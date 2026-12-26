import Foundation
import Security
import UserNotifications

// MARK: - Keychain (token / server address / pinned CA)

enum Keychain {
    private static let service = "com.simgate.app"

    private static func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    static func set(_ data: Data, for key: String) {
        SecItemDelete(baseQuery(key) as CFDictionary)
        var add = baseQuery(key)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> Data? {
        var q = baseQuery(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess else { return nil }
        return out as? Data
    }

    static func delete(_ key: String) {
        SecItemDelete(baseQuery(key) as CFDictionary)
    }

    static func setString(_ value: String, _ key: String) {
        set(Data(value.utf8), for: key)
    }

    static func string(_ key: String) -> String? {
        get(key).flatMap { String(data: $0, encoding: .utf8) }
    }
}

// MARK: - Local notifications

final class Notifier {
    static let shared = Notifier()
    private var requested = false

    private init() {}

    func requestPermission() {
        guard !requested else { return }
        requested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func post(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func notifySMS(_ sms: SMS) {
        guard sms.dir == "in" else { return }
        let preview = sms.text.count > 120 ? String(sms.text.prefix(120)) + "…" : sms.text
        post(id: "sms-\(sms.id)", title: "信息 · \(sms.peer)", body: preview)
    }

    func notifyMissedCall(number: String) {
        post(id: "missed-\(UUID().uuidString)", title: "未接来电", body: number)
    }
}
