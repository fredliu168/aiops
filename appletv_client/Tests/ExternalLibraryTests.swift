import CryptoKit
import Foundation
import XCTest
@testable import XingxunTV

final class ExternalLibraryTests: XCTestCase {
    private let key = String(repeating: "ab", count: 32)
    private let sourceID = "0123456789abcdef"

    override func setUp() {
        super.setUp()
        ExternalMockRecorder.shared.reset()
    }

    // MARK: - Wire models

    func testExternalSourceDecodesServerContract() throws {
        let sample = """
            {"sources":[{"id":"0123456789abcdef","name":"客厅 NAS","protocol":"smb",
              "url":"smb://nas.local/movies","root":"Movies","username":"guest",
              "has_password":true,"created_at":1700000000000,"updated_at":1700000100000},
             {"id":"fedcba9876543210","name":"书房 WebDAV","protocol":"webdav",
              "url":"https://nas.example.com/dav","root":"","username":"",
              "has_password":false,"created_at":1700000001000,"updated_at":1700000001000}]}
            """
        let reply = try JSONDecoder().decode(ExternalSourcesReply.self, from: Data(sample.utf8))
        XCTAssertEqual(reply.sources.count, 2)
        let smb = try XCTUnwrap(reply.sources.first)
        XCTAssertEqual(smb.id, "0123456789abcdef")
        XCTAssertEqual(smb.name, "客厅 NAS")
        XCTAssertEqual(smb.protocolName, "smb")
        XCTAssertEqual(smb.protocolTitle, "SMB")
        XCTAssertEqual(smb.url, "smb://nas.local/movies")
        XCTAssertEqual(smb.root, "Movies")
        XCTAssertEqual(smb.username, "guest")
        XCTAssertTrue(smb.hasPassword)
        XCTAssertEqual(smb.createdAt, 1_700_000_000_000)
        XCTAssertEqual(smb.updatedAt, 1_700_000_100_000)
        XCTAssertEqual(smb.displayAddress, "smb://nas.local/movies / Movies")
        let webdav = try XCTUnwrap(reply.sources.last)
        XCTAssertEqual(webdav.protocolTitle, "WebDAV")
        XCTAssertFalse(webdav.hasPassword)
        XCTAssertEqual(webdav.displayAddress, "https://nas.example.com/dav")
    }

    func testExternalRequestOmitsNilFieldsAndEncodesEmptyPassword() throws {
        var update = ExternalRequest(action: "save_source")
        update.id = sourceID
        update.name = "客厅 NAS"
        update.protocolName = "webdav"
        update.url = "https://nas.example.com/dav"
        update.root = ""
        update.username = "alice"
        update.password = ""
        let encoded = try encodedObject(update)
        XCTAssertEqual(Set(encoded.keys), ["action", "id", "name", "protocol", "url", "root", "username", "password"])
        XCTAssertEqual(encoded["action"] as? String, "save_source")
        XCTAssertEqual(encoded["id"] as? String, sourceID)
        XCTAssertEqual(encoded["protocol"] as? String, "webdav")
        XCTAssertEqual(encoded["root"] as? String, "")
        XCTAssertEqual(encoded["username"] as? String, "alice")
        XCTAssertEqual(encoded["password"] as? String, "")
        XCTAssertNil(encoded["path"])
        XCTAssertNil(encoded["after"])
        XCTAssertNil(encoded["limit"])
        XCTAssertNil(encoded["offset"])

        var keep = ExternalRequest(action: "save_source")
        keep.id = sourceID
        keep.name = "客厅 NAS"
        keep.protocolName = "smb"
        keep.url = "smb://nas.local/movies"
        let kept = try encodedObject(keep)
        XCTAssertEqual(Set(kept.keys), ["action", "id", "name", "protocol", "url"])
        XCTAssertNil(kept["password"], "An omitted password keeps the stored one")
        XCTAssertNil(kept["root"])
        XCTAssertNil(kept["username"])
        // "password": "" must survive encoding as a present empty string.
        var clear = ExternalRequest(action: "save_source")
        clear.password = ""
        let cleared = try encodedObject(clear)
        XCTAssertTrue(cleared.keys.contains("password"))
        XCTAssertEqual(cleared["password"] as? String, "")

        let list = try encodedObject(ExternalRequest(action: "list_sources"))
        XCTAssertEqual(Set(list.keys), ["action"])
    }

    func testExternalRequestEncodesPageAndReadFields() throws {
        var page = ExternalRequest(action: "page")
        page.id = sourceID
        page.path = "Movies"
        page.after = "cursor-2"
        page.limit = 100
        let pageObject = try encodedObject(page)
        XCTAssertEqual(Set(pageObject.keys), ["action", "id", "path", "after", "limit"])
        XCTAssertEqual(pageObject["limit"] as? Int, 100)
        XCTAssertEqual(pageObject["after"] as? String, "cursor-2")

        var read = ExternalRequest(action: "read")
        read.id = sourceID
        read.path = "Movies/Film.mp4"
        read.offset = 4_194_304
        read.limit = 4_194_304
        let readObject = try encodedObject(read)
        XCTAssertEqual(Set(readObject.keys), ["action", "id", "path", "offset", "limit"])
        XCTAssertEqual((readObject["offset"] as? NSNumber)?.int64Value, 4_194_304)
        XCTAssertEqual((readObject["limit"] as? NSNumber)?.intValue, 4_194_304)

        var stat = ExternalRequest(action: "stat")
        stat.id = sourceID
        stat.path = "Movies/Film.mp4"
        XCTAssertEqual(Set(try encodedObject(stat).keys), ["action", "id", "path"])
    }

    func testExternalRepliesDecodeContractJSON() throws {
        let bytes = Data([1, 2, 3, 4])
        let readJSON = """
            {"data":"\(bytes.base64EncodedString())","offset":4,"bytes":4,"total":8,"version":"v1"}
            """
        let reply = try JSONDecoder().decode(ExternalReadReply.self, from: Data(readJSON.utf8))
        XCTAssertEqual(reply.data, bytes)
        XCTAssertEqual(reply.offset, 4)
        XCTAssertEqual(reply.bytes, 4)
        XCTAssertEqual(reply.total, 8)
        XCTAssertEqual(reply.version, "v1")

        let eofJSON = #"{"data":"","offset":8,"bytes":0,"total":8,"version":"v1"}"#
        let eof = try JSONDecoder().decode(ExternalReadReply.self, from: Data(eofJSON.utf8))
        XCTAssertTrue(eof.data.isEmpty)
        XCTAssertEqual(eof.offset, 8)
        XCTAssertEqual(eof.bytes, 0)

        let statJSON = #"{"total":123456789012,"version":"9-1700000000000"}"#
        let stat = try JSONDecoder().decode(ExternalStatReply.self, from: Data(statJSON.utf8))
        XCTAssertEqual(stat.total, 123_456_789_012)
        XCTAssertNil(stat.modified)
        XCTAssertEqual(stat.version, "9-1700000000000")

        let deleted = try JSONDecoder().decode(ExternalDeletedReply.self,
                                               from: Data(#"{"deleted":true}"#.utf8))
        XCTAssertTrue(deleted.deleted)
        let saved = try JSONDecoder().decode(ExternalSourceReply.self, from: Data("""
            {"source":{"id":"0123456789abcdef","name":"n","protocol":"webdav",
            "url":"https://nas.example.com/dav","root":"","username":"","has_password":false,
            "created_at":1,"updated_at":2}}
            """.utf8))
        XCTAssertEqual(saved.source.id, "0123456789abcdef")
    }

    func testExternalIdentityIsDeterministicAndScoped() throws {
        let hub = Connection(address: "https://Library.Example.com:8443/prefix/", key: key, folder: "Movies")
        let namespace = ExternalIdentity.namespace(hubNamespace: hub.namespace, sourceID: sourceID)
        XCTAssertEqual(namespace.count, 64)
        XCTAssertTrue(namespace.allSatisfy(\.isHexDigit))
        XCTAssertEqual(namespace, ExternalIdentity.namespace(hubNamespace: hub.namespace, sourceID: sourceID))
        XCTAssertNotEqual(namespace, hub.namespace)
        let expectedNamespace = SHA256.hash(data: Data("external\n\(hub.namespace)\n\(sourceID)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(namespace, expectedNamespace)

        let origin = ExternalIdentity.originID(canonicalOrigin: hub.canonicalOrigin, sourceID: sourceID)
        XCTAssertEqual(origin.count, 16)
        XCTAssertTrue(origin.allSatisfy(\.isHexDigit))
        XCTAssertEqual(origin, ExternalIdentity.originID(canonicalOrigin: hub.canonicalOrigin, sourceID: sourceID))
        XCTAssertNotEqual(origin, hub.originID)
        XCTAssertNotEqual(origin, ExternalIdentity.originID(canonicalOrigin: hub.canonicalOrigin,
                                                            sourceID: "fedcba9876543210"))
        // Equivalent URLs produce the same canonical origin, hence the same id.
        let other = Connection(address: "https://library.example.com:8443/prefix", key: key, folder: "Other")
        XCTAssertEqual(hub.canonicalOrigin, other.canonicalOrigin)
        XCTAssertEqual(origin, ExternalIdentity.originID(canonicalOrigin: other.canonicalOrigin, sourceID: sourceID))

        var movie = TVMovie(path: "Movies/Film.mp4", title: "Film")
        movie.sourceID = namespace
        movie.originID = origin
        XCTAssertTrue(movie.syncKey.hasPrefix("path:\(origin):"))
        var same = movie
        same.title = "另一个标题"
        XCTAssertEqual(same.syncKey, movie.syncKey, "Sync keys depend only on origin and path")
        var local = movie
        local.sourceID = hub.namespace
        local.originID = hub.originID
        XCTAssertNotEqual(local.syncKey, movie.syncKey)
    }

    func testUnsupportedServerMessageMapping() {
        XCTAssertEqual(ExternalSupport.message(for: ServerError("请求格式无效")),
                       ExternalSupport.unsupportedMessage)
        XCTAssertEqual(ExternalSupport.message(for: ServerError("找不到服务接口，请检查服务器地址和路径。")),
                       ExternalSupport.unsupportedMessage)
        XCTAssertEqual(ExternalSupport.message(for: ServerError("无法连接服务器，请检查网络和服务器地址。")),
                       "无法连接服务器，请检查网络和服务器地址。")
    }

    // MARK: - Scoped client over the encrypted API

    func testScopedPageUsesExternalOperationAndReturnsFilePage() async throws {
        let source = try scopedServer()
        let page = try await source.page(path: "Movies", after: "cursor-2")
        XCTAssertEqual(page.entries.map(\.name), ["Film.mp4", "Subs"])
        XCTAssertEqual(page.entries.first?.kind, "file")
        XCTAssertEqual(page.entries.first?.bytes, Int64(ExternalMockData.total))
        XCTAssertEqual(page.entries.first?.modified, 1_700_000_000_000)
        XCTAssertEqual(page.entries.last?.kind, "dir")
        XCTAssertNil(page.entries.last?.bytes)
        XCTAssertEqual(page.next, "next-cursor")

        let root = try await source.page(path: "", after: nil)
        XCTAssertEqual(root.entries.count, 2)

        let operations = ExternalMockRecorder.shared.operations
        XCTAssertEqual(operations.count, 2)
        let first = try XCTUnwrap(operations.first)
        XCTAssertEqual(Set(first.keys), ["op", "request"])
        XCTAssertEqual(first["op"] as? String, "external")
        let request = try XCTUnwrap(first["request"] as? [String: Any])
        XCTAssertEqual(request["action"] as? String, "page")
        XCTAssertEqual(request["id"] as? String, sourceID)
        XCTAssertEqual(request["path"] as? String, "Movies")
        XCTAssertEqual(request["after"] as? String, "cursor-2")
        XCTAssertNil(request["limit"])
        XCTAssertNil(first["hide_hidden"])
        let second = try XCTUnwrap((operations.last?["request"] as? [String: Any]))
        XCTAssertEqual(second["path"] as? String, ".")
        XCTAssertNil(second["after"])
    }

    func testScopedSmallFileThumbnailAndSizeLimit() async throws {
        let source = try scopedServer()
        let nfo = try await source.smallFile(path: "Film.nfo", limit: 1024)
        XCTAssertEqual(nfo, ExternalMockData.nfo)
        let cover = try await source.thumbnail(path: "cover.png")
        XCTAssertEqual(cover, ExternalMockData.cover)

        do {
            _ = try await source.smallFile(path: "Film.mp4", limit: 1024)
            XCTFail("A file larger than the limit must be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("文件过大"), error.localizedDescription)
        }

        let reads = ExternalMockRecorder.shared.operations.compactMap {
            $0["request"] as? [String: Any]
        }.filter { $0["action"] as? String == "read" }
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(reads[0]["path"] as? String, "Film.nfo")
        XCTAssertEqual((reads[0]["offset"] as? NSNumber)?.int64Value, 0)
        XCTAssertEqual((reads[0]["limit"] as? NSNumber)?.intValue, 1024)
        XCTAssertEqual(reads[1]["path"] as? String, "cover.png")
        XCTAssertEqual((reads[1]["limit"] as? NSNumber)?.intValue, ExternalSupport.maxReadBytes)
        XCTAssertEqual((reads[2]["limit"] as? NSNumber)?.intValue, 1024)
    }

    func testScopedStreamReadsFourMiBChunksAndReportsNetworkMeter() async throws {
        let source = try scopedServer()
        let stream = try await source.stream(path: "Film.mp4")
        XCTAssertEqual(stream.total, Int64(ExternalMockData.total))
        XCTAssertNil(stream.videoSegments)
        XCTAssertNil(stream.mediaInfo)
        let meter = try XCTUnwrap(stream.networkMeter)

        let first = try await stream.read(offset: 0)
        XCTAssertEqual(first.count, 4 * 1024 * 1024)
        XCTAssertEqual(first, ExternalMockData.video.prefix(4 * 1024 * 1024))
        let second = try await stream.read(offset: Int64(first.count))
        XCTAssertEqual(second, ExternalMockData.video.suffix(12_345))
        XCTAssertEqual(first.count + second.count, ExternalMockData.total)
        let eof = try await stream.read(offset: stream.total)
        XCTAssertTrue(eof.isEmpty)
        do {
            _ = try await stream.read(offset: stream.total + 1)
            XCTFail("A read past EOF must fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        let rate = await meter.bytesPerSecond()
        XCTAssertNotNil(rate)
        XCTAssertGreaterThan(rate ?? 0, 0)

        let requests = ExternalMockRecorder.shared.operations.compactMap {
            $0["request"] as? [String: Any]
        }
        XCTAssertEqual(requests.map { $0["action"] as? String }, ["stat", "read", "read"])
        for request in requests {
            XCTAssertEqual(request["id"] as? String, sourceID)
            XCTAssertEqual(request["path"] as? String, "Film.mp4")
        }
        XCTAssertEqual((requests[1]["offset"] as? NSNumber)?.int64Value, 0)
        XCTAssertEqual((requests[1]["limit"] as? NSNumber)?.intValue, 4 * 1024 * 1024)
        XCTAssertEqual((requests[2]["offset"] as? NSNumber)?.int64Value, 4 * 1024 * 1024)
        XCTAssertEqual((requests[2]["limit"] as? NSNumber)?.intValue, 12_345)
        for operation in ExternalMockRecorder.shared.operations {
            XCTAssertEqual(operation["op"] as? String, "external")
            XCTAssertNil(operation["file"])
            XCTAssertNil(operation["path"])
        }
    }

    func testScopedStreamRejectsChangedVersionAndShortChunk() async throws {
        let changed = try scopedServer("changed.invalid")
        let changedStream = try await changed.stream(path: "Film.mp4")
        do {
            _ = try await changedStream.read(offset: 0)
            XCTFail("A changed version must abort the read")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("文件已更改"), error.localizedDescription)
        }

        let short = try scopedServer("short.invalid")
        let shortStream = try await short.stream(path: "Film.mp4")
        do {
            _ = try await shortStream.read(offset: 0)
            XCTFail("A short chunk must abort the read")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("分块不完整"), error.localizedDescription)
        }
    }

    func testScopedCacheAndListOperationsDoNotHitTheNetwork() async throws {
        let source = try scopedServer()
        let entries = try await source.list(path: PosterCache.directory)
        XCTAssertTrue(entries.isEmpty)
        let remote = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg"))
        let artwork = await source.cacheArtwork(Data([0xff, 0xd8, 0xff, 0xd9]), for: remote)
        XCTAssertFalse(artwork)
        let cachePath = SubtitleCache.directory + "/" + String(repeating: "a", count: 64) + ".vtt"
        let cached = await source.cacheFile(Data("WEBVTT\n\n".utf8), at: cachePath, limit: 1024)
        XCTAssertFalse(cached)
        XCTAssertTrue(ExternalMockRecorder.shared.operations.isEmpty)
    }

    func testUnscopedManagementCallsUseTheExternalOperation() async throws {
        let hub = try unscopedServer()
        let sources = try await hub.externalSources()
        XCTAssertEqual(sources.map(\.id), [sourceID])
        XCTAssertTrue(sources[0].hasPassword)

        let created = try await hub.saveExternalSource(
            name: "客厅 WebDAV", protocolName: "webdav", url: "https://nas.example.com/dav",
            root: "", username: "alice", password: "")
        XCTAssertEqual(created.name, "客厅 WebDAV")
        XCTAssertFalse(created.hasPassword)

        _ = try await hub.saveExternalSource(
            id: sourceID, name: "SMB 电影", protocolName: "smb", url: "smb://nas.local/movies",
            root: "Movies", username: "bob", password: nil)
        try await hub.deleteExternalSource(id: sourceID)

        let requests = ExternalMockRecorder.shared.operations.compactMap {
            $0["request"] as? [String: Any]
        }
        XCTAssertEqual(requests.map { $0["action"] as? String },
                       ["list_sources", "save_source", "save_source", "delete_source"])
        XCTAssertEqual(Set(requests[0].keys), ["action"])

        let create = requests[1]
        XCTAssertNil(create["id"])
        XCTAssertEqual(create["name"] as? String, "客厅 WebDAV")
        XCTAssertEqual(create["protocol"] as? String, "webdav")
        XCTAssertEqual(create["url"] as? String, "https://nas.example.com/dav")
        XCTAssertEqual(create["root"] as? String, "")
        XCTAssertEqual(create["username"] as? String, "alice")
        XCTAssertEqual(create["password"] as? String, "")

        let update = requests[2]
        XCTAssertEqual(update["id"] as? String, sourceID)
        XCTAssertEqual(update["protocol"] as? String, "smb")
        XCTAssertEqual(update["root"] as? String, "Movies")
        XCTAssertNil(update["password"], "A nil password must be omitted so the server keeps the stored one")

        XCTAssertEqual(requests[3]["id"] as? String, sourceID)
    }

    func testScopedClientRejectsManagementCallsWithoutTouchingTheNetwork() async throws {
        let source = try scopedServer()
        do {
            _ = try await source.externalSources()
            XCTFail("A scoped reader must not manage sources")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("只能读取"), error.localizedDescription)
        }
        do {
            try await source.deleteExternalSource(id: sourceID)
            XCTFail("A scoped reader must not delete sources")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("只能读取"), error.localizedDescription)
        }
        XCTAssertTrue(ExternalMockRecorder.shared.operations.isEmpty)
    }

    // MARK: - Helpers

    private func encodedObject(_ request: ExternalRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func scopedServer(_ host: String = "external.invalid", sourceID: String? = nil) throws -> TVServer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ExternalLibraryProtocol.self]
        let url = try XCTUnwrap(URL(string: "https://\(host)/"))
        return try TVServer(endpoint: url, key: key, configuration: config,
                            externalSourceID: sourceID ?? self.sourceID)
    }

    private func unscopedServer(_ host: String = "external.invalid") throws -> TVServer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ExternalLibraryProtocol.self]
        let url = try XCTUnwrap(URL(string: "https://\(host)/"))
        return try TVServer(endpoint: url, key: key, configuration: config)
    }
}

// MARK: - Mock encrypted peer

private final class ExternalMockRecorder: @unchecked Sendable {
    static let shared = ExternalMockRecorder()
    private let lock = NSLock()
    private var recorded = [[String: Any]]()

    func reset() {
        lock.lock(); recorded = []; lock.unlock()
    }

    func record(_ operation: [String: Any]) {
        lock.lock(); recorded.append(operation); lock.unlock()
    }

    var operations: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }
}

private enum ExternalMockData {
    static let sourceID = "0123456789abcdef"
    static let total = 4 * 1024 * 1024 + 12_345
    static let nfo = Data("<movie/>".utf8)
    static let cover = Data([0x89, 0x50, 0x4e, 0x47])
    static let video: Data = {
        var bytes = [UInt8](repeating: 0, count: total)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index % 251) }
        return Data(bytes)
    }()
}

/// A local encrypted peer that answers only `{"op":"external","request":…}`
/// operations, mirroring the gateway contract independently of the client
/// Codable models (the request body is decoded with JSONSerialization).
private final class ExternalLibraryProtocol: URLProtocol, @unchecked Sendable {
    private let challenge = String(repeating: "d", count: 64)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.httpMethod, "POST")
            let headers = ["Content-Type": "application/json"]
            let data: Data
            switch url.path {
            case "/v1/challenge":
                data = try JSONSerialization.data(withJSONObject: ["challenge": challenge])
            case "/v1/call":
                let operation = try decryptedOperation()
                ExternalMockRecorder.shared.record(operation)
                let reply = try respond(to: operation, host: url.host)
                let plain = try JSONSerialization.data(withJSONObject: reply)
                let box = try AES.GCM.seal(plain, using: key("response"))
                data = try JSONSerialization.data(withJSONObject: [
                    "challenge": challenge,
                    "iv": Data(box.nonce).base64EncodedString(),
                    "data": (box.ciphertext + box.tag).base64EncodedString(),
                ])
            default:
                throw URLError(.badURL)
            }
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: headers
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func key(_ direction: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(repeating: 0xab, count: 32)),
            salt: Data(challenge.utf8), info: Data("api-ssh/v1/\(direction)".utf8), outputByteCount: 32
        )
    }

    private func decryptedOperation() throws -> [String: Any] {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let envelope = try JSONDecoder().decode([String: String].self, from: body)
        XCTAssertEqual(envelope["challenge"], challenge)
        let nonce = try XCTUnwrap(Data(base64Encoded: envelope["iv"] ?? ""))
        let value = try XCTUnwrap(Data(base64Encoded: envelope["data"] ?? ""))
        let box = try AES.GCM.SealedBox(combined: nonce + value)
        let plain = try AES.GCM.open(box, using: key("request"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
    }

    private func respond(to operation: [String: Any], host: String?) throws -> [String: Any] {
        XCTAssertEqual(operation["op"] as? String, "external")
        XCTAssertEqual(Set(operation.keys), ["op", "request"])
        let request = try XCTUnwrap(operation["request"] as? [String: Any])
        let action = try XCTUnwrap(request["action"] as? String)
        switch action {
        case "list_sources":
            return ["ok": ["sources": [sourceJSON(hasPassword: true)]]]
        case "save_source":
            let password = request["password"] as? String
            let source: [String: Any] = [
                "id": request["id"] as? String ?? ExternalMockData.sourceID,
                "name": request["name"] as? String ?? "",
                "protocol": request["protocol"] as? String ?? "webdav",
                "url": request["url"] as? String ?? "",
                "root": request["root"] as? String ?? "",
                "username": request["username"] as? String ?? "",
                "has_password": !(password ?? "").isEmpty,
                "created_at": 1_700_000_000_000 as Int64,
                "updated_at": 1_700_000_100_000 as Int64,
            ]
            return ["ok": ["source": source]]
        case "delete_source":
            return ["ok": ["deleted": true]]
        case "page":
            return ["ok": [
                "entries": [
                    ["name": "Film.mp4", "kind": "file", "bytes": ExternalMockData.total,
                     "modified": 1_700_000_000_000 as Int64],
                    ["name": "Subs", "kind": "dir"],
                ],
                "next": "next-cursor",
            ]]
        case "stat":
            return ["ok": [
                "total": ExternalMockData.total,
                "modified": 1_700_000_000_000 as Int64,
                "version": "v1",
            ]]
        case "read":
            let path = try XCTUnwrap(request["path"] as? String)
            if path == "Film.nfo" {
                return ["ok": [
                    "data": ExternalMockData.nfo.base64EncodedString(),
                    "offset": 0, "bytes": ExternalMockData.nfo.count,
                    "total": ExternalMockData.nfo.count, "version": "v1",
                ]]
            }
            if path == "cover.png" {
                return ["ok": [
                    "data": ExternalMockData.cover.base64EncodedString(),
                    "offset": 0, "bytes": ExternalMockData.cover.count,
                    "total": ExternalMockData.cover.count, "version": "v1",
                ]]
            }
            XCTAssertEqual(path, "Film.mp4")
            let offset = (request["offset"] as? NSNumber)?.int64Value ?? 0
            let limit = (request["limit"] as? NSNumber)?.intValue ?? 4 * 1024 * 1024
            let available = max(0, ExternalMockData.total - Int(offset))
            var want = min(limit, available)
            if host == "short.invalid" { want /= 2 }
            let start = min(Int(offset), ExternalMockData.total)
            let chunk = ExternalMockData.video.subdata(in: start..<(start + want))
            return ["ok": [
                "data": chunk.base64EncodedString(),
                "offset": offset,
                "bytes": chunk.count,
                "total": ExternalMockData.total,
                "version": host == "changed.invalid" ? "v2" : "v1",
            ]]
        default:
            XCTFail("Unexpected external action \(action)")
            return ["error": "unexpected external action"]
        }
    }

    private func sourceJSON(hasPassword: Bool) -> [String: Any] {
        [
            "id": ExternalMockData.sourceID,
            "name": "客厅 NAS",
            "protocol": "smb",
            "url": "smb://nas.local/movies",
            "root": "Movies",
            "username": "guest",
            "has_password": hasPassword,
            "created_at": 1_700_000_000_000 as Int64,
            "updated_at": 1_700_000_100_000 as Int64,
        ]
    }
}
