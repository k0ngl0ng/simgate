import Foundation
import AVFoundation
import Security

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
    private(set) var lastHTTPStatus = 0

    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 8000,
                                          channels: 1, interleaved: true)!
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000,
                                           channels: 1, interleaved: false)!
    private let sampleRate = 8000.0
    private let chunkSamples = 640         // 80 ms @ 8 kHz

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var inputConverter: AVAudioConverter?
    private var downSession: URLSession?
    private var downTask: URLSessionDataTask?
    private var downDelegate: DownlinkDelegate?
    private var uplinkTask: Task<Void, Never>?
    private var generation = 0

    private let micLock = NSLock()
    private var micSamples: [Int16] = []
    private var mutedFlag = false

    private let downLock = NSLock()
    private var carry = Data()
    private var pendingDownFrames = 0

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
        errorText = nil
        lastHTTPStatus = 0

        let granted = await requestMicPermission()
        guard gen == generation else { return }
        guard granted else {
            errorText = "麦克风权限被拒绝，请到系统设置中允许 SIMGate 使用麦克风"
            lastHTTPStatus = 403
            return
        }
        guard gen == generation else { return }

        var callKitManaged = CallKitBridge.shared.isManaging(callID: callID)
        if callKitManaged {
            let active = await CallKitBridge.shared.waitForAudioSessionActivation()
            guard gen == generation else { return }
            if !active { callKitManaged = false }
        }

        do {
            if engine == nil || !isRunning {
                if !callKitManaged {
                    try configureSession()
                }
                try startEngine()
            } else {
                // Prewarmed engine: refresh the session and drop microphone
                // samples captured before the call became active.
                if !callKitManaged {
                    try? configureSession()
                }
                micLock.lock()
                micSamples.removeAll(keepingCapacity: true)
                micLock.unlock()
                player?.play()
            }
            startDownlink(api: api, callID: callID)
            // The device waits up to ~3 s for the vendor voice scene to become
            // active before opening the PCM taps, so stay here until the
            // downlink is established (or the attempt fails) instead of
            // cancelling and re-issuing the request every second.
            let deadline = Date().addingTimeInterval(8.0)
            while gen == generation {
                if isStreaming { return }
                if !isRunning || errorText != nil { return }
                if Date() >= deadline { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard gen == generation else { return }
            if !isStreaming {
                if errorText == nil { errorText = "通话音频连接超时" }
                lastHTTPStatus = 0
                stopInternal()
            }
        } catch {
            errorText = "音频启动失败：\(error.localizedDescription)"
            lastHTTPStatus = 0
            stopInternal()
        }
    }

    @MainActor
    func stop() {
        generation += 1
        stopInternal()
    }

    /// Start the voice session and engine ahead of time so an outgoing call
    /// does not pay the setup cost once the far end answers. `start(...)`
    /// reuses the running engine and clears the pre-call microphone frames.
    @MainActor
    func prewarm() async {
        guard engine == nil, !isRunning else { return }
        let granted = await requestMicPermission()
        guard granted, engine == nil, !isRunning else { return }
        do {
            try configureSession()
            try startEngine()
        } catch {
            // start() will retry and report when the call becomes active.
        }
    }

    @MainActor
    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        try session.setActive(true)
        if speakerOn {
            try? session.overrideOutputAudioPort(.speaker)
        } else {
            try? session.overrideOutputAudioPort(.none)
        }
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
        pendingDownFrames = 0
        downLock.unlock()
    }

    @MainActor
    private func stopEngine() {
        isRunning = false
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        inputConverter = nil
        micLock.lock()
        micSamples.removeAll(keepingCapacity: false)
        micLock.unlock()
        let session = AVAudioSession.sharedInstance()
        if session.category.rawValue == AVAudioSession.Category.playAndRecord.rawValue {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    @MainActor
    private func stopInternal() {
        stopStreams()
        stopEngine()
    }

    // MARK: - User controls

    @MainActor
    func setMuted(_ on: Bool) {
        isMuted = on
        micLock.lock()
        mutedFlag = on
        micLock.unlock()
    }

    @MainActor
    func setSpeaker(_ on: Bool) {
        speakerOn = on
        guard engine != nil else { return }
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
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
        guard let conv = AVAudioConverter(from: hw, to: pcmFormat) else {
            throw NSError(domain: "SIMGate", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建音频转换器"])
        }
        inputConverter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: hw) { [weak self] buffer, _ in
            self?.handleInput(buffer)
        }
        engine.prepare()
        try engine.start()
        player.play()
        self.engine = engine
        self.player = player
        micLock.lock()
        micSamples.removeAll(keepingCapacity: true)
        micLock.unlock()
        isRunning = true
    }

    private func handleInput(_ buffer: AVAudioPCMBuffer) {
        guard let conv = inputConverter else { return }
        let inRate = buffer.format.sampleRate
        guard inRate > 0 else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 8000.0 / inRate) + 64
        guard capacity > 0, let out = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var convErr: NSError?
        _ = conv.convert(to: out, error: &convErr) { _, status in
            if supplied {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard out.frameLength > 0, let channels = out.int16ChannelData else { return }
        let ptr = channels[0]
        let count = Int(out.frameLength)
        micLock.lock()
        if mutedFlag {
            micSamples.append(contentsOf: [Int16](repeating: 0, count: count))
        } else {
            micSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
        }
        if micSamples.count > 16000 {   // cap at 2 s
            micSamples.removeFirst(micSamples.count - 16000)
        }
        micLock.unlock()
    }

    private func takeUplinkChunk() -> [Int16] {
        var out = [Int16](repeating: 0, count: chunkSamples)
        micLock.lock()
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
            req = try api.audioOutRequest(callID: callID)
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
                errorText = apiErr.message
            } else {
                let ns = err as NSError
                if !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
                    errorText = err.localizedDescription
                }
            }
        }
        // Stream ended: call ended on the device, or a network error occurred.
        stopInternal()
    }

    private func handleDownlink(_ data: Data) {
        guard !data.isEmpty else { return }
        downLock.lock()
        carry.append(data)
        if pendingDownFrames > 12000 {          // > 1.5 s backlog: drop stale audio
            carry.removeAll(keepingCapacity: true)
            downLock.unlock()
            return
        }
        let usable = carry.count - (carry.count % 2)
        if usable <= 0 {
            downLock.unlock()
            return
        }
        let chunk = carry.prefix(usable)
        carry.removeFirst(usable)
        let frames = usable / 2
        pendingDownFrames += frames
        downLock.unlock()

        guard let player else {
            downLock.lock()
            pendingDownFrames = max(0, pendingDownFrames - frames)
            downLock.unlock()
            return
        }
        guard let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buf.floatChannelData else {
            downLock.lock()
            pendingDownFrames = max(0, pendingDownFrames - frames)
            downLock.unlock()
            return
        }
        buf.frameLength = AVAudioFrameCount(frames)
        let dst = channels[0]
        chunk.withUnsafeBytes { raw in
            for i in 0..<frames {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                let v = Int16(bitPattern: lo | (hi << 8))
                dst[i] = Float(v) / 32768.0
            }
        }
        player.scheduleBuffer(buf, at: nil, options: [], completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.downLock.lock()
            self.pendingDownFrames = max(0, self.pendingDownFrames - frames)
            self.downLock.unlock()
        }
    }

    // MARK: - Uplink (8k Int16 queue -> paced POSTs every 80 ms)

    @MainActor
    private func ensureUplink(api: APIClient, callID: String) {
        guard uplinkTask == nil else { return }
        uplinkTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var next = DispatchTime.now().uptimeNanoseconds
            while !Task.isCancelled {
                let chunk = self.takeUplinkChunk()
                do {
                    var req = try api.audioInRequest(callID: callID)
                    req.httpBody = CallAudio.pcmData(from: chunk)
                    req.timeoutInterval = 6
                    _ = try await api.session.data(for: req)
                } catch {
                    if Task.isCancelled { break }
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
