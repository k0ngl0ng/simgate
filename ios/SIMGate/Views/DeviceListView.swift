import SwiftUI

/// 设置 → 已配对设备：本机记住的每台设备各存一份地址 / 令牌 / 固定证书
/// （Keychain），点选即切换当前连接的设备。同一时间只连一台，来电、短信与
/// 后台保活都跟随当前设备；切换不需要重新配对。正在通话时禁止切换。
struct DeviceListView: View {
    @EnvironmentObject var model: AppModel
    @State private var showAdd = false
    @State private var switchingID: String?
    @State private var errorText: String?
    @State private var pendingDelete: PairedDevice?
    @State private var renameTarget: PairedDevice?

    var body: some View {
        List {
            Section {
                ForEach(model.devices) { dev in
                    row(dev)
                        .contentShape(Rectangle())
                        .onTapGesture { select(dev) }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                pendingDelete = dev
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                renameTarget = dev
                            } label: {
                                Label("改名", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                }
            } header: {
                Text("已配对设备（\(model.devices.count)）")
            } footer: {
                Text("同一时间只连接一台设备：点选即切换，来电、短信与后台保活都跟随当前设备。每台设备的令牌独立保存在本机钥匙串，切换不需要重新配对；正在通话时需先挂断。")
            }

            Section {
                Button {
                    if model.hasActiveCall {
                        errorText = "正在通话中，请先挂断再配对新的设备"
                    } else {
                        showAdd = true
                    }
                } label: {
                    Label("配对新的设备", systemImage: "plus.circle")
                }
                .disabled(switchingID != nil)
            } footer: {
                Text("配对前先让手机连上那台设备的热点，在它的终端里生成配对码（simgated pair -ttl 3600），再把地址和配对码填进来。")
            }
        }
        .readableColumn(700)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("已配对设备")
        .navigationBarTitleDisplayMode(.inline)
        .alert("提示", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .confirmationDialog(
            "删除已配对设备？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { dev in
            Button(role: .destructive) {
                delete(dev)
            } label: {
                Text(dev.id == model.currentDeviceID ? "解除配对并删除" : "删除")
            }
            Button("取消", role: .cancel) {}
        } message: { dev in
            if dev.id == model.currentDeviceID {
                Text("将删除本机保存的「\(dev.title)」访问令牌和本地通话记录；如果还配对过其他设备，会自动切换到下一台。")
            } else {
                Text("仅从本机移除「\(dev.title)」的配对信息和本地通话记录；设备上的已配对客户端可在网页控制台「设备」页移除。")
            }
        }
        .sheet(isPresented: $showAdd) {
            PairView(onClose: { showAdd = false })
                .environmentObject(model)
        }
        .sheet(item: $renameTarget) { dev in
            RenameDeviceSheet(device: dev) { newName in
                model.renameDevice(dev.id, to: newName)
            }
            .environmentObject(model)
        }
    }

    private func row(_ dev: PairedDevice) -> some View {
        let current = dev.id == model.currentDeviceID
        return HStack(spacing: 12) {
            Image(systemName: current ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundColor(current ? .accentColor : Color(uiColor: .tertiaryLabel))
            VStack(alignment: .leading, spacing: 2) {
                Text(dev.title)
                    .foregroundColor(.primary)
                Text(dev.base)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if switchingID == dev.id {
                ProgressView().controlSize(.mini)
            } else if current {
                Text("当前")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.accentColor)
            }
        }
        .padding(.vertical, 2)
        .opacity(switchingID != nil && switchingID != dev.id ? 0.55 : 1)
    }

    private func select(_ dev: PairedDevice) {
        guard dev.id != model.currentDeviceID, switchingID == nil else { return }
        if model.hasActiveCall {
            errorText = "正在通话中，请先挂断再切换设备"
            return
        }
        switchingID = dev.id
        Task { @MainActor in
            let err = await model.switchDevice(to: dev.id)
            switchingID = nil
            if let err { errorText = err }
        }
    }

    private func delete(_ dev: PairedDevice) {
        // A call belongs to the device being removed; refuse while live so the
        // user hangs up first instead of silently dropping it.
        if dev.id == model.currentDeviceID && model.hasActiveCall {
            errorText = "正在通话中，请先挂断再解除配对"
            return
        }
        model.removeDevice(dev.id)
    }
}

/// 给一台已配对设备改显示名（留空恢复默认名：设备自报名称或主机地址）。
struct RenameDeviceSheet: View {
    let device: PairedDevice
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(device: PairedDevice, onSave: @escaping (String) -> Void) {
        self.device = device
        self.onSave = onSave
        _name = State(initialValue: device.alias ?? device.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("设备名称", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("显示名称")
                } footer: {
                    Text("留空保存即恢复默认名称（\(device.deviceName ?? device.host)）。只改本机显示，不影响设备。")
                }
            }
            .navigationTitle("重命名设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(name)
                        dismiss()
                    }
                }
            }
        }
    }
}
