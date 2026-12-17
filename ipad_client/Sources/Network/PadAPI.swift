import CryptoKit
import Foundation

enum PadError: LocalizedError {
    case address, key, response, authentication, redirect, http(Int), remote(String)

    var errorDescription: String? {
        switch self {
        case .address: return "请填写完整的 HTTPS 地址，不含账号、查询参数或片段。HTTP 仅限本机调试。"
        case .key: return "连接密钥应为 64 位十六进制字符。"
        case .response: return "无法验证服务端回复，请检查星巡服务地址和版本。"
        case .authentication: return "认证失败，请检查服务地址和连接密钥。"
        case .redirect: return "服务要求重定向，请直接填写最终的 HTTPS 地址。"
        case .http(429): return "服务器正忙，请稍后重试。"
        case .http(let status): return "请求失败（HTTP \(status)）。"
        case .remote(let message): return message
        }
    }
}

// This exception belongs to one connection. It never changes the system trust
// store or the policy used by another window, proxy or server.
struct ServerTrustException: Sendable {
    private let host: String
    private let port: Int

    init?(base: URL, enabled: Bool) {
        guard enabled, base.scheme == "https", let host = base.host else { return nil }
        self.host = Self.normalized(host)
        self.port = base.port ?? 443
    }

    private static func normalized(_ host: String) -> String {
        // URL represents IPv6 literals with brackets, URLProtectionSpace may omit them.
        host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    func matches(_ space: URLProtectionSpace) -> Bool {
        guard !space.isProxy(), space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let scheme = space.protocol?.lowercased(), scheme == "https" || scheme == "wss"
        else { return false }
        return space.port == port && Self.normalized(space.host) == host
    }
}

private final class SessionDelegate: NSObject, URLSessionTaskDelegate {
    let exception: ServerTrustException?

    init(exception: ServerTrustException?) {
        self.exception = exception
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard exception?.matches(space) == true, let trust = space.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct Reply<T: Decodable>: Decodable {
    let ok: T?
    let error: String?
}

private struct Acknowledgement: Decodable {
    init(from decoder: Decoder) {}
}

struct Envelope: Codable {
    let challenge: String
    let iv: Data
    let data: Data

    func open(challenge expected: String, key: SymmetricKey, sequence: UInt64? = nil) throws -> Data {
        guard challenge == expected, iv.count == 12, data.count >= 16 else { throw PadError.response }
        if let sequence {
            let counter = withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
            guard iv == Data(repeating: 0, count: 4) + counter else { throw PadError.response }
        }
        do {
            let box = try AES.GCM.SealedBox(combined: iv + data)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw PadError.response
        }
    }
}

final class PadAPI: Sendable {
    let base: URL
    let secret: SymmetricKey
    let allowInvalidCertificate: Bool
    private let session: URLSession

    static func serverURL(_ address: String) throws -> URL {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URLComponents(string: raw), let host = url.host?.lowercased(),
              !host.isEmpty, !raw.contains("\\"), url.user == nil, url.password == nil,
              url.fragment == nil, url.query == nil, url.port.map({ (1...65535).contains($0) }) ?? true,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
        else { throw PadError.address }
        while url.percentEncodedPath.hasSuffix("/") { url.percentEncodedPath.removeLast() }
        // Use the same identity for equivalent saved addresses, while retaining
        // non-default ports and the case-sensitive reverse proxy path.
        url.scheme = scheme
        url.host = host
        if url.port == (scheme == "https" ? 443 : 80) { url.port = nil }
        guard let addressURL = url.url else { throw PadError.address }
        return addressURL
    }

    init(address: String, key: String, allowInvalidCertificate: Bool = false,
         configuration: URLSessionConfiguration = .ephemeral) throws {
        base = try Self.serverURL(address)
        secret = SymmetricKey(data: try Self.decodeKey(key.trimmingCharacters(in: .whitespacesAndNewlines)))
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 45
        let exception = ServerTrustException(base: base, enabled: allowInvalidCertificate)
        self.allowInvalidCertificate = exception != nil
        session = URLSession(configuration: configuration, delegate: SessionDelegate(exception: exception), delegateQueue: nil)
    }

    static func decodeKey(_ hex: String) throws -> Data {
        guard hex.utf8.count == 64, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw PadError.key
        }
        return try Data(stride(from: 0, to: 64, by: 2).map { index -> UInt8 in
            guard let byte = UInt8(hex.dropFirst(index).prefix(2), radix: 16) else { throw PadError.key }
            return byte
        })
    }

    deinit { close() }
    func close() { session.invalidateAndCancel() }

    func webSocket(path: String, queryItems: [URLQueryItem]) throws -> URLSessionWebSocketTask {
        session.webSocketTask(with: try socketURL(path: path, queryItems: queryItems))
    }

    func socketURL(path: String, queryItems: [URLQueryItem]) throws -> URL {
        let url = base.appendingPathComponent(path)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PadError.address
        }
        components.scheme = base.scheme == "https" ? "wss" : "ws"
        components.queryItems = queryItems
        guard let socket = components.url else { throw PadError.address }
        return socket
    }

    private func post(_ path: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw PadError.response }
        switch http.statusCode {
        case 200: break
        case 300..<400: throw PadError.redirect
        case 401, 403: throw PadError.authentication
        default: throw PadError.http(http.statusCode)
        }
    }

    private func decode<T: Decodable>(_ data: Data, as: T.Type) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw PadError.response }
    }

    // Each request consumes its own one-time challenge, including simultaneous transfers and polls.
    private func prepare(_ path: String, body: [String: Any]) async throws -> (URLRequest, String, SymmetricKey) {
        try Task.checkCancellation()
        let (offer, response) = try await session.data(for: post("v1/challenge"))
        try check(response)
        guard let challenge = try decode(offer, as: [String: String].self)["challenge"],
              challenge.utf8.count == 64, challenge.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw PadError.response }
        func derive(_ direction: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: secret, salt: Data(challenge.utf8),
                info: Data("api-ssh/v1/\(direction)".utf8), outputByteCount: 32)
        }
        let plain = try JSONSerialization.data(withJSONObject: body)
        let box = try AES.GCM.seal(plain, using: derive("request"))
        let envelope = Envelope(challenge: challenge, iv: Data(box.nonce), data: box.ciphertext + box.tag)
        var request = post(path)
        request.httpBody = try JSONEncoder().encode(envelope)
        try Task.checkCancellation()
        return (request, challenge, derive("response"))
    }

    func call<T: Decodable>(_ operation: [String: Any], as: T.Type) async throws -> T {
        let (request, challenge, key) = try await prepare("v1/call", body: operation)
        let (data, response) = try await session.data(for: request)
        try check(response)
        let envelope = try decode(data, as: Envelope.self)
        let plain = try envelope.open(challenge: challenge, key: key)
        let reply = try decode(plain, as: Reply<T>.self)
        if let error = reply.error { throw PadError.remote(error) }
        guard let result = reply.ok else { throw PadError.response }
        return result
    }

    func execute(_ operation: [String: Any]) async throws {
        _ = try await call(operation, as: Acknowledgement.self)
    }

    func diagnose(_ turns: [ChatTurn], update: @MainActor (ChatEvent) -> Void) async throws -> String {
        let context = try ChatTurn.context(turns)
        var (request, challenge, key) = try await prepare("v1/playground", body: [
            "desktop_diagnostics": true, "summarize": false,
            "messages": context.map { ["role": $0.role.rawValue, "text": $0.text] }
        ])
        request.timeoutInterval = 120
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        try check(response)
        var sequence: UInt64 = 0
        var result: String?
        for try await line in stream.lines where !line.isEmpty {
            try Task.checkCancellation()
            guard result == nil else { throw PadError.response }
            let envelope = try decode(Data(line.utf8), as: Envelope.self)
            let plain = try envelope.open(challenge: challenge, key: key, sequence: sequence)
            sequence += 1
            let event = try decode(plain, as: ChatEvent.self)
            switch event.type {
            case "error": throw PadError.remote(event.message ?? "模型调用失败。")
            case "done":
                guard let text = event.text, !text.isEmpty else { throw PadError.response }
                result = text
            case "delta", "tool", "begin": await update(event)
            default: break
            }
        }
        try Task.checkCancellation()
        guard let result else { throw PadError.remote("回复中断，请重试。") }
        return result
    }
}
