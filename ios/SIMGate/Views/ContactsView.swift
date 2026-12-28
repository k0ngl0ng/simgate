import SwiftUI
import UIKit

// MARK: - Contacts tab

struct ContactsView: View {
    @EnvironmentObject var model: AppModel
    @State private var query = ""

    var body: some View {
        NavigationStack {
            Group {
                if !model.contactsAuthorized {
                    permissionPrompt
                } else {
                    contactList
                }
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("联系人")
            .navigationDestination(for: String.self) { id in
                if let contact = model.contacts.first(where: { $0.id == id }) {
                    ContactDetailView(contact: contact)
                }
            }
        }
        .task { await model.refreshContacts() }
    }

    private var filtered: [ContactItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.contacts }
        let qDigits = q.filter { $0.isNumber }
        return model.contacts.filter { c in
            if c.searchKey.contains(q) { return true }
            if !qDigits.isEmpty, c.searchKey.contains(qDigits) { return true }
            return false
        }
    }

    @ViewBuilder
    private var contactList: some View {
        List {
            ForEach(filtered) { contact in
                NavigationLink(value: contact.id) {
                    HStack(spacing: 12) {
                        ContactAvatar(name: contact.name, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(contact.name)
                                .font(.system(size: 17, weight: .medium))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(subtitle(contact))
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
            }
        }
        .listStyle(.plain)
        .readableColumn(640)
        .searchable(text: $query,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜索姓名或号码")
        .refreshable { await model.refreshContacts(force: true) }
        .overlay {
            if model.contactsLoading && model.contacts.isEmpty {
                ProgressView("正在读取联系人…")
            } else if model.contacts.isEmpty {
                EmptyHint(icon: "person.crop.circle.badge.questionmark",
                          title: "没有联系人",
                          subtitle: "系统通讯录为空，或尚未允许访问。下拉可重新读取。")
            } else if filtered.isEmpty {
                EmptyHint(icon: "magnifyingglass",
                          title: "没有匹配的联系人",
                          subtitle: "换一个姓名或号码试试")
            }
        }
    }

    private var permissionPrompt: some View {
        VStack(spacing: 16) {
            EmptyHint(icon: "person.crop.circle.badge.plus",
                      title: "读取系统联系人",
                      subtitle: "允许访问通讯录后，可以在这里直接选联系人拨打或发信息；通话记录、短信和来电提醒也会显示联系人姓名。联系人只在本机读取，不会上传。")
            if model.contactsDenied {
                Button("前往系统设置开启通讯录权限") { openSettings() }
                    .buttonStyle(.borderedProminent)
                Text("路径：设置 → 隐私与安全性 → 通讯录 → SIMGate")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            } else if model.contactsLoading {
                ProgressView()
                    .padding(.top, 4)
            } else {
                Button {
                    Task { await model.refreshContacts(prompt: true) }
                } label: {
                    Text("允许访问联系人")
                        .font(.system(size: 17, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func subtitle(_ contact: ContactItem) -> String {
        guard let first = contact.numbers.first else { return "无电话号码" }
        if contact.numbers.count > 1 {
            return "\(first.number) 等 \(contact.numbers.count) 个号码"
        }
        return first.number
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - Contact detail

struct ContactDetailView: View {
    @EnvironmentObject var model: AppModel
    let contact: ContactItem

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ContactAvatar(name: contact.name, size: 84)
                    .padding(.top, 14)
                Text(contact.name)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                if contact.numbers.isEmpty {
                    Text("该联系人没有电话号码")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                } else {
                    VStack(spacing: 12) {
                        ForEach(contact.numbers) { number in
                            numberCard(number)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func numberCard(_ number: ContactNumber) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(number.label.isEmpty ? "电话" : number.label)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
            Text(number.number)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                actionButton("信息", systemImage: "message.fill", color: .blue) {
                    model.openSMS(to: number.number)
                }
                actionButton("呼叫", systemImage: "phone.fill", color: .green) {
                    model.dial(number.number)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func actionButton(_ title: String,
                              systemImage: String,
                              color: Color,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(color.opacity(0.14))
                .foregroundColor(color)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Shared bits

struct ContactAvatar: View {
    let name: String
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color(uiColor: .systemGray3), Color(uiColor: .systemGray)],
                                     startPoint: .top, endPoint: .bottom))
            Text(initial)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundColor(.white)
        }
        .frame(width: size, height: size)
    }

    private var initial: String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ch = t.first { return String(ch).uppercased() }
        return "?"
    }
}
