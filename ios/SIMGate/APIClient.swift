import Foundation
import Security
import CryptoKit

struct APIError: LocalizedError {
    var message: String
    var status: Int
    /// Machine-readable error code from simgated (e.g. "unconfirmed" when a
    /// modem command timed out and the outcome must be checked, not retried).
    var code: String? = nil
    var errorDescription: String? { message }
}

/// Trust evaluation that pins the device's own local CA (the DER downloaded
/// from `http://<device>:8080/ca.crt`) instead of relying on an installed iOS
/// profile. When no CA is pinned it falls back to normal system trust (relay
/// with a public certificate, or a profile the user installed manually).
final class PinnedSessionDelegate: NSObject, URLSessionDelegate {
    var pinnedCA: Data?

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if let der = pinnedCA, let cert = SecCertificateCreateWithData(nil, der as CFData) {
            SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

final class APIClient: @unchecked Sendable {
    let base: String
    var token: String?
    /// Cached from /api/v1/info (or the pair response); needed for audio v2
    /// key derivation. nil on older devices that omit device_id.
    var deviceID: String?
    let caDER: Data?
    private let trustDelegate = PinnedSessionDelegate()
    let session: URLSession

    init(base: String, token: String?, ca: Data?) {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        self.base = b
        self.token = token
        self.caDER = ca
        self.trustDelegate.pinnedCA = ca

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 90
        cfg.timeoutIntervalForResource = 0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 8
        self.session = URLSession(configuration: cfg, delegate: trustDelegate, delegateQueue: nil)
    }

    // MARK: - Requests

    func makeRequest(_ path: String,
                     method: String = "GET",
                     query: [String: String] = [:],
                     body: Data? = nil,
                     headers: [String: String] = [:]) throws -> URLRequest {
        let full = base + "/" + path
        guard var comps = URLComponents(string: full) else {
            throw APIError(message: "服务器地址无效", status: 0)
        }
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comps.url else {
            throw APIError(message: "服务器地址无效", status: 0)
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func decode<T: Decodable>(_ type: T.Type, data: Data, status: Int) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError(message: "解析响应失败（HTTP \(status)）", status: status)
        }
    }

    private func checkStatus(data: Data, response: URLResponse) throws -> Int {
        guard let http = response as? HTTPURLResponse else {
            throw APIError(message: "没有收到服务器响应", status: 0)
        }
        guard (200..<300).contains(http.statusCode) else {
            let decoded = try? JSONDecoder().decode(ErrorResponse.self, from: data)
            throw APIError(message: decoded?.error ?? "HTTP \(http.statusCode)",
                           status: http.statusCode,
                           code: decoded?.code)
        }
        return http.statusCode
    }

    private func send<T: Decodable>(_ req: URLRequest, _ type: T.Type) async throws -> T {
        let (data, resp) = try await session.data(for: req)
        let status = try checkStatus(data: data, response: resp)
        return try decode(type, data: data, status: status)
    }

    private func sendVoid(_ req: URLRequest) async throws {
        let (data, resp) = try await session.data(for: req)
        _ = try checkStatus(data: data, response: resp)
    }

    // MARK: - Endpoints

    func info() async throws -> DeviceInfo {
        let req = try makeRequest("api/v1/info")
        let info = try await send(req, DeviceInfo.self)
        if let id = info.deviceID, !id.isEmpty { deviceID = id }
        return info
    }

    /// Stable per-install ID persisted in Keychain. Sent with `pair` so the
    /// device replaces this install's stale client record instead of appending
    /// a duplicate on re-pairing (server v0.9.6+ `instance` field).
    static func instanceID() -> String {
        let key = "instance"
        if let existing = Keychain.string(key), !existing.isEmpty { return existing }
        let fresh = UUID().uuidString.lowercased()
        Keychain.setString(fresh, key)
        return fresh
    }

    func pair(code: String, name: String) async throws -> PairResponse {
        struct Body: Encodable { let code: String; let name: String; let instance: String }
        let body = try JSONEncoder().encode(Body(code: code, name: name, instance: Self.instanceID()))
        let req = try makeRequest("api/v1/pair", method: "POST", body: body)
        let resp = try await send(req, PairResponse.self)
        if let id = resp.deviceID, !id.isEmpty { deviceID = id }
        return resp
    }

    // MARK: - Audio v2 key (mirrors internal/audioframe.DeriveKey)

    /// Per-direction AES-256-GCM key for encrypted voice (audio v2):
    /// HKDF-SHA256(ikm = hex(sha256(token)), salt = "simgate-audio/v2/"+deviceID, info = direction).
    /// direction is "out" (downlink) or "in" (uplink). Returns nil when the
    /// token or deviceID is unknown; callers then fall back to plaintext.
    func audioKey(direction: String) -> SymmetricKey? {
        guard let token, !token.isEmpty, let deviceID, !deviceID.isEmpty else { return nil }
        let tokenHash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let ikm = Data(tokenHash.utf8)
        let salt = Data(("simgate-audio/v2/" + deviceID).utf8)
        let info = Data(direction.utf8)
        return SymmetricKey(data: AudioFrame.hkdfSHA256(ikm: ikm, salt: salt, info: info, length: 32))
    }

    func status() async throws -> StatusResponse {
        let req = try makeRequest("api/v1/status")
        return try await send(req, StatusResponse.self)
    }

    func smsList() async throws -> [SMS] {
        let req = try makeRequest("api/v1/sms")
        let r = try await send(req, SMSListResponse.self)
        return r.sms
    }

    func simInfo() async throws -> SIMInfo? {
        let req = try makeRequest("api/v1/sim")
        let r = try await send(req, SIMInfoResponse.self)
        return r.sim
    }

    /// `requestID` (idempotency key, 8–128 chars) makes retries safe: the
    /// device replays the original result for the same ID instead of sending
    /// a second SMS. Devices without the idempotency feature ignore the field.
    /// `card` (0|1) picks the SIM for this message on dual-SIM devices.
    func sendSMS(to: String, text: String, requestID: String? = nil, card: Int? = nil) async throws -> SMS? {
        struct Body: Encodable { let to: String; let text: String; let request_id: String?; let card: Int? }
        let body = try JSONEncoder().encode(Body(to: to, text: text, request_id: requestID, card: card))
        let req = try makeRequest("api/v1/sms", method: "POST", body: body)
        let r = try await send(req, SMSSendResponse.self)
        if r.sms == nil, r.status == "pending" {
            throw APIError(message: "设备正在处理上一条发送，请稍候重试", status: 202, code: "pending")
        }
        return r.sms
    }

    /// Delete one stored message (device-side record as well, when supported).
    func deleteSMS(id: String) async throws {
        let enc = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let req = try makeRequest("api/v1/sms/\(enc)", method: "DELETE")
        try await sendVoid(req)
    }

    /// Offline region label for a number ("广东省深圳市", "北京市", …).
    func region(number: String) async throws -> String {
        let req = try makeRequest("api/v1/region", query: ["number": number])
        let r = try await send(req, RegionResponse.self)
        return r.region ?? ""
    }

    /// `requestID` (idempotency key) makes a retried dial reuse the original
    /// call instead of placing a second one.
    func dial(number: String, requestID: String? = nil) async throws -> Call? {
        struct Body: Encodable { let number: String; let request_id: String? }
        let body = try JSONEncoder().encode(Body(number: number, request_id: requestID))
        let req = try makeRequest("api/v1/call/dial", method: "POST", body: body)
        let r = try await send(req, CallResponse.self)
        if r.call == nil, r.status == "pending" {
            throw APIError(message: "设备正在处理上一条拨号，请稍候", status: 202, code: "pending")
        }
        return r.call
    }

    func answer(id: String) async throws {
        struct Body: Encodable { let id: String }
        let body = try JSONEncoder().encode(Body(id: id))
        let req = try makeRequest("api/v1/call/answer", method: "POST", body: body)
        try await sendVoid(req)
    }

    func hangup(id: String) async throws {
        struct Body: Encodable { let id: String }
        let body = try JSONEncoder().encode(Body(id: id))
        let req = try makeRequest("api/v1/call/hangup", method: "POST", body: body)
        try await sendVoid(req)
    }

    /// Park an active call on hold.
    func hold(id: String) async throws {
        struct Body: Encodable { let id: String }
        let body = try JSONEncoder().encode(Body(id: id))
        let req = try makeRequest("api/v1/call/hold", method: "POST", body: body)
        try await sendVoid(req)
    }

    /// Retrieve a held call.
    func resume(id: String) async throws {
        struct Body: Encodable { let id: String }
        let body = try JSONEncoder().encode(Body(id: id))
        let req = try makeRequest("api/v1/call/resume", method: "POST", body: body)
        try await sendVoid(req)
    }

    /// Play one DTMF keypad tone on an active call (IVR menus).
    func sendDTMF(id: String, digit: String) async throws {
        struct Body: Encodable { let id: String; let digit: String }
        let body = try JSONEncoder().encode(Body(id: id, digit: digit))
        let req = try makeRequest("api/v1/call/dtmf", method: "POST", body: body)
        try await sendVoid(req)
    }

    func audioOutRequest(callID: String, enc: Bool = false) throws -> URLRequest {
        var q = ["call": callID]
        if enc { q["enc"] = AudioFrame.version }
        return try makeRequest("api/v1/audio/out", query: q)
    }

    func audioInRequest(callID: String, enc: Bool = false) throws -> URLRequest {
        var q = ["call": callID]
        if enc { q["enc"] = AudioFrame.version }
        return try makeRequest("api/v1/audio/in", method: "POST", query: q)
    }

    // MARK: - SSE

    func events() -> AsyncThrowingStream<EventPayload, Error> {
        AsyncThrowingStream<EventPayload, Error> { continuation in
            let task = Task { [weak self] in
                guard let self else { continuation.finish(); return }
                do {
                    let req = try self.makeRequest("api/v1/events", headers: ["Accept": "text/event-stream"])
                    let (bytes, resp) = try await self.session.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else {
                        throw APIError(message: "没有收到服务器响应", status: 0)
                    }
                    guard http.statusCode == 200 else {
                        let msg = (try? JSONDecoder().decode(ErrorResponse.self, from: Data()))?.error
                        throw APIError(message: msg ?? "事件流 HTTP \(http.statusCode)", status: http.statusCode)
                    }
                    // simgated sends one JSON object per `data:` line. Decode
                    // every data line directly instead of waiting for a blank
                    // line to end an event: some AsyncLineSequence versions drop
                    // empty lines, which would otherwise swallow every event.
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard line.hasPrefix("data:") else { continue }
                        var v = String(line.dropFirst(5))
                        if v.hasPrefix(" ") { v.removeFirst() }
                        guard let d = v.data(using: .utf8) else { continue }
                        if let ev = try? JSONDecoder().decode(EventPayload.self, from: d) {
                            continuation.yield(ev)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Local CA

    /// Download the device's local CA from `http://<host>:8080/ca.crt` and
    /// convert it from PEM to DER for trust pinning.
    static func fetchLocalCA(base: String) async throws -> Data {
        guard let url = URL(string: base), let host = url.host, !host.isEmpty else {
            throw APIError(message: "服务器地址无效", status: 0)
        }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = host
        comps.port = 8080
        comps.path = "/ca.crt"
        guard let caURL = comps.url else {
            throw APIError(message: "服务器地址无效", status: 0)
        }
        var req = URLRequest(url: caURL)
        req.timeoutInterval = 5
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw APIError(message: "下载设备证书失败", status: (resp as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard let der = pemToDER(data), SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw APIError(message: "设备证书格式无法识别", status: 0)
        }
        return der
    }

    static func pemToDER(_ data: Data) -> Data? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: .newlines).filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("-----")
        }
        return Data(base64Encoded: lines.joined())
    }
}
