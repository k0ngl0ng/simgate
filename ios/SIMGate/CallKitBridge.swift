import Foundation
import CallKit
import AVFoundation

/// Bridges SIMGate incoming calls to the system CallKit UI.
///
/// A plain local notification can only show a banner; the full-screen
/// incoming-call screen (lock screen / background, with the system ringtone)
/// requires reporting the call to CallKit via `reportNewIncomingCall`.
/// There is no APNs VoIP push in a LAN-only setup: this works while the app
/// is still alive in the background (kept by the audio keep-alive), and is
/// used only for calls arriving while the app is not in the foreground. In
/// the foreground the app's own full-screen incoming screen stays in charge.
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
    /// A system CallKit action referenced a call UUID we no longer track
    /// (e.g. the system rebuilt its call UI after an audio reset). It was
    /// ignored instead of being applied to an unrelated call; reported for
    /// the audio log.
    var onStaleAction: ((String) -> Void)?
    /// Whether the app currently wants speaker output; re-applied when
    /// CallKit (re)activates the audio session (didActivate resets the route).
    var speakerWanted: (() -> Bool)?

    private let provider: CXProvider
    private let lock = NSLock()
    private var reportedUUIDs: [String: UUID] = [:]   // callID -> CallKit UUID
    private var callIDByUUID: [UUID: String] = [:]
    private var connectedUUIDs: Set<UUID> = []
    private var systemAnsweredUUIDs: Set<UUID> = []
    private var audioActive = false
    /// Incremented on every didActivate; lets CallAudio spot an engine that
    /// was built before the latest CallKit session (re)configuration.
    private var activationSeq = 0
    /// System actions that arrived for an unknown call UUID.
    private var staleActions = 0
    /// Latched: `reportNewIncomingCall` failed with `unentitled` for this
    /// build. CallKit stays off (local ringer + notifications take over)
    /// until the app build changes or the user explicitly retries.
    private var unentitledLatched = false
    private let unavailableKey = "simgate.callkit.unentitledStamp"

    /// Fixed explanation shown in Settings when the unentitled latch is set.
    static let unavailableMessage = "系统拒绝了 CallKit 来电界面权限（unentitled），已自动降级为应用内铃声 + 重复通知提醒；系统来电界面的静音/键盘/扬声器按钮暂不可用。更新 App 版本后会自动重试，也可以在设置里点「重试」。"

    /// Identity of the running build; a new version/build retries CallKit.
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
    }

    /// Non-nil while CallKit is latched off for this build (unentitled).
    var unavailableReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return unentitledLatched ? Self.unavailableMessage : nil
    }

    /// Clear the unentitled latch so the next incoming call tries CallKit
    /// again (user pressed retry / toggled the setting).
    func resetUnavailable() {
        lock.lock()
        unentitledLatched = false
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: unavailableKey)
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

    // MARK: - Reporting

    /// Report an incoming call to the system. Returns true when the request
    /// was accepted; an asynchronous refusal arrives via `onReportFailed`.
    @discardableResult
    func reportIncoming(callID: String, number: String, callerName: String? = nil) -> Bool {
        lock.lock()
        if unentitledLatched {
            // CallKit refused us as unentitled for this build: fall back to
            // the local ringer + notifications without knocking again.
            lock.unlock()
            return false
        }
        if reportedUUIDs[callID] != nil {
            lock.unlock()
            return true
        }
        let uuid = UUID()
        reportedUUIDs[callID] = uuid
        callIDByUUID[uuid] = callID
        lock.unlock()

        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .phoneNumber, value: number.isEmpty ? "未知号码" : number)
        update.localizedCallerName = (callerName?.isEmpty == false) ? callerName : "SIMGate"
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
                var latched = false
                self.lock.lock()
                self.reportedUUIDs[callID] = nil
                self.callIDByUUID[uuid] = nil
                if CallAudioPolicy.shouldLatchCallKitUnavailable(kind) {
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

    /// Mark a reported call connected (user answered, in-app or in CallKit).
    func markConnected(callID: String) {
        lock.lock()
        guard let uuid = reportedUUIDs[callID], !connectedUUIDs.contains(uuid) else {
            lock.unlock()
            return
        }
        connectedUUIDs.insert(uuid)
        lock.unlock()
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
        lock.unlock()
        provider.reportCall(with: uuid, endedAt: nil, reason: reason)
    }

    /// Number of calls CallKit currently knows about (diagnostics).
    var reportedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reportedUUIDs.count
    }

    /// End every reported CallKit call except `callID`. A stale report left
    /// over from an earlier call keeps the system call UI around and can make
    /// the system treat the audio session as owned by another call, which
    /// surfaces as OSStatus 560557684 ('!int') when we try to activate it.
    func endCalls(except callID: String, reason: CXCallEndedReason = .answeredElsewhere) {
        lock.lock()
        let stale = reportedUUIDs.filter { $0.key != callID }
        for (id, uuid) in stale {
            reportedUUIDs[id] = nil
            callIDByUUID[uuid] = nil
            connectedUUIDs.remove(uuid)
            systemAnsweredUUIDs.remove(uuid)
        }
        lock.unlock()
        for (_, uuid) in stale {
            provider.reportCall(with: uuid, endedAt: nil, reason: reason)
        }
    }

    func isManaging(callID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reportedUUIDs[callID] != nil
    }

    /// True when the user answered this call from the system CallKit UI (lock
    /// screen / banner). Only then will CallKit activate the audio session for
    /// us; a pending report that was never answered in CallKit will not.
    func isSystemAnswered(callID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let uuid = reportedUUIDs[callID] else { return false }
        return systemAnsweredUUIDs.contains(uuid)
    }

    /// True while any CallKit call is still reported (used to keep our own
    /// session deactivation from fighting CallKit for the audio session).
    var managesAnyCall: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !reportedUUIDs.isEmpty
    }

    /// The call is being answered from the in-app screen while a CallKit
    /// report for it is still pending (app was background when it rang, then
    /// the user opened the app and tapped 接听). A pending CallKit call keeps
    /// the system from activating our AVAudioSession (OSStatus 560557684
    /// '!int'), so end the pending report first and take the session over
    /// ourselves. Returns true when a report was ended.
    @discardableResult
    func endPendingCallForInAppAnswer(callID: String) -> Bool {
        lock.lock()
        let uuid = reportedUUIDs[callID]
        let answered = uuid.map { systemAnsweredUUIDs.contains($0) } ?? false
        if let uuid, !answered {
            reportedUUIDs[callID] = nil
            callIDByUUID[uuid] = nil
            connectedUUIDs.remove(uuid)
            systemAnsweredUUIDs.remove(uuid)
        }
        lock.unlock()
        if let uuid, !answered {
            provider.reportCall(with: uuid, endedAt: nil, reason: .answeredElsewhere)
            return true
        }
        return false
    }

    /// CallKit activates the audio session after the user answers; wait for
    /// that before starting AVAudioEngine instead of calling setActive(true)
    /// ourselves (which would fight CallKit for the session).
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

    /// Number of CallKit didActivate callbacks so far (diagnostics / engine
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
        return id
    }

    // MARK: - CXProviderDelegate

    func providerDidReset(_ provider: CXProvider) {
        lock.lock()
        let ids = Array(reportedUUIDs.keys)
        reportedUUIDs.removeAll()
        callIDByUUID.removeAll()
        connectedUUIDs.removeAll()
        systemAnsweredUUIDs.removeAll()
        audioActive = false
        lock.unlock()
        for id in ids {
            DispatchQueue.main.async { [weak self] in self?.onEnd?(id) }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        let id = callID(for: action.callUUID)
        if id != nil {
            lock.lock()
            systemAnsweredUUIDs.insert(action.callUUID)
            lock.unlock()
        } else {
            noteStaleAction("answer")
        }
        action.fulfill()
        if let id {
            DispatchQueue.main.async { [weak self] in self?.onAnswer?(id) }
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
        // CallKit owns activation here: only configure the category/mode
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

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        lock.lock()
        audioActive = false
        lock.unlock()
    }
}
