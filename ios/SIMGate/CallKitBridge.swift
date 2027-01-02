import Foundation
import CallKit
import AVFoundation
#if canImport(LiveCommunicationKit)
import LiveCommunicationKit
#endif

/// Bridges SIMGate incoming calls to the system call UI.
///
/// A plain local notification can only show a banner; the full-screen
/// incoming-call screen (lock screen / background, with the system ringtone)
/// requires reporting the call. There is no APNs VoIP push in a LAN-only
/// setup: this works while the app is still alive in the background (kept by
/// the audio keep-alive), and is used only for calls arriving while the app
/// is not in the foreground. In the foreground the app's own full-screen
/// incoming screen stays in charge.
///
/// Two system backends share the same call bookkeeping (callID <-> UUID,
/// connected / system-answered sets, audio-session activation state):
/// - **CallKit** (`CXProvider`), the default everywhere.
/// - **LiveCommunicationKit** (`ConversationManager`, iOS 17.4+), the
///   framework Apple provides on iPhones sold in mainland China where
///   CallKit VoIP reporting is refused with `unentitled`. The bridge switches
///   to it automatically for the same call when CallKit refuses, and sticks
///   with it (persisted) once it accepts; `resetUnavailable()` clears that.
final class CallKitBridge: NSObject, CXProviderDelegate {
    static let shared = CallKitBridge()

    /// Called when the user answers from the system call UI.
    var onAnswer: ((String) -> Void)?
    /// Called when the user ends/declines from the system call UI.
    var onEnd: ((String) -> Void)?
    /// System accepted the report (the system incoming UI is now in charge).
    var onReportAccepted: ((String) -> Void)?
    /// Reporting failed (e.g. CallKit unavailable): fall back to notifications.
    var onReportFailed: ((String, String?) -> Void)?
    /// The system call UI toggled mute (lock screen / Control Center /
    /// Dynamic Island). The provider owns muting the actual audio stream.
    var onMuteChanged: ((String, Bool) -> Void)?
    /// The system call UI's keypad sent DTMF digits (CXPlayDTMFCallAction).
    /// The provider forwards each one to the device over the DTMF API.
    var onDTMF: ((String, String) -> Void)?
    /// A system action referenced a call UUID we no longer track
    /// (e.g. the system rebuilt its call UI after an audio reset). It was
    /// ignored instead of being applied to an unrelated call; reported for
    /// the audio log.
    var onStaleAction: ((String) -> Void)?
    /// Diagnostic log sink (audio log).
    var onNote: ((String) -> Void)?
    /// Whether the app currently wants speaker output; re-applied when
    /// the system (re)activates the audio session (didActivate resets the route).
    var speakerWanted: (() -> Bool)?

    private let provider: CXProvider
    private let lock = NSLock()
    private var reportedUUIDs: [String: UUID] = [:]   // callID -> system UUID
    private var callIDByUUID: [UUID: String] = [:]
    private var backendByUUID: [UUID: CallAudioPolicy.SystemCallBackend] = [:]
    private var connectedUUIDs: Set<UUID> = []
    private var systemAnsweredUUIDs: Set<UUID> = []
    private var audioActive = false
    /// Incremented on every didActivate; lets CallAudio spot an engine that
    /// was built before the latest system session (re)configuration.
    private var activationSeq = 0
    /// System actions that arrived for an unknown call UUID.
    private var staleActions = 0
    /// Latched: no system call UI worked for this build (CallKit refused
    /// with `unentitled` and LiveCommunicationKit is unavailable or failed).
    /// The in-app ringer + notifications take over until the app build changes
    /// or the user explicitly retries.
    private var unentitledLatched = false
    private let unavailableKey = "simgate.callkit.unentitledStamp"
    private let preferenceKey = "simgate.callui.preference"
    private let restrictedKey = "simgate.callui.callkitRestricted"
    /// CallKit refused with `unentitled` before and LiveCommunicationKit
    /// accepted: go straight to LiveCommunicationKit from now on (persisted).
    private var callKitRestricted = false
    private var backendPreference: CallAudioPolicy.CallUIPreference = .auto
    /// `LiveCommKitBridge` once created (typed as AnyObject so the property
    /// works below the framework's iOS 17.4 availability).
    private var lckBridge: AnyObject?

    /// Fixed explanation shown in Settings when the system UI latch is set.
    static let unavailableMessage = "系统拒绝了系统来电界面权限（CallKit 与 LiveCommunicationKit 均不可用，或本系统版本不支持 LiveCommunicationKit），已自动降级为应用内铃声 + 重复通知提醒；系统来电界面的静音/键盘/扬声器按钮暂不可用。更新 App 版本后会自动重试，也可以在设置里点「重试」。"

    /// True on iOS 17.4+ with the LiveCommunicationKit SDK available.
    static var supportsLiveCommunicationKit: Bool {
        #if canImport(LiveCommunicationKit)
        if #available(iOS 17.4, *) { return true }
        #endif
        return false
    }

    /// Identity of the running build; a new version/build retries the system UI.
    private static var buildStamp: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return CallAudioPolicy.callKitUnavailableStamp(version: version, build: build)
    }

    private override init() {
        let cfg = CXProviderConfiguration(localizedName: "SIMGate")
        cfg.supportsVideo = false
        cfg.maximumCallGroups = 1
        cfg.maximumCallsPerCallGroup = 1
        cfg.supportedHandleTypes = [.phoneNumber]
        cfg.includesCallsInRecents = false
        provider = CXProvider(configuration: cfg)
        super.init()
        provider.setDelegate(self, queue: .main)
        if UserDefaults.standard.string(forKey: unavailableKey) == Self.buildStamp {
            unentitledLatched = true
        }
        let raw = UserDefaults.standard.string(forKey: preferenceKey) ?? ""
        backendPreference = CallAudioPolicy.CallUIPreference(rawValue: raw) ?? .auto
        callKitRestricted = UserDefaults.standard.bool(forKey: restrictedKey)
    }

    /// Backend the next incoming report would use (diagnostics / Settings).
    var activeBackend: CallAudioPolicy.SystemCallBackend {
        lock.lock()
        let pref = backendPreference
        let restricted = callKitRestricted
        lock.unlock()
        return CallAudioPolicy.resolvedBackend(
            preference: pref,
            callKitRestricted: restricted,
            supportsLiveCommunicationKit: Self.supportsLiveCommunicationKit)
    }

    var activeBackendLabel: String { activeBackend.label }

    /// The backend that currently owns `callID` (nil when not reported).
    func backend(callID: String) -> CallAudioPolicy.SystemCallBackend? {
        lock.lock()
        defer { lock.unlock() }
        return reportedUUIDs[callID].flatMap { backendByUUID[$0] }
    }

    /// Non-nil while the system call UI is latched off for this build.
    var unavailableReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return unentitledLatched ? Self.unavailableMessage : nil
    }

    /// Clear the system-UI latch / restricted decision so the next incoming
    /// call tries CallKit again (user pressed retry / toggled the setting).
    func resetUnavailable() {
        lock.lock()
        unentitledLatched = false
        callKitRestricted = false
        backendPreference = .auto
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: unavailableKey)
        UserDefaults.standard.removeObject(forKey: restrictedKey)
        UserDefaults.standard.removeObject(forKey: preferenceKey)
    }

    /// Number of system actions ignored for an unknown call UUID (diagnostics).
    var staleActionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return staleActions
    }

    private func noteStaleAction(_ name: String) {
        lock.lock()
        staleActions += 1
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onStaleAction?(name) }
    }

    private func note(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onNote?(text) }
    }

    // MARK: - LiveCommunicationKit glue

    #if canImport(LiveCommunicationKit)
    @available(iOS 17.4, *)
    private func liveBridge() -> LiveCommKitBridge {
        if let existing = lckBridge as? LiveCommKitBridge { return existing }
        let bridge = LiveCommKitBridge()
        bridge.onAnswerUUID = { [weak self] uuid in self?.handleSystemAnswer(uuid) }
        bridge.onEndUUID = { [weak self] uuid in self?.handleSystemEnd(uuid) }
        bridge.onMuteUUID = { [weak self] uuid, muted in
            guard let self, let id = self.callID(for: uuid) else { return }
            DispatchQueue.main.async { self.onMuteChanged?(id, muted) }
        }
        bridge.onDTMFUUID = { [weak self] uuid, digits in
            guard let self, let id = self.callID(for: uuid), !digits.isEmpty else { return }
            DispatchQueue.main.async { self.onDTMF?(id, digits) }
        }
        bridge.onAudioActivate = { [weak self] session in self?.systemDidActivate(session) }
        bridge.onAudioDeactivate = { [weak self] _ in self?.systemDidDeactivate() }
        bridge.onReset = { [weak self] in self?.handleSystemReset() }
        lckBridge = bridge
        return bridge
    }
    #endif

    private func liveReport(uuid: UUID,
                            callID: String,
                            number: String,
                            title: String,
                            afterCallKitRefusal: Bool) {
        #if canImport(LiveCommunicationKit)
        if #available(iOS 17.4, *) {
            let bridge = liveBridge()
            bridge.report(uuid: uuid, number: number, displayName: title) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.lock.lock()
                    self.reportedUUIDs[callID] = nil
                    self.callIDByUUID[uuid] = nil
                    self.backendByUUID[uuid] = nil
                    self.unentitledLatched = true
                    self.lock.unlock()
                    UserDefaults.standard.set(Self.buildStamp, forKey: self.unavailableKey)
                    let message = "系统来电界面不可用（CallKit 被拒，LiveCommunicationKit 也失败）：\(error.localizedDescription)"
                    self.note("live communication kit report failed call=\(callID) err=\(error.localizedDescription)")
                    DispatchQueue.main.async { self.onReportFailed?(callID, message) }
                    return
                }
                // LiveCommunicationKit accepted the call: remember that CallKit
                // is restricted on this device and use LiveCommunicationKit
                // directly for the following calls.
                self.lock.lock()
                self.callKitRestricted = true
                let stillManaged = self.reportedUUIDs[callID] == uuid
                self.lock.unlock()
                if afterCallKitRefusal || stillManaged {
                    UserDefaults.standard.set(true, forKey: self.restrictedKey)
                }
                self.note("live communication kit accepted call=\(callID)")
                DispatchQueue.main.async { self.onReportAccepted?(callID) }
            }
            return
        }
        #endif
        // LiveCommunicationKit is not available: latch the local fallback.
        lock.lock()
        reportedUUIDs[callID] = nil
        callIDByUUID[uuid] = nil
        backendByUUID[uuid] = nil
        unentitledLatched = true
        lock.unlock()
        UserDefaults.standard.set(Self.buildStamp, forKey: unavailableKey)
        DispatchQueue.main.async { [weak self] in
            self?.onReportFailed?(callID, Self.unavailableMessage)
        }
    }

    private func liveEnd(uuid: UUID, reason: CXCallEndedReason) {
        #if canImport(LiveCommunicationKit)
        if #available(iOS 17.4, *) {
            let lckReason: Conversation.EndedReason
            switch reason {
            case .declinedElsewhere, .unanswered:
                lckReason = .unanswered
            default:
                lckReason = .remoteEnded
            }
            liveBridge().end(uuid: uuid, reason: lckReason)
        }
        #endif
    }

    // MARK: - Reporting

    /// Report an incoming call to the system. Returns true when the request
    /// was accepted; an asynchronous refusal arrives via `onReportFailed`.
    @discardableResult
    func reportIncoming(callID: String, number: String, callerName: String? = nil) -> Bool {
        lock.lock()
        if unentitledLatched {
            // No system UI worked for this build: fall back to the local
            // ringer + notifications without knocking again.
            lock.unlock()
            return false
        }
        if reportedUUIDs[callID] != nil {
            lock.unlock()
            return true
        }
        let backend = CallAudioPolicy.resolvedBackend(
            preference: backendPreference,
            callKitRestricted: callKitRestricted,
            supportsLiveCommunicationKit: Self.supportsLiveCommunicationKit)
        let uuid = UUID()
        reportedUUIDs[callID] = uuid
        callIDByUUID[uuid] = callID
        backendByUUID[uuid] = backend
        lock.unlock()

        let numberText = number.isEmpty ? "未知号码" : number
        let title = (callerName?.isEmpty == false) ? callerName! : "SIMGate"
        if backend == .liveCommunicationKit {
            liveReport(uuid: uuid, callID: callID, number: numberText, title: title, afterCallKitRefusal: false)
            return true
        }

        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .phoneNumber, value: numberText)
        update.localizedCallerName = title
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = true
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            guard let self else { return }
            if let error {
                let ns = error as NSError
                let kind = CallAudioPolicy.classifyIncomingReportFailure(domain: ns.domain, code: ns.code)
                if kind == .duplicateUUID {
                    // Already reported (e.g. the system still shows it): fine.
                    DispatchQueue.main.async { self.onReportAccepted?(callID) }
                    return
                }
                self.lock.lock()
                let pref = self.backendPreference
                let supported = Self.supportsLiveCommunicationKit
                self.lock.unlock()
                let action = CallAudioPolicy.incomingFailureAction(
                    kind: kind, preference: pref, supportsLiveCommunicationKit: supported)
                if action == .fallbackToLiveCommunicationKit {
                    self.note("callkit refused (unentitled) call=\(callID); retrying via LiveCommunicationKit")
                    self.liveReport(uuid: uuid, callID: callID, number: numberText, title: title,
                                    afterCallKitRefusal: true)
                    return
                }
                var latched = false
                self.lock.lock()
                self.reportedUUIDs[callID] = nil
                self.callIDByUUID[uuid] = nil
                self.backendByUUID[uuid] = nil
                if action == .latchUnavailable {
                    self.unentitledLatched = true
                    latched = true
                }
                self.lock.unlock()
                if latched {
                    UserDefaults.standard.set(Self.buildStamp, forKey: self.unavailableKey)
                }
                let message = latched
                    ? "\(Self.unavailableMessage)（\(ns.domain) \(ns.code): \(error.localizedDescription)）"
                    : error.localizedDescription
                DispatchQueue.main.async { self.onReportFailed?(callID, message) }
            } else {
                DispatchQueue.main.async { self.onReportAccepted?(callID) }
            }
        }
        return true
    }

    /// Mark a reported call connected (user answered, in-app or in the system UI).
    func markConnected(callID: String) {
        lock.lock()
        guard let uuid = reportedUUIDs[callID], !connectedUUIDs.contains(uuid) else {
            lock.unlock()
            return
        }
        connectedUUIDs.insert(uuid)
        let backend = backendByUUID[uuid] ?? .callKit
        lock.unlock()
        guard backend == .callKit else {
            // LiveCommunicationKit marks the conversation connected through
            // `JoinConversationAction.fulfill(dateConnected:)` in its delegate.
            return
        }
        // CallKit has no "connectedAt" report call; refresh the call metadata
        // so the system call UI reflects the now-active call.
        let update = CXCallUpdate()
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = true
        provider.reportCall(with: uuid, updated: update)
    }

    /// Remove a call from the system call UI (ended, missed, declined).
    func endCall(callID: String, reason: CXCallEndedReason = .remoteEnded) {
        lock.lock()
        guard let uuid = reportedUUIDs.removeValue(forKey: callID) else {
            lock.unlock()
            return
        }
        callIDByUUID[uuid] = nil
        connectedUUIDs.remove(uuid)
        systemAnsweredUUIDs.remove(uuid)
        let backend = backendByUUID.removeValue(forKey: uuid) ?? .callKit
        lock.unlock()
        if backend == .liveCommunicationKit {
            liveEnd(uuid: uuid, reason: reason)
        } else {
            provider.reportCall(with: uuid, endedAt: nil, reason: reason)
        }
    }

    /// Number of calls the system UI currently knows about (diagnostics).
    var reportedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reportedUUIDs.count
    }

    /// End every reported call except `callID`. A stale report left over from
    /// an earlier call keeps the system call UI around and can make the system
    /// treat the audio session as owned by another call, which surfaces as
    /// OSStatus 560557684 ('!int') when we try to activate it.
    func endCalls(except callID: String, reason: CXCallEndedReason = .answeredElsewhere) {
        lock.lock()
        let stale = reportedUUIDs.filter { $0.key != callID }
        var lckUUIDs: [UUID] = []
        var callKitUUIDs: [UUID] = []
        for (id, uuid) in stale {
            reportedUUIDs[id] = nil
            callIDByUUID[uuid] = nil
            connectedUUIDs.remove(uuid)
            systemAnsweredUUIDs.remove(uuid)
            let backend = backendByUUID.removeValue(forKey: uuid) ?? .callKit
            if backend == .liveCommunicationKit { lckUUIDs.append(uuid) } else { callKitUUIDs.append(uuid) }
        }
        lock.unlock()
        for uuid in callKitUUIDs {
            provider.reportCall(with: uuid, endedAt: nil, reason: reason)
        }
        for uuid in lckUUIDs {
            liveEnd(uuid: uuid, reason: reason)
        }
    }

    func isManaging(callID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reportedUUIDs[callID] != nil
    }

    /// True when the user answered this call from the system UI (lock screen /
    /// banner). Only then will the system activate the audio session for us;
    /// a pending report that was never answered will not.
    func isSystemAnswered(callID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let uuid = reportedUUIDs[callID] else { return false }
        return systemAnsweredUUIDs.contains(uuid)
    }

    /// True while any system call UI call is still reported (used to keep our
    /// own session deactivation from fighting the system for the session).
    var managesAnyCall: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !reportedUUIDs.isEmpty
    }

    /// The call is being answered from the in-app screen while a system report
    /// for it is still pending (app was background when it rang, then the user
    /// opened the app and tapped 接听). A pending system call keeps the system
    /// from activating our AVAudioSession (OSStatus 560557684 '!int'), so end
    /// the pending report first and take the session over ourselves. Returns
    /// true when a report was ended.
    @discardableResult
    func endPendingCallForInAppAnswer(callID: String) -> Bool {
        lock.lock()
        let uuid = reportedUUIDs[callID]
        let answered = uuid.map { systemAnsweredUUIDs.contains($0) } ?? false
        var backend = CallAudioPolicy.SystemCallBackend.callKit
        if let uuid, !answered {
            reportedUUIDs[callID] = nil
            callIDByUUID[uuid] = nil
            connectedUUIDs.remove(uuid)
            systemAnsweredUUIDs.remove(uuid)
            backend = backendByUUID.removeValue(forKey: uuid) ?? .callKit
        }
        lock.unlock()
        if let uuid, !answered {
            if backend == .liveCommunicationKit {
                liveEnd(uuid: uuid, reason: .remoteEnded)
            } else {
                provider.reportCall(with: uuid, endedAt: nil, reason: .answeredElsewhere)
            }
            return true
        }
        return false
    }

    /// The system activates the audio session after the user answers; wait
    /// for that before starting AVAudioEngine instead of calling
    /// setActive(true) ourselves (which would fight the system for the session).
    func waitForAudioSessionActivation(timeout: TimeInterval = 2.5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isAudioSessionActive() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isAudioSessionActive()
    }

    private func isAudioSessionActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return audioActive
    }

    /// Number of system didActivate callbacks so far (diagnostics / engine
    /// freshness checks).
    var activationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activationSeq
    }

    private func callID(for uuid: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return callIDByUUID[uuid]
    }

    private func forget(uuid: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let id = callIDByUUID.removeValue(forKey: uuid)
        if let id { reportedUUIDs[id] = nil }
        connectedUUIDs.remove(uuid)
        systemAnsweredUUIDs.remove(uuid)
        backendByUUID.removeValue(forKey: uuid)
        return id
    }

    // MARK: - System call-UI actions (shared by both backends)

    private func handleSystemAnswer(_ uuid: UUID) {
        lock.lock()
        guard callIDByUUID[uuid] != nil else {
            lock.unlock()
            noteStaleAction("answer")
            return
        }
        systemAnsweredUUIDs.insert(uuid)
        let id = callIDByUUID[uuid]
        lock.unlock()
        if let id {
            DispatchQueue.main.async { [weak self] in self?.onAnswer?(id) }
        }
    }

    private func handleSystemEnd(_ uuid: UUID) {
        let id = forget(uuid: uuid)
        guard let id else {
            noteStaleAction("end")
            return
        }
        DispatchQueue.main.async { [weak self] in self?.onEnd?(id) }
    }

    private func handleSystemReset() {
        lock.lock()
        let ids = Array(reportedUUIDs.keys)
        reportedUUIDs.removeAll()
        callIDByUUID.removeAll()
        backendByUUID.removeAll()
        connectedUUIDs.removeAll()
        systemAnsweredUUIDs.removeAll()
        audioActive = false
        lock.unlock()
        for id in ids {
            DispatchQueue.main.async { [weak self] in self?.onEnd?(id) }
        }
    }

    private func systemDidActivate(_ audioSession: AVAudioSession) {
        // The system owns activation here: only configure the category/mode
        // (never setActive) and let CallAudio start its engine on this session.
        // Re-applying setCategory to a session that already carries the voice
        // category resets the I/O of an AVAudioEngine running on it: the
        // engine keeps reporting isRunning=true while its input tap goes
        // silent (observed as micPeak=0 for a whole call). Only set it when
        // something actually differs.
        if CallAudioPolicy.didActivateNeedsCategory(
            categoryIsPlayAndRecord: audioSession.category == .playAndRecord,
            modeIsVoiceChat: audioSession.mode == .voiceChat,
            allowBluetoothSet: audioSession.categoryOptions.contains(.allowBluetooth)) {
            try? audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        }
        // Activation resets the output route; re-assert speaker/earpiece.
        if let want = speakerWanted?() {
            try? audioSession.overrideOutputAudioPort(
                CallAudioPolicy.overrideToSpeaker(speakerOn: want) ? .speaker : .none)
        }
        lock.lock()
        audioActive = true
        activationSeq += 1
        lock.unlock()
    }

    private func systemDidDeactivate() {
        lock.lock()
        audioActive = false
        lock.unlock()
    }

    // MARK: - CXProviderDelegate

    func providerDidReset(_ provider: CXProvider) {
        handleSystemReset()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let id = callID(for: action.callUUID)
        if id == nil { noteStaleAction("answer") }
        action.fulfill()
        if id != nil {
            lock.lock()
            systemAnsweredUUIDs.insert(action.callUUID)
            lock.unlock()
            handleSystemAnswer(action.callUUID)
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let id = forget(uuid: action.callUUID)
        action.fulfill()
        guard let id else {
            noteStaleAction("end")
            return
        }
        DispatchQueue.main.async { [weak self] in self?.onEnd?(id) }
    }

    func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        if callID(for: action.callUUID) == nil { noteStaleAction("hold") }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        let id = callID(for: action.callUUID)
        action.fulfill()
        guard let id else {
            noteStaleAction("mute")
            return
        }
        let muted = action.isMuted
        DispatchQueue.main.async { [weak self] in self?.onMuteChanged?(id, muted) }
    }

    func provider(_ provider: CXProvider, perform action: CXSetGroupCallAction) {
        if callID(for: action.callUUID) == nil { noteStaleAction("group") }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        action.fulfill()
        let id = callID(for: action.callUUID)
        let digits = action.digits
        guard let id else {
            noteStaleAction("dtmf")
            return
        }
        guard !digits.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in self?.onDTMF?(id, digits) }
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        if callID(for: action.callUUID) == nil { noteStaleAction("start") }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        systemDidActivate(audioSession)
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        systemDidDeactivate()
    }
}
