import CryptoKit
import Foundation
import Security

private struct ServerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let invalidResponse = ServerError("服务器返回的数据无效，请检查服务地址和版本。")
    static let unauthorized = ServerError("认证失败，请检查服务器地址和连接密钥。")
}

private struct Command: Encodable {
    struct Download: Encodable {
        let direction = "download"
        let path: String
        let stream: Bool
    }

    let op: String
    var path: String? = nil
    var after: String? = nil
    var hide_hidden: Bool? = nil
    var file: Download? = nil
}

private struct Envelope: Codable {
    let challenge: String
    let iv: Data
    let data: Data
}

private struct Reply<Value: Decodable>: Decodable {
    let ok: Value?
    let error: String?
}

private struct Attachment: Decodable { let data: Data }

private let blockSize = 4 * 1024 * 1024

struct ServerCertificatePin: Sendable {
    private let host: String
    private let port: Int
    private let digest: Data

    init(endpoint: URL, digest: Data) throws {
        guard endpoint.scheme?.lowercased() == "https", let host = endpoint.host, !host.isEmpty,
              digest.count == SHA256.byteCount else {
            throw ServerError("请为 HTTPS 服务器提供有效的 SHA-256 证书指纹。")
        }
        self.host = host.lowercased()
        self.port = endpoint.port ?? 443
        self.digest = digest
    }

    func matches(host: String, port: Int, certificateDER: Data) -> Bool {
        host.lowercased() == self.host && port == self.port && SHA256.hash(data: certificateDER) == digest
    }
}

private final class ServerSessionDelegate: NSObject, URLSessionTaskDelegate {
    private let pin: ServerCertificatePin?

    init(pin: ServerCertificatePin?) { self.pin = pin }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard let pin, space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              pin.matches(host: space.host, port: space.port, certificateDER: SecCertificateCopyData(leaf) as Data) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor TVServer: LibrarySource {
    private let baseURL: URL
    private let secret: SymmetricKey
    private let session: URLSession
    private let pinned: Bool

    init(endpoint: URL, key: String, certificateSHA256: Data? = nil,
         configuration: URLSessionConfiguration = .ephemeral) throws {
        guard let url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true else {
            throw ServerError("请输入完整的服务器地址，不要包含账号、密码、查询参数或片段。")
        }
        let local = ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)
        let scheme = url.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && local) else {
            throw ServerError("请使用 HTTPS 地址，HTTP 仅限本机调试。")
        }
        let hex = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bytes = Connection.decodeHex256(hex) else {
            throw ServerError("连接密钥必须是 64 位十六进制字符。")
        }
        secret = SymmetricKey(data: bytes)
        baseURL = endpoint.appendingPathComponent("v1")
        pinned = certificateSHA256 != nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        let pin = try certificateSHA256.map { try ServerCertificatePin(endpoint: endpoint, digest: $0) }
        session = URLSession(configuration: configuration, delegate: ServerSessionDelegate(pin: pin), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func page(path: String, after: String?) async throws -> FilePage {
        try await call(Command(op: "page", path: path.isEmpty ? "." : path, after: after, hide_hidden: true))
    }

    func thumbnail(path: String) async throws -> Data {
        let reply: Attachment = try await call(Command(op: "thumbnail", path: path))
        return reply.data
    }

    func smallFile(path: String, limit: Int) async throws -> Data {
        // A library scan can read thousands of NFO files. Use the bounded
        // encrypted read operation so these don't exhaust transfer tickets.
        let tooLarge = ServerError("文件过大，已跳过下载。")
        if limit <= blockSize {
            let reply: Attachment = try await call(Command(op: "read", path: path))
            guard reply.data.count <= limit else { throw tooLarge }
            return reply.data
        }
        let file = try await open(path: path, stream: false)
        guard file.total <= limit else { throw tooLarge }
        var bytes = Data()
        while bytes.count < file.total {
            bytes.append(try await file.read(offset: Int64(bytes.count)))
        }
        return bytes
    }

    func stream(path: String) async throws -> any MovieStream {
        let file = try await open(path: path, stream: true)
        guard file.total > 0 else { throw ServerError("视频文件为空，无法播放。") }
        return file
    }

    private func open(path: String, stream: Bool) async throws -> RemoteFile {
        let transfer = Transfer(server: self, file: .init(path: path, stream: stream))
        let probe = try await transfer.fetch(offset: 0, probe: true)
        return RemoteFile(transfer: transfer, total: probe.total, version: probe.version)
    }

    private func derive(_ challenge: String, _ direction: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: secret, salt: Data(challenge.utf8),
            info: Data("api-ssh/v1/\(direction)".utf8), outputByteCount: 32
        )
    }

    private func call<Value: Decodable>(_ command: Command) async throws -> Value {
        let decoder = JSONDecoder()
        do {
            let offer = try await post("challenge")
            let challenge = try decoder.decode([String: String].self, from: offer.data)["challenge"]
            guard let challenge, challenge.utf8.count == 64, challenge.allSatisfy(\.isHexDigit) else {
                throw ServerError.invalidResponse
            }
            let encoder = JSONEncoder()
            let sealed = try AES.GCM.seal(encoder.encode(command), using: derive(challenge, "request"))
            let request = Envelope(
                challenge: challenge, iv: Data(sealed.nonce), data: sealed.ciphertext + sealed.tag
            )
            let response = try await post("call", body: encoder.encode(request))
            let reply = try decoder.decode(Envelope.self, from: response.data)
            guard reply.challenge == challenge, reply.iv.count == 12, reply.data.count >= 16 else {
                throw ServerError.invalidResponse
            }
            let box = try AES.GCM.SealedBox(combined: reply.iv + reply.data)
            let plain = try AES.GCM.open(box, using: derive(challenge, "response"))
            let result = try decoder.decode(Reply<Value>.self, from: plain)
            if let message = result.error { throw ServerError(message) }
            guard let value = result.ok else { throw ServerError.invalidResponse }
            return value
        } catch is CryptoKitError {
            throw ServerError("无法验证服务器回复，请检查连接密钥后重试。")
        } catch is DecodingError {
            throw ServerError.invalidResponse
        }
    }

    fileprivate func authorize(_ file: Command.Download) async throws -> String {
        struct Ticket: Decodable { let token: String }
        let ticket: Ticket = try await call(Command(op: "transfer", file: file))
        guard ticket.token.utf8.count == 64, ticket.token.allSatisfy(\.isHexDigit) else {
            throw ServerError.invalidResponse
        }
        return ticket.token
    }

    fileprivate func download(token: String, offset: Int64, probe: Bool) async throws -> Block? {
        var headers = ["Authorization": "Bearer \(token)", "X-Offset": String(offset)]
        if probe { headers["X-Probe"] = "1" }
        let (data, response) = try await post("data", headers: headers)
        if response.statusCode == 401 { return nil }
        guard let length = response.value(forHTTPHeaderField: "X-Total"),
              let total = Int64(length), total >= offset,
              let version = response.value(forHTTPHeaderField: "X-Version"), !version.isEmpty,
              data.count == (probe ? 0 : min(Int64(blockSize), total - offset)) else {
            throw ServerError("文件分块不完整，请重新打开文件。")
        }
        return Block(total: total, version: version, data: data)
    }

    private func post(
        _ route: String, body: Data? = nil, headers: [String: String] = [:]
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        try Task.checkCancellation()
        var request = URLRequest(url: baseURL.appendingPathComponent(route))
        request.httpMethod = "POST"
        request.httpBody = body
        request.allHTTPHeaderFields = headers
        request.setValue(route == "data" ? "application/octet-stream" : "application/json",
                         forHTTPHeaderField: "Content-Type")
        do {
            let (data, result) = try await session.data(for: request)
            guard let http = result as? HTTPURLResponse else { throw ServerError.invalidResponse }
            switch http.statusCode {
            case 200: return (data, http)
            case 300..<400: throw ServerError("服务器要求重定向，请直接填写最终的 HTTPS 地址。")
            case 401 where route == "data": return (data, http)
            case 401, 403: throw ServerError.unauthorized
            case 404: throw ServerError("找不到服务接口，请检查服务器地址和路径。")
            case 409 where data.starts(with: "偏移或大小超限".utf8):
                throw ServerError("服务器不支持播放此大小的文件，请升级服务端。")
            case 409: throw ServerError("无法读取文件，请检查文件是否仍然存在并可访问。")
            case 429: throw ServerError("服务器繁忙，请稍后再试。")
            default: throw ServerError("服务器请求失败（HTTP \(http.statusCode)）。")
            }
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            switch error.code {
            case .cancelled:
                throw pinned
                    ? ServerError("HTTPS 证书指纹不匹配，请核对服务器证书指纹后重试。")
                    : ServerError("连接已取消。")
            case .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed:
                throw ServerError("HTTPS 连接失败，请检查服务器证书和域名。")
            case .timedOut: throw ServerError("连接超时，请检查网络后重试。")
            default: throw ServerError("无法连接服务器，请检查网络和服务器地址。")
            }
        }
    }
}

private struct Block: Sendable {
    let total: Int64
    let version: String
    let data: Data
}

// Each encrypted ticket belongs to exactly one file. Concurrent seeks share
// one renewal, and a late 401 cannot invalidate a newer ticket.
private actor Transfer {
    let server: TVServer
    let file: Command.Download
    private var ticket: Task<String, Error>?

    init(server: TVServer, file: Command.Download) {
        self.server = server
        self.file = file
    }

    func fetch(offset: Int64, probe: Bool) async throws -> Block {
        for _ in 0..<2 {
            try Task.checkCancellation()
            let current = ticket ?? Task { try await server.authorize(file) }
            ticket = current
            let token: String
            do {
                token = try await current.value
            } catch {
                if current == ticket { ticket = nil }
                throw error
            }
            if let block = try await server.download(token: token, offset: offset, probe: probe) {
                return block
            }
            if current == ticket { ticket = nil }
        }
        throw ServerError.unauthorized
    }
}

private struct RemoteFile: MovieStream {
    let transfer: Transfer
    let total: Int64
    let version: String

    func read(offset: Int64) async throws -> Data {
        guard (0...total).contains(offset) else { throw ServerError("读取位置超出文件范围。") }
        if offset == total { return Data() }
        let block = try await transfer.fetch(offset: offset, probe: false)
        guard block.total == total, block.version == version else {
            throw ServerError("文件已更改，请重新打开。")
        }
        return block.data
    }
}
