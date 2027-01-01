import SwiftUI

struct PairView: View {
    @EnvironmentObject var model: AppModel
    /// When presented modally to add another device while already paired,
    /// shows a 取消 row and dismisses on a successful pairing. The root
    /// (unpaired) presentation leaves this nil.
    var onClose: (() -> Void)?

    init(onClose: (() -> Void)? = nil) {
        self.onClose = onClose
    }

    @State private var address = ""
    @State private var code = ""
    @State private var name = "iPhone"
    @State private var errorText = ""
    @FocusState private var focused: Field?

    private enum Field: Hashable { case address, code, name }

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 22) {
                    if let onClose {
                        HStack {
                            Spacer()
                            Button("取消", action: onClose)
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.bottom, -14)
                    }
                    header
                    formCard
                    if !errorText.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(errorText).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.footnote)
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    pairButton
                    tipsCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 28)
                .padding(.bottom, 36)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            if address.isEmpty {
                address = model.baseURLText.isEmpty ? "https://192.168.9.1:8443" : model.baseURLText
            }
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.22, green: 0.74, blue: 0.97),
                                                  Color(red: 0.15, green: 0.39, blue: 0.92)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "phone.fill")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 88, height: 88)
            .shadow(color: Color.blue.opacity(0.25), radius: 10, y: 4)

            Text("SIMGate")
                .font(.system(size: 30, weight: .bold))
            Text("把随身 WiFi 变成你的家用话机")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    private var formCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("服务器地址")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
                TextField("https://192.168.9.1:8443", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused, equals: .address)
                    .font(.system(size: 17))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill)))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("配对码")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
                TextField("6 位数字", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($focused, equals: .code)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill)))
                    .onChange(of: code) { newValue in
                        let digits = String(newValue.filter { $0.isNumber }.prefix(6))
                        if digits != newValue { code = digits }
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("这台手机的名称")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
                TextField("iPhone", text: $name)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused, equals: .name)
                    .font(.system(size: 17))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill)))
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    private var pairButton: some View {
        Button(action: submit) {
            HStack(spacing: 8) {
                if model.pairing {
                    ProgressView()
                        .tint(.white)
                }
                Text(model.pairing ? "正在配对…" : "配对并连接")
                    .font(.system(size: 17, weight: .semibold))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.blue.opacity(model.pairing ? 0.6 : 1)))
        }
        .disabled(model.pairing)
    }

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("如何配对")
                .font(.subheadline.weight(.semibold))
            tipRow("1", "手机先连上设备的热点（热点名与密码以部署时设置的为准）")
            tipRow("2", "在设备终端生成配对码：simgated pair -ttl 3600；也可以用手机浏览器打开 http://<设备地址>:7681 在网页终端里执行")
            tipRow("3", "把 6 位配对码填到上面，点「配对并连接」")
            Text("原生 App 会自动固定设备的本地证书，不需要安装描述文件。如果 HTTPS 连不上，可把地址改成 http://<设备地址>:8080 再试。")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    private func tipRow(_ num: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(num)
                .font(.caption.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.blue))
            Text(text)
                .font(.footnote)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func submit() {
        focused = nil
        errorText = ""
        let addr = address
        let codeValue = code
        let deviceName = name
        Task {
            if let err = await model.pair(address: addr, code: codeValue, name: deviceName) {
                errorText = err
            } else {
                onClose?()
            }
        }
    }
}
