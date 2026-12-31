import SwiftUI
import WebKit
import Security
import UIKit

/// 设置 → 设备后台：把设备上的两个网页后台内嵌进 App。
///
/// - **SIMGate 设备页**：`https://<host>:8443/`。用 App 里已固定的本地 CA
///   （Keychain `ca`）通过 WKWebView 的服务器信任校验，并把 App 已配对的
///   Bearer token 注入页面 `localStorage['simgate.token']`，免去在 WebView 里
///   重新配对。证书不匹配（例如 middlebox / 其他主机）时直接拒绝。
/// - **UFI 工具台**：`http://<host>:2333/`（UFI-TOOLS 插件，移动端适配）。
///   登录态存在页面 `localStorage['kano_sms_token']`（口令的 SHA-256），首次
///   进入若本地还没有记录则注入初始口令 `admin` 的哈希，免输口令；用户改过
///   口令后，在页面里登录一次即可（WKWebsiteDataStore.default() 会持久化）。
///
/// 仅允许停留在设备 host；其他链接交给系统浏览器打开。
struct DeviceAdminView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("simgate.adminPage") private var pageRaw = AdminPage.simgate.rawValue

    private var page: AdminPage { AdminPage(rawValue: pageRaw) ?? .simgate }
    private var host: String? { Self.deviceHost(from: model.baseURLText) }

    var body: some View {
        VStack(spacing: 0) {
            Picker("后台", selection: Binding(
                get: { page },
                set: { pageRaw = $0.rawValue }
            )) {
                ForEach(AdminPage.allCases) { p in
                    Text(p.title).tag(p)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if let host {
                AdminWebView(url: page.url(host: host), host: host, inject: page.injectScript())
                    .id(page)
            } else {
                EmptyHint(icon: "wifi.slash", title: "尚未配对", subtitle: "配对设备后即可打开设备后台。")
                    .frame(maxHeight: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("设备后台")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 从 App 的服务器地址（Keychain `base`，形如 `https://192.168.9.1:8443`）取主机名。
    static func deviceHost(from base: String) -> String? {
        guard let h = URLComponents(string: base)?.host, !h.isEmpty else { return nil }
        return h
    }
}

enum AdminPage: String, CaseIterable, Identifiable {
    case simgate
    case ufi

    var id: String { rawValue }

    var title: String {
        switch self {
        case .simgate: return "SIMGate 设备页"
        case .ufi: return "UFI 工具台"
        }
    }

    func url(host: String) -> URL {
        switch self {
        case .simgate: return URL(string: "https://\(host):8443/")!
        case .ufi: return URL(string: "http://\(host):2333/")!
        }
    }

    /// 在 documentStart 注入的脚本（只作用于主框架）。
    func injectScript() -> String {
        switch self {
        case .simgate:
            let token = Keychain.string("token") ?? ""
            let lit = jsStringLiteral(token)
            return """
            (function(){ try {
              if (\(lit)) { localStorage.setItem('simgate.token', \(lit)); }
            } catch (e) {} })();
            """
        case .ufi:
            // SHA-256("admin")：UFI-TOOLS 初始口令的哈希。只在本地没有保存过时写入，
            // 让用户自己改过的口令保持生效。
            let adminHash = "8c6976e5b5410415bde908bd4dee15dfb167a9c873fc4bb8a81f6f2ab448a918"
            return """
            (function(){ try {
              if (!localStorage.getItem('kano_sms_token')) {
                localStorage.setItem('kano_sms_token', '\(adminHash)');
              }
            } catch (e) {} })();
            """
        }
    }

    private func jsStringLiteral(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s], options: [])
        guard let data, let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }
}

/// 内嵌 WKWebView：持久化站点数据、注入 token、固定设备 CA、限制外链。
struct AdminWebView: UIViewRepresentable {
    let url: URL
    let host: String
    let inject: String

    func makeCoordinator() -> Coordinator {
        Coordinator(host: host)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let uc = WKUserContentController()
        uc.addUserScript(WKUserScript(source: inject,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: true))
        cfg.userContentController = uc

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        wv.scrollView.keyboardDismissMode = .interactive
        wv.isOpaque = false
        wv.backgroundColor = .systemBackground
        wv.load(URLRequest(url: url))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let host: String
        private let pinnedCA: Data?

        init(host: String) {
            self.host = host
            self.pinnedCA = Keychain.get("ca")
        }

        // 自签证书：用 App 已下载的设备本地 CA 校验，只有校验通过才放行。
        func webView(_ webView: WKWebView,
                     didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust,
                  let der = pinnedCA,
                  let cert = SecCertificateCreateWithData(nil, der as CFData),
                  challenge.protectionSpace.host.caseInsensitiveCompare(host) == .orderedSame else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        // 只允许停留在设备 host；其他链接交给系统浏览器。
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let u = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if let scheme = u.scheme?.lowercased(),
               ["about", "data", "blob", "javascript"].contains(scheme) {
                decisionHandler(.allow)
                return
            }
            if let h = u.host, h.caseInsensitiveCompare(host) == .orderedSame {
                decisionHandler(.allow)
                return
            }
            if navigationAction.targetFrame?.isMainFrame ?? true {
                UIApplication.shared.open(u)
            }
            decisionHandler(.cancel)
        }

        // 页面里 target=_blank / window.open：在当前 WebView 打开，不弹新窗口。
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let u = navigationAction.request.url {
                webView.load(URLRequest(url: u))
            }
            return nil
        }
    }
}
