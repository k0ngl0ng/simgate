import Foundation
import SwiftUI
import Combine
import AVFoundation
import UIKit
import Contacts
import UserNotifications

enum ConnectionState: Equatable {
    case connecting
    case online
    case offline(String)

    var isOnline: Bool {
        if case .online = self { return true }
        return false
    }

    var isOffline: Bool {
        if case .offline = self { return true }
        return false
    }

    var text: String {
        switch self {
        case .connecting: return "正在连接…"
        case .online: return "在线"
        case .offline(let msg): return msg.isEmpty ? "离线" : "离线 · \(msg)"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    // UI state
    @Published var paired = false
    /// Remembered devices (Keychain-backed) and the active one. Switching
    /// reuses each device's own token/CA; only one device is connected at a
    /// time.
    @Published var devices: [PairedDevice] = []
    @Published var currentDeviceID: String?
    @Published var info: DeviceInfo?
    @Published var status: StatusResponse?
    @Published var simInfo: SIMInfo?
    @Published var connection: ConnectionState = .connecting
    @Published var sms: [SMS] = []
    @Published var calls: [Call] = []
    @Published var focusCall: Call?
    @Published var callScreenPresented = false {
        didSet {
            if oldValue && !callScreenPresented { lastCallScreenClosedAt = Date() }
        }
    }
    /// A call that just ended locally. It stays on screen for a short
    /// "通话已结束" beat before the call screen is dismissed: the device takes
    /// ~2 s to confirm a hang-up, and without a visible end state a second
    /// tap landed on the dialer underneath (its call button sits exactly
    /// where the red hang-up button was) and redialed.
    @Published var endingCall: Call?
    /// When the call screen last closed; the dialer ignores its call button
    /// for a short window after that (same mis-tap guard).
    var lastCallScreenClosedAt: Date?
    @Published var history: [HistoryEntry] = []
    @Published var lastError: String?

    /// Idempotency keys for SMS send / dial (v0.9.1). An intent keeps its
    /// request_id until it succeeds, so a manual retry after a timeout or a
    /// dropped connection reuses the same key and the device replays the
    /// original result instead of sending / dialing twice.
    private var smsIntentIDs: [String: (id: String, at: Date)] = [:]
    private var dialIntent: (number: String, id: String, at: Date)?
    private let intentTTL: TimeInterval = 300
    @Published var pairing = false
    @Published var baseURLText = "https://192.168.9.1:8443"
    @Published var keepAliveEnabled = true
    /// Battery saver: idle status polling backs off from 2 s to 15 s and the
    /// app relies on the SSE event stream; while a call is live it polls at
    /// 1 s. Off keeps the original fixed 2 s fallback polling.
    @Published var batterySaver = false
    /// Auto-reconnect after the event stream drops: the offline banner shows
    /// a countdown and lets the user pause/resume or retry immediately.
    @Published var autoReconnect = true
    @Published var reconnectSeconds = 0
    /// Cached offline region labels keyed by normalized number.
    @Published var regionCache: [String: String] = [:]
    private var regionRequested: Set<String> = []
    /// Selected incoming-call ringtone and alert notification tone (raw
    /// values of `Ringtone` / `NotificationTone`).
    @Published var ringtone = Ringtone.classic.rawValue
    @Published var notificationTone = NotificationTone.tritone.rawValue
    @Published var audioNotice: String?
    @Published var dtmfError: String?
    /// Background/locked incoming calls use the system CallKit UI when on;
    /// otherwise the app's own ringtone + notification reminders are used and
    /// tapping the notification opens the full-screen incoming screen.
    @Published var useSystemCallUI = true
    /// Last CallKit reportNewIncomingCall failure message, shown in Settings.
    @Published var callKitError: String?
    /// CallKit was refused with `unentitled` for this build and is latched
    /// off (local ringer + notifications take over) until retried / updated.
    @Published var callKitUnavailable = false
    /// Currently applied alternate app icon name (nil = default AppIcon).
    @Published var appIconName: String?
    /// System contacts (read-only snapshot; empty until access is granted).
    @Published var contacts: [ContactItem] = []
    @Published var contactsAuthorized = false
    @Published var contactsDenied = false
    @Published var contactsLoading = false
    /// Selected bottom tab, and a pending "open conversation" request coming
    /// from a contact card or the `simgate://sms` deep link.
    @Published var selectedTab: AppTab = .recents
    @Published var pendingSMS: PendingSMS?
    /// Local unread counters that drive the app icon badge and the tab badges:
    /// incoming SMS not yet opened in their conversation, and missed incoming
    /// calls not yet seen in Recents. The device API has no mark-read endpoint,
    /// so the acknowledged IDs are stored on this phone.
    @Published var unreadSMSCount = 0
    @Published var unseenMissedCount = 0
    var badgeCount: Int { unreadSMSCount + unseenMissedCount }

    let callAudio = CallAudio()
    private let ringer = Ringer()
    private let keepAlive = KeepAlive()

    private var api: APIClient?
    private var eventsTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var audioTaskToken: UUID?
    private var audioCallID: String?
    private var audioUnavailableCallID: String?
    /// Forwards CallAudio's objectWillChange to the model so views observing
    /// only `model` (call screen mute/speaker buttons, audio diagnostics)
    /// refresh the moment a control or the stream state changes.
    private var audioCancellable: AnyCancellable?

    // SMS bookkeeping
    private var knownSMSIDs: Set<String> = []
    private var smsInitialized = false

    // Call bookkeeping
    private var liveCallIDs: Set<String> = []
    private var callInfoMap: [String: Call] = [:]
    private var connectedForCall: [String: Date] = [:]
    private var historyRecorded: Set<String> = []
    private var declinedIDs: Set<String> = []
    private var ringingCallID: String?
    /// In-app answered calls (id → tap time). A stale /status poll or SSE
    /// snapshot that still says "ringing" is overridden to "active" for a
    /// short grace window so the UI does not flip back to the incoming-call
    /// screen (and tear down the audio that just started) before the device
    /// acknowledges the answer.
    private var answeredAt: [String: Date] = [:]
    /// Calls whose hang-up request is in flight (drives the "正在挂断…" state).
    @Published private(set) var hangingUpIDs: Set<String> = []
    private var endingTask: Task<Void, Never>?

    private var isAppActive = true
    /// CallKit reports waiting for the system's accept/refuse callback, plus
    /// the per-call watchdog that falls back locally if CallKit never answers.
    private var callKitPending: Set<String> = []
    private var callKitWatchdogs: [String: Task<Void, Never>] = [:]
    private var booted = false

    // Badge bookkeeping: IDs of SMS / missed calls already seen on this phone.
    private var ackedSMSIDs: Set<String> = []
    private var ackedMissedIDs: Set<String> = []
    /// Incoming SMS for this conversation are auto-acknowledged while it is
    /// actually on screen and the app is active.
    private var visibleSMSPeer: String?
    private var needsSMSBaseline = false

    // Contacts bookkeeping
    private var contactNames: [String: String] = [:]
    private var contactsFetched = false

    static let legacyDeviceID = "legacy"
    var currentDevice: PairedDevice? {
        guard let id = currentDeviceID else { return nil }
        return devices.first { $0.id == id }
    }
    /// True while a call is dialing / ringing / active; switching or pairing
    /// another device is blocked until it is hung up.
    var hasActiveCall: Bool {
        focusCall != nil || ringingCallID != nil || !calls.isEmpty
    }

    private let devicesKeychainKey = "devices"
    private let currentDeviceKeychainKey = "currentDevice"
    /// Per-device local data (call history, read/unread IDs). The device
    /// migrated from the single-device layout keeps the original unsuffixed
    /// keys; every other remembered device appends its own id.
    private var deviceKeySuffix: String {
        guard let id = currentDeviceID, id != Self.legacyDeviceID else { return "" }
        return ".\(id)"
    }
    private var historyKey: String { "simgate.history" + deviceKeySuffix }
    private var ackedSMSKey: String { "simgate.ackedSMS" + deviceKeySuffix }
    private var ackedMissedKey: String { "simgate.ackedMissed" + deviceKeySuffix }
    private let keepAliveKey = "simgate.keepAlive"
    private let batterySaverKey = "simgate.batterySaver"
    private let ringtoneKey = "simgate.ringtone"
    private let notificationToneKey = "simgate.notificationTone"
    private let systemCallUIKey = "simgate.callkit"

    // MARK: - Init / persistence

    init() {
        loadDeviceRegistry()
        loadScopedState()
        if UserDefaults.standard.object(forKey: "simgate.keepAlive") != nil {
            keepAliveEnabled = UserDefaults.standard.bool(forKey: "simgate.keepAlive")
        }
        keepAlive.enabled = keepAliveEnabled
        if UserDefaults.standard.object(forKey: "simgate.batterySaver") != nil {
            batterySaver = UserDefaults.standard.bool(forKey: "simgate.batterySaver")
        }
        if let r = UserDefaults.standard.string(forKey: "simgate.ringtone"),
           Ringtone(rawValue: r) != nil || r.hasPrefix("sys:") {
            ringtone = r
        }
        if let t = UserDefaults.standard.string(forKey: "simgate.notificationTone"),
           NotificationTone(rawValue: t) != nil || t.hasPrefix("sys:") {
            notificationTone = t
        }
        if UserDefaults.standard.object(forKey: "simgate.callkit") != nil {
            useSystemCallUI = UserDefaults.standard.bool(forKey: "simgate.callkit")
        } else {
            // Mainland-China region iPhones restrict CallKit VoIP reporting.
            // On iOS 17.4+ LiveCommunicationKit is the sanctioned system call
            // UI there (CallKitBridge falls back to it automatically), so the
            // system UI can stay on by default; without it keep the old
            // app-ringer default for CN.
            let region = Locale.current.region?.identifier ?? ""
            useSystemCallUI = CallAudioPolicy.shouldDefaultSystemCallUI(
                region: region,
                supportsLiveCommunicationKit: CallKitBridge.supportsLiveCommunicationKit)
        }

        if let cur = currentDevice {
            baseURLText = cur.base
            api = APIClient(base: cur.base, token: cur.token, ca: cur.ca)
            paired = true
            mirrorLegacyKeychain(cur)
        }
        appIconName = UIApplication.shared.alternateIconName
        Notifier.shared.requestPermission()
        // System incoming-call UI (CallKit) callbacks.
        CallKitBridge.shared.onAnswer = { [weak self] id in
            Task { @MainActor in self?.answer(id) }
        }
        CallKitBridge.shared.onEnd = { [weak self] id in
            Task { @MainActor in self?.systemEndedCall(id) }
        }
        CallKitBridge.shared.onReportAccepted = { [weak self] id in
            Task { @MainActor in self?.systemIncomingAccepted(id) }
        }
        CallKitBridge.shared.onReportFailed = { [weak self] id, message in
            Task { @MainActor in self?.systemIncomingFailed(id, message: message) }
        }
        CallKitBridge.shared.onMuteChanged = { [weak self] id, muted in
            Task { @MainActor in self?.systemMuteChanged(callID: id, muted: muted) }
        }
        CallKitBridge.shared.onDTMF = { [weak self] id, digits in
            Task { @MainActor in self?.systemDTMFAction(callID: id, digits: digits) }
        }
        CallKitBridge.shared.onStaleAction = { [weak self] name in
            Task { @MainActor in
                self?.callAudio.note("callkit stale action ignored: \(name) uuid unknown")
            }
        }
        CallKitBridge.shared.onNote = { [weak self] text in
            Task { @MainActor in self?.callAudio.note(text) }
        }
        callKitUnavailable = CallKitBridge.shared.unavailableReason != nil
        callAudio.note("system call ui backend=\(CallKitBridge.shared.activeBackendLabel) lckSupported=\(CallKitBridge.supportsLiveCommunicationKit ? 1 : 0) region=\(Locale.current.region?.identifier ?? "?")")
        // Audio coordination diagnostics + keep-alive guard: the silent
        // keep-alive loop must never reset the shared session to .playback
        // while a call or the ringer owns it (that stops the call engine and
        // leaves the call silent in both directions).
        keepAlive.suppressReason = { [weak self] in
            guard let self else { return nil }
            return MainActor.assumeIsolated { self.keepAliveSuppressionReason() }
        }
        keepAlive.onDiag = { [weak self] text in
            Task { @MainActor in self?.callAudio.note(text) }
        }
        ringer.onDiag = { [weak self] text in
            Task { @MainActor in self?.callAudio.note(text) }
        }
        // CallAudio is a nested ObservableObject: SwiftUI views holding only
        // `model` do not observe it unless the model re-publishes its changes.
        // Without this the in-call mute / speaker buttons (and the audio log)
        // only refreshed on the next 2 s status poll, so a tap looked ignored.
        audioCancellable = callAudio.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.objectWillChange.send() }
            } else {
                Task { @MainActor in self.objectWillChange.send() }
            }
        }
        recomputeBadge()
    }

    /// Why the keep-alive silent loop must not touch the audio session now
    /// (nil = it may restart the loop normally).
    private func keepAliveSuppressionReason() -> String? {
        if audioCallID != nil || callAudio.isStreaming || callAudio.isRunning {
            return "call audio active (audioCallID=\(audioCallID ?? "-"))"
        }
        if ringingCallID != nil { return "ringing" }
        return nil
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    // MARK: - Paired devices

    /// Load the remembered devices from the Keychain. Older installs stored a
    /// single `base` / `token` / `ca` set; migrate it to a one-device list
    /// under the fixed `legacy` id so its local history and unread state keep
    /// working under the original unsuffixed keys.
    private func loadDeviceRegistry() {
        if let data = Keychain.get(devicesKeychainKey),
           let list = try? JSONDecoder().decode([PairedDevice].self, from: data),
           !list.isEmpty {
            devices = list
            if let saved = Keychain.string(currentDeviceKeychainKey),
               list.contains(where: { $0.id == saved }) {
                currentDeviceID = saved
            } else {
                currentDeviceID = list.first?.id
            }
            return
        }
        if let base = Keychain.string("base"), let token = Keychain.string("token"),
           !base.isEmpty, !token.isEmpty {
            let legacy = PairedDevice(id: Self.legacyDeviceID, base: base, token: token,
                                      ca: Keychain.get("ca"))
            devices = [legacy]
            currentDeviceID = legacy.id
            saveDeviceRegistry()
        }
    }

    private func saveDeviceRegistry() {
        if let data = try? JSONEncoder().encode(devices) {
            Keychain.set(data, for: devicesKeychainKey)
        }
        if let id = currentDeviceID, !id.isEmpty {
            Keychain.setString(id, currentDeviceKeychainKey)
        } else {
            Keychain.delete(currentDeviceKeychainKey)
        }
    }

    /// Keep the single-device keys in sync with the active device. The
    /// embedded device-admin WebView still reads `token` / `ca` from them.
    private func mirrorLegacyKeychain(_ device: PairedDevice?) {
        guard let device else {
            Keychain.delete("base")
            Keychain.delete("token")
            Keychain.delete("ca")
            return
        }
        Keychain.setString(device.base, "base")
        Keychain.setString(device.token, "token")
        if let ca = device.ca {
            Keychain.set(ca, for: "ca")
        } else {
            Keychain.delete("ca")
        }
    }

    /// Load call history and unread-ID sets for the active device.
    private func loadScopedState() {
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            history = list
        } else {
            history = []
        }
        // Unread state is tracked locally (see unreadSMSCount / unseenMissedCount).
        if let ids = UserDefaults.standard.stringArray(forKey: ackedSMSKey) {
            ackedSMSIDs = Set(ids)
            needsSMSBaseline = false
        } else {
            // First sync on this device: treat SMS already on the device as
            // seen so old conversations do not flood the badge.
            ackedSMSIDs = []
            needsSMSBaseline = true
        }
        if let ids = UserDefaults.standard.stringArray(forKey: ackedMissedKey) {
            ackedMissedIDs = Set(ids)
        } else {
            // Upgrade from a version without badges: the existing Recents list
            // has already been visible, so do not count its missed calls.
            ackedMissedIDs = Set(history.filter { $0.outcome == "missed" }.map { $0.id })
            UserDefaults.standard.set(Array(ackedMissedIDs), forKey: ackedMissedKey)
        }
        unreadSMSCount = 0
        unseenMissedCount = 0
    }

    /// Delete one device's local call history and unread bookkeeping.
    private func clearScopedState(for deviceID: String) {
        let suffix = deviceID == Self.legacyDeviceID ? "" : ".\(deviceID)"
        let d = UserDefaults.standard
        d.removeObject(forKey: "simgate.history" + suffix)
        d.removeObject(forKey: "simgate.ackedSMS" + suffix)
        d.removeObject(forKey: "simgate.ackedMissed" + suffix)
    }

    // MARK: - Boot & loops

    func boot() async {
        guard paired, let api else { return }
        guard !booted else { return }
        booted = true
        _ = api
        startLoops()
        await refreshContacts()
        await refreshAll()
        if keepAliveEnabled { keepAlive.start() }
    }

    // MARK: - System contacts

    /// Load the system address book if access was already granted. With
    /// `prompt: true` (Contacts tab / Settings button) the system permission
    /// alert is requested when the status is still "not determined".
    func refreshContacts(prompt: Bool = false, force: Bool = false) async {
        var status = CNContactStore.authorizationStatus(for: .contacts)
        if !Self.contactsUsable(status), prompt, status == .notDetermined {
            _ = await ContactsStore.requestAccess()
            status = CNContactStore.authorizationStatus(for: .contacts)
        }
        let ok = Self.contactsUsable(status)
        contactsAuthorized = ok
        contactsDenied = (status == .denied || status == .restricted)
        guard ok else {
            contacts = []
            contactNames = [:]
            contactsFetched = false
            contactsLoading = false
            return
        }
        if contactsLoading || (contactsFetched && !force) { return }
        contactsLoading = true
        let loaded = await Task.detached(priority: .utility) { ContactsStore.load() }.value
        contacts = loaded.contacts
        contactNames = loaded.names
        contactsFetched = true
        contactsLoading = false
    }

    nonisolated private static func contactsUsable(_ status: CNAuthorizationStatus) -> Bool {
        // `.authorized` or iOS 18's "limited" access (raw value 4, where the
        // user picked a subset of contacts to share).
        status == .authorized || status.rawValue == 4
    }

    /// Contact name for a phone number, or nil when the address book has no
    /// match (or access has not been granted).
    func contactName(for number: String) -> String? {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for alias in ContactsStore.aliases(trimmed) {
            if let name = contactNames[alias] { return name }
        }
        return nil
    }

    /// Contact name when known, otherwise the number itself.
    func displayName(for number: String) -> String {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        return contactName(for: trimmed) ?? trimmed
    }

    // MARK: - Deep links / cross-tab navigation

    /// Open the conversation with `peer` (from a contact card, or an external
    /// `simgate://sms?to=...` link) and switch to the Messages tab.
    func openSMS(to peer: String, body: String? = nil) {
        let p = peer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        pendingSMS = PendingSMS(to: p, body: body)
        selectedTab = .messages
    }

    /// Handle `simgate://` URLs from the Share extension / Shortcuts / other apps:
    ///   simgate://call?number=13800138000
    ///   simgate://sms?to=13800138000[&body=...]
    func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "simgate",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let items = comps.queryItems ?? []
        func value(_ names: String...) -> String? {
            for name in names {
                let raw = items.first(where: { $0.name == name })?.value ?? ""
                let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { return v }
            }
            return nil
        }
        switch (comps.host ?? "").lowercased() {
        case "call":
            if let number = value("number", "to") {
                dial(number)
            }
        case "sms":
            if let to = value("to", "number") {
                openSMS(to: to, body: value("body"))
            }
        default:
            break
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isAppActive = true
            guard paired else { return }
            Task { await refreshAll() }
            if ringingCallID != nil {
                ringer.start()          // rebuild if the tone was interrupted
            }
            keepAlive.start()
        case .background:
            isAppActive = false
            keepAlive.start()
            // A call still ringing when we leave the foreground is handed to
            // CallKit so the lock screen / other apps get the full-screen
            // incoming call UI instead of a banner.
            if let id = ringingCallID,
               let c = calls.first(where: { $0.id == id }) ?? callInfoMap[id] {
                presentSystemIncoming(c)
            }
        default:
            break
        }
    }

    private func startLoops() {
        eventsTask?.cancel()
        pollTask?.cancel()
        eventsTask = Task { [weak self] in await self?.eventLoop() }
        pollTask = Task { [weak self] in await self?.pollLoop() }
    }

    private func eventLoop() async {
        while !Task.isCancelled {
            guard let api else { return }
            var reason = "事件流已断开"
            do {
                for try await ev in api.events() {
                    if Task.isCancelled { return }
                    guard self.api === api else { return }
                    connection = .online
                    reconnectSeconds = 0
                    handleEvent(ev)
                }
            } catch {
                reason = Self.shortError(error)
            }
            if Task.isCancelled { return }
            if !connection.isOffline {
                connection = .offline(reason)
            }
            // Visible reconnect countdown; while paused the loop idles until
            // the user resumes or taps "立即重连".
            var wait = 2
            while !Task.isCancelled {
                if !autoReconnect {
                    if reconnectSeconds != 0 { reconnectSeconds = 0 }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                reconnectSeconds = wait
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                wait -= 1
                if wait <= 0 { break }
            }
        }
    }

    /// Pause / resume automatic reconnection after a drop.
    func setAutoReconnect(_ on: Bool) {
        autoReconnect = on
        if on {
            reconnectSeconds = 2
            restartEventStream()
        }
    }

    /// Manual "立即重连": restart the event stream and refresh everything.
    func reconnectNow() {
        restartEventStream()
        Task { await refreshAll() }
    }

    private func restartEventStream() {
        eventsTask?.cancel()
        eventsTask = Task { [weak self] in await self?.eventLoop() }
    }

    private func pollLoop() async {
        var tick = 0
        while !Task.isCancelled {
            if paired {
                await refreshStatus()
                if tick % 3 == 0 { await refreshSMS() }
                if tick % 6 == 0 {
                    await refreshInfo()
                    await refreshSIMInfo()
                }
            }
            tick += 1
            await waitBeforeNextPoll()
        }
    }

    /// Seconds until the next status poll. Normal mode keeps the fixed 2 s
    /// fallback. Saver mode is event-driven: 15 s while idle, 1 s while a
    /// call is live so connection / audio start stays quick.
    private func pollInterval() -> Double {
        guard batterySaver else { return 2 }
        let inCall = !liveCallIDs.isEmpty || focusCall != nil || ringingCallID != nil
        return inCall ? 1 : 15
    }

    /// Sleeps until the next poll, in short slices so a call starting (or the
    /// saver toggle changing) shortens the wait instead of sleeping the whole
    /// idle interval.
    private func waitBeforeNextPoll() async {
        let start = Date()
        var target = pollInterval()
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSince(start)
            if elapsed >= target { return }
            let step = min(target - elapsed, 0.5)
            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
            let next = pollInterval()
            if next < target { target = next }
        }
    }

    // MARK: - Refresh

    func refreshAll() async {
        await refreshInfo()
        await refreshSIMInfo()
        await refreshStatus()
        await refreshSMS()
    }

    func refreshInfo() async {
        guard let client = api else { return }
        do {
            let fresh = try await client.info()
            guard api === client else { return }
            info = fresh
            // Remember the device-reported name for the device list (only when
            // the response still belongs to the active device).
            if let name = fresh.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
               let idx = devices.firstIndex(where: { $0.id == currentDeviceID }),
               devices[idx].deviceName != name {
                devices[idx].deviceName = name
                saveDeviceRegistry()
            }
        } catch {
            // /info is unauthenticated; connectivity is tracked by refreshStatus.
        }
    }

    func refreshStatus() async {
        guard let client = api else { return }
        do {
            let r = try await client.status()
            guard api === client else { return }
            connection = .online
            status = r
            applyCalls(r.calls)
        } catch let e as APIError where e.status == 401 {
            handleUnauthorized(from: client)
        } catch {
            guard api === client else { return }
            if connection.isOnline || connection == .connecting {
                connection = .offline(Self.shortError(error))
            }
        }
    }

    func refreshSMS() async {
        guard let client = api else { return }
        do {
            let list = try await client.smsList()
            guard api === client else { return }
            applySMSList(list)
        } catch let e as APIError where e.status == 401 {
            handleUnauthorized(from: client)
        } catch {
            // Ignore transient failures; next poll retries.
        }
    }

    /// SIM slot snapshot (dual-SIM picker for outgoing SMS). Failures keep the
    /// last known value; old devices without /api/v1/sim simply stay nil.
    func refreshSIMInfo() async {
        guard let client = api else { return }
        do {
            if let sim = try await client.simInfo() {
                guard api === client else { return }
                simInfo = sim
            }
        } catch let e as APIError where e.status == 401 {
            handleUnauthorized(from: client)
        } catch {
            // Ignore transient failures.
        }
    }

    /// True when the device has two populated SIM slots and can send an SMS
    /// through a chosen card.
    var smsCardChoiceAvailable: Bool {
        guard let info = simInfo, info.dualSim == true else { return false }
        return info.presentSlots.count >= 2
    }

    // MARK: - SMS

    private func applySMSList(_ list: [SMS]) {
        if !smsInitialized {
            smsInitialized = true
            knownSMSIDs = Set(list.map { $0.id })
            sms = list.sorted { $0.date > $1.date }
            if needsSMSBaseline {
                needsSMSBaseline = false
                for m in list where m.dir == "in" {
                    ackedSMSIDs.insert(m.id)
                }
                saveAckedSMS()
            }
            recomputeBadge()
            return
        }
        for m in list where !knownSMSIDs.contains(m.id) {
            mergeSingleSMS(m)
        }
    }

    private func mergeSingleSMS(_ m: SMS) {
        if knownSMSIDs.contains(m.id) {
            if !sms.contains(where: { $0.id == m.id }) {
                sms.append(m)
                sms.sort { $0.date > $1.date }
            }
            return
        }
        knownSMSIDs.insert(m.id)
        sms.removeAll { $0.id == m.id }
        sms.append(m)
        sms.sort { $0.date > $1.date }
        if m.dir == "in" {
            // If the user is looking at this very conversation, it is read
            // immediately; otherwise it counts toward the unread badge.
            if visibleSMSPeer == m.peer,
               UIApplication.shared.applicationState == .active,
               !callScreenPresented {
                ackedSMSIDs.insert(m.id)
                saveAckedSMS()
            }
            recomputeBadge()
            Notifier.shared.notifySMS(m, name: displayName(for: m.peer), badge: badgeCount)
        }
    }

    // MARK: - Unread badges

    private func saveAckedSMS() {
        UserDefaults.standard.set(Array(ackedSMSIDs), forKey: ackedSMSKey)
    }

    private func saveAckedMissed() {
        UserDefaults.standard.set(Array(ackedMissedIDs), forKey: ackedMissedKey)
    }

    /// Recompute the unread counters from the acknowledged-ID sets and push
    /// the combined count to the home-screen badge.
    private func recomputeBadge() {
        guard paired else {
            unreadSMSCount = 0
            unseenMissedCount = 0
            applyBadge(0)
            return
        }
        let unreadSMS = sms.filter {
            $0.dir == "in" && $0.read != true && !ackedSMSIDs.contains($0.id)
        }.count
        let unseenMissed = history.filter {
            $0.outcome == "missed" && !ackedMissedIDs.contains($0.id)
        }.count
        if unreadSMSCount != unreadSMS { unreadSMSCount = unreadSMS }
        if unseenMissedCount != unseenMissed { unseenMissedCount = unseenMissed }
        applyBadge(unreadSMS + unseenMissed)
    }

    private func applyBadge(_ n: Int) {
        let count = max(0, n)
        if #available(iOS 16.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(count, withCompletionHandler: nil)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = count
        }
    }

    /// ConversationView reports whether `peer`'s thread is actually visible
    /// on screen in the foreground; opening it clears that thread's unread
    /// SMS from the badge.
    func conversationVisibilityChanged(peer: String, visible: Bool) {
        if visible {
            visibleSMSPeer = peer
            markConversationRead(peer)
        } else if visibleSMSPeer == peer {
            visibleSMSPeer = nil
        }
    }

    private func markConversationRead(_ peer: String) {
        let ids = sms.filter {
            $0.dir == "in" && $0.peer == peer && !ackedSMSIDs.contains($0.id)
        }.map { $0.id }
        guard !ids.isEmpty else { return }
        ackedSMSIDs.formUnion(ids)
        saveAckedSMS()
        recomputeBadge()
    }

    /// RecentsView reports itself on screen in the foreground; seeing the
    /// list clears the missed-call part of the badge.
    func markMissedCallsSeen() {
        let ids = history.filter {
            $0.outcome == "missed" && !ackedMissedIDs.contains($0.id)
        }.map { $0.id }
        guard !ids.isEmpty else { return }
        ackedMissedIDs.formUnion(ids)
        saveAckedMissed()
        recomputeBadge()
    }

    /// Remove one row from the local recent-calls history (Recents swipe
    /// action). The list is local-only, so no device request is involved.
    func deleteHistory(_ id: String) {
        history.removeAll { $0.id == id }
        if ackedMissedIDs.remove(id) != nil {
            saveAckedMissed()
        }
        saveHistory()
        recomputeBadge()
    }

    var smsThreads: [SMSThread] {
        let groups = Dictionary(grouping: sms, by: { $0.peer })
        var out: [SMSThread] = []
        for (peer, list) in groups {
            let sorted = list.sorted { $0.date < $1.date }
            if !sorted.isEmpty {
                out.append(SMSThread(peer: peer, messages: sorted))
            }
        }
        out.sort { $0.last.date > $1.last.date }
        return out
    }

    func sendSMS(to peer: String, text: String, card: Int? = nil) async throws {
        guard let api else { throw APIError(message: "尚未配对", status: 0) }
        let key = peer + "\n" + text + "\n" + (card.map { String($0) } ?? "-")
        let now = Date()
        let reqID: String
        if let prev = smsIntentIDs[key], now.timeIntervalSince(prev.at) < intentTTL {
            reqID = prev.id
        } else {
            reqID = UUID().uuidString
        }
        smsIntentIDs[key] = (reqID, now)
        let m = try await api.sendSMS(to: peer, text: text, requestID: reqID, card: card)
        smsIntentIDs.removeValue(forKey: key)
        if let m { mergeSingleSMS(m) }
    }

    /// Delete one SMS on the device (and locally). Failures surface through
    /// `lastError`; an "unconfirmed" timeout refreshes the list instead of
    /// inviting an immediate retry.
    func deleteSMS(_ id: String) {
        guard let api else { return }
        Task {
            do {
                try await api.deleteSMS(id: id)
                self.sms.removeAll { $0.id == id }
                self.knownSMSIDs.remove(id)
                self.recomputeBadge()
            } catch let e as APIError {
                if e.code == "unconfirmed" {
                    self.lastError = e.message
                    await self.refreshSMS()
                } else {
                    self.lastError = "删除失败：\(e.message)"
                }
            } catch {
                self.lastError = "删除失败：\(Self.shortError(error))"
            }
        }
    }

    /// Delete every message exchanged with `peer` (the whole conversation).
    /// Used by the conversation-list swipe action: each message is removed on
    /// the device too so the next status/SMS poll cannot bring it back.
    /// Partial failures leave the failed rows in place, refresh from the
    /// device and surface one alert instead of silently dropping them.
    func deleteConversation(peer: String) {
        let ids = sms.filter { $0.peer == peer }.map { $0.id }
        guard !ids.isEmpty else { return }
        guard let api else {
            sms.removeAll { $0.peer == peer }
            knownSMSIDs.subtract(ids)
            recomputeBadge()
            return
        }
        Task {
            var failed = 0
            var unconfirmed: String?
            for id in ids {
                do {
                    try await api.deleteSMS(id: id)
                    self.sms.removeAll { $0.id == id }
                    self.knownSMSIDs.remove(id)
                } catch let e as APIError {
                    failed += 1
                    if e.code == "unconfirmed" { unconfirmed = e.message }
                } catch {
                    failed += 1
                }
            }
            self.recomputeBadge()
            if failed > 0 {
                self.lastError = unconfirmed ?? "有 \(failed) 条短信删除失败，请稍后重试"
                await self.refreshSMS()
            }
        }
    }

    // MARK: - Offline region lookup

    /// Cached region label for a number ("" until loaded).
    func regionLabel(for number: String) -> String {
        regionCache[Self.normalizedDialNumber(number)] ?? ""
    }

    /// Fetch the region label once per number when the device supports it.
    func loadRegion(for number: String) {
        let key = Self.normalizedDialNumber(number)
        guard !key.isEmpty, !regionRequested.contains(key) else { return }
        guard info?.features?.region ?? true else { return }
        guard let api else { return }
        regionRequested.insert(key)
        Task {
            if let r = try? await api.region(number: key), !r.isEmpty {
                self.regionCache[key] = r
            }
        }
    }

    // MARK: - Events

    private func handleEvent(_ ev: EventPayload) {
        switch ev.type {
        case "call.update":
            guard let c = ev.call else { return }
            if c.state == "ended" {
                finishCall(c)
                calls.removeAll { $0.id == c.id }
                applyCalls(calls)
            } else {
                calls.removeAll { $0.id == c.id }
                calls.append(c)
                applyCalls(calls)
            }
        case "sms.new":
            if let m = ev.sms {
                mergeSingleSMS(m)
            } else {
                Task { await refreshSMS() }
            }
        default:
            break
        }
    }

    // MARK: - Calls

    nonisolated static func rank(_ state: String) -> Int {
        switch state {
        case "ringing": return 4
        case "active": return 3
        case "dialing", "alerting": return 2
        case "held": return 1
        default: return 0
        }
    }

    private func applyCalls(_ list: [Call]) {
        let now = Date()
        var live = list.filter { Self.rank($0.state) > 0 }
        if !answeredAt.isEmpty {
            for i in live.indices {
                let id = live[i].id
                guard let t = answeredAt[id] else { continue }
                if now.timeIntervalSince(t) > 12 {
                    answeredAt.removeValue(forKey: id)
                } else if live[i].state == "ringing" {
                    live[i].state = "active"
                } else if live[i].state != "active" {
                    answeredAt.removeValue(forKey: id)
                }
            }
        }
        var liveByID: [String: Call] = [:]
        for c in live { liveByID[c.id] = c }

        for c in live {
            callInfoMap[c.id] = c
            if c.state == "active" && connectedForCall[c.id] == nil {
                connectedForCall[c.id] = Date()
            }
        }

        // Calls that disappeared from the live set (ended via poll, or vanished).
        let gone = liveCallIDs.subtracting(Set(liveByID.keys))
        for id in gone {
            if let c = callInfoMap[id] {
                finishCall(c)
            }
        }
        liveCallIDs = Set(liveByID.keys)

        let sorted = live.sorted { a, b in
            let ra = Self.rank(a.state), rb = Self.rank(b.state)
            if ra != rb { return ra > rb }
            return a.startedDate > b.startedDate
        }
        let newFocus = sorted.first
        if focusCall?.id != newFocus?.id {
            dtmfError = nil
        }
        focusCall = newFocus
        if newFocus != nil {
            if endingCall != nil {
                endingCall = nil
                endingTask?.cancel()
            }
            callScreenPresented = true
        } else if endingCall == nil {
            callScreenPresented = false
        }

        // Ringtone / incoming-call UI lifecycle
        if let f = newFocus, f.state == "ringing", f.dir == "in" {
            if ringingCallID != f.id {
                if let old = ringingCallID {
                    clearCallKitPending(old)
                    Notifier.shared.cancelIncomingCall(old)
                    CallKitBridge.shared.endCall(callID: old, reason: .answeredElsewhere)
                }
                ringingCallID = f.id
                // Keep the silent keep-alive running while ringing: since
                // v0.7.2 the local ringer stops as soon as CallKit accepts
                // the report, and if we had paused KeepAlive here the app
                // got suspended in the background right after acceptance,
                // dropping the SSE stream and missing later calls until the
                // app was opened again. KeepAlive is paused only when the
                // call actually connects and CallAudio takes the session.
                if isAppActive {
                    // Foreground: the app's own full-screen incoming screen.
                    ringer.start()
                } else {
                    // Locked / background: CallKit system incoming call UI.
                    presentSystemIncoming(f)
                }
            } else if isAppActive, callScreenPresented, ringer.isRinging, !ringerIsAudible {
                ringer.start()
            }
        } else if let old = ringingCallID {
            ringingCallID = nil
            clearCallKitPending(old)
            ringer.stop()
            Notifier.shared.cancelIncomingCall(old)
            if newFocus == nil || newFocus?.state != "active" {
                keepAliveResumeIfNeeded()
            }
        }

        // Audio lifecycle: the focused active call; an outgoing call once the
        // device reports alerting (ringing-out) so the carrier's early media
        // (ringback, colour ring-back tone, busy / switched-off prompt) is
        // streamed while the far end rings; and a prewarmed engine while still
        // dialing. Dialing itself carries no early media on the device (the
        // voice scene switches to its ring-back profile only at alerting), so
        // the downlink is not requested until then.
        if let f = newFocus, f.state == "active" {
            CallKitBridge.shared.markConnected(callID: f.id)
            ensureAudio(for: f)
        } else if let f = newFocus, f.dir == "out", f.state == "alerting",
                  (info?.audio ?? true) {
            ensureAudio(for: f)
        } else if let f = newFocus, f.dir == "out", f.state == "dialing",
                  (info?.audio ?? true) {
            prewarmAudio(for: f)
        } else {
            stopAudio()
        }
    }

    /// Show the system CallKit incoming-call screen (full screen, system
    /// ringtone). Our own ringtone keeps running as a safety net until the
    /// system confirms the report; if CallKit refuses, times out, or the app
    /// is in an unusable state, the local ringtone + reminder notifications
    /// take over so an incoming call is never silent.
    private func presentSystemIncoming(_ call: Call) {
        guard useSystemCallUI else {
            presentLocalIncoming(call)
            return
        }
        if CallKitBridge.shared.isManaging(callID: call.id) {
            // Already reported to CallKit. If the report is still pending the
            // local ringtone is already running; once accepted the system UI
            // owns the alert and our ringer/notifications are stopped.
            if !callKitPending.contains(call.id) {
                ringer.stop()
                Notifier.shared.cancelIncomingCall(call.id)
            }
            return
        }
        let reporting = CallKitBridge.shared.reportIncoming(
            callID: call.id, number: call.number, callerName: contactName(for: call.number))
        guard reporting else {
            if let reason = CallKitBridge.shared.unavailableReason {
                callKitUnavailable = true
                callKitError = reason
                callAudio.note("callkit latched unavailable (unentitled); using local incoming flow")
            }
            presentLocalIncoming(call)
            return
        }
        // Report submitted: keep ringing locally and schedule a watchdog in
        // case the system never calls back (e.g. CallKit silently ignored).
        callKitPending.insert(call.id)
        // Do not start our own ringtone while CallKit is being asked: once
        // the system accepts, its ringtone takes over and any local tone
        // just causes an audible ~1s switch between two different
        // ringtones. KeepAlive (never paused while ringing) keeps the app
        // alive so the watchdog / failure callback can still fall back to
        // the local ringtone + notifications if the system never answers.
        ringer.stop()
        Notifier.shared.cancelIncomingCall(call.id)
        // System-delivered backup: fires even if iOS suspends the app before
        // the CallKit callback/watchdog can run. Cancelled on acceptance or
        // replaced by the regular local reminders on fallback.
        Notifier.shared.scheduleIncomingBackup(callID: call.id,
                                               number: call.number,
                                               callerName: contactName(for: call.number),
                                               badge: badgeCount)
        callKitWatchdogs[call.id]?.cancel()
        callKitWatchdogs[call.id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.callKitPending.contains(call.id) else { return }
                self.systemIncomingFailed(call.id, message: "系统来电界面超时未响应")
            }
        }
    }

    private func presentLocalIncoming(_ call: Call) {
        ringer.start()
        Notifier.shared.cancelIncomingBackup(call.id)
        Notifier.shared.notifyIncomingCall(callID: call.id,
                                           number: call.number,
                                           callerName: contactName(for: call.number),
                                           badge: badgeCount)
    }

    /// CallKit accepted the report: stop our own ringtone/notifications and
    /// let the system incoming UI drive the call.
    private func systemIncomingAccepted(_ callID: String) {
        clearCallKitPending(callID)
        callKitError = nil
        callAudio.note("system incoming accepted call=\(callID) backend=\(CallKitBridge.shared.backend(callID: callID)?.label ?? CallKitBridge.shared.activeBackendLabel)")
        guard ringingCallID == callID else {
            // The call ended (or changed) while the report was in flight.
            CallKitBridge.shared.endCall(callID: callID, reason: .remoteEnded)
            return
        }
        ringer.stop()
        Notifier.shared.cancelIncomingCall(callID)
        // The system incoming UI is in charge now, but keep the silent
        // keep-alive loop running so the app stays reachable for the end of
        // this call and the next incoming call.
        if !isAppActive, keepAliveEnabled { keepAlive.ensurePlaying() }
    }

    /// CallKit refused the report (or never answered): always fall back to
    /// our ringtone + reminder notifications unless the phone is genuinely
    /// foreground-active with the in-app incoming screen already on display.
    private func systemIncomingFailed(_ callID: String, message: String?) {
        clearCallKitPending(callID)
        callKitUnavailable = CallKitBridge.shared.unavailableReason != nil
        if let message, !message.isEmpty { callKitError = message }
        if callKitUnavailable { callAudio.note("system call ui unavailable (callkit + live communication kit failed / unsupported); latched off for this build") }
        else { callAudio.note("system incoming report failed call=\(callID): \(message ?? "?")") }
        guard ringingCallID == callID else { return }
        guard let c = calls.first(where: { $0.id == callID && $0.state == "ringing" && $0.dir == "in" })
                ?? callInfoMap[callID] else { return }
        if UIApplication.shared.applicationState == .active, callScreenPresented {
            // Foreground with the app's own incoming screen visible: make
            // sure it is actually ringing.
            ringer.start()
        } else {
            presentLocalIncoming(c)
        }
    }

    private func clearCallKitPending(_ callID: String) {
        callKitPending.remove(callID)
        callKitWatchdogs.removeValue(forKey: callID)?.cancel()
    }

    /// The user toggled mute in the system CallKit UI (lock screen, Control
    /// Center, Dynamic Island). CallKit does not mute our PCM stream itself,
    /// so the state must be forwarded to CallAudio's uplink gate.
    private func systemMuteChanged(callID: String, muted: Bool) {
        callAudio.note("callkit mute action call=\(callID) muted=\(muted ? 1 : 0)")
        callAudio.setMuted(muted)
    }

    /// The system CallKit call UI's keypad sent digits. Forward them to the
    /// device one by one (same path as the in-app keypad); `digits` can hold
    /// several characters when the user types quickly on the system keypad.
    private func systemDTMFAction(callID: String, digits: String) {
        callAudio.note("callkit dtmf action call=\(callID) digits=\(digits)")
        for ch in digits {
            sendDTMF(String(ch), callID: callID)
        }
    }

    /// The user ended/declined the call from the system CallKit UI.
    private func systemEndedCall(_ callID: String) {
        if let c = calls.first(where: { $0.id == callID }), c.state == "ringing", c.dir == "in" {
            decline(callID)
        } else {
            hangup(callID)
        }
    }

    private func finishCall(_ call: Call) {
        clearCallKitPending(call.id)
        Notifier.shared.cancelIncomingCall(call.id)
        CallKitBridge.shared.endCall(callID: call.id)
        answeredAt.removeValue(forKey: call.id)
        guard !historyRecorded.contains(call.id) else { return }
        historyRecorded.insert(call.id)
        let meta = callInfoMap[call.id] ?? call
        let wasConnected = connectedForCall[call.id] != nil

        let outcome: String
        if meta.dir == "out" {
            outcome = "out"
        } else if declinedIDs.contains(call.id) {
            outcome = "declined"
        } else if wasConnected {
            outcome = "in"
        } else {
            outcome = "missed"
        }
        let duration = connectedForCall[call.id].map { Int(max(0, Date().timeIntervalSince($0))) } ?? 0
        let entry = HistoryEntry(id: UUID().uuidString,
                                 number: meta.number,
                                 dir: meta.dir,
                                 outcome: outcome,
                                 date: DateFmt.parse(meta.startedAt) ?? Date(),
                                 duration: duration)
        history.removeAll { $0.id == entry.id }
        history.insert(entry, at: 0)
        if history.count > 200 {
            history.removeLast(history.count - 200)
        }
        saveHistory()
        recomputeBadge()

        if outcome == "missed" && meta.dir == "in" && !isAppActive {
            Notifier.shared.notifyMissedCall(number: meta.number,
                                             callerName: contactName(for: meta.number),
                                             badge: badgeCount)
        }
        callInfoMap[call.id] = nil
        connectedForCall[call.id] = nil
        declinedIDs.remove(call.id)
    }

    func connectedDate(for id: String) -> Date? {
        connectedForCall[id]
    }

    // MARK: - Audio coordination

    /// Warm the audio session and AVAudioEngine while an outgoing call is
    /// still dialing, so the first alerting frame does not pay engine
    /// start-up latency. `ensureAudio` reuses the running engine as soon as
    /// the call reaches alerting / active (and keeps the user's per-call
    /// mute / speaker choices made in the meantime).
    private func prewarmAudio(for call: Call) {
        guard info?.audio ?? true else {
            stopAudio()
            return
        }
        if audioUnavailableCallID == call.id { return }
        if audioCallID == call.id && (callAudio.isStreaming || callAudio.isRunning) { return }
        if audioCallID != call.id {
            if audioCallID != nil { stopAudio() }
            audioTask?.cancel()
            audioTask = nil
            audioUnavailableCallID = nil
        }
        audioCallID = call.id
        audioNotice = nil
        keepAlive.pause()
        CallKitBridge.shared.endCalls(except: call.id)
        audioTask?.cancel()
        audioTask = nil
        Task { [weak self] in
            guard let self else { return }
            await self.callAudio.prewarm()
        }
    }

    private func ensureAudio(for call: Call) {
        guard info?.audio ?? true else {
            stopAudio()
            return
        }
        if audioUnavailableCallID == call.id { return }
        if audioCallID == call.id && (callAudio.isStreaming || audioTask != nil) { return }
        if audioCallID != call.id {
            audioUnavailableCallID = nil
            audioTask?.cancel()
            audioTask = nil
        }
        audioCallID = call.id
        audioNotice = nil
        callAudio.note("ensureAudio call=\(call.id) state=\(call.state) dir=\(call.dir) ckReported=\(CallKitBridge.shared.reportedCount)")
        keepAlive.pause()
        // A stale CallKit report from an earlier call keeps the system call
        // UI alive and can make the system treat the audio session as held by
        // another call, surfacing as OSStatus 560557684 ('!int') when we
        // activate it. End anything still reported before starting audio.
        CallKitBridge.shared.endCalls(except: call.id)
        audioTask?.cancel()
        let token = UUID()
        audioTaskToken = token
        audioTask = Task { [weak self] in
            guard let self, let api = self.api else { return }
            // Keep trying for the first 12 s of each phase: an activation can
            // fail transiently ('!int') right after a previous CallKit-managed
            // session deactivates, and the device side may need a moment to
            // open its voice taps (501 while the voice scene is not ready).
            // While an outgoing call is still alerting, a failed window is not
            // fatal: when the far end answers the call becomes active and
            // applyCalls starts a fresh window.
            var windowStart = Date()
            var windowActive = (self.focusCall?.state == "active")
            while !Task.isCancelled {
                guard let f = self.focusCall, f.id == call.id else { break }
                let isActive = f.state == "active"
                let isAlerting = f.dir == "out" && f.state == "alerting"
                guard isActive || isAlerting else { break }
                if isActive && !windowActive {
                    windowActive = true
                    windowStart = Date()
                }
                if self.callAudio.isStreaming { break }
                await self.callAudio.start(api: api, callID: call.id)
                self.callAudio.note("start returned: streaming=\(self.callAudio.isStreaming ? 1 : 0) http=\(self.callAudio.lastHTTPStatus) err=\(self.callAudio.errorText ?? "-")")
                if self.callAudio.isStreaming { break }
                if self.callAudio.lastHTTPStatus == 403 {
                    self.audioUnavailableCallID = call.id
                    break
                }
                if Date().timeIntervalSince(windowStart) >= 12 { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            // The retry loop is done (streaming, unavailable, window spent or
            // call moved on). Clearing the handle here lets a stream that ends
            // mid-call be restarted by the next applyCalls/ensureAudio instead
            // of looking like a still-running task forever.
            if self.audioTaskToken == token {
                self.audioTask = nil
                self.audioTaskToken = nil
            }
            if Task.isCancelled { return }
            if self.audioCallID == call.id && !self.callAudio.isStreaming {
                let active = self.focusCall?.id == call.id && self.focusCall?.state == "active"
                if active {
                    self.audioUnavailableCallID = call.id
                    if let err = self.callAudio.errorText, !err.isEmpty {
                        self.audioNotice = err
                    } else if self.callAudio.lastHTTPStatus == 501 {
                        self.audioNotice = "设备暂时无法建立通话音频（语音通道未就绪）"
                    } else {
                        self.audioNotice = "无法建立通话音频，请检查局域网连接"
                    }
                }
            }
        }
    }

    private func stopAudio() {
        audioTask?.cancel()
        audioTask = nil
        audioTaskToken = nil
        audioNotice = nil
        guard audioCallID != nil || callAudio.isRunning || callAudio.isStreaming else {
            keepAliveResumeIfNeeded()
            return
        }
        audioCallID = nil
        callAudio.stop()
        keepAliveResumeIfNeeded()
    }

    private func keepAliveResumeIfNeeded() {
        guard keepAliveEnabled, paired, focusCall == nil, ringingCallID == nil else { return }
        keepAlive.resume()
    }

    private var ringerIsAudible: Bool {
        ringer.isPlaying
    }

    func toggleMute() {
        callAudio.setMuted(!callAudio.isMuted)
    }

    func toggleSpeaker() {
        callAudio.setSpeaker(!callAudio.speakerOn)
    }

    /// Start/stop recording the downlink (remote party) of the current call.
    func toggleRecording() {
        callAudio.toggleRecording()
    }

    /// Hold the active call or resume a held one. The server answers with a
    /// conflict when the call is no longer in the expected state, so the UI
    /// refreshes either way.
    func toggleHold(_ callID: String) {
        guard let api else { return }
        let current = calls.first(where: { $0.id == callID }) ?? callInfoMap[callID]
        let hold = current?.state != "held"
        Task {
            do {
                if hold {
                    try await api.hold(id: callID)
                } else {
                    try await api.resume(id: callID)
                }
                await self.refreshStatus()
            } catch let e as APIError {
                self.lastError = e.code == "unconfirmed" ? e.message : "保持失败：\(e.message)"
                await self.refreshStatus()
            } catch {
                self.lastError = "保持失败：\(Self.shortError(error))"
            }
        }
    }

    /// Send one DTMF tone to the device for the active call.
    func sendDTMF(_ digit: String, callID: String) {
        guard let api else { return }
        dtmfError = nil
        Task {
            do {
                try await api.sendDTMF(id: callID, digit: digit)
            } catch let e as APIError {
                self.dtmfError = e.message
            } catch {
                self.dtmfError = "按键发送失败：\(Self.shortError(error))"
            }
        }
    }

    // MARK: - Call actions

    /// Strip formatting copied from Contacts or the clipboard so numbers like
    /// "138 2559 2001" / "+86 (138) 2559-2001" dial as digits with an optional
    /// leading "+" and * # codes; keeps the device's number validation happy.
    nonisolated static func normalizedDialNumber(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            switch ch {
            case "+" where out.isEmpty:
                out.append(ch)
            case "0"..."9", "*", "#":
                out.append(ch)
            default:
                continue
            }
        }
        return out
    }

    func dial(_ number: String) {
        let num = Self.normalizedDialNumber(number)
        guard !num.isEmpty else {
            lastError = "无效的电话号码"
            return
        }
        guard let api else {
            lastError = "尚未配对"
            return
        }
        let now = Date()
        let reqID: String
        if let prev = dialIntent, prev.number == num, now.timeIntervalSince(prev.at) < 120 {
            reqID = prev.id
        } else {
            reqID = UUID().uuidString
        }
        dialIntent = (num, reqID, now)
        Task {
            do {
                let c = try await api.dial(number: num, requestID: reqID)
                self.dialIntent = nil
                if let c {
                    self.calls.removeAll { $0.id == c.id }
                    self.calls.append(c)
                    self.applyCalls(self.calls)
                }
            } catch let e as APIError where e.code == "unconfirmed" {
                // The modem may have dialed; check state before retrying.
                // Keep dialIntent so an immediate retry reuses the request_id.
                self.lastError = e.message
                await self.refreshStatus()
            } catch let e as APIError where e.code == "pending" {
                self.lastError = e.message
            } catch {
                self.lastError = "拨号失败：\(Self.shortError(error))"
            }
        }
    }

    func answer(_ id: String) {
        // Answering from the in-app screen while a CallKit report for this
        // call is still pending: end the pending report so the system does
        // not hold the audio session (otherwise setActive fails with '!int'
        // and the call connects without audio).
        if CallKitBridge.shared.endPendingCallForInAppAnswer(callID: id) {
            callAudio.note("answer in-app: ended pending CallKit report")
        }
        if ringingCallID == id {
            ringingCallID = nil
            ringer.stop()
            Notifier.shared.cancelIncomingCall(id)
        }
        answeredAt[id] = Date()
        if let idx = calls.firstIndex(where: { $0.id == id }) {
            calls[idx].state = "active"
            applyCalls(calls)
        }
        guard let api else { return }
        Task {
            do {
                try await api.answer(id: id)
            } catch {
                if Self.isCallGoneError(error) {
                    // Caller gave up before the answer reached the modem.
                    self.clearLocalCall(id)
                } else {
                    self.answeredAt.removeValue(forKey: id)
                    self.lastError = "接听失败：\(Self.shortError(error))"
                }
            }
        }
    }

    func decline(_ id: String) {
        CallKitBridge.shared.endCall(callID: id, reason: .declinedElsewhere)
        declinedIDs.insert(id)
        answeredAt.removeValue(forKey: id)
        if ringingCallID == id {
            ringingCallID = nil
            ringer.stop()
        }
        Notifier.shared.cancelIncomingCall(id)
        calls.removeAll { $0.id == id }
        applyCalls(calls)
        hangup(id, linger: false)
    }

    /// Hang up a call. Idempotent and optimistic: tapping twice, or hanging up
    /// a call that already ended on the network, succeeds instead of showing
    /// an error popup; the call leaves the screen as soon as the request is
    /// accepted.
    func hangup(_ id: String, linger: Bool = true) {
        guard !hangingUpIDs.contains(id) else { return }
        // Immediate acknowledgement: mark the call as hanging up before the
        // request leaves, so the button turns into "正在挂断…" at once and
        // cannot be tapped again while the device (~2 s in mmcli --hangup)
        // works on it.
        hangingUpIDs.insert(id)
        CallKitBridge.shared.endCall(callID: id)
        guard let api else {
            hangingUpIDs.remove(id)
            clearLocalCall(id)
            return
        }
        Task {
            defer { self.hangingUpIDs.remove(id) }
            do {
                try await api.hangup(id: id)
                self.clearLocalCall(id, linger: linger)
            } catch {
                if Self.isCallGoneError(error) {
                    self.clearLocalCall(id, linger: linger)
                } else {
                    self.lastError = "挂断失败：\(Self.shortError(error))"
                }
            }
        }
    }

    /// Remove a call locally and record it in history (used when the call is
    /// known to be over: hangup succeeded, or the device says it is gone).
    private func clearLocalCall(_ id: String, linger: Bool = false) {
        CallKitBridge.shared.endCall(callID: id)
        answeredAt.removeValue(forKey: id)
        if ringingCallID == id {
            ringingCallID = nil
            ringer.stop()
        }
        Notifier.shared.cancelIncomingCall(id)
        let ended = callInfoMap[id] ?? calls.first(where: { $0.id == id })
        let stillLive = calls.contains { $0.id == id }
        if let c = ended {
            finishCall(c)
            if linger, stillLive {
                endingCall = c
                scheduleEndingDismiss(c.id)
            }
        }
        calls.removeAll { $0.id == id }
        applyCalls(calls)
    }

    /// Keep the "通话已结束" beat on screen briefly, then dismiss the call
    /// screen. Cancelled if a new call takes focus first.
    private func scheduleEndingDismiss(_ id: String) {
        endingTask?.cancel()
        endingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.endingCall?.id == id, self.focusCall == nil {
                self.endingCall = nil
                self.callScreenPresented = false
            }
        }
    }

    // MARK: - Pairing

    func pair(address: String, code: String, name: String) async -> String? {
        let base = Self.normalizeBase(address)
        guard let comps = URLComponents(string: base),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host, !host.isEmpty,
              scheme == "http" || scheme == "https" else {
            return "服务器地址格式不正确"
        }
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedCode.count == 6, trimmedCode.allSatisfy({ $0.isNumber }) else {
            return "请输入 6 位数字配对码"
        }
        if hasActiveCall {
            return "正在通话中，请先挂断再配对或切换设备"
        }
        pairing = true
        defer { pairing = false }

        var ca: Data?
        if scheme == "https" {
            ca = try? await APIClient.fetchLocalCA(base: base)
        }
        let client = APIClient(base: base, token: nil, ca: ca)
        do {
            let resp = try await client.pair(code: trimmedCode, name: name.isEmpty ? "iPhone" : name)
            teardownActiveSession()
            let device: PairedDevice
            if let idx = devices.firstIndex(where: { $0.base.caseInsensitiveCompare(base) == .orderedSame }) {
                // Re-pairing a known address refreshes its token in place
                // (keeps the custom name and the device's local history).
                devices[idx].token = resp.token
                devices[idx].ca = ca
                device = devices[idx]
            } else {
                device = PairedDevice(id: UUID().uuidString.lowercased(), base: base,
                                      token: resp.token, ca: ca)
                devices.append(device)
            }
            currentDeviceID = device.id
            saveDeviceRegistry()
            if activateCurrentDevice() {
                await boot()
            }
            return nil
        } catch {
            return "配对失败：\(Self.shortError(error))"
        }
    }

    /// Switch the active connection to another remembered device. Returns an
    /// error message for the UI, or nil on success.
    func switchDevice(to id: String) async -> String? {
        guard id != currentDeviceID else { return nil }
        guard devices.contains(where: { $0.id == id }) else { return "设备不存在" }
        guard !pairing else { return "正在配对中，请稍候" }
        if hasActiveCall { return "正在通话中，请先挂断再切换设备" }
        teardownActiveSession()
        currentDeviceID = id
        saveDeviceRegistry()
        if activateCurrentDevice() {
            await boot()
        }
        return nil
    }

    /// Remove one remembered device. Removing the active device behaves like
    /// 解除配对 (its token is deleted and the next device, if any, becomes
    /// active); other devices are only forgotten locally.
    func removeDevice(_ id: String) {
        guard devices.contains(where: { $0.id == id }) else { return }
        if id == currentDeviceID {
            unpair()
        } else {
            devices.removeAll { $0.id == id }
            clearScopedState(for: id)
            saveDeviceRegistry()
        }
    }

    /// Custom label for a remembered device; blank restores the default name.
    func renameDevice(_ id: String, to name: String) {
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        devices[idx].alias = trimmed.isEmpty ? nil : trimmed
        saveDeviceRegistry()
    }

    /// 解除当前设备的配对：删除它的令牌与本地记录；如果还配对过其他设备，
    /// 自动切换到下一台，否则回到未配对页。
    func unpair() {
        guard let curID = currentDeviceID else { return }
        teardownActiveSession()
        clearScopedState(for: curID)
        devices.removeAll { $0.id == curID }
        currentDeviceID = devices.first?.id
        saveDeviceRegistry()
        // Clear what belonged to the removed device before loading the next.
        history = []
        ackedSMSIDs = []
        ackedMissedIDs = []
        visibleSMSPeer = nil
        unreadSMSCount = 0
        unseenMissedCount = 0
        pairing = false
        if activateCurrentDevice() {
            Task { @MainActor [weak self] in await self?.boot() }
        }
    }

    /// Stop everything tied to the active connection (loops, audio, ringing,
    /// CallKit) and reset in-memory session state. Stored devices and their
    /// tokens are left alone so another device can be attached afterwards.
    private func teardownActiveSession() {
        eventsTask?.cancel()
        eventsTask = nil
        pollTask?.cancel()
        pollTask = nil
        audioTask?.cancel()
        audioTask = nil
        audioTaskToken = nil
        callAudio.stop()
        ringer.stop()
        if let id = ringingCallID { Notifier.shared.cancelIncomingCall(id) }
        for c in calls { CallKitBridge.shared.endCall(callID: c.id) }
        if let id = ringingCallID { CallKitBridge.shared.endCall(callID: id) }
        for (_, watchdog) in callKitWatchdogs { watchdog.cancel() }
        callKitWatchdogs = [:]
        callKitPending = []
        ringingCallID = nil
        hangingUpIDs = []
        endingCall = nil
        endingTask?.cancel()
        endingTask = nil
        keepAlive.disable()
        keepAlive.enabled = keepAliveEnabled

        api = nil
        booted = false
        info = nil
        status = nil
        simInfo = nil
        sms = []
        calls = []
        focusCall = nil
        callScreenPresented = false
        liveCallIDs = []
        callInfoMap = [:]
        connectedForCall = [:]
        historyRecorded = []
        declinedIDs = []
        answeredAt = [:]
        knownSMSIDs = []
        smsInitialized = false
        audioCallID = nil
        audioUnavailableCallID = nil
        audioNotice = nil
        dtmfError = nil
        lastCallScreenClosedAt = nil
        connection = .connecting
        reconnectSeconds = 0
        regionCache = [:]
        regionRequested = []
        smsIntentIDs = [:]
        dialIntent = nil
        visibleSMSPeer = nil
    }

    /// Point the client at the device stored for `currentDeviceID`
    /// (synchronous part). Returns true when a device is attached; callers
    /// then await `boot()` to start connecting.
    @discardableResult
    private func activateCurrentDevice() -> Bool {
        guard let dev = currentDevice else {
            api = nil
            paired = false
            baseURLText = "https://192.168.9.1:8443"
            connection = .connecting
            reconnectSeconds = 0
            mirrorLegacyKeychain(nil)
            history = []
            ackedSMSIDs = []
            ackedMissedIDs = []
            visibleSMSPeer = nil
            unreadSMSCount = 0
            unseenMissedCount = 0
            applyBadge(0)
            return false
        }
        baseURLText = dev.base
        api = APIClient(base: dev.base, token: dev.token, ca: dev.ca)
        paired = true
        booted = false
        connection = .connecting
        reconnectSeconds = 0
        mirrorLegacyKeychain(dev)
        loadScopedState()
        recomputeBadge()
        return true
    }

    func setKeepAlive(_ on: Bool) {
        keepAliveEnabled = on
        UserDefaults.standard.set(on, forKey: keepAliveKey)
        keepAlive.enabled = on
        if on {
            if focusCall == nil && ringingCallID == nil {
                keepAlive.start()
            }
        } else {
            keepAlive.disable()
            keepAlive.enabled = false
        }
    }

    func setBatterySaver(_ on: Bool) {
        batterySaver = on
        UserDefaults.standard.set(on, forKey: batterySaverKey)
    }

    var ringtoneTitle: String {
        if let r = Ringtone(rawValue: ringtone) { return r.title }
        return SystemSoundCatalog.shared.title(for: ringtone) ?? Ringtone.classic.title
    }

    var notificationToneTitle: String {
        if let t = NotificationTone(rawValue: notificationTone) { return t.title }
        return SystemSoundCatalog.shared.title(for: notificationTone) ?? NotificationTone.tritone.title
    }

    func setRingtone(_ id: String) {
        guard Ringtone(rawValue: id) != nil || id.hasPrefix("sys:") else { return }
        ringtone = id
        UserDefaults.standard.set(id, forKey: ringtoneKey)
        // Apply immediately if an incoming call is ringing in the foreground.
        if ringingCallID != nil, isAppActive {
            ringer.reload()
        }
    }

    func setNotificationTone(_ id: String) {
        guard NotificationTone(rawValue: id) != nil || id.hasPrefix("sys:") else { return }
        notificationTone = id
        UserDefaults.standard.set(id, forKey: notificationToneKey)
    }

    func previewRingtone(_ id: String? = nil) {
        SoundPreview.shared.playRingtone(id ?? ringtone)
    }

    func previewNotificationTone(_ id: String? = nil) {
        SoundPreview.shared.playNotification(id ?? notificationTone)
    }

    func stopSoundPreview() {
        SoundPreview.shared.stop()
    }

    /// Switch the home-screen icon. `nil` selects the default icon.
    func setAppIcon(_ alternateName: String?) {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        guard UIApplication.shared.alternateIconName != alternateName else { return }
        UIApplication.shared.setAlternateIconName(alternateName) { [weak self] error in
            Task { @MainActor in
                if let error {
                    self?.lastError = "切换图标失败：\(error.localizedDescription)"
                } else {
                    self?.appIconName = alternateName
                }
            }
        }
    }

    func setSystemCallUI(_ on: Bool) {
        useSystemCallUI = on
        UserDefaults.standard.set(on, forKey: systemCallUIKey)
        callKitError = nil
        if on {
            // Turning the setting back on is an explicit retry: drop a
            // previous unentitled latch so CallKit is asked again.
            CallKitBridge.shared.resetUnavailable()
            callKitUnavailable = false
        }
        // A call already ringing in the background switches to the new style.
        if !isAppActive, let id = ringingCallID,
           let c = calls.first(where: { $0.id == id }) ?? callInfoMap[id] {
            if on {
                presentSystemIncoming(c)
            } else {
                clearCallKitPending(id)
                CallKitBridge.shared.endCall(callID: id, reason: .answeredElsewhere)
                presentLocalIncoming(c)
            }
        }
    }

    /// Clear a latched CallKit refusal and let the next background/locked
    /// call ask for the system incoming UI again (Settings retry button).
    func retrySystemCallUI() {
        CallKitBridge.shared.resetUnavailable()
        callKitUnavailable = false
        callKitError = nil
        callAudio.note("system call ui latch cleared by user retry; backend=\(CallKitBridge.shared.activeBackendLabel)")
    }

    /// "CallKit" / "LiveCommunicationKit" for the next background incoming
    /// call (shown in Settings → 来电).
    var callUIBackendLabel: String { CallKitBridge.shared.activeBackendLabel }

    /// A 401 from the active device: forget only that device (its token is
    /// stale) and fall back to the next remembered one, if any. Responses from
    /// an older client after a switch are ignored.
    private func handleUnauthorized(from client: APIClient) {
        guard api === client, paired, let cur = currentDevice else { return }
        lastError = "「\(cur.title)」的配对已失效，请重新配对"
        teardownActiveSession()
        clearScopedState(for: cur.id)
        devices.removeAll { $0.id == cur.id }
        currentDeviceID = devices.first?.id
        saveDeviceRegistry()
        history = []
        ackedSMSIDs = []
        ackedMissedIDs = []
        visibleSMSPeer = nil
        unreadSMSCount = 0
        unseenMissedCount = 0
        if activateCurrentDevice() {
            Task { @MainActor [weak self] in await self?.boot() }
        }
    }

    // MARK: - Helpers

    nonisolated static func normalizeBase(_ input: String) -> String {
        var t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { t = "192.168.9.1" }
        let lower = t.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            t = "https://" + t
        }
        if let comps = URLComponents(string: t), let host = comps.host, !host.isEmpty {
            let scheme = (comps.scheme ?? "https").lowercased()
            var port = comps.port
            if port == nil && scheme == "https" && isLANHost(host) {
                port = 8443
            }
            var rebuilt = "\(scheme)://\(host)"
            if let port { rebuilt += ":\(port)" }
            if !comps.path.isEmpty && comps.path != "/" { rebuilt += comps.path }
            if let q = comps.query, !q.isEmpty { rebuilt += "?\(q)" }
            while rebuilt.hasSuffix("/") { rebuilt.removeLast() }
            return rebuilt
        }
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    nonisolated private static func isLANHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        if host.contains(":") { return true }
        let parts = host.split(separator: ".")
        if parts.count == 4, parts.allSatisfy({ Int(String($0)) != nil }) { return true }
        return false
    }

    /// True when the device says the call no longer exists: the far end hung
    /// up first, or a previous hangup/answer request already finished it.
    /// Such responses are treated as success instead of alerting the user.
    nonisolated static func isCallGoneError(_ error: Error) -> Bool {
        if let e = error as? APIError, e.status == 404 { return true }
        let msg = shortError(error).lowercased()
        let needles = ["not active", "no such call", "not found", "already ended",
                       "already been", "terminated", "does not exist", "not exist",
                       "通话已结束", "已结束", "已挂断"]
        return needles.contains { msg.contains($0) }
    }

    nonisolated static func shortError(_ error: Error) -> String {
        if let apiErr = error as? APIError { return apiErr.message }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorTimedOut,
                 NSURLErrorDNSLookupFailed:
                return "无法连接设备"
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
