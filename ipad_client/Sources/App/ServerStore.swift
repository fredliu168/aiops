import CryptoKit
import Foundation
import Security

struct SavedServer: Codable, Equatable, Identifiable {
    let address: String
    let name: String

    var id: String { address }
    var title: String { name.isEmpty ? address : name }
    var menuLabel: String { name.isEmpty ? address : "\(name) · \(address)" }
}

struct ServerForm {
    var name = ""
    var address = "" {
        didSet {
            guard oldValue != address else { return }
            allowInvalidCertificate = false
            if selected != nil {
                key = ""
                name = ""
                remember = false
                selected = nil
            }
        }
    }
    var key = ""
    var remember = false
    var allowInvalidCertificate = false
    private(set) var selected: SavedServer?

    mutating func select(_ server: SavedServer) {
        self = ServerForm()
        address = server.address
        name = server.name
        selected = server
        remember = true
    }

    func credential(from store: ServerStore) async throws -> String {
        let input = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty, let selected, selected.address == address {
            return try await store.key(for: selected)
        }
        return input
    }
}

// The Keychain stores one atomic record per endpoint. Keep secrets out of
// the list, the editable text field and the indexed account attribute.
actor ServerStore {
    static let shared = ServerStore(service: "com.xingxun.aiops.pad.servers.v1")

    private struct Record: Codable {
        let server: SavedServer
        let key: String
    }

    private struct StorageError: LocalizedError {
        var errorDescription: String? { "无法读写本机钥匙串。请解锁设备后重试，或手动输入密钥并关闭保存选项。" }
    }

    private let service: String

    init(service: String) { self.service = service }

    private func query(_ server: SavedServer? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if let server {
            let digest = SHA256.hash(data: Data(server.address.utf8))
            query[kSecAttrAccount as String] = Data(digest).base64EncodedString()
        }
        return query
    }

    private func decode(_ data: Data) throws -> Record {
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else { throw StorageError() }
        return record
    }

    func list() throws -> [SavedServer] {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [Data] else { throw StorageError() }
        return try rows.map { try decode($0).server }
            .sorted { $0.menuLabel.localizedStandardCompare($1.menuLabel) == .orderedAscending }
    }

    func key(for server: SavedServer) throws -> String {
        var request = query(server)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { throw StorageError() }
        let record = try decode(data)
        guard record.server.address == server.address else { throw StorageError() }
        return record.key
    }

    func save(_ server: SavedServer, key: String) throws {
        let data = try JSONEncoder().encode(Record(server: server, key: key))
        let target = query(server)
        let values: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        var status = SecItemUpdate(target as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(target.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StorageError() }
    }

    func remove(_ server: SavedServer) throws {
        let status = SecItemDelete(query(server) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StorageError() }
    }
}
