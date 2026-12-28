import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if model.paired {
                MainTabView()
            } else {
                PairView()
            }
        }
        .task { await model.boot() }
        .onChange(of: scenePhase) { phase in
            model.scenePhaseChanged(phase)
        }
        .fullScreenCover(isPresented: $model.callScreenPresented) {
            CallScreen()
                .environmentObject(model)
        }
        .onOpenURL { url in
            model.handleOpenURL(url)
        }
        .alert("提示", isPresented: Binding(
            get: { model.lastError != nil },
            set: { if !$0 { model.lastError = nil } }
        )) {
            Button("好", role: .cancel) { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "")
        }
    }
}

struct MainTabView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if #available(iOS 18.0, *) {
            // On wide screens (iPhone Duo unfolded) this becomes a leading
            // sidebar instead of a bottom bar; compact phones are unchanged.
            tabs.tabViewStyle(.sidebarAdaptable)
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: $model.selectedTab) {
            RecentsView()
                .tabItem { Label("最近通话", systemImage: "clock") }
                .badge(model.unseenMissedCount)
                .tag(AppTab.recents)
            KeypadView()
                .tabItem { Label("拨号键盘", systemImage: "circle.grid.3x3.fill") }
                .tag(AppTab.keypad)
            ContactsView()
                .tabItem { Label("联系人", systemImage: "person.crop.circle") }
                .tag(AppTab.contacts)
            MessagesView()
                .tabItem { Label("信息", systemImage: "message.fill") }
                .badge(model.unreadSMSCount)
                .tag(AppTab.messages)
            SettingsView()
                .tabItem { Label("设置", systemImage: "gear") }
                .tag(AppTab.settings)
        }
    }
}

struct OfflineBanner: View {
    @EnvironmentObject var model: AppModel
    let state: ConnectionState

    var body: some View {
        if state != .online {
            HStack(spacing: 8) {
                if state == .connecting {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    Image(systemName: "wifi.exclamationmark")
                }
                Text(text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if state != .connecting {
                    Button(model.autoReconnect ? "暂停" : "恢复") {
                        model.setAutoReconnect(!model.autoReconnect)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.white.opacity(0.92))
                    Button("立即重连") {
                        model.reconnectNow()
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.white)
                }
            }
            .font(.footnote.weight(.medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(state == .connecting ? Color.orange : Color.red)
            .clipShape(Capsule())
        }
    }

    private var text: String {
        if state == .connecting { return state.text }
        if !model.autoReconnect { return "自动连接已暂停" }
        if model.reconnectSeconds > 0 {
            return "\(state.text) · \(model.reconnectSeconds) 秒后自动重连"
        }
        return state.text
    }
}

struct EmptyHint: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 44, weight: .light))
                .foregroundColor(Color(uiColor: .tertiaryLabel))
            Text(title)
                .font(.headline)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity)
    }
}
