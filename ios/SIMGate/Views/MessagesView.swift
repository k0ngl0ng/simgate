import SwiftUI
import UIKit

struct MessagesView: View {
    @EnvironmentObject var model: AppModel
    @State private var path: [ConversationRoute] = []
    @State private var showCompose = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if model.smsThreads.isEmpty {
                    VStack(spacing: 12) {
                        EmptyHint(icon: "message",
                                  title: "暂无信息",
                                  subtitle: "点右上角写新信息，或等待短信到达")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.smsThreads) { thread in
                                NavigationLink(value: ConversationRoute(peer: thread.peer)) {
                                    ThreadRow(thread: thread, title: model.displayName(for: thread.peer))
                                }
                                .buttonStyle(.plain)
                                Divider().padding(.leading, 74)
                            }
                        }
                    }
                }
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("信息")
            .navigationDestination(for: ConversationRoute.self) { route in
                ConversationView(peer: route.peer, autoFocus: route.autoFocus, initialDraft: route.draft)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showCompose = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新信息")
                }
            }
            .sheet(isPresented: $showCompose) {
                ComposeSheet(
                    onStart: { peer in
                        showCompose = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            path.append(ConversationRoute(peer: peer))
                        }
                    },
                    onCancel: { showCompose = false }
                )
            }
            .onAppear { consumePending() }
            .onChange(of: model.pendingSMS) { _ in consumePending() }
        }
    }

    /// A contact card or `simgate://sms` link asked to open a conversation:
    /// jump straight into it (keyboard focused) and clear the request.
    private func consumePending() {
        guard let pending = model.pendingSMS else { return }
        model.pendingSMS = nil
        showCompose = false
        let route = ConversationRoute(peer: pending.to, autoFocus: true, draft: pending.body ?? "")
        DispatchQueue.main.async {
            path = [route]
        }
    }
}

struct ThreadRow: View {
    let thread: SMSThread
    var title: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color(uiColor: .systemGray3), Color(uiColor: .systemGray)],
                                         startPoint: .top, endPoint: .bottom))
                Text(initial)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title ?? thread.peer)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(DateFmt.timeShort(thread.last.date))
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(uiColor: .tertiaryLabel))
                }
                Text(preview)
                    .font(.system(size: 15))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    private var initial: String {
        let t = thread.peer.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ch = t.first { return String(ch).uppercased() }
        return "?"
    }

    private var preview: String {
        let m = thread.last
        let body = m.text.replacingOccurrences(of: "\n", with: " ")
        return (m.dir == "out" ? "你：" : "") + body
    }
}

struct ConversationView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    let peer: String
    var autoFocus: Bool = false
    var initialDraft: String = ""

    @State private var draft = ""
    @State private var sending = false
    @State private var sendError: String?
    @State private var visible = false
    @State private var pendingDelete: SMS?
    @FocusState private var inputFocused: Bool

    private var messages: [SMS] {
        model.sms.filter { $0.peer == peer }.sorted { $0.date < $1.date }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(Array(messages.indices), id: \.self) { idx in
                        let m = messages[idx]
                        if idx == 0 || !Calendar.current.isDate(messages[idx - 1].date, inSameDayAs: m.date) {
                            Text(DateFmt.dayHeader(m.date))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.secondary)
                                .padding(.top, 12)
                                .padding(.bottom, 4)
                        }
                        BubbleRow(sms: m, onDelete: { pendingDelete = m })
                        if idx == messages.count - 1 && m.dir == "out" {
                            Text(outStatus(m))
                                .font(.system(size: 11))
                                .foregroundColor(m.status == "failed" ? Color.red : Color.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.trailing, 8)
                                .padding(.top, 2)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 8)
            }
            .background(Color(uiColor: .systemBackground))
            .onAppear {
                if !initialDraft.isEmpty && draft.isEmpty {
                    draft = initialDraft
                }
                DispatchQueue.main.async {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                if autoFocus {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        inputFocused = true
                    }
                }
                visible = true
                if scenePhase == .active, !model.callScreenPresented {
                    model.conversationVisibilityChanged(peer: peer, visible: true)
                }
            }
            .onChange(of: messages.count) { _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: inputFocused) { focused in
                if focused {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { inputBar }
        // Opening (or returning to) this conversation clears its unread SMS
        // from the badge; leaving the foreground stops auto-acknowledging.
        .onDisappear {
            visible = false
            model.conversationVisibilityChanged(peer: peer, visible: false)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active, visible, !model.callScreenPresented {
                model.conversationVisibilityChanged(peer: peer, visible: true)
            } else if phase != .active {
                model.conversationVisibilityChanged(peer: peer, visible: false)
            }
        }
        .onChange(of: model.callScreenPresented) { presented in
            if presented {
                model.conversationVisibilityChanged(peer: peer, visible: false)
            } else if visible, scenePhase == .active {
                model.conversationVisibilityChanged(peer: peer, visible: true)
            }
        }
        .onChange(of: messages.count) { _ in
            if visible, scenePhase == .active, !model.callScreenPresented {
                model.conversationVisibilityChanged(peer: peer, visible: true)
            }
        }
        .navigationTitle(model.displayName(for: peer))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    model.dial(peer)
                } label: {
                    Image(systemName: "phone")
                }
                .accessibilityLabel("拨打")
            }
        }
        .alert("发送失败", isPresented: Binding(
            get: { sendError != nil },
            set: { if !$0 { sendError = nil } }
        )) {
            Button("好", role: .cancel) { sendError = nil }
        } message: {
            Text(sendError ?? "")
        }
        .alert("删除这条短信？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let m = pendingDelete {
                    model.deleteSMS(m.id)
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("将删除本机及模块中的这条记录，无法撤销，也不会撤回已发送短信。")
        }
    }

    private var inputBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                TextField("短信", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color(uiColor: .separator), lineWidth: 1)
                    )
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .foregroundColor(canSend ? Color.blue : Color(uiColor: .systemGray3))
                }
                .disabled(!canSend || sending)
                .accessibilityLabel("发送")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(Color(uiColor: .systemBackground))
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func outStatus(_ m: SMS) -> String {
        switch m.status ?? "" {
        case "pending": return "发送中…"
        case "failed": return "发送失败"
        case "sent": return "已送达"
        default: return ""
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        sending = true
        Task {
            do {
                try await model.sendSMS(to: peer, text: text)
                sending = false
            } catch {
                sending = false
                sendError = error.localizedDescription
                if draft.isEmpty { draft = text }
            }
        }
    }
}

struct BubbleRow: View {
    let sms: SMS
    var onDelete: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if sms.dir == "out" { Spacer(minLength: 44) }
            Text(sms.text)
                .font(.system(size: 17))
                .foregroundColor(sms.dir == "out" ? Color.white : Color.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(sms.dir == "out" ? Color.blue : Color(uiColor: .secondarySystemFill))
                )
                .contextMenu {
                    Button {
                        UIPasteboard.general.string = sms.text
                    } label: {
                        Label("拷贝", systemImage: "doc.on.doc")
                    }
                    if let onDelete {
                        Button(role: .destructive) {
                            onDelete()
                        } label: {
                            Label("删除短信", systemImage: "trash")
                        }
                    }
                }
            if sms.dir != "out" { Spacer(minLength: 44) }
        }
        .frame(maxWidth: .infinity, alignment: sms.dir == "out" ? .trailing : .leading)
    }
}

struct ComposeSheet: View {
    @State private var peer = ""
    let onStart: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("收件人") {
                    TextField("手机号码", text: $peer)
                        .keyboardType(.phonePad)
                }
            }
            .navigationTitle("新信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { onCancel() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("开始") {
                        let p = peer.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !p.isEmpty { onStart(p) }
                    }
                    .disabled(peer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
