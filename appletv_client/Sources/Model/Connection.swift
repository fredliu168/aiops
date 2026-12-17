import CryptoKit
import Foundation
import Security

struct Connection: Codable, Equatable, Sendable {
    var address = ""
    var key = ""
    var folder = ""
    var tmdbToken = ""
    var certificateSHA256: Data?

    var fingerprint: String {
        certificateSHA256?.map { String(format: "%02X", $0) }.joined(separator: ":") ?? ""
    }

    mutating func setFingerprint(_ text: String) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            certificateSHA256 = nil
            return
        }
        guard let bytes = Self.decodeHex256(value.replacingOccurrences(of: ":", with: "")) else {
            throw TVMessage("请输入 64 位十六进制 SHA-256 证书指纹，或留空使用系统验证。")
        }
        certificateSHA256 = bytes
    }

    static func decodeHex256(_ hex: String) -> Data? {
        guard hex.utf8.count == 64, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var bytes = Data()
        for start in stride(from: 0, to: 64, by: 2) {
            guard let byte = UInt8(hex.dropFirst(start).prefix(2), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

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
                          folder: parts.filter { $0 != "." }.joined(separator: "/"), tmdbToken: trim(tmdbToken),
                          certificateSHA256: certificateSHA256)
    }

    func server() throws -> TVServer {
        guard let url = URL(string: address) else { throw TVMessage("请填写星巡服务器的完整 HTTPS 地址。") }
        return try TVServer(endpoint: url, key: key, certificateSHA256: certificateSHA256)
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
