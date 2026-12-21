import CryptoKit
import Foundation

/// One SMB/WebDAV library registered on the hub server. Passwords never leave
/// the server; `hasPassword` only tells the UI whether one is stored.
struct ExternalSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    /// Wire name is `protocol`; the Swift property avoids the keyword.
    var protocolName: String
    var url: String
    var root: String
    var username: String
    var hasPassword: Bool
    var createdAt: Int
    var updatedAt: Int

    enum CodingKeys: String, CodingKey {
        case id, name, url, root, username
        case protocolName = "protocol"
        case hasPassword = "has_password"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var protocolTitle: String { ExternalProtocol(rawValue: protocolName.lowercased())?.title ?? protocolName }
    var displayAddress: String { root.isEmpty ? url : url + " / " + root }
}

/// The two protocols the gateway understands. Used by the picker in the
/// management UI; the wire model keeps a plain string for forward compatibility.
enum ExternalProtocol: String, CaseIterable, Identifiable, Sendable {
    case webdav
    case smb

    var id: String { rawValue }
    var title: String { self == .smb ? "SMB" : "WebDAV" }
    var urlPlaceholder: String {
        self == .smb ? "smb://nas.local/share" : "https://nas.example.com/dav"
    }
    var hint: String {
        self == .smb
            ? "SMB 2/3 地址形如 smb://nas.local/share，子目录写在「根目录」。支持用户名/密码或来宾。"
            : "WebDAV 地址形如 https://nas.example.com/dav，支持 Basic 认证或无认证。"
    }
}

/// Encrypted `external` operation payload. Nil fields are omitted so the
/// server keeps the stored value on update; an empty password or root is a
/// real value that clears the stored data as documented.
struct ExternalRequest: Encodable, Sendable {
    let action: String
    var id: String? = nil
    var name: String? = nil
    var protocolName: String? = nil
    var url: String? = nil
    var root: String? = nil
    var username: String? = nil
    var password: String? = nil
    var path: String? = nil
    var after: String? = nil
    var limit: Int? = nil
    var offset: Int64? = nil

    enum CodingKeys: String, CodingKey {
        case action, id, name, url, root, username, password, path, after, limit, offset
        case protocolName = "protocol"
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(action, forKey: .action)
        if let id { try box.encode(id, forKey: .id) }
        if let name { try box.encode(name, forKey: .name) }
        if let protocolName { try box.encode(protocolName, forKey: .protocolName) }
        if let url { try box.encode(url, forKey: .url) }
        if let root { try box.encode(root, forKey: .root) }
        if let username { try box.encode(username, forKey: .username) }
        if let password { try box.encode(password, forKey: .password) }
        if let path { try box.encode(path, forKey: .path) }
        if let after { try box.encode(after, forKey: .after) }
        if let limit { try box.encode(limit, forKey: .limit) }
        if let offset { try box.encode(offset, forKey: .offset) }
    }
}

struct ExternalSourcesReply: Decodable, Sendable { let sources: [ExternalSource] }
struct ExternalSourceReply: Decodable, Sendable { let source: ExternalSource }
struct ExternalDeletedReply: Decodable, Sendable { let deleted: Bool }
struct ExternalStatReply: Decodable, Sendable {
    let total: Int64
    let modified: Int64?
    let version: String
}
struct ExternalReadReply: Decodable, Sendable {
    let data: Data
    let offset: Int64
    let bytes: Int
    let total: Int64
    let version: String
}

/// Stable client-side identifiers for an external source. The hub namespace
/// (server address + movie folder) scopes the source to the server connection,
/// exactly like a local library; the origin replaces `Connection.originID` in
/// path-based sync keys so external progress stays tied to this source.
enum ExternalIdentity {
    static func namespace(hubNamespace: String, sourceID: String) -> String {
        SHA256.hash(data: Data("external\n\(hubNamespace)\n\(sourceID)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func originID(canonicalOrigin: String, sourceID: String) -> String {
        SHA256.hash(data: Data("external\n\(canonicalOrigin)\n\(sourceID)".utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

enum ExternalSupport {
    static let unsupportedMessage = "当前服务端不支持 SMB/WebDAV 片库，请升级服务端"
    static let maxReadBytes = 8 * 1024 * 1024
    static let readChunkBytes = 4 * 1024 * 1024

    /// A server built before the external gateway rejects `{"op":"external"}`
    /// with `请求格式无效` (or lacks the endpoint entirely).
    static func isUnsupportedServer(_ error: Error) -> Bool {
        let message = error.localizedDescription
        return message.contains("请求格式无效") || message.contains("找不到服务接口")
    }

    static func message(for error: Error) -> String {
        isUnsupportedServer(error) ? unsupportedMessage : error.localizedDescription
    }
}

extension TVServer {
    var isExternalScoped: Bool { externalSourceID != nil }

    /// Management calls are only valid on the unscoped hub client.
    private func requireHub() throws {
        guard externalSourceID == nil else {
            throw ServerError("当前客户端只能读取这一个外部片库。")
        }
    }

    func externalSources() async throws -> [ExternalSource] {
        try requireHub()
        let reply: ExternalSourcesReply = try await external(ExternalRequest(action: "list_sources"))
        return reply.sources
    }

    /// Creates a source when `id` is nil, otherwise updates it. Passing `nil`
    /// for `root`, `username` or `password` keeps the stored value; an empty
    /// string clears it. The UI always sends the current root/username text.
    func saveExternalSource(id: String? = nil, name: String, protocolName: String, url: String,
                            root: String? = nil, username: String? = nil,
                            password: String? = nil) async throws -> ExternalSource {
        try requireHub()
        var request = ExternalRequest(action: "save_source")
        request.id = id
        request.name = name
        request.protocolName = protocolName
        request.url = url
        request.root = root
        request.username = username
        request.password = password
        let reply: ExternalSourceReply = try await external(request)
        return reply.source
    }

    func deleteExternalSource(id: String) async throws {
        try requireHub()
        var request = ExternalRequest(action: "delete_source")
        request.id = id
        let reply: ExternalDeletedReply = try await external(request)
        guard reply.deleted else { throw ServerError("外部片库删除失败，请刷新后重试。") }
    }
}
