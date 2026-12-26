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

                Section("连接") {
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
                    NavigationLink {
                        AudioDiagnosticsView()
                    } label: {
                        Text("通话音频")
                    }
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

                Section("关于") {
                    infoRow("应用", "SIMGate for iOS")
                    infoRow("版本", appVersion)
                    infoRow("说明", "局域网通话 / 短信网关客户端，不经过公网服务器。")
                }
            }
            .navigationTitle("设置")
            .confirmationDialog("确定解除配对？", isPresented: $showUnpair, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) { model.unpair() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("本机需要重新输入配对码才能再次连接。")
            }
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
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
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
