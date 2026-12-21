import CryptoKit
import Foundation
import Security

struct ServerError: LocalizedError {
    let message: String
    let retryable: Bool

    init(_ message: String, retryable: Bool = false) {
        self.message = message
        self.retryable = retryable
    }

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
    var data: String? = nil
    var request: OperationRequest? = nil
}

/// The encrypted `request` object differs per operation. Both variants encode
/// as one JSON object so the wire format stays `{"op": …, "request": {…}}`.
private enum OperationRequest: Encodable {
    case cinema(CinemaRequest)
    case external(ExternalRequest)

    func encode(to encoder: Encoder) throws {
        switch self {
        case .cinema(let request): try request.encode(to: encoder)
        case .external(let request): try request.encode(to: encoder)
        }
    }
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
private struct Stored: Decodable { let bytes: Int }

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
    /// Set for a client scoped to one SMB/WebDAV source on the hub server.
    /// Directory/file operations then go through the encrypted `external`
    /// gateway instead of the server workspace API.
    nonisolated let externalSourceID: String?
    private var preparedCacheDirectories = Set<String>()

    init(endpoint: URL, key: String, certificateSHA256: Data? = nil,
         configuration: URLSessionConfiguration = .ephemeral,
         externalSourceID: String? = nil) throws {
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
        self.externalSourceID = externalSourceID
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
        if let sourceID = externalSourceID {
            var request = ExternalRequest(action: "page")
            request.id = sourceID
            request.path = path.isEmpty ? "." : path
            request.after = after
            let reply: FilePage = try await external(request)
            return reply
        }
        return try await call(Command(op: "page", path: path.isEmpty ? "." : path, after: after, hide_hidden: true))
    }

    func thumbnail(path: String) async throws -> Data {
        if let sourceID = externalSourceID {
            var request = ExternalRequest(action: "read")
            request.id = sourceID
            request.path = path
            request.offset = 0
            request.limit = ExternalSupport.maxReadBytes
            let reply: ExternalReadReply = try await external(request)
            guard reply.offset == 0, reply.bytes == reply.data.count else {
                throw ServerError("外部片库返回的图片数据不完整，请重试。")
            }
            return reply.data
        }
        let reply: Attachment = try await call(Command(op: "thumbnail", path: path))
        return reply.data
    }

    func smallFile(path: String, limit: Int) async throws -> Data {
        if let sourceID = externalSourceID {
            let tooLarge = ServerError("文件过大，已跳过下载。")
            guard limit > 0 else { throw tooLarge }
            var request = ExternalRequest(action: "read")
            request.id = sourceID
            request.path = path
            request.offset = 0
            request.limit = min(limit, ExternalSupport.maxReadBytes)
            let reply: ExternalReadReply = try await external(request)
            guard reply.total <= Int64(limit) else { throw tooLarge }
            guard reply.offset == 0, reply.bytes == reply.data.count,
                  reply.data.count == Int(reply.total) else {
                throw ServerError("外部片库返回的文件数据不完整，请重试。")
            }
            return reply.data
        }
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

    /// Saves a small file into the hidden client cache on the server. Existing
    /// files are left untouched, so concurrent devices can race safely.
    func cacheFile(_ data: Data, at path: String, limit: Int) async -> Bool {
        guard externalSourceID == nil else { return false }
        let directory = (path as NSString).deletingLastPathComponent
        guard data.count <= limit,
              directory == PosterCache.directory || directory == SubtitleCache.directory else { return false }
        if !preparedCacheDirectories.contains(directory) {
            let parent = (directory as NSString).deletingLastPathComponent
            if !parent.isEmpty {
                let _: Bool? = try? await call(Command(op: "mkdir", path: parent))
            }
            let _: Bool? = try? await call(Command(op: "mkdir", path: directory))
            preparedCacheDirectories.insert(directory)
        }
        let stored: Stored? = try? await call(
            Command(op: "upload", path: path, data: data.base64EncodedString())
        )
        return stored?.bytes == data.count
    }

    /// Saves a TMDB image into the hidden cache folder in the server workspace.
    func cacheArtwork(_ data: Data, for remote: URL) async -> Bool {
        guard externalSourceID == nil else { return false }
        guard let path = PosterCache.path(for: remote) else { return false }
        return await cacheFile(data, at: path, limit: PosterCache.maxBytes)
    }

    func list(path: String) async throws -> [FileEntry] {
        // External sources have no server-side cache directory to list.
        guard externalSourceID == nil else { return [] }
        return try await call(Command(op: "list", path: path))
    }

    func cinema<Value: Decodable>(_ request: CinemaRequest) async throws -> Value {
        try await call(Command(op: "cinema", request: .cinema(request)))
    }

    /// Runs one encrypted external-gateway operation. Cinema helpers live in
    /// CinemaClient.swift; external management helpers live in ExternalClient.swift.
    func external<Value: Decodable>(_ request: ExternalRequest) async throws -> Value {
        try await call(Command(op: "external", request: .external(request)))
    }

    func stream(path: String) async throws -> any MovieStream {
        if let sourceID = externalSourceID {
            var request = ExternalRequest(action: "stat")
            request.id = sourceID
            request.path = path
            let stat: ExternalStatReply = try await external(request)
            guard stat.total > 0 else { throw ServerError("视频文件为空，无法播放。") }
            return ExternalMovieStream(server: self, sourceID: sourceID, path: path,
                                       total: stat.total, version: stat.version, meter: NetworkMeter())
        }
        let file = try await open(path: path, stream: true)
        guard file.total > 0 else { throw ServerError("视频文件为空，无法播放。") }
        return file
    }

    private func open(path: String, stream: Bool) async throws -> RemoteFile {
        let transfer = Transfer(server: self, file: .init(path: path, stream: stream))
        let probe = try await transfer.fetch(offset: 0, probe: true)
        return RemoteFile(transfer: transfer, total: probe.total, version: probe.version, video: probe.video,
                          mediaInfo: probe.mediaInfo, meter: NetworkMeter())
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
        var video: VideoStreamInfo?
        if response.value(forHTTPHeaderField: "X-Video-Hls") == "1",
           let duration = response.value(forHTTPHeaderField: "X-Video-Duration-Ms").flatMap({ Int($0) }),
           let width = response.value(forHTTPHeaderField: "X-Video-Width").flatMap({ Int($0) }),
           let height = response.value(forHTTPHeaderField: "X-Video-Height").flatMap({ Int($0) }),
           duration > 0, duration <= 7 * 24 * 3600 * 1000,
           width > 0, height > 0, Int64(width) * Int64(height) <= 33_554_432 {
            video = VideoStreamInfo(durationMs: duration, width: width, height: height)
        }
        return Block(total: total, version: version, data: data, video: video,
                     mediaInfo: PlaybackMediaInfo(response: response))
    }

    fileprivate func segment(token: String, height: Int, index: Int) async throws -> Block? {
        let (data, response) = try await post("data", headers: [
            "Authorization": "Bearer \(token)",
            "X-Offset": "0",
            "X-Video-Height": String(height),
            "X-Video-Segment": String(index),
        ])
        if response.statusCode == 401 { return nil }
        guard let total = response.value(forHTTPHeaderField: "X-Total").flatMap({ Int64($0) }), total >= 0,
              let version = response.value(forHTTPHeaderField: "X-Version"), !version.isEmpty,
              response.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("video/mp2t") == true,
              !data.isEmpty, data.count <= 12 * 1024 * 1024 else {
            throw ServerError("视频分段无效，请检查服务端转码。")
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
        if headers["X-Video-Segment"] != nil { request.timeoutInterval = 35 }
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
            case 422: throw ServerError("服务器无法转码此视频，请检查文件或服务端的 FFmpeg。")
            case 429: throw ServerError("服务器繁忙，请稍后再试。", retryable: true)
            case 503: throw ServerError("服务器转码繁忙，请稍后重试。", retryable: true)
            case 504: throw ServerError("服务器转码超时，请稍后重试。", retryable: true)
            case 500..<600: throw ServerError("服务器请求失败（HTTP \(http.statusCode)）。", retryable: true)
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
            case .timedOut: throw ServerError("连接超时，请检查网络后重试。", retryable: true)
            default: throw ServerError("无法连接服务器，请检查网络和服务器地址。", retryable: true)
            }
        }
    }
}

private struct Block: Sendable {
    let total: Int64
    let version: String
    let data: Data
    let video: VideoStreamInfo?
    let mediaInfo: PlaybackMediaInfo?

    init(total: Int64, version: String, data: Data, video: VideoStreamInfo? = nil,
         mediaInfo: PlaybackMediaInfo? = nil) {
        self.total = total
        self.version = version
        self.data = data
        self.video = video
        self.mediaInfo = mediaInfo
    }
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

    private func authorized() async throws -> (token: String, ticket: Task<String, Error>) {
        let current = ticket ?? Task { try await server.authorize(file) }
        ticket = current
        do {
            return (try await current.value, current)
        } catch {
            if current == ticket { ticket = nil }
            throw error
        }
    }

    func fetch(offset: Int64, probe: Bool) async throws -> Block {
        for _ in 0..<2 {
            try Task.checkCancellation()
            let (token, current) = try await authorized()
            if let block = try await server.download(token: token, offset: offset, probe: probe) {
                return block
            }
            if current == ticket { ticket = nil }
        }
        throw ServerError.unauthorized
    }

    func fetchSegment(height: Int, index: Int) async throws -> Block {
        for _ in 0..<2 {
            try Task.checkCancellation()
            let (token, current) = try await authorized()
            if let block = try await server.segment(token: token, height: height, index: index) {
                return block
            }
            if current == ticket { ticket = nil }
        }
        throw ServerError.unauthorized
    }
}

private struct RemoteVideoSegments: VideoSegmentSource {
    let transfer: Transfer
    let total: Int64
    let version: String
    let videoInfo: VideoStreamInfo
    let meter: NetworkMeter

    func segment(height: Int, index: Int) async throws -> Data {
        let block = try await transfer.fetchSegment(height: height, index: index)
        guard block.total == total, block.version == version else {
            throw ServerError("文件已更改，请重新打开。")
        }
        await meter.record(bytes: block.data.count)
        return block.data
    }
}

private struct RemoteFile: MovieStream {
    let transfer: Transfer
    let total: Int64
    let version: String
    let video: VideoStreamInfo?
    let mediaInfo: PlaybackMediaInfo?
    let meter: NetworkMeter

    var networkMeter: NetworkMeter? { meter }

    var videoSegments: (any VideoSegmentSource)? {
        video.map {
            RemoteVideoSegments(transfer: transfer, total: total, version: version, videoInfo: $0, meter: meter)
        }
    }

    func read(offset: Int64) async throws -> Data {
        guard (0...total).contains(offset) else { throw ServerError("读取位置超出文件范围。") }
        if offset == total { return Data() }
        let block = try await transfer.fetch(offset: offset, probe: false)
        guard block.total == total, block.version == version else {
            throw ServerError("文件已更改，请重新打开。")
        }
        await meter.record(bytes: block.data.count)
        return block.data
    }
}

/// Read-only stream for a file on an SMB/WebDAV source. Bytes are fetched via
/// the encrypted external `read` operation in 4 MiB chunks; there is no
/// server-side HLS transcoding for external sources, so `videoSegments` and
/// `mediaInfo` stay nil and the normal system/local decoder paths are used.
private struct ExternalMovieStream: MovieStream {
    let server: TVServer
    let sourceID: String
    let path: String
    let total: Int64
    let version: String
    let meter: NetworkMeter

    var networkMeter: NetworkMeter? { meter }

    func read(offset: Int64) async throws -> Data {
        guard (0...total).contains(offset) else { throw ServerError("读取位置超出文件范围。") }
        if offset == total { return Data() }
        let expected = Int(min(Int64(ExternalSupport.readChunkBytes), total - offset))
        var request = ExternalRequest(action: "read")
        request.id = sourceID
        request.path = path
        request.offset = offset
        request.limit = expected
        let reply: ExternalReadReply = try await server.external(request)
        guard reply.offset == offset else {
            throw ServerError("外部片库返回的读取位置无效，请重新打开文件。")
        }
        guard reply.total == total, reply.version == version else {
            throw ServerError("文件已更改，请重新打开。")
        }
        guard reply.bytes == reply.data.count, reply.data.count == expected else {
            throw ServerError("文件分块不完整，请重新打开文件。")
        }
        await meter.record(bytes: reply.data.count)
        return reply.data
    }
}
