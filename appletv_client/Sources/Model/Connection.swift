import CryptoKit
import Foundation
import Security

struct Connection: Codable, Equatable, Sendable {
    var address = ""
    var key = ""
    var folder = ""
    var tmdbToken = ""

    var namespace: String {
        SHA256.hash(data: Data((address + "\n" + folder).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func normalized() throws -> Connection {
        func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let path = trim(folder)
        let parts = path.split(separator: "/")
        guard !path.hasPrefix("/"), !parts.contains(".."), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw TVMessage("请填写工作目录内的相对路径，例如 Movies。留空可扫描整个工作目录。")
        }
        return Connection(address: trim(address), key: trim(key),
                          folder: parts.filter { $0 != "." }.joined(separator: "/"), tmdbToken: trim(tmdbToken))
    }

    func server() throws -> TVServer {
        guard let url = URL(string: address) else { throw TVMessage("请填写星巡服务器的完整 HTTPS 地址。") }
        return try TVServer(endpoint: url, key: key)
    }
}

struct TVMessage: LocalizedError {
    private let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ConnectionVault {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "com.xingxun.cinema.tv",
         kSecAttrAccount as String: "library"]
    }

    static func load() throws -> Connection? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw TVMessage("无法读取钥匙串，请重新连接服务器。")
        }
        return try JSONDecoder().decode(Connection.self, from: data)
    }

    static func save(_ connection: Connection) throws {
        let changes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(connection),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(changes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw TVMessage("无法将连接信息保存到钥匙串。") }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TVMessage("未能从钥匙串移除连接信息，请重试。")
        }
    }
}
