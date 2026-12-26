import Foundation
import AVFoundation
import AudioToolbox

/// Incoming-call ringtone + vibration. Uses a generated two-tone WAV so no
/// bundled ringtone asset is needed, and works over the `.playback` category
/// (audible even with the ringer switch off, like the system Phone app).
final class Ringer {
    private var player: AVAudioPlayer?
    private var vibrateTimer: Timer?
    private(set) var isRinging = false
    var isPlaying: Bool { player?.isPlaying ?? false }

    func start() {
        // Keep ringing if the player is already going; otherwise (re)build it,
        // e.g. after an audio interruption or when returning to foreground.
        if isRinging, let p = player, p.isPlaying { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers, .duckOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: Ringer.toneWAV())
            p.numberOfLoops = -1
            p.volume = 1.0
            p.prepareToPlay()
            p.play()
            player?.stop()
            player = p
        } catch {
            // Even without audio output the vibration below still runs.
        }
        guard !isRinging else { return }
        isRinging = true
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        vibrateTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: true) { _ in
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    func stop() {
        guard isRinging else { return }
        isRinging = false
        vibrateTimer?.invalidate()
        vibrateTimer = nil
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Generated audio

    static func toneWAV() -> Data {
        let sr = 22050
        var samples: [Int16] = []
        func addTone(_ freq: Double, _ dur: Double, _ amp: Double) {
            let n = Int(Double(sr) * dur)
            let fade = max(1, Int(Double(sr) * 0.015))
            if n <= 0 { return }
            for i in 0..<n {
                let env = min(1.0, Double(i) / Double(fade), Double(n - i) / Double(fade))
                let s = sin(2.0 * Double.pi * freq * Double(i) / Double(sr)) * amp * env
                samples.append(Int16(s * 32767.0))
            }
        }
        func addSilence(_ dur: Double) {
            let n = max(0, Int(Double(sr) * dur))
            samples.append(contentsOf: [Int16](repeating: 0, count: n))
        }
        addTone(880, 0.30, 0.42)
        addSilence(0.10)
        addTone(1175, 0.30, 0.42)
        addSilence(0.55)
        return wav(samples: samples, sampleRate: sr)
    }

    static func silentWAV(seconds: Double = 1.0) -> Data {
        let sr = 8000
        let count = max(1, Int(Double(sr) * seconds))
        return wav(samples: [Int16](repeating: 0, count: count), sampleRate: sr)
    }

    private static func wav(samples: [Int16], sampleRate: Int) -> Data {
        let byteCount = samples.count * 2
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.appendLE32(UInt32(36 + byteCount))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.appendLE32(16)
        d.appendLE16(1)                       // PCM
        d.appendLE16(1)                       // mono
        d.appendLE32(UInt32(sampleRate))
        d.appendLE32(UInt32(sampleRate * 2))  // byte rate
        d.appendLE16(2)                       // block align
        d.appendLE16(16)                      // bits per sample
        d.append(contentsOf: Array("data".utf8))
        d.appendLE32(UInt32(byteCount))
        samples.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                d.append(UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self), count: byteCount)
            }
        }
        return d
    }
}

/// Silent looping playback that keeps the app alive in the background while
/// "后台保持连接" is on (UIBackgroundModes: audio). This lets the SSE stream
/// keep receiving call.update events and ring when the screen is locked.
/// Personal/self-signed builds only — not something App Review would accept.
final class KeepAlive {
    var enabled = false
    private var player: AVAudioPlayer?
    private var paused = false
    private var watchdog: Timer?
    private var interruptionObserver: NSObjectProtocol?

    /// Start (or restart) the silent loop and keep checking that iOS has not
    /// stopped or interrupted it behind our back.
    func start() {
        guard enabled else { return }
        startWatchdog()
        ensurePlaying()
    }

    /// Make sure the silent loop is actually playing. No-op while a call is in
    /// progress (paused) or when the user turned keep-alive off.
    func ensurePlaying() {
        guard enabled, !paused else { return }
        if let p = player, p.isPlaying { return }
        player?.stop()
        player = nil
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: Ringer.silentWAV())
            p.numberOfLoops = -1
            p.volume = 0.05
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            player = nil
        }
    }

    private func startWatchdog() {
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, self.enabled, !self.paused else { return }
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                if AVAudioSession.InterruptionType(rawValue: raw) == .ended {
                    self.ensurePlaying()
                }
            }
        }
        guard watchdog == nil else { return }
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.ensurePlaying()
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    func pause() {
        guard let p = player, !paused else { return }
        p.pause()
        paused = true
    }

    func resume() {
        guard enabled else { return }
        paused = false
        ensurePlaying()
    }

    func disable() {
        enabled = false
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player = nil
        paused = false
    }
}

private extension Data {
    mutating func appendLE16(_ v: UInt16) {
        var x = v.littleEndian
        let bytes = Swift.withUnsafeBytes(of: &x) { Array($0) }
        append(contentsOf: bytes)
    }

    mutating func appendLE32(_ v: UInt32) {
        var x = v.littleEndian
        let bytes = Swift.withUnsafeBytes(of: &x) { Array($0) }
        append(contentsOf: bytes)
    }
}
