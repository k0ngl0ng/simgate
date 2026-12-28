import Foundation
import Security
import UserNotifications
import SwiftUI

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

    /// Notification sound picked in Settings -> 声音 (built-in synthesized
    /// tone written into Library/Sounds, a copied system sound, or nil for
    /// iPhone's default).
    private func alertSound() -> UNNotificationSound {
        let raw = UserDefaults.standard.string(forKey: "simgate.notificationTone") ?? ""
        if let name = SoundLibrary.shared.notificationFileName(for: raw) {
            return UNNotificationSound(named: UNNotificationSoundName(name))
        }
        return .default
    }

    private func post(id: String, title: String, body: String, badge: Int? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = alertSound()
        if let badge, badge >= 0 {
            // Keeps the app icon badge in sync when the notification is shown
            // while the app itself is suspended in the background.
            content.badge = NSNumber(value: badge)
        }
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func notifySMS(_ sms: SMS, name: String? = nil, badge: Int? = nil) {
        guard sms.dir == "in" else { return }
        let preview = sms.text.count > 120 ? String(sms.text.prefix(120)) + "…" : sms.text
        let who: String
        if let name, !name.isEmpty { who = name } else { who = sms.peer }
        post(id: "sms-\(sms.id)", title: "信息 · \(who)", body: preview, badge: badge)
    }

    func notifyMissedCall(number: String, callerName: String? = nil, badge: Int? = nil) {
        post(id: "missed-\(UUID().uuidString)", title: "未接来电",
             body: Self.callerBody(number: number, callerName: callerName), badge: badge)
    }

    /// "张三 · 138…" when the caller is in Contacts, otherwise just the number.
    private static func callerBody(number: String, callerName: String?) -> String {
        let num = number.isEmpty ? "未显示号码" : number
        if let name = callerName, !name.isEmpty, name != number {
            return "\(name) · \(num)"
        }
        return num
    }

    // MARK: - Incoming call alerts

    /// Delays for the reminder notifications of one incoming call. Scheduled
    /// when the app is not in the foreground so the banner + sound repeats
    /// even if iOS suspends the app right after the ring event arrived.
    private static let incomingDelays: [Double] = [0.1, 6.0, 12.0, 18.0]

    func notifyIncomingCall(callID: String, number: String, callerName: String? = nil, badge: Int? = nil) {
        let body = Self.callerBody(number: number, callerName: callerName)
        for (idx, delay) in Self.incomingDelays.enumerated() {
            let content = UNMutableNotificationContent()
            content.title = "来电"
            content.body = body
            content.sound = alertSound()
            if let badge, badge >= 0 {
                content.badge = NSNumber(value: badge)
            }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(0.1, delay), repeats: false)
            let req = UNNotificationRequest(identifier: "call-\(callID)-\(idx)", content: content, trigger: trigger)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        }
    }

    /// One system-delivered reminder scheduled as soon as a call is reported
    /// to CallKit. It fires even if iOS suspends the app before the CallKit
    /// callback / watchdog runs (v0.7.4+), so a missed call is never silent.
    func scheduleIncomingBackup(callID: String, number: String, callerName: String? = nil, badge: Int? = nil) {
        let content = UNMutableNotificationContent()
        content.title = "来电"
        content.body = Self.callerBody(number: number, callerName: callerName)
        content.sound = alertSound()
        if let badge, badge >= 0 {
            content.badge = NSNumber(value: badge)
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3.0, repeats: false)
        let req = UNNotificationRequest(identifier: Self.backupID(callID), content: content, trigger: trigger)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.backupID(callID)])
        center.add(req, withCompletionHandler: nil)
    }

    func cancelIncomingBackup(_ callID: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.backupID(callID)])
        center.removeDeliveredNotifications(withIdentifiers: [Self.backupID(callID)])
    }

    private static func backupID(_ callID: String) -> String { "call-\(callID)-backup" }

    func cancelIncomingCall(_ callID: String) {
        let ids = Self.incomingDelays.indices.map { "call-\(callID)-\($0)" } + [Self.backupID(callID)]
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}

// MARK: - Adaptive layout (iPhone Duo / wide windows)

extension View {
    /// Centers content in a readable column on wide windows (iPhone Duo
    /// unfolded ~890 pt, landscape) and stays full width on compact phones.
    func readableColumn(_ maxWidth: CGFloat = 640) -> some View {
        frame(maxWidth: maxWidth, alignment: .center)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
