import SwiftUI
import AVFoundation
import UIKit

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var ringerState = RingerState.shared
    @State private var showUnpair = false

    var body: some View {
        NavigationStack {
            List {
                Section("设备") {
                    NavigationLink {
                        DeviceListView()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.currentDevice?.title ?? "未选择设备")
                                .foregroundColor(.primary)
                            Text("当前设备 · 已配对 \(model.devices.count) 台，点击切换")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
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
                    NavigationLink {
                        DeviceAdminView()
                    } label: {
                        Text("设备后台")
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

                Section("外观") {
                    NavigationLink {
                        IconPickerView()
                    } label: {
                        soundRow("应用图标", currentIconTitle)
                    }
                }

                Section {
                    infoRow("系统联系人", contactsStatusText)
                    if model.contactsAuthorized {
                        Button("重新读取系统联系人") {
                            Task { await model.refreshContacts(force: true) }
                        }
                    } else if model.contactsDenied {
                        Button("前往系统设置开启通讯录权限") { openAppSettings() }
                    } else {
                        Button("允许读取系统联系人") {
                            Task { await model.refreshContacts(prompt: true) }
                        }
                    }
                } header: {
                    Text("联系人")
                } footer: {
                    Text("授权后可在「联系人」标签页直接选号码呼叫或发信息，通话记录、短信、来电界面与提醒会显示联系人姓名。联系人只在本机读取，不会上传。在系统「通讯录」里打开联系人 → 共享联系人 → 选择 SIMGate，也能直接呼叫或发信息。")
                }

                Section {
                    infoRow("静音模式", ringerStateText)
                    infoRow("系统来电界面", model.callUIBackendLabel)
                    Toggle("后台来电使用系统界面", isOn: Binding(
                        get: { model.useSystemCallUI },
                        set: { model.setSystemCallUI($0) }
                    ))
                    if let err = model.callKitError {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.callKitUnavailable ? "系统来电界面已降级" : "上次系统来电上报失败")
                                .font(.system(size: 13, weight: .semibold))
                            Text(err)
                                .font(.system(size: 12))
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                            if model.callKitUnavailable {
                                Button("重试系统来电界面") {
                                    model.retrySystemCallUI()
                                }
                                .font(.system(size: 13))
                            }
                        }
                    }
                } header: {
                    Text("来电")
                } footer: {
                    Text("开启后，App 在后台或锁屏时通过系统来电界面全屏提醒并使用系统铃声：默认是 CallKit；在 CallKit 被系统拒绝（unentitled，常见于国行 iPhone）时，会自动改用 LiveCommunicationKit（iOS 17.4+，灵动岛 / 锁屏来电横幅）重新上报同一通来电，之后直接使用它；两者都不可用时自动回退为应用内铃声 + 重复通知，不会没有提醒（点「重试系统来电界面」可重新尝试 CallKit）。如锁屏来电没有系统界面，请关闭此项，改用应用内铃声 + 重复通知提醒，点击通知或回到 App 即显示全屏来电页。「静音模式」跟随系统静音开关（含操作按钮 / 控制中心静音）：开启时应用内铃声与后台兜底铃声只振动不响铃，与系统电话一致；检测不可用时按响铃处理。")
                }

                Section {
                    Button("解除当前设备配对", role: .destructive) {
                        showUnpair = true
                    }
                } footer: {
                    Text("只删除当前设备的访问令牌与本地通话记录，其他已配对设备保留并自动切换；设备上的已配对客户端可以在网页控制台的「设备」页移除。")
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
            .readableColumn(700)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("设置")
            .onDisappear { model.stopSoundPreview() }
            .confirmationDialog("确定解除当前设备的配对？", isPresented: $showUnpair, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) { model.unpair() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除「\(model.currentDevice?.title ?? "当前设备")」在本机的访问令牌；需要重新输入配对码才能再次连接这台设备。其他已配对设备不受影响。")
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

    private var currentIconTitle: String {
        AppIconOption.all.first(where: { $0.alternateName == model.appIconName })?.title ?? "信号"
    }

    private var contactsStatusText: String {
        if model.contactsAuthorized {
            return model.contactsLoading ? "读取中…" : "已读取 \(model.contacts.count) 位"
        }
        return model.contactsDenied ? "未授权" : "未开启"
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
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
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.8.0"
    }

    private var ringerStateText: String {
        if !ringerState.available { return "无法检测（按响铃处理）" }
        return ringerState.isMuted ? "开（来电仅振动）" : "关"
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
        .readableColumn(680)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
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

struct AppIconOption: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let alternateName: String?
    let previewAsset: String

    static let all: [AppIconOption] = [
        AppIconOption(id: "default", title: "信号", subtitle: "默认", alternateName: nil, previewAsset: "IconPreviewSignal"),
        AppIconOption(id: "phone", title: "电话", subtitle: "iPhone 原生风格", alternateName: "AppIconPhone", previewAsset: "IconPreviewPhone"),
        AppIconOption(id: "bluephone", title: "蓝底电话", subtitle: "蓝色听筒", alternateName: "AppIconBluePhone", previewAsset: "IconPreviewBluePhone"),
        AppIconOption(id: "messages", title: "信息", subtitle: "绿色气泡", alternateName: "AppIconMessages", previewAsset: "IconPreviewMessages"),
        AppIconOption(id: "dark", title: "深色信号", subtitle: "深色模式", alternateName: "AppIconDark", previewAsset: "IconPreviewDark"),
    ]
}

struct IconPickerView: View {
    @EnvironmentObject var model: AppModel

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 18)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 22) {
                ForEach(AppIconOption.all) { option in
                    iconCell(option)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Text("点击图标即可切换；iOS 会弹出一次「已更改图标」确认提示，属正常现象。切换图标仅影响主屏幕显示，不会影响配对、短信记录和通话设置。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 24)
        }
        .navigationTitle("应用图标")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func iconCell(_ option: AppIconOption) -> some View {
        let selected = model.appIconName == option.alternateName
        return VStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Image(option.previewAsset)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 2.5)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 4, x: 0, y: 2)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white, Color.accentColor)
                        .offset(x: 5, y: 5)
                }
            }
            VStack(spacing: 1) {
                Text(option.title)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundColor(.primary)
                Text(option.subtitle)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            model.setAppIcon(option.alternateName)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(option.title)，\(option.subtitle)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }
}

struct AudioDiagnosticsView: View {
    @EnvironmentObject var model: AppModel
    @State private var recordings: [URL] = []
    @State private var exportURL: URL?
    @State private var savedLogName: String?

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
                row("录音", model.callAudio.isRecording ? "正在录制 \(DateFmt.clock(model.callAudio.recordingSeconds))" : "未录音")
                if let url = model.callAudio.lastRecordingURL {
                    ShareLink(item: url) { Text("导出上次录音") }
                }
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

            Section("录音文件（保存在 文件 App → 我的 iPhone → SIMGate → Recordings）") {
                if recordings.isEmpty {
                    Text("暂无录音")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(recordings, id: \.self) { url in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent)
                                    .font(.footnote)
                                    .lineLimit(1)
                                Text(Self.durationText(url))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets { model.callAudio.deleteRecording(recordings[i]) }
                        reloadRecordings()
                    }
                }
            }

            Section {
                if model.callAudio.log.isEmpty {
                    Text("暂无记录")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Button {
                        UIPasteboard.general.string = model.callAudio.logText()
                    } label: {
                        Label("复制全部日志（\(model.callAudio.log.count) 条）", systemImage: "doc.on.doc")
                    }
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label("导出日志（分享 / 存到「文件」）", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button {
                        savedLogName = model.callAudio.saveLogToDocuments()?.lastPathComponent
                    } label: {
                        Label("保存日志到「文件」App", systemImage: "folder")
                    }
                    if let savedLogName {
                        Text("已保存：我的 iPhone → SIMGate → Logs/\(savedLogName)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    ForEach(model.callAudio.log) { e in
                        Text("\(Self.clock.string(from: e.time)) \(e.text)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text("音频日志（最近 \(model.callAudio.log.count) 条，复现后可导出或复制）")
            }

            Section {
                Text("通话时 App 通过 /api/v1/audio/out 拉取对方声音，并把麦克风声音按 80 ms 一包 POST 到 /api/v1/audio/in。设备端没有可用音频通路时接口返回 501，此时只能控制通话、听不到声音。通话录音把对方下行与本机麦克风混合写入 8 kHz 单声道 WAV。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .readableColumn(680)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("通话音频")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            reloadRecordings()
            refreshExport()
        }
        .onChange(of: model.callAudio.isRecording) { _ in reloadRecordings() }
        .onChange(of: model.callAudio.lastRecordingURL) { _ in reloadRecordings() }
        .onChange(of: model.callAudio.log.count) { _ in refreshExport() }
    }

    private func reloadRecordings() {
        recordings = model.callAudio.recordingFiles()
    }

    private func refreshExport() {
        exportURL = model.callAudio.writeShareLog()
    }

    private static func durationText(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let secs = max(0, (size - 44)) / 16000
        return String(format: "%ld:%02ld · %.1f KB", secs / 60, secs % 60, Double(size) / 1024.0)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var micPermissionText: String {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return "已允许"
        case .denied: return "已拒绝（请到系统设置开启）"
        case .undetermined: return "尚未询问"
        @unknown default: return "未知"
        }
    }
}
