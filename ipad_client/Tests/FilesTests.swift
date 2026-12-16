import XCTest
@testable import XingxunPad

private final class FileService: WorkspaceCalling {
    let reply: ([String: Any]) throws -> [String: Any]

    init(_ reply: @escaping ([String: Any]) throws -> [String: Any]) {
        self.reply = reply
    }

    func call<T: Decodable>(_ operation: [String: Any], as: T.Type) async throws -> T {
        let data = try JSONSerialization.data(withJSONObject: reply(operation))
        return try JSONDecoder().decode(T.self, from: data)
    }
}

final class FilesTests: XCTestCase {
    private func entry(_ size: Int64) -> WorkspaceFile {
        WorkspaceFile(name: "日志.txt", kind: .file, bytes: size, modified: nil, permissions: nil)
    }

    func testOfflineNavigationAndPreview() async throws {
        let files = WorkspaceFiles(api: nil)
        let root = try await files.page(in: [], after: nil)
        let folder = try XCTUnwrap(root.entries.first { $0.kind == .dir })
        let page = try await files.page(in: [folder.name], after: nil)
        let file = try XCTUnwrap(page.entries.first)
        guard case .text(let text, false) = try await files.preview(file, in: [folder.name]) else {
            return XCTFail("Expected a text preview")
        }
        XCTAssertEqual(text.utf8.count, file.bytes.map(Int.init))
    }

    func testDirectoryCursorPreservesDistinctLinuxNames() async throws {
        let files = WorkspaceFiles(api: FileService { operation in
            XCTAssertEqual(operation["op"] as? String, "page")
            XCTAssertEqual(operation["path"] as? String, "configs/tls")
            XCTAssertEqual(operation["after"] as? String, "a")
            return ["entries": [["name": "e\u{301}", "kind": "dir"], ["name": "é", "kind": "file"]], "next": "é"]
        })
        let page = try await files.page(in: ["configs", "tls"], after: "a")
        XCTAssertEqual(Set(page.entries.map(\.id)).count, 2)
    }

    func testRejectUnsafeNamesBeforeCreatingExport() {
        for name in ["", ".", "..", "../file", "a/\u{301}b", "a\0b", ".api-ssh", ".api-part-123"] {
            XCTAssertThrowsError(try WorkspaceDownload(name: name))
        }
    }

    func testPreviewLimits() async throws {
        let files = WorkspaceFiles(api: FileService { _ in
            XCTFail("Large file should not be read")
            return [:]
        })
        guard case .unavailable = try await files.preview(entry(4_194_305), in: []) else { return XCTFail() }
        guard case .unavailable = FilePreview.decode(Data([0, 1, 2])) else { return XCTFail() }
        guard case .text(let text, true) = FilePreview.decode(Data(repeating: 65, count: 70_000)) else {
            return XCTFail()
        }
        XCTAssertEqual(text.count, 65_536)
    }

    func testDownloadUsesOffsetsAndCleansUpTemporaryFile() async throws {
        let files = WorkspaceFiles(api: FileService { operation in
            XCTAssertEqual(operation["op"] as? String, "range")
            XCTAssertEqual(operation["path"] as? String, "logs/日志.txt")
            let offset = try XCTUnwrap(operation["offset"] as? Int64)
            XCTAssertTrue([0, 2].contains(offset))
            return ["version": "v1", "total": 3, "data": offset == 0 ? "AQI=" : "Aw=="]
        })
        var download: WorkspaceDownload? = try await files.download(entry(3), in: ["logs"]) { _, _ in }
        let url = try XCTUnwrap(download?.url)
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
        download = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDownloadRejectsChangedVersionAndStalls() async throws {
        for changed in [false, true] {
            let files = WorkspaceFiles(api: FileService { operation in
                let first = operation["offset"] as? Int64 == 0
                return ["version": first || !changed ? "v1" : "v2",
                        "total": 2, "data": first || changed ? "AQ==" : ""]
            })
            do {
                _ = try await files.download(entry(2), in: []) { _, _ in }
                XCTFail("Unexpected completed download")
            } catch is WorkspaceError {}
        }
    }

    func testChunkedAndEmptyUploads() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for size in [0, 2 * 1024 * 1024 + 3] {
            let source = Data(repeating: 255, count: size)
            try source.write(to: url)
            var received = Data()
            var ids = Set<String>()
            let files = WorkspaceFiles(api: FileService { operation in
                XCTAssertEqual(operation["op"] as? String, "part")
                XCTAssertEqual(operation["total"] as? Int, size)
                XCTAssertEqual(operation["path"] as? String, "logs/\(url.lastPathComponent)")
                XCTAssertEqual(operation["offset"] as? Int64, Int64(received.count))
                let id = try XCTUnwrap(operation["id"] as? String)
                XCTAssertEqual(id.count, 64)
                ids.insert(id)
                let encoded = try XCTUnwrap(operation["data"] as? String)
                let data = try XCTUnwrap(Data(base64Encoded: encoded))
                XCTAssertLessThanOrEqual(data.count, 2 * 1024 * 1024)
                received.append(data)
                return ["offset": received.count]
            })
            try await files.upload(url, to: ["logs"]) { _, _ in }
            XCTAssertEqual(ids.count, 1)
            XCTAssertEqual(received, source)
        }
    }
}
