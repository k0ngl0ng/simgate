import UIKit
import SwiftUI
import Contacts
import Combine

// MARK: - Model

@MainActor
final class ShareModel: ObservableObject {
    @Published var loading = true
    @Published var name = ""
    @Published var numbers: [SharedNumber] = []
    @Published var message: String?

    func load(providers: [NSItemProvider]) async {
        let type = "public.vcard"
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type) }) else {
            message = "没有收到联系人名片，请从系统「通讯录」里选择联系人后共享。"
            loading = false
            return
        }
        var data = await Self.loadData(provider, type: type)
        if data == nil {
            data = await Self.loadRepresentation(provider, type: type)
        }
        guard let data,
              let contacts = try? CNContactVCardSerialization.contacts(with: data),
              let contact = contacts.first else {
            message = "无法解析联系人名片。"
            loading = false
            return
        }
        name = Self.displayName(contact)
        var seen = Set<String>()
        var out: [SharedNumber] = []
        for (index, phone) in contact.phoneNumbers.enumerated() {
            let raw = phone.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !seen.contains(raw) else { continue }
            seen.insert(raw)
            let label = CNLabeledValue<NSString>.localizedString(forLabel: phone.label ?? "")
            out.append(SharedNumber(id: "\(index)-\(raw)",
                                    label: label.isEmpty ? "电话" : label,
                                    number: raw))
        }
        numbers = out
        if out.isEmpty { message = "该联系人没有电话号码。" }
        loading = false
    }

    private static func displayName(_ contact: CNContact) -> String {
        let full = (CNContactFormatter.string(from: contact, style: .fullName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !full.isEmpty { return full }
        let org = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !org.isEmpty { return org }
        return contact.phoneNumbers.first?.value.stringValue ?? "联系人"
    }

    private static func loadData(_ provider: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                let data: Data?
                if let d = item as? Data {
                    data = d
                } else if let url = item as? URL {
                    let scoped = url.startAccessingSecurityScopedResource()
                    data = try? Data(contentsOf: url)
                    if scoped { url.stopAccessingSecurityScopedResource() }
                } else if let s = item as? String {
                    data = s.data(using: .utf8)
                } else if let a = item as? NSAttributedString {
                    data = a.string.data(using: .utf8)
                } else {
                    data = nil
                }
                cont.resume(returning: data)
            }
        }
    }

    private static func loadRepresentation(_ provider: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                cont.resume(returning: data)
            }
        }
    }
}

struct SharedNumber: Identifiable, Hashable {
    let id: String
    let label: String
    let number: String
}

// MARK: - SwiftUI UI

struct ContactShareView: View {
    @ObservedObject var model: ShareModel
    let onCall: (String) -> Void
    let onMessage: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(Color(uiColor: .systemBackground))
    }

    private var header: some View {
        ZStack {
            Text("SIMGate")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.primary)
            HStack {
                Button("关闭") { onCancel() }
                    .font(.system(size: 16))
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    @ViewBuilder
    private var content: some View {
        if model.loading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在读取联系人…")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.numbers.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 40, weight: .light))
                    .foregroundColor(.secondary)
                Text(model.name.isEmpty ? "无法读取联系人" : model.name)
                    .font(.headline)
                Text(model.message ?? "该联系人没有电话号码。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(spacing: 8) {
                        monogram
                        Text(model.name)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(.primary)
                            .multilineTextAlignment(.center)
                        Text("选择号码，用 SIMGate 通过 5G 设备拨打或发信息")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)

                    ForEach(model.numbers) { item in
                        numberCard(item)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    private var monogram: some View {
        ZStack {
            Circle().fill(Color.accentColor.opacity(0.15))
            Text(initial)
                .font(.system(size: 24, weight: .semibold))
                .foregroundColor(.accentColor)
        }
        .frame(width: 54, height: 54)
    }

    private var initial: String {
        let t = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ch = t.first { return String(ch).uppercased() }
        return "?"
    }

    private func numberCard(_ item: SharedNumber) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(item.label)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Text(item.number)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            HStack(spacing: 10) {
                actionButton("呼叫", systemImage: "phone.fill", color: .green) {
                    onCall(item.number)
                }
                actionButton("发信息", systemImage: "message.fill", color: .blue) {
                    onMessage(item.number)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func actionButton(_ title: String,
                              systemImage: String,
                              color: Color,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(color.opacity(0.15))
                .foregroundColor(color)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Share extension controller

final class ShareViewController: UIViewController {
    private let model = ShareModel()
    private var cancellables = Set<AnyCancellable>()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 0, height: 420)

        let root = ContactShareView(
            model: model,
            onCall: { [weak self] number in self?.open("call", key: "number", number: number) },
            onMessage: { [weak self] number in self?.open("sms", key: "to", number: number) },
            onCancel: { [weak self] in self?.finish() }
        )
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        model.$numbers
            .receive(on: RunLoop.main)
            .sink { [weak self] numbers in
                if numbers.isEmpty {
                    self?.preferredContentSize = CGSize(width: 0, height: 340)
                } else {
                    let rows = min(numbers.count, 5)
                    self?.preferredContentSize = CGSize(width: 0, height: CGFloat(220 + rows * 96))
                }
            }
            .store(in: &cancellables)

        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        Task { @MainActor in
            await model.load(providers: providers)
        }
    }

    /// Open the containing app through its `simgate://` URL scheme, then
    /// finish the extension request.
    private func open(_ host: String, key: String, number: String) {
        var comps = URLComponents()
        comps.scheme = "simgate"
        comps.host = host
        comps.queryItems = [URLQueryItem(name: key, value: number)]
        guard let url = comps.url else {
            finish()
            return
        }
        extensionContext?.open(url) { [weak self] _ in
            DispatchQueue.main.async { self?.finish() }
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
