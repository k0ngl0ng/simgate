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
    let state: ConnectionState

    var body: some View {
        if state != .online {
            HStack(spacing: 6) {
                if state == .connecting {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    Image(systemName: "wifi.exclamationmark")
                }
                Text(state.text)
                    .lineLimit(1)
            }
            .font(.footnote.weight(.medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(state == .connecting ? Color.orange : Color.red)
            .clipShape(Capsule())
        }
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
