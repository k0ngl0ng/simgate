import Foundation
import AVFoundation
import CryptoKit
import Security
import UIKit

/// One line in the in-app call-audio diagnostic log (设置 → 通话音频).
struct AudioLogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
}

/// Error from one named setup step (category / activation / engine start).
/// Carries the underlying OSStatus so the call screen and the diagnostic log
/// show exactly which step failed. 560557684 ('!int',
/// AVAudioSessionErrorCodeCannotInterruptOthers) is what iOS returns when
/// another audio owner blocks the session from activating.
struct AudioStageError: LocalizedError {
    let stage: String
    let underlying: Error
    var errorDescription: String? {
        "\(stage)失败：" + CallAudio.describe(underlying)
    }
}

/// Two-way PCM audio for one active call.
///
/// Wire format is 8 kHz mono S16LE (what the device's e5 bridge speaks):
///   downlink: GET  /api/v1/audio/out?call=<id>  (streamed, 640-byte chunks)
///   uplink:   POST /api/v1/audio/in?call=<id>   (raw PCM body, 80 ms chunks)
///
/// On the phone we run AVAudioEngine in `.voiceChat` mode (AEC, receiver by
/// default, speaker toggle via overrideOutputAudioPort). The mic tap is
/// converted to 8 kHz Int16; downlink Int16 chunks are converted to Float32
/// and scheduled on an AVAudioPlayerNode.
final class CallAudio: NSObject, ObservableObject, @unchecked Sendable {
    @Published var isRunning = false       // engine started
    @Published var isStreaming = false     // downlink HTTP 200 received
    @Published var isMuted = false
    @Published var speakerOn = false
    @Published var errorText: String?
    /// Ring buffer of the last ~80 audio setup/stream events, shown in
    /// Settings → 通话音频 so a failed call can be diagnosed on-device.
    @Published private(set) var log: [AudioLogEntry] = []
    // Call recording: downlink PCM (remote party) mixed with the local mic
    // (uplink) into an 8 kHz mono WAV under Documents/Recordings; visible in
    // the Files app and exportable via the share sheet.
    @Published var isRecording = false
    @Published var recordingSeconds = 0
    @Published var lastRecordingURL: URL?
    @Published var recordingError: String?
    private let recLock = NSLock()
    private var recHandle: FileHandle?
    private var recURL: URL?
    private var recBytes = 0
    private var recMic: [Int16] = []   // local mic samples waiting to be mixed
    private var recTimer: Timer?
    private(set) var lastHTTPStatus = 0
    private static let logLimit = 200

    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000,
                                           channels: 1, interleaved: false)!
    private let sampleRate = 8000.0
    private let chunkSamples = 640         // 80 ms @ 8 kHz

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    /// Stateful 8 kHz downsampler fed by the input tap (guarded by micLock):
    /// a windowed-sinc FIR low-pass at the tap rate (flat to ~3 kHz, -50 dB
    /// at 4 kHz, so nothing above 4 kHz folds back when decimating) followed
    /// by fractional linear interpolation at 8 kHz. Replaced an AVAudioConverter
    /// that latched end-of-stream after the first buffer (convErr == tap), and
    /// a plain 6-tap boxcar whose stopband was only ~10 dB.
    private var firHist: [Float] = []
    private var firTaps: [Float] = []
    private var firRate: Double = 0
    private var rsTail: [Float] = []
    private var rsPos: Double = 0
    private var downSession: URLSession?
    private var downTask: URLSessionDataTask?
    private var downDelegate: DownlinkDelegate?
    private var uplinkTask: Task<Void, Never>?
    private var generation = 0

    private let micLock = NSLock()
    private var micSamples: [Int16] = []
    private var mutedFlag = false
    private var micPeak: Int32 = 0

    private let downLock = NSLock()
    private var carry = Data()
    private var pendingDownFrames = 0
    private var dlBytes = 0
    private var dlChunks = 0
    private var dlPeak: Int32 = 0
    private var dlStatAt = Date()
    private var dlFirstLogged = false
    /// Adaptive downlink gain state (guarded by downLock).
    private var dlEnv: Float = 0
    private var dlGain: Float = 2.0
    /// Mirror of `speakerOn` for the downlink queue (guarded by downLock).
    /// While the session stays in `.voiceChat` the output level scales with
    /// the phone-call volume, whose ceiling is far below media volume — the
    /// speaker toggle was barely audible. Speaker mode therefore raises the
    /// adaptive target and the gain ceiling (~+6 dB).
    private var dlSpeakerBoost = false
    /// Downlink jitter buffer (guarded by downLock): the device streams 8 kHz
    /// PCM in 40 ms chunks, so scheduling each chunk the moment it arrives
    /// leaves only 40-80 ms of playout cushion — any Wi-Fi/device hiccup
    /// starves the player and the receiver pops (audible clicks in the
    /// earpiece, also leaking into the mic). Hold ~200 ms before the first
    /// schedule, then keep that much queued ahead of playout.
    private var dlQueue: [Float] = []
    private var dlPrebuffering = true
    private var dlFirstInAt: Date?
    private let dlJitterFrames = 1600          // 200 ms @ 8 kHz kept ahead of playout
    private let dlMaxFrames = 2400             // 300 ms ceiling; excess shed gradually
    private var dlDropped = 0                  // frames discarded to keep latency bounded

    // Audio v2 (encrypted frames, see AudioFrame.swift). Keys are derived per
    // call from the bearer token; txPrefix is random per session.
    private var audioEnc = false
    private var keyOut: SymmetricKey?
    private var keyIn: SymmetricKey?
    private var txPrefix: UInt32 = 0
    /// Partial downlink frame bytes, guarded by downLock.
    private var encBuf = Data()

    // Self-healing / diagnostics state
    private var callKitOwned = false      // CallKit activated the session; never deactivate it
    private var recoveryTimer: Timer?
    private var engineObserver: NSObjectProtocol?
    private var sessionObservers: [NSObjectProtocol] = []
    private var recovering = false
    private var speakerRequestGen = 0
    private var speakerRepairCount = 0
    /// Only adopt the output route chosen by the system CallKit UI while a
    /// call we own is live. Route changes during teardown/new-call start (a
    /// leftover speaker override from the previous call) must never latch
    /// speakerOn = true for the next call.
    private var routeSyncArmed = false
    // Microphone health (guarded by micLock): when the input tap last fired,
    // how many callbacks/frames arrived since the last 2 s report, and how
    // many converts failed. A streaming call with tap=0 means the engine's
    // input is dead (it kept "running" through a session reconfiguration);
    // tap>0 with micPeak=0 means the routed microphone itself is silent.
    private var lastTapAt: Date?
    private var engineStartedAt: Date?
    private var tapCallbacks = 0
    private var tapFrames = 0
    private var convertErrors = 0
    private var tapFormatLogged = false
    private var micRepairAttempts = 0
    /// CallKit activation count when the current engine was started; an
    /// engine older than CallKit's latest didActivate gets rebuilt.
    private var engineActivationSeq = -1
    /// The call audio should be up (between start() and stopInternal()). The
    /// engine watchdog uses this instead of `isStreaming`, because iOS also
    /// stops AVAudioEngine on route/category changes while the downlink is
    /// still connecting (isStreaming == false).
    private var sessionWanted = false
    /// Set when the downlink GET was answered with 501: the device's voice
    /// scene is not ready yet (outgoing call before alerting, incoming call
    /// before answer). The engine is kept alive and the caller retries.
    private var retryAfterResponse = false

    override init() {
        super.init()
        // CallKit re-activates the session when the call answers; re-apply
        // the wanted output route there, because didActivate resets it.
        CallKitBridge.shared.speakerWanted = { [weak self] in self?.speakerOn ?? false }
        let nc = NotificationCenter.default
        sessionObservers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            let began = AVAudioSession.InterruptionType(rawValue: raw) == .began
            let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt ?? 0
            let opt = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                self.note("interruption \(began ? "began" : "ended") reason=\(reason) opt=\(opt) streaming=\(self.isStreaming ? 1 : 0) eng=\(self.engine?.isRunning == true ? 1 : 0)")
                if !began { self.recoveryTick() }
            }
        })
        sessionObservers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            Task { @MainActor in
                let route = AVAudioSession.sharedInstance().currentRoute
                let outs = route.outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",")
                let ins = route.inputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",")
                self.note("route change reason=\(raw) out=[\(outs)] in=[\(ins)] streaming=\(self.isStreaming ? 1 : 0) eng=\(self.engine?.isRunning == true ? 1 : 0)")
                self.syncSpeakerFromRoute(route)
                self.recoveryTick()
            }
        })
        sessionObservers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.note("media services reset")
                self.teardownEngineOnly()
                self.recoveryTick()
            }
        })
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.recoveryTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        recoveryTimer = t
    }

    deinit {
        recoveryTimer?.invalidate()
        if let o = engineObserver { NotificationCenter.default.removeObserver(o) }
        for o in sessionObservers { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: - Engine watchdog

    /// While a downlink is streaming the engine must be running. iOS stops an
    /// AVAudioEngine on interruptions / configuration changes without telling
    /// us, leaving the HTTP stream alive but silent in both directions; rebuild
    /// the engine in place (keeping the stream) when that is detected.
    @MainActor
    private func recoveryTick() {
        guard sessionWanted, !recovering else { return }
        if engine == nil || !(engine?.isRunning ?? false) {
            recoverEngine(reason: isStreaming ? "engine stopped while streaming" : "engine stopped before streaming")
            return
        }
        if let p = player, !p.isPlaying {
            note("player not playing; play()")
            p.play()
        }
        // Deaf-engine watchdog: while a call is streaming the input tap must
        // keep firing. If it has been silent (no callback at all) for 1.5 s
        // with the engine still reporting running, rebuild the engine; the
        // output side keeps working in that state, so nothing else notices.
        if isStreaming {
            let mic = micTapStall()
            if mic.stalled && !mic.muted && micRepairAttempts < 2 {
                micRepairAttempts += 1
                let c = micTapCounters()
                note("mic tap stalled \(String(format: "%.1f", mic.since))s while streaming (tap=\(c.0)/\(c.1)f convErr=\(c.2)); rebuilding engine (attempt \(micRepairAttempts))")
                recoverEngine(reason: "mic tap stalled")
            }
        }
    }

    /// True when the input tap has not delivered anything for > 1.5 s
    /// (measured from engine start before the first callback arrives).
    private func micTapStall() -> (stalled: Bool, since: TimeInterval, muted: Bool) {
        micLock.lock()
        defer { micLock.unlock() }
        guard let ref = lastTapAt ?? engineStartedAt else { return (false, 0, mutedFlag) }
        let since = Date().timeIntervalSince(ref)
        return (since > 1.5, since, mutedFlag)
    }

    private func micTapCounters() -> (Int, Int, Int) {
        micLock.lock()
        defer { micLock.unlock() }
        return (tapCallbacks, tapFrames, convertErrors)
    }

    @MainActor
    private func recoverEngine(reason: String) {
        guard sessionWanted, !recovering else { return }
        recovering = true
        defer { recovering = false }
        note("recover engine: \(reason) (eng=\(engine?.isRunning == true ? 1 : 0) play=\(player?.isPlaying == true ? 1 : 0) session=\(Self.sessionSummary()))")
        teardownEngineOnly()
        do {
            // Keep the session category and current output route untouched
            // when they are already right: re-applying setCategory here would
            // reset the earpiece/speaker override the user just chose.
            let s = AVAudioSession.sharedInstance()
            if s.category == .playAndRecord, s.mode == .voiceChat {
                if callKitOwned {
                    try? s.setActive(true)
                } else {
                    try s.setActive(true)
                }
            } else {
                try configureSession()
            }
            try startEngine()
            applySpeakerRoute(reason: "recover")
            note("recover ok: eng=\(engine?.isRunning == true ? 1 : 0) play=\(player?.isPlaying == true ? 1 : 0) route=[\(Self.routeSummary(s))]")
        } catch {
            let message = (error as? AudioStageError)?.errorDescription ?? Self.describe(error)
            note("recover failed: \(message) — will retry")
        }
    }

    // MARK: - Diagnostics

    @MainActor
    func note(_ text: String) {
        log.append(AudioLogEntry(time: Date(), text: text))
        if log.count > Self.logLimit {
            log.removeFirst(log.count - Self.logLimit)
        }
    }

    nonisolated private func noteAsync(_ text: String) {
        Task { @MainActor in
            self.note(text)
        }
    }

    /// Plain-text dump of the diagnostic log with an app/device header, used
    /// by 设置 → 通话音频 → 导出日志 / 保存日志.
    @MainActor
    func logText() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let info = Bundle.main.infoDictionary
        let ver = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let dev = UIDevice.current
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss.SSS"
        var lines: [String] = []
        lines.append("SIMGate iOS \(ver) (\(build)) · \(dev.model) · iOS \(dev.systemVersion)")
        lines.append("导出时间 \(f.string(from: Date())) · \(log.count) 条")
        lines.append("")
        for e in log {
            lines.append("\(clock.string(from: e.time)) \(e.text)")
        }
        return lines.joined(separator: "\n")
    }

    /// Overwrites a temp .txt for the share sheet.
    @MainActor
    func writeShareLog() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SIMGate-音频日志.txt")
        do {
            try logText().data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Saves a timestamped copy under Documents/Logs (Files → 我的 iPhone → SIMGate → Logs).
    @MainActor
    func saveLogToDocuments() -> URL? {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("Logs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("simgate-audio-\(f.string(from: Date())).txt")
        do {
            try logText().data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var s = ns.localizedDescription
        if ns.domain == NSOSStatusErrorDomain {
            let code = ns.code
            let bytes: [UInt8] = [
                UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
                UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF),
            ]
            let fourcc = String(bytes: bytes, encoding: .ascii) ?? ""
            s += String(format: " (OSStatus %d '%@')", code, fourcc)
        }
        return s
    }

    static func sessionSummary(_ s: AVAudioSession = .sharedInstance()) -> String {
        let outs = s.currentRoute.outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",")
        let ins = s.currentRoute.inputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",")
        return "cat=\(s.category.rawValue) mode=\(s.mode.rawValue) opt=\(s.categoryOptions.rawValue) sr=\(Int(s.sampleRate)) out=[\(outs)] in=[\(ins)] vol=\(String(format: "%.2f", s.outputVolume)) other=\(s.isOtherAudioPlaying ? 1 : 0)"
    }

    static func routeSummary(_ s: AVAudioSession = .sharedInstance()) -> String {
        s.currentRoute.outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",")
    }

    private static func appStateLabel(_ st: UIApplication.State) -> String {
        switch st {
        case .active: return "foreground"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    // MARK: - Lifecycle

    /// Start the bidirectional audio for an active call. Reuses a prewarmed
    /// engine (outgoing call while the far end was ringing) and, when the
    /// call was answered from the CallKit system UI, waits for CallKit to
    /// activate the audio session instead of activating it ourselves.
    @MainActor
    func start(api: APIClient, callID: String) async {
        stopStreams()
        generation += 1
        let gen = generation
        if CallAudioPolicy.shouldResetPerCallState(sessionWanted: sessionWanted) {
            // Fresh call: never inherit the previous call's speaker choice.
            speakerOn = false
            setSpeakerBoost(false)
        }
        micRepairAttempts = 0
        retryAfterResponse = false
        errorText = nil
        lastHTTPStatus = 0

        // Audio v2: derive per-direction keys from the bearer token; fall
        // back to plaintext with older devices or missing device_id.
        if let ko = api.audioKey(direction: "out"), let ki = api.audioKey(direction: "in") {
            audioEnc = true
            keyOut = ko
            keyIn = ki
            txPrefix = UInt32.random(in: 0...UInt32.max)
            downLock.lock()
            encBuf.removeAll(keepingCapacity: true)
            downLock.unlock()
        } else {
            audioEnc = false
            keyOut = nil
            keyIn = nil
            txPrefix = 0
        }

        note("start call=\(callID) gen=\(gen) enc=\(audioEnc ? AudioFrame.version : "plain") app=\(Self.appStateLabel(UIApplication.shared.applicationState)) prewarmed=\(engine?.isRunning == true ? 1 : 0) ckReported=\(CallKitBridge.shared.reportedCount) speaker=\(speakerOn ? 1 : 0)")
        note("before: " + Self.sessionSummary())

        let granted = await requestMicPermission()
        guard gen == generation else { return }
        guard granted else {
            note("mic permission=0")
            errorText = "麦克风权限被拒绝，请到系统设置中允许 SIMGate 使用麦克风"
            lastHTTPStatus = 403
            return
        }
        guard gen == generation else { return }
        note("mic permission=1")

        let ckManaging = CallKitBridge.shared.isManaging(callID: callID)
        let ckAnswered = CallKitBridge.shared.isSystemAnswered(callID: callID)
        var callKitManaged = CallAudioPolicy.isCallKitManaged(reported: ckManaging, systemAnswered: ckAnswered)
        note("callkit managing=\(ckManaging ? 1 : 0) answered=\(ckAnswered ? 1 : 0)")
        if CallAudioPolicy.shouldEndPendingReportForInAppAnswer(reported: ckManaging, systemAnswered: ckAnswered) {
            // Pending (never answered in system UI) CallKit report: it never
            // activates the session for us, so end it and take the session over.
            let ended = CallKitBridge.shared.endPendingCallForInAppAnswer(callID: callID)
            note("callkit report pending (not answered in system UI); taking over session (ended=\(ended ? 1 : 0))")
        }
        if callKitManaged {
            let active = await CallKitBridge.shared.waitForAudioSessionActivation()
            guard gen == generation else { return }
            note("callkit audio active=\(active ? 1 : 0)")
            if !active { callKitManaged = false }
            // An engine built before CallKit's didActivate ran (for instance
            // by the watchdog while we were waiting here) survived the
            // setCategory that didActivate posts, but its I/O is dead: the
            // player keeps consuming buffers while the input tap never fires
            // again (micPeak=0 for the whole call). Rebuild on the settled
            // session.
            if CallAudioPolicy.shouldRebuildEngineAfterCallKitActivation(
                callKitActive: active, enginePresent: engine != nil,
                engineActivationSeq: engineActivationSeq,
                currentActivationCount: CallKitBridge.shared.activationCount) {
                note("engine predates CallKit activation (seq \(engineActivationSeq) < \(CallKitBridge.shared.activationCount)); rebuilding")
                teardownEngineOnly()
            }
        }
        callKitOwned = callKitManaged
        // Arm the watchdog only now: letting it start an engine while CallKit
        // is still activating is what produced the deaf-engine state above.
        sessionWanted = true

        do {
            let s = AVAudioSession.sharedInstance()
            let engineRunning = engine != nil && (engine?.isRunning ?? false)
            let sessionIsVoice = s.category == .playAndRecord && s.mode == .voiceChat
            let plan = CallAudioPolicy.startSessionPlan(
                engineRunning: engineRunning,
                callKitManaged: callKitManaged,
                sessionIsVoice: sessionIsVoice)
            switch plan {
            case .keepCallKitSession:
                // CallKit already activated the session, but only skip our own
                // setup while the session still carries the voice category:
                // anything that switched it back to .playback (ringer /
                // keep-alive) would leave the engine running without a mic.
                note("callkit session kept: " + Self.sessionSummary(s))
                try? s.setActive(true)
            case .configure:
                if callKitManaged {
                    note("callkit session was: " + Self.sessionSummary(s) + " — reconfiguring")
                } else if engineRunning, !sessionIsVoice {
                    note("session changed since prewarm; reconfiguring")
                }
                try configureSession()
            case .reactivate:
                // Re-applying setCategory to the already-configured session
                // while the engine renders can make the engine stop
                // (configuration change) and leave the call silent even though
                // HTTP streaming is up; only re-assert active and reconfigure
                // if that throws.
                do {
                    try s.setActive(true)
                } catch {
                    note("re-setActive failed: " + Self.describe(error))
                    try configureSession()
                }
            case .leaveCallKit:
                break
            }
            if !engineRunning {
                if engine != nil || isRunning {
                    note("prewarmed engine no longer running; rebuilding")
                }
                try startEngine()
            } else {
                micLock.lock()
                micSamples.removeAll(keepingCapacity: true)
                micLock.unlock()
                player?.play()
                note("reuse prewarmed engine (player playing=\(player?.isPlaying == true ? 1 : 0))")
            }
            // CallKit's didActivate and the prewarm configure both reset the
            // output route; re-assert the wanted earpiece/speaker route now
            // that the engine is running.
            applySpeakerRoute(reason: "start")
            note("downlink GET call=\(callID)")
            startDownlink(api: api, callID: callID)
            // The device answers 200 only once the vendor voice scene is in a
            // tappable phase (outgoing: alerting / active, incoming: active);
            // a 501 means "not yet" and is retried by the caller with the
            // engine kept alive. Stay here until the downlink is established,
            // the request fails, or the (6 s device + margin) wait expires.
            let deadline = Date().addingTimeInterval(8.0)
            while gen == generation {
                if isStreaming { return }
                if retryAfterResponse || errorText != nil { return }
                if Date() >= deadline { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard gen == generation else { return }
            if !isStreaming {
                if errorText == nil {
                    errorText = "通话音频连接超时"
                    note("timeout: no downlink response within 8s")
                }
                lastHTTPStatus = 0
                stopInternal()
            }
        } catch {
            let message = (error as? AudioStageError)?.errorDescription ?? Self.describe(error)
            note("FAILED: \(message)")
            errorText = "音频启动失败：\(message)"
            lastHTTPStatus = 0
            stopInternal()
        }
    }

    @MainActor
    func stop() {
        generation += 1
        note("stop (muted=\(isMuted ? 1 : 0) speaker=\(speakerOn ? 1 : 0) route=\(Self.routeSummary()))")
        stopInternal()
        errorText = nil
        callKitOwned = false
        // Speaker/mute are per-call states; without resetting them the next
        // call starts with the previous call's speaker/mute still latched.
        speakerRequestGen += 1
        speakerRepairCount = 0
        micRepairAttempts = 0
        speakerOn = false
        setSpeakerBoost(false)
        isMuted = false
        micLock.lock()
        mutedFlag = false
        micSamples.removeAll(keepingCapacity: true)
        micLock.unlock()
    }

    /// Start the voice session and engine ahead of time so an outgoing call
    /// does not pay the setup cost once the far end answers. `start(...)`
    /// reuses the running engine and clears the pre-call microphone frames.
    @MainActor
    func prewarm() async {
        errorText = nil
        guard engine == nil, !isRunning else { return }
        let gen = generation
        // A fresh outgoing call defaults to the earpiece and unmuted; these
        // flags otherwise stay latched from the previous call and make
        // prewarm configure the session for the wrong route.
        speakerOn = false
        setSpeakerBoost(false)
        isMuted = false
        speakerRepairCount = 0
        routeSyncArmed = false
        micLock.lock()
        mutedFlag = false
        micSamples.removeAll(keepingCapacity: true)
        micLock.unlock()
        let granted = await requestMicPermission()
        // stop()/start() may have run while the permission prompt was up;
        // never bring an engine up for a call that already ended.
        guard granted, engine == nil, !isRunning, gen == generation else { return }
        do {
            try configureSession()
            try startEngine()
            sessionWanted = true
            note("prewarm ok")
        } catch {
            let message = (error as? AudioStageError)?.errorDescription ?? Self.describe(error)
            note("prewarm failed: \(message) | " + Self.sessionSummary())
            // start() will retry and report when the call becomes active.
        }
    }

    @MainActor
    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        } catch {
            throw AudioStageError(stage: "设置音频会话类别", underlying: error)
        }
        do {
            try session.setActive(true)
        } catch {
            throw AudioStageError(stage: "激活音频会话", underlying: error)
        }
        do {
            // Every fresh configure re-asserts the per-call route. A leftover
            // .speaker override from the previous call must not survive into
            // the next call; mid-call CallKit toggles are adopted through
            // syncSpeakerFromRoute + applySpeakerRoute instead of here.
            try session.overrideOutputAudioPort(
                CallAudioPolicy.overrideToSpeaker(speakerOn: speakerOn) ? .speaker : .none)
        } catch {
            note("configure override failed: " + Self.describe(error))
        }
        note("configured: " + Self.sessionSummary(session) + " route=[\(Self.routeSummary(session))]")
    }

    /// Tear down the HTTP streams only, keeping a running audio engine.
    @MainActor
    private func stopStreams() {
        isStreaming = false
        uplinkTask?.cancel()
        uplinkTask = nil
        downTask?.cancel()
        downTask = nil
        downSession?.invalidateAndCancel()
        downSession = nil
        downDelegate = nil
        downLock.lock()
        carry.removeAll(keepingCapacity: false)
        encBuf.removeAll(keepingCapacity: false)
        dlQueue.removeAll(keepingCapacity: false)
        dlPrebuffering = true
        dlFirstInAt = nil
        pendingDownFrames = 0
        dlDropped = 0
        dlBytes = 0
        dlChunks = 0
        dlPeak = 0
        dlFirstLogged = false
        dlStatAt = Date()
        dlEnv = 0
        dlGain = 2.0
        downLock.unlock()
    }

    /// Tear the engine down without touching the shared audio session.
    @MainActor
    private func teardownEngineOnly() {
        isRunning = false
        if let o = engineObserver {
            NotificationCenter.default.removeObserver(o)
            engineObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        downLock.lock()
        dlQueue.removeAll(keepingCapacity: false)
        pendingDownFrames = 0
        dlPrebuffering = true
        dlFirstInAt = nil
        downLock.unlock()
        micLock.lock()
        firHist.removeAll(keepingCapacity: false)
        firTaps.removeAll(keepingCapacity: false)
        firRate = 0
        rsTail.removeAll(keepingCapacity: false)
        rsPos = 0
        micSamples.removeAll(keepingCapacity: false)
        lastTapAt = nil
        engineStartedAt = nil
        micLock.unlock()
    }

    @MainActor
    private func stopEngine() {
        teardownEngineOnly()
        let session = AVAudioSession.sharedInstance()
        // Never deactivate while CallKit still manages a call: fighting
        // CallKit for the session causes the '!int' activation loops.
        if CallAudioPolicy.shouldDeactivateSession(
            callKitOwned: callKitOwned,
            callKitManagesAnyCall: CallKitBridge.shared.managesAnyCall,
            categoryIsPlayAndRecord: session.category.rawValue == AVAudioSession.Category.playAndRecord.rawValue) {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    @MainActor
    private func stopInternal() {
        sessionWanted = false
        routeSyncArmed = false
        if isRecording { stopRecording() }
        stopStreams()
        stopEngine()
    }

    // MARK: - Call recording (downlink PCM → 8 kHz mono WAV)

    /// 44-byte PCM WAV header for 8 kHz / 16-bit / mono.
    private static func wavHeader(dataBytes: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        d.append(contentsOf: Array("RIFF".utf8))
        u32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        u32(16)
        u16(1)          // PCM
        u16(1)          // mono
        u32(8000)       // sample rate
        u32(16000)      // byte rate = 8000 * 1 * 2
        u16(2)          // block align
        u16(16)         // bits per sample
        d.append(contentsOf: Array("data".utf8))
        u32(UInt32(dataBytes))
        return d
    }

    static func recordingsDirectory() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    @MainActor
    func recordingFiles() -> [URL] {
        guard let dir = Self.recordingsDirectory() else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        return urls.filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return da > db
            }
    }

    @MainActor
    func deleteRecording(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        if lastRecordingURL == url { lastRecordingURL = nil }
    }

    @MainActor
    func startRecording() {
        guard !isRecording else { return }
        let fm = FileManager.default
        guard let dir = Self.recordingsDirectory() else {
            recordingError = "无法访问本机存储"
            return
        }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"
            let url = dir.appendingPathComponent("通话录音-\(f.string(from: Date())).wav")
            fm.createFile(atPath: url.path, contents: nil)
            let h = try FileHandle(forWritingTo: url)
            try h.write(contentsOf: Self.wavHeader(dataBytes: 0))
            recLock.lock()
            recHandle = h
            recURL = url
            recBytes = 0
            recMic.removeAll(keepingCapacity: true)
            recLock.unlock()
            lastRecordingURL = nil
            recordingSeconds = 0
            recordingError = nil
            isRecording = true
            note("record start \(url.lastPathComponent)")
            recTimer?.invalidate()
            recTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.recLock.lock()
                let b = self.recBytes
                self.recLock.unlock()
                let s = b / 16000
                if self.recordingSeconds != s { self.recordingSeconds = s }
            }
        } catch {
            recordingError = "录音启动失败：\(Self.describe(error))"
        }
    }

    @MainActor
    func stopRecording() {
        recTimer?.invalidate()
        recTimer = nil
        recLock.lock()
        let h = recHandle
        let url = recURL
        let bytes = recBytes
        recHandle = nil
        recURL = nil
        recBytes = 0
        recMic.removeAll(keepingCapacity: true)
        recLock.unlock()
        guard let h else {
            isRecording = false
            return
        }
        do {
            try h.seek(toOffset: 0)
            try h.write(contentsOf: Self.wavHeader(dataBytes: bytes))
            try h.close()
        } catch {
            recordingError = "录音保存失败：\(Self.describe(error))"
        }
        isRecording = false
        if bytes > 0, let url {
            lastRecordingURL = url
            note("record saved \(url.lastPathComponent) \(bytes / 16000)s")
        } else if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    @MainActor
    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    /// Called on the downlink queue with raw 8 kHz S16LE bytes. Mixes the
    /// local mic samples (collected on the input tap) so the WAV holds both
    /// sides of the call.
    private func appendRecording(_ data: Data) {
        guard !data.isEmpty else { return }
        recLock.lock()
        guard let h = recHandle else {
            recLock.unlock()
            return
        }
        let frames = data.count / 2
        guard frames > 0 else {
            recLock.unlock()
            return
        }
        var mixed = [Int16](repeating: 0, count: frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let b0 = UInt16(raw[i * 2])
                let b1 = UInt16(raw[i * 2 + 1])
                let remote = Int32(Int16(bitPattern: b0 | (b1 << 8)))
                let local: Int32 = i < recMic.count ? Int32(recMic[i]) : 0
                // 0.75 sum keeps both sides audible without hard clipping
                // when they overlap.
                mixed[i] = Int16(clamping: (remote + local) * 3 / 4)
            }
        }
        if recMic.count >= frames {
            recMic.removeFirst(frames)
        } else {
            recMic.removeAll(keepingCapacity: true)
        }
        let out = mixed.withUnsafeBufferPointer { Data(buffer: $0) }
        do {
            try h.write(contentsOf: out)
            recBytes += out.count
        } catch {
            recHandle = nil
        }
        recLock.unlock()
    }

    // MARK: - User controls

    @MainActor
    func setMuted(_ on: Bool) {
        isMuted = on
        micLock.lock()
        mutedFlag = on
        // Drop already-captured mic frames so muting takes effect at once
        // instead of sending up to 2 s of buffered speech first.
        micSamples.removeAll(keepingCapacity: true)
        micLock.unlock()
        note("muted=\(on ? 1 : 0)")
    }

    /// Publish the speaker choice to the downlink queue's gain logic
    /// (guarded by downLock; called on the main actor).
    private func setSpeakerBoost(_ on: Bool) {
        downLock.lock()
        dlSpeakerBoost = on
        downLock.unlock()
    }

    @MainActor
    func setSpeaker(_ on: Bool) {
        speakerOn = on
        setSpeakerBoost(on)
        speakerRepairCount = 0
        note("setSpeaker(\(on ? 1 : 0)) eng=\(engine != nil ? 1 : 0) running=\(engine?.isRunning == true ? 1 : 0) streaming=\(isStreaming ? 1 : 0) route=[\(Self.routeSummary())] " + Self.sessionSummary())
        guard engine != nil else {
            // Engine not up yet (e.g. while the call is still dialing):
            // start()/configureSession applies the recorded choice.
            note("setSpeaker recorded for later (engine nil)")
            return
        }
        applySpeakerRoute(reason: "toggle")
    }

    /// Adopt the output route the system CallKit in-call UI chose. Its
    /// speaker button flips the shared AVAudioSession route (built-in
    /// speaker <-> receiver) without a CXProviderDelegate callback, so the
    /// only signal is `routeChangeNotification`. Keep `speakerOn` and the
    /// downlink speaker gain in step with it; otherwise the next configure /
    /// engine rebuild would override the route back and the button looks
    /// dead. Non-built-in outputs (headset / Bluetooth / AirPlay) are left
    /// alone — those are handled by the system route, not our toggle.
    @MainActor
    private func syncSpeakerFromRoute(_ route: AVAudioSessionRouteDescription) {
        // System CallKit UI is the only source we adopt from, and only during
        // a live call. Ignore teardown / startup route changes: they still
        // carry the previous call's leftover .speaker route.
        guard let actual = CallAudioPolicy.adoptedSpeakerFromSystemRoute(
            routeArmed: routeSyncArmed,
            callKitOwned: callKitOwned,
            sessionWanted: sessionWanted,
            enginePresent: engine != nil,
            recovering: recovering,
            ports: route.outputs.map { Self.policyPort($0.portType) },
            currentSpeakerOn: speakerOn) else { return }
        speakerOn = actual
        setSpeakerBoost(actual)
        speakerRequestGen += 1
        speakerRepairCount = 0
        note("speaker synced from system route: \(actual ? 1 : 0) route=[\(Self.routeSummary())]")
    }

    /// Map an AVAudioSession port to the policy's coarse route class.
    private static func policyPort(_ port: AVAudioSession.Port) -> CallAudioPolicy.RoutePort {
        if port == .builtInSpeaker { return .speaker }
        if port == .builtInReceiver { return .receiver }
        return .other
    }

    /// Apply the wanted earpiece/speaker route through
    /// `overrideOutputAudioPort`; if that errors or does not actually move
    /// the built-in route, rebuild the session category with/without
    /// `.defaultToSpeaker` and restart the engine in place.
    @MainActor
    private func applySpeakerRoute(reason: String) {
        let want = speakerOn
        // From here on the route belongs to this call: a system CallKit
        // speaker toggle may be adopted.
        routeSyncArmed = true
        setSpeakerBoost(want)
        speakerRequestGen += 1
        let gen = speakerRequestGen
        let session = AVAudioSession.sharedInstance()
        let before = Self.routeSummary(session)
        do {
            try session.overrideOutputAudioPort(want ? .speaker : .none)
            note("speaker \(want ? "on" : "off") [\(reason)] override ok route [\(before)] -> [\(Self.routeSummary(session))] cat=\(session.category.rawValue) mode=\(session.mode.rawValue) opts=\(session.categoryOptions.rawValue)")
        } catch {
            note("speaker \(want ? "on" : "off") [\(reason)] override FAILED: \(Self.describe(error)) | " + Self.sessionSummary(session))
            if engine != nil, speakerRepairCount < 4 {
                speakerRepairCount += 1
                reconfigureForSpeaker(reason: reason)
            }
            return
        }
        // currentRoute may update a beat after overrideOutputAudioPort
        // returns; verify (twice: some route changes land late on newer iOS)
        // and repair only if the built-in route disagrees.
        scheduleSpeakerVerify(gen: gen, want: want, delay: 0.25)
        scheduleSpeakerVerify(gen: gen, want: want, delay: 0.9)
    }

    private func scheduleSpeakerVerify(gen: Int, want: Bool, delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map { Self.policyPort($0.portType) }
                let decision = CallAudioPolicy.speakerVerifyDecision(
                    generationMatches: self.speakerRequestGen == gen,
                    speakerWantedMatches: self.speakerOn == want,
                    enginePresent: self.engine != nil,
                    recovering: self.recovering,
                    ports: ports,
                    wantSpeaker: want,
                    repairCount: self.speakerRepairCount)
                switch decision {
                case .ignore, .ok:
                    return
                case .repair:
                    self.speakerRepairCount += 1
                    self.note("speaker verify mismatch want=\(want ? 1 : 0) actual=\(ports) — reconfiguring (#\(self.speakerRepairCount))")
                    self.reconfigureForSpeaker(reason: "verify")
                case .giveUp:
                    self.note("speaker still \(ports.contains(.speaker) ? "speaker" : "receiver") want=\(want ? "speaker" : "receiver") after \(self.speakerRepairCount) repairs — giving up")
                }
            }
        }
    }

    @MainActor
    private func reconfigureForSpeaker(reason: String) {
        guard engine != nil, !recovering else { return }
        recovering = true
        defer { recovering = false }
        speakerRequestGen += 1
        routeSyncArmed = true
        let gen = speakerRequestGen
        let want = speakerOn
        let session = AVAudioSession.sharedInstance()
        note("speaker reconfigure [\(reason)] want=\(want ? 1 : 0) callKitOwned=\(callKitOwned ? 1 : 0) before=[\(Self.routeSummary(session))] " + Self.sessionSummary(session))
        teardownEngineOnly()
        do {
            let options: AVAudioSession.CategoryOptions = want
                ? [.allowBluetooth, .defaultToSpeaker]
                : [.allowBluetooth]
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            if callKitOwned {
                try? session.setActive(true)
            } else {
                try session.setActive(true)
            }
            do {
                try session.overrideOutputAudioPort(want ? .speaker : .none)
            } catch {
                note("speaker reconfigure override failed: " + Self.describe(error))
            }
            try startEngine()
            if isStreaming, let p = player, !p.isPlaying { p.play() }
            let after = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
            note("speaker reconfigured want=\(want ? 1 : 0) route=[\(Self.routeSummary(session))] eng=\(engine?.isRunning == true ? 1 : 0) play=\(player?.isPlaying == true ? 1 : 0) opts=\(session.categoryOptions.rawValue)")
            // Confirm the rebuilt route actually took; retries are bounded
            // by speakerRepairCount inside scheduleSpeakerVerify.
            scheduleSpeakerVerify(gen: gen, want: want, delay: 0.4)
            if want, !after.contains(AVAudioSession.Port.builtInSpeaker.rawValue) {
                note("speaker reconfigure: route is still [\(after.joined(separator: ","))]")
            }
        } catch {
            let message = (error as? AudioStageError)?.errorDescription ?? Self.describe(error)
            note("speaker reconfigure FAILED: \(message) | " + Self.sessionSummary(session))
        }
    }

    // MARK: - Microphone permission

    private func requestMicPermission() async -> Bool {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { cont in
                session.requestRecordPermission { ok in
                    cont.resume(returning: ok)
                }
            }
        @unknown default:
            return false
        }
    }

    // MARK: - Capture (mic -> 8k Int16 queue)

    @MainActor
    private func startEngine() throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)

        let input = engine.inputNode
        let hw = input.outputFormat(forBus: 0)
        guard hw.sampleRate > 0, hw.channelCount > 0 else {
            throw NSError(domain: "SIMGate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风输入"])
        }
        let taps = Self.lowpassTaps(rate: Double(hw.sampleRate))
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: hw) { [weak self] buffer, _ in
            self?.handleInput(buffer)
        }
        let outFmt = engine.outputNode.outputFormat(forBus: 0)
        note("engine: hw in sr=\(Int(hw.sampleRate)) ch=\(hw.channelCount), out sr=\(Int(outFmt.sampleRate)) ch=\(outFmt.channelCount)")
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw AudioStageError(stage: "启动音频引擎", underlying: error)
        }
        player.play()
        self.engine = engine
        self.player = player
        if let old = engineObserver {
            NotificationCenter.default.removeObserver(old)
            engineObserver = nil
        }
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self else { return }
                self.note("engine config change (running=\(engine?.isRunning == true ? 1 : 0) streaming=\(self.isStreaming ? 1 : 0))")
                self.recoveryTick()
            }
        }
        micLock.lock()
        micSamples.removeAll(keepingCapacity: true)
        firTaps = taps
        firRate = Double(hw.sampleRate)
        firHist = [Float](repeating: 0, count: max(0, taps.count - 1))
        rsTail.removeAll(keepingCapacity: true)
        rsPos = 0
        micPeak = 0
        tapCallbacks = 0
        tapFrames = 0
        convertErrors = 0
        tapFormatLogged = false
        lastTapAt = nil
        engineStartedAt = Date()
        micLock.unlock()
        engineActivationSeq = CallKitBridge.shared.activationCount
        isRunning = true
        note("engine started (running=\(engine.isRunning ? 1 : 0) player=\(player.isPlaying ? 1 : 0) ckAct=\(engineActivationSeq))")
    }

    private func handleInput(_ buffer: AVAudioPCMBuffer) {
        let inRate = Double(buffer.format.sampleRate)
        let inFrames = Int(buffer.frameLength)
        guard inRate > 0 else { return }
        micLock.lock()
        tapCallbacks += 1
        tapFrames += inFrames
        lastTapAt = Date()
        let firstTap = !tapFormatLogged
        if firstTap { tapFormatLogged = true }
        micLock.unlock()
        if firstTap {
            let f = buffer.format
            noteAsync("tap #1: sr=\(Int(f.sampleRate)) ch=\(f.channelCount) frames=\(inFrames) float=\(buffer.floatChannelData != nil ? 1 : 0) int16=\(buffer.int16ChannelData != nil ? 1 : 0) interleaved=\(f.isInterleaved ? 1 : 0)")
        }
        guard inFrames > 0, let mono = Self.monoFloatSamples(from: buffer) else {
            if inFrames > 0 {
                micLock.lock()
                convertErrors += 1
                micLock.unlock()
            }
            return
        }

        // Band-limit + decimate to 8 kHz: windowed-sinc FIR low-pass at the
        // tap rate, then fractional linear interpolation at the 8 kHz sample
        // instants. The filter state (firHist / rsTail / rsPos) carries
        // across buffers so no converter can go stale mid-call.
        micLock.lock()
        if firRate != inRate || firTaps.isEmpty {
            firRate = inRate
            firTaps = Self.lowpassTaps(rate: inRate)
            firHist = [Float](repeating: 0, count: max(0, firTaps.count - 1))
            rsTail.removeAll(keepingCapacity: true)
            rsPos = 0
        }
        let h = firTaps
        let tapCount = h.count
        var filtered: [Float]
        if tapCount == 1 {
            filtered = mono
        } else {
            var combined = firHist
            combined.append(contentsOf: mono)
            let base = firHist.count          // == tapCount - 1
            filtered = [Float](repeating: 0, count: mono.count)
            h.withUnsafeBufferPointer { hp in
                combined.withUnsafeBufferPointer { cp in
                    for j in 0..<mono.count {
                        let c = base + j
                        var acc: Float = 0
                        var idx = c
                        for k in 0..<tapCount {
                            acc += hp[k] * cp[idx]
                            idx -= 1
                        }
                        filtered[j] = acc
                    }
                }
            }
            firHist = Array(combined.suffix(tapCount - 1))
        }
        var samples = rsTail
        samples.append(contentsOf: filtered)
        let step = inRate / sampleRate
        var pos = rsPos
        let total = Double(samples.count)
        var out: [Int16] = []
        out.reserveCapacity(Int(total / step) + 8)
        while pos + 1.0 <= total - 1e-9 {
            let i = Int(pos)
            let frac = pos - Double(i)
            let a = samples[i]
            let v: Float = frac < 1e-6 ? a : a + (samples[i + 1] - a) * Float(frac)
            out.append(Int16(clamping: Int((v * 32767.0).rounded())))
            pos += step
        }
        // Keep the samples the next interpolation window still needs.
        let drop = min(samples.count, Int(pos))
        if drop > 0 {
            samples.removeFirst(drop)
            pos -= Double(drop)
        }
        rsTail = samples
        rsPos = pos
        micLock.unlock()

        guard !out.isEmpty else { return }
        var peak: Int32 = 0
        for v in out {
            let a = abs(Int32(v))
            if a > peak { peak = a }
        }
        // Feed the local side of an active call recording. Captured even while
        // muted: the recording is local and should still hold what was said.
        recLock.lock()
        if recHandle != nil {
            recMic.append(contentsOf: out)
            if recMic.count > 24000 {          // cap at 3 s
                recMic.removeFirst(recMic.count - 24000)
            }
        }
        recLock.unlock()
        micLock.lock()
        if mutedFlag {
            // Muted: discard captured frames; the uplink loop sends paced
            // digital silence for as long as nothing is queued.
            micSamples.removeAll(keepingCapacity: true)
        } else {
            micSamples.append(contentsOf: out)
            if peak > micPeak { micPeak = peak }
            if micSamples.count > 16000 {   // cap at 2 s
                micSamples.removeFirst(micSamples.count - 16000)
            }
        }
        micLock.unlock()
    }

    /// Windowed-sinc (Hamming) low-pass for the tap rate. At 48 kHz: flat
    /// to ~3 kHz, -3.4 dB at 3.5 kHz, -50 dB at 4 kHz (alias rejection when
    /// decimating to 8 kHz). Passthrough for rates at or below 9.6 kHz.
    private static func lowpassTaps(rate: Double, cutoff: Double = 3500,
                                    transition: Double = 1000) -> [Float] {
        guard rate > 9600 else { return [1] }
        let n = max(3, Int((3.3 * rate / transition).rounded()) | 1)
        let mid = n / 2
        let fc = cutoff / rate
        var h = [Float](repeating: 0, count: n)
        var sum = 0.0
        for i in 0..<n {
            let k = Double(i - mid)
            let x = 2.0 * fc * k
            let sinc = abs(x) < 1e-9 ? 1.0 : sin(Double.pi * x) / (Double.pi * x)
            let w = 0.54 - 0.46 * cos(2.0 * Double.pi * Double(i) / Double(n - 1))
            let v = sinc * w
            h[i] = Float(v)
            sum += v
        }
        if sum != 0 {
            for i in 0..<n { h[i] /= Float(sum) }
        }
        return h
    }

    /// Tap buffer → mono Float32 samples ([-1, 1]). Handles both hardware
    /// Float32 and Int16 buffers, interleaved or not.
    private static func monoFloatSamples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let n = Int(buffer.frameLength)
        let ch = Int(buffer.format.channelCount)
        guard n > 0, ch > 0 else { return nil }
        let interleaved = buffer.format.isInterleaved
        if let f = buffer.floatChannelData {
            let p = f[0]
            if interleaved {
                var out = [Float](repeating: 0, count: n)
                for i in 0..<n { out[i] = p[i * ch] }
                return out
            }
            return Array(UnsafeBufferPointer(start: p, count: n))
        }
        if let s = buffer.int16ChannelData {
            let p = s[0]
            if interleaved {
                var out = [Float](repeating: 0, count: n)
                for i in 0..<n { out[i] = Float(p[i * ch]) / 32768.0 }
                return out
            }
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n { out[i] = Float(p[i]) / 32768.0 }
            return out
        }
        return nil
    }

    private func takeMicStats() -> (peak: Int32, tap: Int, frames: Int, convErr: Int) {
        micLock.lock()
        defer { micLock.unlock() }
        let r = (micPeak, tapCallbacks, tapFrames, convertErrors)
        micPeak = 0
        tapCallbacks = 0
        tapFrames = 0
        convertErrors = 0
        return r
    }

    private func mutedSnapshot() -> Bool {
        micLock.lock()
        defer { micLock.unlock() }
        return mutedFlag
    }

    private func takeUplinkChunk() -> [Int16] {
        var out = [Int16](repeating: 0, count: chunkSamples)
        micLock.lock()
        if mutedFlag {
            micSamples.removeAll(keepingCapacity: true)
            micLock.unlock()
            return out
        }
        let n = min(chunkSamples, micSamples.count)
        if n > 0 {
            out.replaceSubrange(0..<n, with: micSamples[0..<n])
            micSamples.removeFirst(n)
        }
        micLock.unlock()
        return out
    }

    private static func pcmData(from samples: [Int16]) -> Data {
        var data = Data(count: samples.count * 2)
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            data.withUnsafeMutableBytes { raw in
                if let dst = raw.bindMemory(to: Int16.self).baseAddress {
                    dst.update(from: base, count: samples.count)
                }
            }
        }
        return data
    }

    // MARK: - Downlink (HTTP stream -> AVAudioPlayerNode)

    @MainActor
    private func startDownlink(api: APIClient, callID: String) {
        let req: URLRequest
        do {
            req = try api.audioOutRequest(callID: callID, enc: audioEnc)
        } catch {
            errorText = error.localizedDescription
            stopInternal()
            return
        }
        let delegate = DownlinkDelegate(
            pinnedCA: api.caDER,
            onResponse: { [weak self] code in
                Task { @MainActor in
                    self?.handleDownlinkResponse(code, api: api, callID: callID)
                }
            },
            onData: { [weak self] data in
                self?.handleDownlink(data)
            },
            onFinish: { [weak self] err in
                Task { @MainActor in
                    self?.handleDownlinkFinish(err)
                }
            })
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: req)
        downDelegate = delegate
        downSession = session
        downTask = task
        task.resume()
    }

    @MainActor
    private func handleDownlinkResponse(_ code: Int, api: APIClient, callID: String) {
        lastHTTPStatus = code
        note("downlink HTTP \(code)")
        guard code == 200 else { return }
        isStreaming = true
        ensureUplink(api: api, callID: callID)
    }

    @MainActor
    private func handleDownlinkFinish(_ err: Error?) {
        guard isStreaming || isRunning else { return }
        if let err {
            if let apiErr = err as? APIError {
                lastHTTPStatus = apiErr.status
                if apiErr.status == 501 {
                    // The device's voice scene is not in a tappable phase yet
                    // (outgoing before alerting, incoming before answer). Keep
                    // the engine and active session alive; the caller retries
                    // the GET shortly and start() reuses this engine.
                    retryAfterResponse = true
                    note("downlink not ready (501: \(apiErr.message)) — keeping engine for retry")
                    stopStreams()
                    return
                }
                errorText = apiErr.message
            } else {
                let ns = err as NSError
                if !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
                    errorText = err.localizedDescription
                }
            }
        }
        let reason = err.map { Self.describe($0) } ?? "eof"
        let st = "dl=\(dlBytes)B chunks=\(dlChunks) err=\(reason)"
        note("downlink finished: \(st)")
        // Stream ended: call ended on the device, or a network error occurred.
        stopInternal()
    }

    /// Entry point for downlink bytes from URLSession. In audio v2 mode the
    /// stream is a sequence of AES-GCM frames: reassemble, verify, decrypt,
    /// then hand the plaintext PCM to processDownlinkPCM.
    private func handleDownlink(_ data: Data) {
        guard !data.isEmpty else { return }
        guard audioEnc, let key = keyOut else {
            processDownlinkPCM(data)
            return
        }
        downLock.lock()
        encBuf.append(data)
        if encBuf.count > 96 * 1024 { // 1.5 s+ of unconsumed frame bytes: resync
            encBuf.removeAll(keepingCapacity: true)
            downLock.unlock()
            return
        }
        var frames: [Data] = []
        var bad: String?
        while encBuf.count >= AudioFrame.headerLen {
            let h = [UInt8](encBuf.prefix(AudioFrame.headerLen))
            guard h[0] == AudioFrame.typePCM else { bad = "frame type \(h[0])"; break }
            let len = Int(h[9]) << 8 | Int(h[10])
            guard len >= 2, len <= AudioFrame.maxPayload, len % 2 == 0 else { bad = "frame len \(len)"; break }
            let total = AudioFrame.headerLen + len + AudioFrame.tagLen
            if encBuf.count < total { break }
            frames.append(Data(encBuf.prefix(total)))
            encBuf.removeFirst(total)
        }
        downLock.unlock()
        if let bad {
            noteAsync("downlink \(bad)")
            Task { @MainActor in
                self.errorText = "音频帧无效：" + bad
                self.stopInternal()
            }
            return
        }
        for f in frames {
            guard let fr = AudioFrame.open(key: key, frame: f) else {
                noteAsync("downlink frame auth failed (\(f.count)B)")
                Task { @MainActor in
                    self.errorText = "音频帧校验失败"
                    self.stopInternal()
                }
                return
            }
            processDownlinkPCM(fr.payload)
        }
    }

    private func processDownlinkPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        var first = false
        var statLine: String?
        downLock.lock()
        carry.append(data)
        if pendingDownFrames + dlQueue.count > 12000 {   // > 1.5 s backlog: drop stale audio
            carry.removeAll(keepingCapacity: true)
            dlQueue.removeAll(keepingCapacity: true)
            downLock.unlock()
            return
        }
        dlBytes += data.count
        dlChunks += 1
        if !dlFirstLogged {
            dlFirstLogged = true
            first = true
        }
        if dlFirstInAt == nil { dlFirstInAt = Date() }
        let now = Date()
        if now.timeIntervalSince(dlStatAt) >= 2.0 {
            let eng = engine?.isRunning == true ? 1 : 0
            let ply = player?.isPlaying == true ? 1 : 0
            let s = AVAudioSession.sharedInstance()
            let route = s.currentRoute.outputs.first?.portType.rawValue ?? "-"
            let cat: String
            switch s.category {
            case .playAndRecord: cat = "par"
            case .playback: cat = "pb"
            case .record: cat = "rec"
            default: cat = s.category.rawValue
            }
            statLine = "dl \(dlBytes)B/\(dlChunks)ch pending=\(pendingDownFrames)f q=\(dlQueue.count)f drop=\(dlDropped)f peak=\(dlPeak) gain=\(String(format: "%.1f", dlGain)) spk=\(dlSpeakerBoost ? 1 : 0) eng=\(eng) play=\(ply) sr=\(Int(s.sampleRate)) route=\(route) cat=\(cat)"
            dlStatAt = now
            dlPeak = 0
        }
        let usable = carry.count - (carry.count % 2)
        if usable <= 0 {
            downLock.unlock()
            if first { noteAsync("first downlink chunk \(data.count)B (no frame yet)") }
            if let statLine { noteAsync(statLine) }
            return
        }
        let chunk = carry.prefix(usable)
        carry.removeFirst(usable)
        let frames = usable / 2
        downLock.unlock()

        // Tap the raw downlink for call recording while the player path runs.
        appendRecording(Data(chunk))

        if first { noteAsync("first downlink chunk \(data.count)B") }
        if let statLine { noteAsync(statLine) }

        guard let player else { return }
        var chunkPeak: Int32 = 0
        var sumSq: Float = 0
        chunk.withUnsafeBytes { raw in
            for i in 0..<frames {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                let v = Int16(bitPattern: lo | (hi << 8))
                let a = abs(Int32(v))
                if a > chunkPeak { chunkPeak = a }
                let f = Float(v) / 32768.0
                sumSq += f * f
            }
        }
        // Adaptive digital gain + soft limiter: the 8 kHz modem downlink
        // ranges from very quiet speech to already-hot carrier tones, so a
        // fixed gain either leaves speech too quiet or hard-clips it. Track a
        // slow RMS envelope, steer the gain toward a target RMS (~0.16 FS,
        // bounded 1x..6x) and soft-limit the peaks with tanh.
        let rms = sqrtf(sumSq / Float(max(1, frames)))
        downLock.lock()
        if rms > 0.004 {
            dlEnv = max(rms, dlEnv * 0.90)
            // Earpiece aims for a quiet-safe ~0.16 FS. The speaker toggle
            // used to change the route only: the `.voiceChat` output still
            // scaled with the phone-call volume, whose maximum sits well
            // below media volume, so "speaker on" was barely louder than the
            // earpiece. With the speaker selected raise the target (~+6 dB)
            // and let the gain ceiling stretch to 14x for quiet speech; the
            // tanh soft limiter still catches peaks.
            let targetRms: Float = dlSpeakerBoost ? 0.32 : 0.16
            let maxGain: Float = dlSpeakerBoost ? 14.0 : 6.0
            let target = min(maxGain, max(1.0, targetRms / max(dlEnv, 0.004)))
            dlGain += (target - dlGain) * 0.35
        }
        let gain = dlGain
        if chunkPeak > 0 && chunkPeak > dlPeak { dlPeak = chunkPeak }
        downLock.unlock()
        var processed = [Float](repeating: 0, count: frames)
        chunk.withUnsafeBytes { raw in
            for i in 0..<frames {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                let v = Int16(bitPattern: lo | (hi << 8))
                let x = Float(v) / 32768.0 * gain * 1.1
                processed[i] = tanhf(x)
            }
        }

        // Jitter buffer: hold ~200 ms before the first schedule (or 0.45 s of
        // waiting so a slow stream still starts), then keep that much queued
        // ahead of playout. If a network stall is followed by a burst flush
        // from the device, the backlog must not stay ~1 s for the rest of the
        // call: shed at most 10 ms per chunk arrival until total latency is
        // back under dlMaxFrames.
        var toSchedule: [[Float]] = []
        downLock.lock()
        dlQueue.append(contentsOf: processed)
        if dlPrebuffering {
            let waited = dlFirstInAt.map { Date().timeIntervalSince($0) } ?? 0
            if dlQueue.count >= dlJitterFrames || waited >= 0.45 {
                dlPrebuffering = false
                noteAsync("downlink prebuffer done: \(dlQueue.count)f buffered after \(String(format: "%.0f", waited * 1000))ms")
            }
        }
        if !dlPrebuffering {
            let total = pendingDownFrames + dlQueue.count
            if total > dlMaxFrames {
                let drop = min(total - dlMaxFrames, 80, dlQueue.count)
                if drop > 0 {
                    dlQueue.removeFirst(drop)
                    dlDropped += drop
                }
            }
            while pendingDownFrames < dlJitterFrames, !dlQueue.isEmpty {
                let n = min(dlQueue.count, 320)
                let slice = Array(dlQueue.prefix(n))
                dlQueue.removeFirst(n)
                pendingDownFrames += n
                toSchedule.append(slice)
            }
        }
        downLock.unlock()
        for slice in toSchedule {
            let n = slice.count
            guard let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(n)),
                  let channels = buf.floatChannelData else { continue }
            buf.frameLength = AVAudioFrameCount(n)
            slice.withUnsafeBufferPointer { src in
                channels[0].update(from: src.baseAddress!, count: n)
            }
            player.scheduleBuffer(buf, at: nil, options: [], completionCallbackType: .dataConsumed) { [weak self] _ in
                guard let self else { return }
                self.downLock.lock()
                self.pendingDownFrames = max(0, self.pendingDownFrames - n)
                self.downLock.unlock()
            }
        }
    }

    // MARK: - Uplink (8k Int16 queue -> paced POSTs every 80 ms)

    @MainActor
    private func ensureUplink(api: APIClient, callID: String) {
        guard uplinkTask == nil else { return }
        let enc = audioEnc
        let keyInLocal = keyIn
        let prefixLocal = txPrefix
        uplinkTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var next = DispatchTime.now().uptimeNanoseconds
            var ok = 0
            var fail = 0
            var lastErr = ""
            var lastStat = DispatchTime.now().uptimeNanoseconds
            var seq: UInt32 = 0
            while !Task.isCancelled {
                let chunk = self.takeUplinkChunk()
                do {
                    var req = try api.audioInRequest(callID: callID, enc: enc)
                    let pcm = CallAudio.pcmData(from: chunk)
                    if enc, let key = keyInLocal {
                        seq &+= 1
                        let ts = UInt32(truncatingIfNeeded: UInt64(Date().timeIntervalSince1970 * 1000))
                        req.httpBody = try AudioFrame.seal(key: key, seq: seq, ts: ts, prefix: prefixLocal, payload: pcm)
                    } else {
                        req.httpBody = pcm
                    }
                    req.timeoutInterval = 6
                    _ = try await api.session.data(for: req)
                    ok += 1
                } catch {
                    if Task.isCancelled { break }
                    fail += 1
                    lastErr = CallAudio.describe(error)
                }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs - lastStat >= 2_000_000_000 {
                    let mic = self.takeMicStats()
                    let muted = self.mutedSnapshot() ? 1 : 0
                    self.noteAsync("ul ok=\(ok) fail=\(fail) micPeak=\(mic.peak) tap=\(mic.tap)/\(mic.frames)f convErr=\(mic.convErr) muted=\(muted)\(lastErr.isEmpty ? "" : " lastErr=\(lastErr)")")
                    lastStat = nowNs
                }
                next = next &+ 80_000_000
                let now = DispatchTime.now().uptimeNanoseconds
                if next > now {
                    try? await Task.sleep(nanoseconds: next - now)
                } else if now - next > 400_000_000 {
                    next = now
                }
            }
        }
    }
}

/// URLSession delegate for the downlink GET: streams PCM chunks as they arrive,
/// enforces the same local-CA pinning as APIClient, and collects an optional
/// JSON error body for non-200 responses.
final class DownlinkDelegate: NSObject, URLSessionDataDelegate {
    private let pinnedCA: Data?
    private let onResponse: (Int) -> Void
    private let onData: (Data) -> Void
    private let onFinish: (Error?) -> Void
    private var status = 0
    private var body = Data()

    init(pinnedCA: Data?,
         onResponse: @escaping (Int) -> Void,
         onData: @escaping (Data) -> Void,
         onFinish: @escaping (Error?) -> Void) {
        self.pinnedCA = pinnedCA
        self.onResponse = onResponse
        self.onData = onData
        self.onFinish = onFinish
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if let der = pinnedCA, let cert = SecCertificateCreateWithData(nil, der as CFData) {
            SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        status = code
        onResponse(code)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if status == 200 {
            onData(data)
        } else {
            body.append(data)
            if body.count > 8192 {
                body.removeFirst(body.count - 8192)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if status != 200 {
            let msg = (try? JSONDecoder().decode(ErrorResponse.self, from: body))?.error
                ?? "通话音频不可用（HTTP \(status)）"
            onFinish(APIError(message: msg, status: status))
            return
        }
        onFinish(error)
    }
}
