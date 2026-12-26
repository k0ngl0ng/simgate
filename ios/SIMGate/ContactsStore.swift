import Foundation
import Contacts

/// One phone number of a system contact.
struct ContactNumber: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let number: String
}

/// A read-only snapshot of a system address-book contact.
struct ContactItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let numbers: [ContactNumber]
    /// Lowercased name + numbers, used for client-side search.
    let searchKey: String
}

/// Reads the system address book via Contacts (CNContactStore). Only read
/// access is requested; nothing leaves the phone.
enum ContactsStore {
    /// `authorized`, or iOS 18's "limited" access (raw value 4) where the
    /// user picked a subset of contacts.
    static var isAuthorized: Bool {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        return status == .authorized || status.rawValue == 4
    }

    static var isDenied: Bool {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        return status == .denied || status == .restricted
    }

    static var isNotDetermined: Bool {
        CNContactStore.authorizationStatus(for: .contacts) == .notDetermined
    }

    static func requestAccess() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            CNContactStore().requestAccess(for: .contacts) { granted, _ in
                cont.resume(returning: granted)
            }
        }
    }

    /// Load all contacts sorted in the system's order. Returns the contact
    /// list plus a normalized phone number -> contact name lookup table.
    static func load() -> (contacts: [ContactItem], names: [String: String]) {
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.sortOrder = .userDefault

        var contacts: [ContactItem] = []
        var names: [String: String] = [:]
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                let name = displayName(contact)
                var numbers: [ContactNumber] = []
                var seen = Set<String>()
                for (index, phone) in contact.phoneNumbers.enumerated() {
                    let raw = phone.value.stringValue
                    let key = digits(raw)
                    guard !key.isEmpty, !seen.contains(key) else { continue }
                    seen.insert(key)
                    let label = CNLabeledValue<NSString>.localizedString(forLabel: phone.label ?? "")
                    numbers.append(ContactNumber(id: "\(contact.identifier)-\(index)",
                                                 label: label.isEmpty ? "电话" : label,
                                                 number: raw))
                    for alias in aliases(raw) where names[alias] == nil {
                        names[alias] = name
                    }
                }
                let searchKey = (name + " " + numbers.map { $0.number }.joined(separator: " "))
                    .lowercased()
                contacts.append(ContactItem(id: contact.identifier,
                                            name: name,
                                            numbers: numbers,
                                            searchKey: searchKey))
            }
        } catch {
            return ([], [:])
        }
        return (contacts, names)
    }

    static func displayName(_ contact: CNContact) -> String {
        let full = (CNContactFormatter.string(from: contact, style: .fullName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !full.isEmpty { return full }
        let org = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !org.isEmpty { return org }
        if let first = contact.phoneNumbers.first?.value.stringValue, !first.isEmpty { return first }
        return "未命名联系人"
    }

    static func digits(_ raw: String) -> String {
        raw.filter { $0.isNumber }
    }

    /// Equivalent digit keys for matching a number between the address book
    /// and the SIM/device formats: "13812345678", "8613812345678",
    /// "+86 138 1234 5678", "010-88886666" vs "+86 10 8888 6666".
    static func aliases(_ raw: String) -> [String] {
        let base = digits(raw)
        guard !base.isEmpty else { return [] }
        var out: [String] = [base]
        func add(_ s: String) {
            if !s.isEmpty, !out.contains(s) { out.append(s) }
        }
        if base.count > 11 { add(String(base.suffix(11))) }
        if base.hasPrefix("86") {
            let local = String(base.dropFirst(2))
            add(local)
            if !local.hasPrefix("1") { add("0" + local) }
        }
        return out
    }
}
