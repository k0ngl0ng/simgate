import Foundation
import AVFoundation
import AudioToolbox

// MARK: - Sound choices

enum Ringtone: String, CaseIterable, Identifiable {
    case classic, tritone, retro

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "马林巴琴（默认）"
        case .tritone: return "三全音"
        case .retro: return "复古电话铃"
        }
    }
}

enum NotificationTone: String, CaseIterable, Identifiable {
    case tritone, system, chime

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tritone: return "音符（默认）"
        case .system: return "系统默认（跟随 iPhone 设置）"
        case .chime: return "清脆叮咚"
        }
    }
}

// MARK: - Synthesized iOS-style sounds

/// Generates ringtones and alert tones at runtime (no bundled audio assets).
/// The default ringtone is an iOS-style marimba pattern (马林巴琴), and the
/// default notification tone is the classic three-note "音符" (tri-tone).
final class SoundLibrary {
    static let shared = SoundLibrary()

    private static let sr = 44100
    private var cache: [String: Data] = [:]
    private var prepared: Set<String> = []

    private init() {}

    func ringtoneData(_ id: String) -> Data {
        let key = "ring-\(id)"
        if let d = cache[key] { return d }
        let ring = Ringtone(rawValue: id) ?? .classic
        let samples: [Int16]
        switch ring {
        case .classic: samples = SoundLibrary.renderClassicMarimba()
        case .tritone: samples = SoundLibrary.renderTritoneRing()
        case .retro: samples = SoundLibrary.renderRetroBell()
        }
        let d = SoundLibrary.encodeWAV(samples)
        cache[key] = d
        return d
    }

    /// File name inside Library/Sounds for UNNotificationSound, or nil when
    /// the system default sound should be used.
    func notificationFileName(for tone: NotificationTone) -> String? {
        let name: String
        let key: String
        switch tone {
        case .system:
            return nil
        case .tritone:
            name = "simgate-tritone.wav"
            key = "notif-tritone"
        case .chime:
            name = "simgate-chime.wav"
            key = "notif-chime"
        }
        if !prepared.contains(name) {
            let data = notificationData(tone)
            if let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Sounds", isDirectory: true) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
            }
            prepared.insert(name)
        }
        _ = key
        return name
    }

    func notificationData(_ tone: NotificationTone) -> Data {
        switch tone {
        case .system, .tritone:
            let key = "notif-tritone"
            if let d = cache[key] { return d }
            let d = SoundLibrary.encodeWAV(SoundLibrary.renderTritoneNotification())
            cache[key] = d
            return d
        case .chime:
            let key = "notif-chime"
            if let d = cache[key] { return d }
            let d = SoundLibrary.encodeWAV(SoundLibrary.renderChime())
            cache[key] = d
            return d
        }
    }

    // MARK: Synthesis

    private static func makeBuffer(seconds: Double) -> [Double] {
        [Double](repeating: 0, count: max(1, Int(seconds * Double(sr))))
    }

    private static func mixMarimba(_ buf: inout [Double], freq: Double, start: Double,
                                   dur: Double, amp: Double, decay: Double) {
        let i0 = Int(start * Double(sr))
        let n = max(1, Int(dur * Double(sr)))
        let tail = max(1, min(600, n / 4))
        let twoPi = 2.0 * Double.pi
        for i in 0..<n {
            let idx = i0 + i
            if idx < 0 || idx >= buf.count { continue }
            let t = Double(i) / Double(sr)
            let attack = min(1.0, t / 0.004)
            let release = min(1.0, Double(n - i) / Double(tail))
            let w = twoPi * freq * t
            let env = exp(-t / decay)
            // Marimba-ish partials: fundamental, tuned 4th partial, higher click.
            let s = sin(w)
                + 0.30 * sin(4.0 * w) * exp(-t / (decay * 0.35))
                + 0.10 * sin(9.8 * w) * exp(-t / (decay * 0.15))
            buf[idx] += amp * attack * release * env * s
        }
    }

    private static func mixBell(_ buf: inout [Double], start: Double, dur: Double, amp: Double) {
        let i0 = Int(start * Double(sr))
        let n = max(1, Int(dur * Double(sr)))
        let tail = 300
        let twoPi = 2.0 * Double.pi
        for i in 0..<n {
            let idx = i0 + i
            if idx < 0 || idx >= buf.count { continue }
            let t = Double(i) / Double(sr)
            let attack = min(1.0, t / 0.004)
            let release = min(1.0, Double(n - i) / Double(tail))
            let trem = 0.62 + 0.38 * sin(twoPi * 24.0 * t)
            let s = sin(twoPi * 1080.0 * t)
                + 0.8 * sin(twoPi * 1420.0 * t)
                + 0.25 * sin(twoPi * 2160.0 * t)
            buf[idx] += amp * attack * release * trem * s
        }
    }

    private static func addTritoneMotif(_ buf: inout [Double], start: Double, amp: Double) {
        let notes: [Double] = [783.991, 1174.659, 1396.913]   // G5, D6, F6
        for (i, f) in notes.enumerated() {
            mixMarimba(&buf, freq: f, start: start + Double(i) * 0.085,
                       dur: 0.55, amp: amp, decay: 0.18)
        }
    }

    private static func renderClassicMarimba() -> [Int16] {
        // Likely the classic iPhone "Marimba" motif (G4/E4/B4/E5/C5/G5).
        var buf = makeBuffer(seconds: 2.80)
        let step = 1.0 / 6.0
        let g4 = 391.995, e4 = 329.628, b4 = 493.883, e5 = 659.255
        let c5 = 523.251, g5 = 783.991
        let seq: [[Double]] = [
            [g4], [e4], [b4, e5], [e4], [b4], [c5, g5],
            [b4], [e4], [c5, g5], [b4], [e4], [b4, e5],
        ]
        for (i, chord) in seq.enumerated() {
            let start = Double(i) * step
            let amp = chord.count > 1 ? 0.34 : 0.55
            let dur = i == seq.count - 1 ? 0.90 : 0.72
            let decay = i == seq.count - 1 ? 0.40 : 0.30
            for f in chord {
                mixMarimba(&buf, freq: f, start: start, dur: dur, amp: amp, decay: decay)
            }
        }
        return finish(buf)
    }

    private static func renderTritoneNotification() -> [Int16] {
        var buf = makeBuffer(seconds: 0.80)
        addTritoneMotif(&buf, start: 0.0, amp: 0.45)
        return finish(buf)
    }

    private static func renderTritoneRing() -> [Int16] {
        var buf = makeBuffer(seconds: 2.70)
        addTritoneMotif(&buf, start: 0.0, amp: 0.42)
        addTritoneMotif(&buf, start: 1.35, amp: 0.42)
        return finish(buf)
    }

    private static func renderRetroBell() -> [Int16] {
        var buf = makeBuffer(seconds: 2.60)
        for start in [0.0, 0.42, 1.35, 1.77] {
            mixBell(&buf, start: start, dur: 0.36, amp: 0.30)
        }
        return finish(buf)
    }

    private static func renderChime() -> [Int16] {
        var buf = makeBuffer(seconds: 0.90)
        mixMarimba(&buf, freq: 1046.502, start: 0.0, dur: 0.62, amp: 0.42, decay: 0.22)
        mixMarimba(&buf, freq: 1567.982, start: 0.11, dur: 0.70, amp: 0.40, decay: 0.26)
        return finish(buf)
    }

    private static func finish(_ buf: [Double]) -> [Int16] {
        var peak = 0.0
        for v in buf { peak = max(peak, abs(v)) }
        let gain = peak > 0 ? 0.86 / peak : 1.0
        var out = [Int16](repeating: 0, count: buf.count)
        let fade = min(buf.count, 660)
        for i in 0..<buf.count {
            let tail = i >= buf.count - fade
                ? Double(buf.count - 1 - i) / Double(fade)
                : 1.0
            let v = max(-1.0, min(1.0, buf[i] * gain * tail))
            out[i] = Int16(v * 32000.0)
        }
        return out
    }

    private static func encodeWAV(_ samples: [Int16]) -> Data {
        let byteCount = samples.count * 2
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.appendLE32(UInt32(36 + byteCount))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.appendLE32(16)
        d.appendLE16(1)                       // PCM
        d.appendLE16(1)                       // mono
        d.appendLE32(UInt32(sr))
        d.appendLE32(UInt32(sr * 2))          // byte rate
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

/// Plays a short preview from the sound settings screen.
final class SoundPreview {
    static let shared = SoundPreview()
    private var player: AVAudioPlayer?

    private init() {}

    func playRingtone(_ id: String) {
        stop()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers, .duckOthers])
        try? session.setActive(true)
        player = try? AVAudioPlayer(data: SoundLibrary.shared.ringtoneData(id))
        player?.numberOfLoops = 0
        player?.volume = 1.0
        player?.play()
    }

    func playNotification(_ tone: NotificationTone) {
        stop()
        if tone == .system {
            AudioServicesPlaySystemSound(1007)
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        player = try? AVAudioPlayer(data: SoundLibrary.shared.notificationData(tone))
        player?.numberOfLoops = 0
        player?.volume = 1.0
        player?.play()
    }

    func stop() {
        player?.stop()
        player = nil
    }
}

// MARK: - Incoming call ringtone + vibration

/// Incoming-call ringtone + vibration. Uses a generated iOS-style ringtone so
/// no bundled asset is needed, and works over the `.playback` category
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
            let selected = UserDefaults.standard.string(forKey: "simgate.ringtone") ?? ""
            let data = SoundLibrary.shared.ringtoneData(selected)
            let p = try AVAudioPlayer(data: data)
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

    /// Restart with the newly selected ringtone while a call is ringing.
    func reload() {
        guard isRinging else { return }
        stop()
        start()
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

    static func silentWAV(seconds: Double = 1.0) -> Data {
        let sr = 8000
        let count = max(1, Int(Double(sr) * seconds))
        let samples = [Int16](repeating: 0, count: count)
        let byteCount = samples.count * 2
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.appendLE32(UInt32(36 + byteCount))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.appendLE32(16)
        d.appendLE16(1)
        d.appendLE16(1)
        d.appendLE32(UInt32(sr))
        d.appendLE32(UInt32(sr * 2))
        d.appendLE16(2)
        d.appendLE16(16)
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
