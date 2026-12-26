import SwiftUI
import AVFoundation

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var showUnpair = false

    var body: some View {
        NavigationStack {
            List {
                Section("设备") {
                    infoRow("名称", model.info?.name ?? "—")
                    infoRow("运营商", model.status?.modem?.op ?? "—")
                    infoRow("信号", signalText)
                    infoRow("本机号码", model.status?.modem?.number ?? "—")
                    infoRow("型号", model.status?.modem?.model ?? "—")
                    infoRow("IMEI", model.status?.modem?.imei ?? "—")
                    infoRow("设备 ID", model.info?.deviceID ?? "—")
                    infoRow("固件版本", model.info?.version ?? "—")
                }

                Section {
                    infoRow("服务器", model.baseURLText)
                    HStack {
                        Text("状态")
                        Spacer()
                        Text(model.connection.text)
                            .foregroundColor(connectionColor)
                            .multilineTextAlignment(.trailing)
                    }
                    Button {
                        Task { await model.refreshAll() }
                    } label: {
                        HStack {
                            Text("立即刷新")
                            Spacer()
                            if model.connection == .connecting {
                                ProgressView().controlSize(.mini)
                            }
                        }
                    }
                    Toggle("后台保持连接", isOn: Binding(
                        get: { model.keepAliveEnabled },
                        set: { model.setKeepAlive($0) }
                    ))
                    Toggle("省电模式", isOn: Binding(
                        get: { model.batterySaver },
                        set: { model.setBatterySaver($0) }
                    ))
                    NavigationLink {
                        AudioDiagnosticsView()
                    } label: {
                        Text("通话音频")
                    }
                } header: {
                    Text("连接")
                } footer: {
                    Text("省电模式：平时靠事件流即时更新，空闲每 15 秒、通话中每 1 秒才向设备查询一次，减少后台唤醒和耗电；关闭时固定每 2 秒轮询。开启后若事件流断开，恢复可能慢几秒。")
                }

                Section {
                    NavigationLink {
                        SoundPickerView(kind: .ringtone)
                    } label: {
                        soundRow("来电铃声", model.ringtoneTitle)
                    }
                    Button("试听来电铃声") { model.previewRingtone() }
                    NavigationLink {
                        SoundPickerView(kind: .notification)
                    } label: {
                        soundRow("通知提示音", model.notificationToneTitle)
                    }
                    Button("试听通知提示音") { model.previewNotificationTone() }
                } header: {
                    Text("声音")
                } footer: {
                    Text("来电铃声默认「马林巴琴」，用于 App 内来电页和后台兜底响铃；通知提示音默认「音符」，用于短信、未接来电与来电提醒。可在选择页使用 App 内置音色，也可以直接选用 iPhone 内置的系统声音（提示音、经典短信音、系统铃声等）。系统 CallKit 全屏来电的铃声由 iPhone 系统「电话铃声」决定，App 无法修改。")
                }

                Section {
                    Toggle("后台来电使用系统界面", isOn: Binding(
                        get: { model.useSystemCallUI },
                        set: { model.setSystemCallUI($0) }
                    ))
                } header: {
                    Text("来电")
                } footer: {
                    Text("开启后，App 在后台或锁屏时通过系统来电界面（CallKit）全屏提醒并使用系统铃声。国行 iPhone 或受系统限制的机型可能不显示系统来电界面：如锁屏来电没有全屏界面，请关闭此项，改用应用内铃声 + 重复通知提醒，点击通知或回到 App 即显示全屏来电页。")
                }

                Section {
                    Button("解除配对", role: .destructive) {
                        showUnpair = true
                    }
                } footer: {
                    Text("解除后本机将删除访问令牌。设备上的已配对客户端可以在网页控制台的「设备」页移除。")
                }

                Section {
                    infoRow("应用", "SIMGate for iOS")
                    infoRow("版本", appVersion)
                    if !appBuild.isEmpty {
                        infoRow("构建号", appBuild)
                    }
                    infoRow("说明", "局域网通话 / 短信网关客户端，不经过公网服务器。")
                } footer: {
                    Text("构建号由 GitHub Actions 每次构建自动递增，安装新 IPA 后可在「设置 → 关于」核对是否已更新。")
                }
            }
            .navigationTitle("设置")
            .onDisappear { model.stopSoundPreview() }
            .confirmationDialog("确定解除配对？", isPresented: $showUnpair, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) { model.unpair() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("本机需要重新输入配对码才能再次连接。")
            }
        }
    }

    private func soundRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private var signalText: String {
        guard let s = model.status?.modem?.signal else { return "—" }
        return "\(s)/5"
    }

    private var connectionColor: Color {
        switch model.connection {
        case .online: return .green
        case .connecting: return .orange
        case .offline: return .red
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.1"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    }
}

struct SoundPickerView: View {
    enum Kind {
        case ringtone, notification

        var title: String { self == .ringtone ? "来电铃声" : "通知提示音" }
    }

    let kind: Kind
    @EnvironmentObject var model: AppModel
    @State private var query = ""

    private struct Option: Identifiable {
        let id: String
        let title: String
        let detail: String?
    }

    var body: some View {
        List {
            Section {
                ForEach(builtinOptions) { option in
                    row(option, selected: isSelected(option.id)) {
                        choose(option.id)
                    }
                }
            } header: {
                Text("内置")
            } footer: {
                Text("App 实时合成的 iOS 风格音色，不占存储空间。")
            }

            let systems = filteredSystem
            if !systems.isEmpty {
                Section {
                    ForEach(systems) { option in
                        row(option, selected: isSelected(option.id)) {
                            choose(option.id)
                        }
                    }
                } header: {
                    Text("系统声音（\(systems.count)）")
                } footer: {
                    Text(kind == .ringtone
                         ? "来自 iPhone 系统内置的提示音与铃声文件，点击即可选中并试听。"
                         : "来自 iPhone 系统内置的提示音文件（aiff / wav / caf），可用于短信与来电提醒通知。")
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索声音")
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { model.stopSoundPreview() }
    }

    private var builtinOptions: [Option] {
        switch kind {
        case .ringtone:
            return Ringtone.allCases.map { Option(id: $0.rawValue, title: $0.title, detail: "内置") }
        case .notification:
            return NotificationTone.allCases.map { Option(id: $0.rawValue, title: $0.title, detail: "内置") }
        }
    }

    private var filteredSystem: [Option] {
        let source = kind == .ringtone
            ? SystemSoundCatalog.shared.ringtoneSounds
            : SystemSoundCatalog.shared.notificationSounds
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return source
            .filter { q.isEmpty || $0.title.lowercased().contains(q)
                || $0.url.lastPathComponent.lowercased().contains(q) }
            .map { Option(id: $0.id, title: $0.title, detail: $0.url.lastPathComponent) }
    }

    private func isSelected(_ id: String) -> Bool {
        kind == .ringtone ? model.ringtone == id : model.notificationTone == id
    }

    private func choose(_ id: String) {
        switch kind {
        case .ringtone:
            model.setRingtone(id)
            model.previewRingtone(id)
        case .notification:
            model.setNotificationTone(id)
            model.previewNotificationTone(id)
        }
    }

    private func row(_ option: Option, selected: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(option.title)
                    .foregroundColor(.primary)
                if let d = option.detail {
                    Text(d)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if selected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            action()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }
}

struct AudioDiagnosticsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List {
            Section("设备能力") {
                row("后端", model.info?.backend ?? "—")
                row("音频能力", (model.info?.audio ?? false) ? "支持" : "不支持")
                row("HTTPS 端口", model.info?.https ?? "—")
                row("麦克风权限", micPermissionText)
            }

            Section("当前通话音频") {
                row("引擎运行", model.callAudio.isRunning ? "是" : "否")
                row("正在传输", model.callAudio.isStreaming ? "是" : "否")
                row("静音", model.callAudio.isMuted ? "是" : "否")
                row("扬声器", model.callAudio.speakerOn ? "开" : "关")
                row("HTTP 状态", model.callAudio.lastHTTPStatus == 0 ? "—" : "\(model.callAudio.lastHTTPStatus)")
                if let err = model.callAudio.errorText {
                    Text(err)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
                if let notice = model.audioNotice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundColor(.orange)
                }
            }

            Section {
                Text("通话时 App 通过 /api/v1/audio/out 拉取对方声音，并把麦克风声音按 80 ms 一包 POST 到 /api/v1/audio/in。设备端没有可用音频通路时接口返回 501，此时只能控制通话、听不到声音。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("通话音频")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }

    private var micPermissionText: String {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return "已允许"
        case .denied: return "已拒绝（请到系统设置开启）"
        case .undetermined: return "尚未询问"
        @unknown default: return "未知"
        }
    }
}
