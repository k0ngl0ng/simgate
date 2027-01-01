import Foundation

// MARK: - API models (mirror simgated's JSON)

struct DeviceFeatures: Codable, Equatable {
    var hold: Bool?
    var smsDelete: Bool?
    var region: Bool?
    var audioEnc: Bool?
    var idempotency: Bool?
    var battery: Bool?
    var smsCard: Bool?

    enum CodingKeys: String, CodingKey {
        case hold, region, idempotency, battery
        case smsDelete = "sms_delete"
        case audioEnc = "audio_enc"
        case smsCard = "sms_card"
    }
}

struct DeviceInfo: Codable, Equatable {
    var product: String?
    var version: String?
    var deviceID: String?
    var name: String?
    var backend: String?
    var paired: Bool?
    var audio: Bool?
    var https: String?
    var features: DeviceFeatures?

    enum CodingKeys: String, CodingKey {
        case product, version, name, backend, paired, audio, https, features
        case deviceID = "device_id"
    }
}

struct ModemStatus: Codable, Equatable {
    var backend: String?
    var present: Bool?
    var registered: Bool?
    var op: String?
    var signal: Int?
    var number: String?
    var model: String?
    var imei: String?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case backend, present, registered, signal, number, model, imei, error
        case op = "operator"
    }
}

struct Call: Codable, Identifiable, Equatable {
    var id: String
    var number: String
    var dir: String          // "in" | "out"
    var state: String        // dialing | alerting | ringing | active | held | ended
    var startedAt: String

    enum CodingKeys: String, CodingKey {
        case id, number, dir, state
        case startedAt = "started_at"
    }

    var startedDate: Date { DateFmt.parse(startedAt) ?? Date() }
}

struct SMS: Codable, Identifiable, Equatable {
    var id: String
    var dir: String          // "in" | "out"
    var peer: String
    var text: String
    var ts: String
    var read: Bool?
    var status: String?
    var card: Int?           // 0 | 1 when the device reports the SIM used
    var sim: String?         // "SIM1" | "SIM2"

    var date: Date { DateFmt.parse(ts) ?? Date.distantPast }
}

struct BatteryStatus: Codable, Equatable {
    var present: Bool?
    var percent: Int?
    var charging: Bool?
    var plugged: Bool?
    var status: String?
}

struct SIMSlot: Codable, Equatable, Identifiable {
    var card: Int
    var name: String?
    var present: Bool?
    var active: Bool?
    var op: String?
    var id: Int { card }

    enum CodingKeys: String, CodingKey {
        case card, name, present, active
        case op = "operator"
    }
}

struct SIMInfo: Codable, Equatable {
    var active: Int?
    var dualSim: Bool?
    var op: String?
    var slots: [SIMSlot]?

    enum CodingKeys: String, CodingKey {
        case active, slots
        case dualSim = "dual_sim"
        case op = "operator"
    }

    /// Slots with a card inserted (selectable for sending).
    var presentSlots: [SIMSlot] { (slots ?? []).filter { $0.present == true } }
}

struct SIMInfoResponse: Codable { var sim: SIMInfo? }

struct DeviceSummary: Codable, Equatable {
    var id: String?
    var name: String?
    var version: String?
    var backend: String?
    var uptime: Int?
}

struct StatusResponse: Codable {
    var modem: ModemStatus?
    var calls: [Call]
    var battery: BatteryStatus?
    var device: DeviceSummary?
    var relay: String?
    var pairOpen: Bool?

    enum CodingKeys: String, CodingKey {
        case modem, calls, battery, device, relay
        case pairOpen = "pair_open"
    }
}

struct SMSListResponse: Codable { var sms: [SMS] }
struct SMSSendResponse: Codable { var sms: SMS?; var status: String? }
struct CallsResponse: Codable { var calls: [Call] }
struct CallResponse: Codable { var call: Call?; var status: String? }

struct PairResponse: Codable {
    var token: String
    var deviceID: String?
    var name: String?

    enum CodingKeys: String, CodingKey {
        case token, name
        case deviceID = "device_id"
    }
}

struct ErrorResponse: Codable {
    var error: String?
    var code: String?
}

struct RegionResponse: Codable {
    var number: String?
    var region: String?
}

struct EventPayload: Codable {
    var type: String
    var sms: SMS?
    var call: Call?
    var status: ModemStatus?
}

// MARK: - Local models

struct SMSThread: Identifiable {
    var peer: String
    var messages: [SMS]
    var id: String { peer }
    var last: SMS { messages[messages.count - 1] }
}

/// One row in the local "最近通话" history (the device API has no history endpoint;
/// MM keeps ended call objects, but they are not reliable across restarts).
struct HistoryEntry: Codable, Identifiable {
    var id: String
    var number: String
    var dir: String          // in | out
    var outcome: String      // missed | declined | in | out
    var date: Date
    var duration: Int
}

/// One paired device remembered on this phone. Each carries its own address,
/// bearer token and pinned CA (stored as a JSON array in Keychain `devices`),
/// so switching between devices never needs re-pairing. Only the active
/// device is connected at a time.
struct PairedDevice: Codable, Identifiable, Equatable {
    var id: String
    var base: String
    var token: String
    var ca: Data?
    /// Device-reported name from /api/v1/info (e.g. "changxing60").
    var deviceName: String?
    /// User-defined label; takes precedence over `deviceName` / host.
    var alias: String?

    /// Label shown in Settings and the device list.
    var title: String {
        if let a = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty { return a }
        if let n = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { return n }
        return host
    }

    /// Host part of `base`, used as a fallback label and in the admin view.
    var host: String {
        URLComponents(string: base)?.host ?? base
    }
}

/// Bottom tab selection (kept in AppModel so deep links / contacts can jump
/// straight to a tab).
enum AppTab: Hashable {
    case recents, keypad, contacts, messages, settings
}

/// A request from a contact card or an external `simgate://sms?to=` link to
/// open a conversation; consumed by MessagesView.
struct PendingSMS: Identifiable, Equatable {
    let id = UUID()
    let to: String
    var body: String? = nil
}

/// Value pushed onto MessagesView's navigation stack.
struct ConversationRoute: Hashable {
    let peer: String
    var autoFocus: Bool = false
    var draft: String = ""
}

// MARK: - Date helpers

enum DateFmt {
    private static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Go's RFC3339Nano may print 0..9 fractional digits (and trims trailing zeros).
    /// Normalise the fraction to exactly 3 digits before handing it to ISO8601DateFormatter.
    static func parse(_ s: String) -> Date? {
        guard !s.isEmpty else { return nil }
        var str = s
        if let dot = str.firstIndex(of: ".") {
            let fracStart = str.index(after: dot)
            var tzIdx = str.endIndex
            var i = fracStart
            while i < str.endIndex {
                let ch = str[i]
                if ch == "+" || ch == "-" || ch == "Z" { tzIdx = i; break }
                i = str.index(after: i)
            }
            var digits = String(str[fracStart..<tzIdx])
            if !digits.isEmpty && digits.allSatisfy({ $0.isNumber }) {
                if digits.count > 3 { digits = String(digits.prefix(3)) }
                while digits.count < 3 { digits += "0" }
                str = String(str[..<fracStart]) + digits + String(str[tzIdx...])
            }
        }
        return frac.date(from: str) ?? plain.date(from: str)
    }

    private static func hm(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    private static func md(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f.string(from: d)
    }

    static func timeShort(_ s: String) -> String {
        guard let d = parse(s) else { return "" }
        return timeShort(d)
    }

    static func timeShort(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return hm(d) }
        if cal.isDateInYesterday(d) { return "昨天 " + hm(d) }
        if cal.component(.year, from: d) == cal.component(.year, from: Date()) { return md(d) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy/M/d"
        return f.string(from: d)
    }

    /// Conversation row / recents detail: "今天 10:20" style.
    static func timeRecents(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "今天 " + hm(d) }
        if cal.isDateInYesterday(d) { return "昨天 " + hm(d) }
        if cal.component(.year, from: d) == cal.component(.year, from: Date()) { return md(d) + " " + hm(d) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f.string(from: d)
    }

    static func dayHeader(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "今天 " + hm(d) }
        if cal.isDateInYesterday(d) { return "昨天 " + hm(d) }
        return md(d) + " " + hm(d)
    }

    static func clock(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
