import CryptoKit
import Foundation
import ImageIO

protocol WorkspaceCalling {
    func call<T: Decodable>(_ operation: [String: Any], as: T.Type) async throws -> T
}
extension PadAPI: WorkspaceCalling {}

struct WorkspaceFile: Decodable, Identifiable {
    enum Kind: String, Decodable { case dir, file, other }

    let name: String
    let kind: Kind
    let bytes: Int64?
    let modified: TimeInterval?
    let permissions: String?

    // Linux can contain names with different UTF-8 encodings of the same grapheme.
    var id: Data { Data(name.utf8) }

    static func validate(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(47), !name.utf8.contains(0),
              !name.hasPrefix(".api-ssh"), !name.hasPrefix(".api-part-") else {
            throw WorkspaceError("文件名无效或由服务器保留。")
        }
    }
}

struct WorkspacePage: Decodable {
    let entries: [WorkspaceFile]
    let next: String?
}

struct WorkspaceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum FilePreview {
    case text(String, truncated: Bool)
    case image(CGImage)
    case unavailable(String)

    static func decode(_ data: Data) -> Self {
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 2048,
               kCGImageSourceShouldCacheImmediately: true
           ] as CFDictionary) {
            return .image(image)
        }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            return .unavailable("支持预览 UTF-8 文本和常用图片格式。")
        }
        let limit = 64 * 1024
        return .text(String(text.prefix(limit)), truncated: text.count > limit)
    }
}

// Own the scratch directory until the system file picker finishes making its copy.
// A throw or cancellation before presentation releases partial downloads too.
final class WorkspaceDownload: Identifiable {
    private let directory: URL
    let url: URL

    init(name: String) throws {
        try WorkspaceFile.validate(name)
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        url = directory.appending(path: name, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct WorkspaceFiles {
    typealias Progress = @MainActor (Int64, Int64) -> Void
    static let limit: Int64 = 10 * 1024 * 1024 * 1024
    static let block = 4 * 1024 * 1024

    let api: (any WorkspaceCalling)?

    private static let examples = [
        "README.md": """
        # edge-shanghai-01

        星巡运维 · 演示工作目录

        config/   服务配置
        logs/     最近一次备份日志

        在左侧选择目录或文件，查看内容和权限。
        连接真实服务器后，可与 iPad 的「文件」App 互传文件。
        """,
        "config/gateway.json": """
        {
          "service": "gateway",
          "host": "edge-shanghai-01",
          "port": 443,
          "healthCheck": "/health"
        }
        """,
        "logs/backup.log": """
        02:00:01  开始备份
        02:00:14  数据库快照完成
        02:00:27  校验通过
        02:00:28  备份完成
        """
    ]

    func page(in folder: [String], after: String?) async throws -> WorkspacePage {
        guard let api else {
            let names = folder.isEmpty ? ["config", "logs", "README.md"] :
                Self.examples.keys.filter { $0.hasPrefix(folder.joined(separator: "/") + "/") }
            let entries = names.map { path in
                let size = Self.examples[path]?.utf8.count
                return WorkspaceFile(name: (path as NSString).lastPathComponent, kind: size == nil ? .dir : .file,
                                     bytes: size.map(Int64.init), modified: nil,
                                     permissions: size == nil ? "rwxr-xr-x" : "rw-r--r--")
            }
            return WorkspacePage(entries: entries, next: nil)
        }
        var operation: [String: Any] = ["op": "page", "path": folder.isEmpty ? "." : folder.joined(separator: "/")]
        if let after { operation["after"] = after }
        let page = try await api.call(operation, as: WorkspacePage.self)
        // The service pages in bytewise name order. Reject repeated entries
        // and cursors instead of accumulating duplicates in the SwiftUI list.
        var cursor = after ?? ""
        for entry in page.entries {
            try WorkspaceFile.validate(entry.name)
            guard cursor.utf8.lexicographicallyPrecedes(entry.name.utf8) else {
                throw WorkspaceError("目录内容已更改，请刷新后重试。")
            }
            cursor = entry.name
        }
        if let next = page.next, !next.utf8.elementsEqual(cursor.utf8) || page.entries.isEmpty {
            throw WorkspaceError("目录分页信息无效，请重新加载。")
        }
        return page
    }

    func preview(_ file: WorkspaceFile, in folder: [String]) async throws -> FilePreview {
        guard let bytes = file.bytes, bytes <= Self.block else {
            return .unavailable("文件超过 4 MiB，可下载到 iPad 后打开。")
        }
        let path = (folder + [file.name]).joined(separator: "/")
        guard let api else {
            return .text(Self.examples[path] ?? "", truncated: false)
        }
        struct Content: Decodable { let data: Data }
        let result = try await api.call(["op": "read", "path": path], as: Content.self)
        try Task.checkCancellation()
        return .decode(result.data)
    }

    func download(_ file: WorkspaceFile, in folder: [String], progress: Progress) async throws -> WorkspaceDownload {
        guard let api, file.kind == .file, let total = file.bytes, (0...Self.limit).contains(total) else {
            throw WorkspaceError("仅支持下载不超过 10 GiB 的普通文件。")
        }
        struct Block: Decodable {
            let data: Data
            let total: Int64
            let version: String
        }
        let download = try WorkspaceDownload(name: file.name)
        let path = (folder + [file.name]).joined(separator: "/")
        try Data().write(to: download.url)
        let output = try FileHandle(forWritingTo: download.url)
        var offset: Int64 = 0
        var version: String?
        repeat {
            try Task.checkCancellation()
            let block = try await api.call(["op": "range", "path": path, "offset": offset], as: Block.self)
            try Task.checkCancellation()
            guard total == block.total, !block.version.isEmpty, version == nil || version == block.version,
                  block.data.count <= min(Int64(Self.block), total - offset), total == 0 || !block.data.isEmpty else {
                throw WorkspaceError("文件已更改或下载数据异常，请刷新后重试。")
            }
            version = block.version
            try output.write(contentsOf: block.data)
            offset += Int64(block.data.count)
            await progress(offset, total)
        } while offset < total
        try output.close()
        return download
    }

    func upload(_ url: URL, to folder: [String], progress: Progress) async throws {
        guard let api else { throw WorkspaceError("请先连接服务器。") }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        try WorkspaceFile.validate(name)
        // File providers can hand us the same URL again after an edit. Compare two
        // fresh snapshots, never the picker's cached size or modification date.
        var source = url
        source.removeAllCachedResourceValues()
        let metadata = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize, (0...Self.limit).contains(Int64(size)) else {
            throw WorkspaceError("仅支持上传不超过 10 GiB 的普通文件。")
        }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let path = (folder + [name]).joined(separator: "/")
        let id = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        struct Position: Decodable { let offset: Int64 }
        var offset: Int64 = 0
        repeat {
            try Task.checkCancellation()
            // Leave room for both Base64 layers inside the 8 MiB request limit.
            let length = min(2 * 1024 * 1024, size - Int(offset))
            let data = length == 0 ? Data() : try input.read(upToCount: length) ?? Data()
            guard data.count == length else { throw WorkspaceError("文件读取不完整，请重新选择。") }
            if offset + Int64(length) == size {
                var current = url
                current.removeAllCachedResourceValues()
                let latest = try current.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                guard size == latest.fileSize, metadata.contentModificationDate == latest.contentModificationDate else {
                    throw WorkspaceError("本地文件已更改，请重新选择。")
                }
            }
            try Task.checkCancellation()
            let reply = try await api.call([
                "op": "part", "path": path, "id": id, "total": size,
                "offset": offset, "data": data.base64EncodedString()
            ], as: Position.self)
            guard reply.offset == offset + Int64(length) else {
                throw WorkspaceError("服务器返回的上传位置异常，请刷新后核对文件。")
            }
            offset = reply.offset
            await progress(offset, Int64(size))
        } while offset < size
    }
}
