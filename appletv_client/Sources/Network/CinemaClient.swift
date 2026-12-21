import Foundation
import Security

/// Wire types for the encrypted cinema coordination API. The server contract is
/// documented in docs/cinema-sync.md; field names are snake_case on the wire.
enum CinemaValue: Encodable {
    case flag(Bool)
    case number(Double)

    func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .flag(let value): try box.encode(value)
        case .number(let value): try box.encode(value)
        }
    }
}

struct CinemaRequest: Encodable {
    let action: String
    var token: String? = nil
    var id: String? = nil
    var name: String? = nil
    var pin: String? = nil
    var color: String? = nil
    var deviceId: String? = nil
    var device: CinemaDeviceInfo? = nil
    var since: Int? = nil
    var state: CinemaPlaybackState? = nil
    var entries: [CinemaProgressUpdate]? = nil
    var kind: String? = nil
    var key: String? = nil
    var value: CinemaValue? = nil
    var item: CinemaItem? = nil
    var command: String? = nil
    var title: String? = nil
    var serverId: String? = nil
    var path: String? = nil
    var ids: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case action, token, id, name, pin, color, device, since, state, entries
        case deviceId = "device_id"
        case kind, key, value, item, command, title, path, ids
        case serverId = "server_id"
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(action, forKey: .action)
        if let token { try box.encode(token, forKey: .token) }
        if let id { try box.encode(id, forKey: .id) }
        if let name { try box.encode(name, forKey: .name) }
        if let pin { try box.encode(pin, forKey: .pin) }
        if let color { try box.encode(color, forKey: .color) }
        if let deviceId { try box.encode(deviceId, forKey: .deviceId) }
        if let device { try box.encode(device, forKey: .device) }
        if let since { try box.encode(since, forKey: .since) }
        if let state {
            try box.encode(state, forKey: .state)
        } else if action == "heartbeat" {
            // The server preserves the previous snapshot when the field is
            // omitted and clears it on an explicit null. Closing the player
            // must clear "now playing" on the phone.
            try box.encodeNil(forKey: .state)
        }
        if let entries { try box.encode(entries, forKey: .entries) }
        if let kind { try box.encode(kind, forKey: .kind) }
        if let key { try box.encode(key, forKey: .key) }
        if let value { try box.encode(value, forKey: .value) }
        if let item { try box.encode(item, forKey: .item) }
        if let command { try box.encode(command, forKey: .command) }
        if let title { try box.encode(title, forKey: .title) }
        if let serverId { try box.encode(serverId, forKey: .serverId) }
        if let path { try box.encode(path, forKey: .path) }
        if let ids { try box.encode(ids, forKey: .ids) }
    }
}

struct CinemaProfile: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var color: String
    var hasPin: Bool
    var createdAt: Int
    var updatedAt: Int
    var initials: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(1)).uppercased()
    }

    enum CodingKeys: String, CodingKey {
        case id, name, color
        case hasPin = "has_pin"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct CinemaDeviceInfo: Codable, Sendable {
    let id: String
    let name: String
    let kind: String
}

struct CinemaPlaybackState: Codable, Hashable, Sendable {
    var key: String
    var title: String
    var serverId: String
    var path: String
    var time: Double
    var duration: Double
    var playing: Bool

    enum CodingKeys: String, CodingKey {
        case key, title, path, time, duration, playing
        case serverId = "server_id"
    }
}

struct CinemaDevice: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var kind: String
    var lastSeen: Int
    var online: Bool
    var state: CinemaPlaybackState?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, online, state
        case lastSeen = "last_seen"
    }

    var isRemoteTarget: Bool { kind == "tv" || kind == "mac" }
}

struct CinemaItem: Codable, Hashable, Sendable {
    var title: String?
    var year: Int?
    var season: Int?
    var episode: Int?
    var serverId: String?
    var path: String?

    enum CodingKeys: String, CodingKey {
        case title, year, season, episode, path
        case serverId = "server_id"
    }
}

struct CinemaProgressUpdate: Encodable, Sendable {
    var key: String
    var time: Double
    var duration: Double
    var completed: Bool?
    var remove: Bool?
    var title: String?
    var serverId: String?
    var path: String?
    var year: Int?
    var season: Int?
    var episode: Int?

    enum CodingKeys: String, CodingKey {
        case key, time, duration, completed, remove, title, path, year, season, episode
        case serverId = "server_id"
    }
}

struct CinemaProgressRow: Codable, Identifiable, Hashable, Sendable {
    var key: String
    var time: Double
    var duration: Double
    var completed: Bool
    var serverId: String?
    var path: String?
    var title: String?
    var year: Int?
    var season: Int?
    var episode: Int?
    var updatedAt: Int
    var removed: Bool
    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, time, duration, completed, title, path, year, season, episode, removed
        case serverId = "server_id"
        case updatedAt = "updated_at"
    }

    var item: CinemaItem {
        CinemaItem(title: title, year: year, season: season, episode: episode,
                   serverId: serverId, path: path)
    }
}

struct CinemaListRow: Codable, Identifiable, Hashable, Sendable {
    var key: String
    var kind: String
    var removed: Bool
    var updatedAt: Int
    var item: CinemaItem?
    var id: String { kind + "\u{0}" + key }

    enum CodingKeys: String, CodingKey {
        case key, kind, removed, item
        case updatedAt = "updated_at"
    }
}

struct CinemaCommand: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let action: String
    let value: Double?
    let key: String?
    let title: String?
    let serverId: String?
    let path: String?
    let createdAt: Int
    let expiresAt: Int

    enum CodingKeys: String, CodingKey {
        case id, action, value, key, title, path
        case serverId = "server_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

struct CinemaProfilesReply: Decodable { let profiles: [CinemaProfile] }
struct CinemaAuthReply: Decodable {
    let profile: CinemaProfile
    let token: String
    let revision: Int
}
struct CinemaProfileReply: Decodable { let profile: CinemaProfile }
struct CinemaDeletedReply: Decodable { let deleted: Bool }
struct CinemaSyncReply: Decodable {
    let profile: CinemaProfile?
    let revision: Int
    let reset: Bool
    let progress: [CinemaProgressRow]
    let lists: [CinemaListRow]
}
struct CinemaMutationReply: Decodable {
    let revision: Int
    let progress: [CinemaProgressRow]?
    let lists: [CinemaListRow]?
    let list: CinemaListRow?
}
struct CinemaHeartbeatReply: Decodable {
    let revision: Int
    let commands: [CinemaCommand]
    let serverTime: Int
    enum CodingKeys: String, CodingKey {
        case revision, commands
        case serverTime = "server_time"
    }
}
struct CinemaDevicesReply: Decodable {
    let devices: [CinemaDevice]
    let serverTime: Int
    enum CodingKeys: String, CodingKey {
        case devices
        case serverTime = "server_time"
    }
}
struct CinemaCommandReply: Decodable { let command: CinemaCommand }
struct CinemaAckReply: Decodable { let acked: Int }
struct CinemaRemovedReply: Decodable { let removed: Bool }

/// Only the cinema profile token is kept in the system keychain. The server
/// connection key remains in ConnectionVault and is never duplicated here.
enum CinemaVault {
    private struct Saved: Codable {
        let profileId: String
        let token: String
    }

    private static let service = "com.xingxun.cinema.profile"

    private static func query(namespace: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "profile." + namespace]
    }

    static func load(namespace: String) -> (profileId: String, token: String)? {
        var request = query(namespace: namespace)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              !saved.profileId.isEmpty, !saved.token.isEmpty else { return nil }
        return (saved.profileId, saved.token)
    }

    static func save(profileId: String, token: String, namespace: String) {
        guard let data = try? JSONEncoder().encode(Saved(profileId: profileId, token: token)) else { return }
        let changes: [String: Any] = [kSecValueData as String: data]
        let base = query(namespace: namespace)
        var status = SecItemUpdate(base as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(base.merging(changes) { _, new in new } as CFDictionary, nil)
        }
        _ = status
    }

    static func remove(namespace: String) {
        SecItemDelete(query(namespace: namespace) as CFDictionary)
    }
}

extension TVServer {
    func cinemaProfileList() async throws -> [CinemaProfile] {
        let reply: CinemaProfilesReply = try await cinema(CinemaRequest(action: "list_profiles"))
        return reply.profiles
    }

    func cinemaUnlock(id: String, pin: String?) async throws -> CinemaAuthReply {
        var request = CinemaRequest(action: "unlock_profile")
        request.id = id
        request.pin = pin
        return try await cinema(request)
    }

    func cinemaCreate(name: String, pin: String?) async throws -> CinemaAuthReply {
        var request = CinemaRequest(action: "create_profile")
        request.name = name
        request.pin = pin
        return try await cinema(request)
    }

    func cinemaSync(token: String, device: CinemaDeviceInfo, since: Int?) async throws -> CinemaSyncReply {
        var request = CinemaRequest(action: "sync")
        request.token = token
        request.device = device
        request.since = since
        return try await cinema(request)
    }

    func cinemaProgress(token: String, deviceId: String, entries: [CinemaProgressUpdate]) async throws -> CinemaMutationReply {
        var request = CinemaRequest(action: "update_progress")
        request.token = token
        request.deviceId = deviceId
        request.entries = entries
        return try await cinema(request)
    }

    func cinemaSetList(token: String, deviceId: String, kind: String, key: String,
                       value: Bool, item: CinemaItem?) async throws -> CinemaMutationReply {
        var request = CinemaRequest(action: "set_list")
        request.token = token
        request.deviceId = deviceId
        request.kind = kind
        request.key = key
        request.value = .flag(value)
        request.item = item
        return try await cinema(request)
    }

    func cinemaHeartbeat(token: String, device: CinemaDeviceInfo, state: CinemaPlaybackState?) async throws -> CinemaHeartbeatReply {
        var request = CinemaRequest(action: "heartbeat")
        request.token = token
        request.device = device
        request.state = state
        return try await cinema(request)
    }

    func cinemaDevices(token: String) async throws -> [CinemaDevice] {
        var request = CinemaRequest(action: "devices")
        request.token = token
        let reply: CinemaDevicesReply = try await cinema(request)
        return reply.devices
    }

    func cinemaCommand(token: String, deviceId: String, command: String, value: Double?,
                       key: String?, title: String?, serverId: String?, path: String?) async throws -> CinemaCommand {
        var request = CinemaRequest(action: "command")
        request.token = token
        request.deviceId = deviceId
        request.command = command
        request.value = value.map(CinemaValue.number)
        request.key = key
        request.title = title
        request.serverId = serverId
        request.path = path
        let reply: CinemaCommandReply = try await cinema(request)
        return reply.command
    }

    func cinemaAck(token: String, deviceId: String, ids: [String]) async throws -> Int {
        var request = CinemaRequest(action: "ack")
        request.token = token
        request.deviceId = deviceId
        request.ids = ids
        let reply: CinemaAckReply = try await cinema(request)
        return reply.acked
    }
}
