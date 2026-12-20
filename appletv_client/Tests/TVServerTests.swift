import CryptoKit
import Foundation
import XCTest
@testable import XingxunTV

final class TVServerTests: XCTestCase {
    private let key = String(repeating: "ab", count: 32)

    private func server(_ host: String = "library.invalid") throws -> TVServer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LibraryProtocol.self]
        let endpoint = URL(string: "https://\(host)/prefix/")!
        return try TVServer(endpoint: endpoint, key: key, configuration: config)
    }

    func testAddressAndKeyValidation() throws {
        for address in ["http://example.com", "ftp://example.com", "https://name:pass@example.com",
                        "https://example.com/?key=value", "https://example.com/#fragment"] {
            XCTAssertThrowsError(try TVServer(endpoint: XCTUnwrap(URL(string: address)), key: key))
        }
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8010"))
        XCTAssertNoThrow(try TVServer(endpoint: endpoint, key: "\n\(key.uppercased())\n"))
        XCTAssertThrowsError(try TVServer(endpoint: endpoint, key: String(key.dropLast())))
        XCTAssertThrowsError(try TVServer(endpoint: endpoint, key: String(repeating: "z", count: 64)))
    }

    func testSavedConnectionsWithAndWithoutCertificatePin() throws {
        let legacy = Data("""
            {"address":"https://library.invalid","key":"\(key)","folder":"Movies","tmdbToken":""}
            """.utf8)
        var connection = try JSONDecoder().decode(Connection.self, from: legacy)
        XCTAssertNil(connection.certificateSHA256)
        XCTAssertNoThrow(try connection.server())

        let digest = Data(repeating: 0xab, count: 32)
        connection.certificateSHA256 = digest
        let encoded = try JSONEncoder().encode(connection.normalized())
        let saved = try JSONDecoder().decode(Connection.self, from: encoded)
        XCTAssertEqual(saved.certificateSHA256, digest)
        XCTAssertNoThrow(try saved.server())
    }

    func testServerRejectsInvalidOrNonHTTPSPins() {
        var connection = Connection(address: "https://library.invalid", key: key)
        for count in [0, 31, 33] {
            connection.certificateSHA256 = Data(repeating: 0xab, count: count)
            XCTAssertThrowsError(try connection.server())
        }
        connection.address = "http://127.0.0.1"
        connection.certificateSHA256 = Data(repeating: 0xab, count: 32)
        XCTAssertThrowsError(try connection.server())
    }

    func testEditingCertificateFingerprint() throws {
        var connection = Connection()
        try connection.setFingerprint(" " + key + "\n")
        let formatted = Array(repeating: "AB", count: 32).joined(separator: ":")
        XCTAssertEqual(connection.fingerprint, formatted)
        try connection.setFingerprint(formatted)
        XCTAssertThrowsError(try connection.setFingerprint("::"))
        XCTAssertThrowsError(try connection.setFingerprint("invalid"))
        XCTAssertEqual(connection.certificateSHA256, Data(repeating: 0xab, count: 32))
        try connection.setFingerprint(" ")
        XCTAssertNil(connection.certificateSHA256)
    }

    func testPinRequiresMatchingHostPortAndCertificate() throws {
        let certificate = Data("test certificate".utf8)
        let digest = Data(SHA256.hash(data: certificate))
        let endpoint = try XCTUnwrap(URL(string: "https://library.invalid:8443/media"))
        let pin = try ServerCertificatePin(endpoint: endpoint, digest: digest)
        XCTAssertTrue(pin.matches(host: "LIBRARY.invalid", port: 8443, certificateDER: certificate))
        XCTAssertFalse(pin.matches(host: "other.invalid", port: 8443, certificateDER: certificate))
        XCTAssertFalse(pin.matches(host: "library.invalid", port: 443, certificateDER: certificate))
        XCTAssertFalse(pin.matches(host: "library.invalid", port: 8443, certificateDER: Data("other".utf8)))

        let standard = try XCTUnwrap(URL(string: "https://library.invalid"))
        let defaultPin = try ServerCertificatePin(endpoint: standard, digest: digest)
        XCTAssertTrue(defaultPin.matches(host: "library.invalid", port: 443, certificateDER: certificate))
    }

    func testEmptyPathUsesWorkspaceRootAndPreservesCursor() async throws {
        let page = try await server().page(path: "", after: "第一部")
        XCTAssertEqual(page.entries.first?.name, "第二部.mp4")
        XCTAssertEqual(page.next, "第二部.mp4")
    }

    func testInvalidReplyAuthenticationIsRejected() async throws {
        for host in ["challenge.invalid", "ciphertext.invalid"] {
            do {
                _ = try await server(host).page(path: "", after: "第一部")
                XCTFail("Should not accept a mismatched or modified envelope")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains(key))
            }
        }
    }

    func testSidecarsAndThumbnailsUseTheEncryptedAPI() async throws {
        let source = try server()
        let nfo = try await source.smallFile(path: "movie.nfo", limit: 1024)
        XCTAssertEqual(nfo, Data("<movie/>".utf8))
        let image = try await source.thumbnail(path: "cover.png")
        XCTAssertEqual(image, Data([0x89, 0x50, 0x4e, 0x47]))
        do {
            _ = try await source.smallFile(path: "movie.nfo", limit: 3)
            XCTFail("Should enforce the requested size limit")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("文件过大"))
        }
    }

    func testPosterCacheIsStoredAndListedOnTheServer() async throws {
        let server = try server()
        let remote = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg"))
        let image = Data([0xff, 0xd8, 0xff, 0xd9])
        let stored = await server.cacheArtwork(image, for: remote)
        XCTAssertTrue(stored)
        let entries = try await server.list(path: PosterCache.directory)
        XCTAssertEqual(entries.map(\.name), [try XCTUnwrap(PosterCache.fileName(for: remote))])
        let oversized = Data(repeating: 0, count: PosterCache.maxBytes + 1)
        let rejected = await server.cacheArtwork(oversized, for: remote)
        XCTAssertFalse(rejected)
    }

    func testSubtitleCacheUsesHiddenWorkspaceFolder() async throws {
        let server = try server()
        let path = SubtitleCache.directory + "/" + String(repeating: "a", count: 64) + ".vtt"
        let data = Data("WEBVTT\n\n".utf8)
        let stored = await server.cacheFile(data, at: path, limit: SubtitleCache.maxBytes)
        XCTAssertTrue(stored)
        let rejected = await server.cacheFile(data, at: ".xingxun/other/x.vtt", limit: SubtitleCache.maxBytes)
        XCTAssertFalse(rejected)
        let tooBig = await server.cacheFile(Data(repeating: 0, count: 16), at: path, limit: 4)
        XCTAssertFalse(tooBig)
    }

    func testLargeSeekAndFileConsistency() async throws {
        let file = try await server().stream(path: "movie.mp4")
        XCTAssertEqual(file.total, 13_809_745_920)
        let tail = try await file.read(offset: file.total - 4)
        XCTAssertEqual(tail, Data([1, 2, 3, 4]))
        let eof = try await file.read(offset: file.total)
        XCTAssertTrue(eof.isEmpty)
        // The fixture returns a changed version, a short block and a changed total.
        for offset in [file.total - 3, file.total - 2, file.total - 1, -1, file.total + 1] {
            do {
                _ = try await file.read(offset: offset)
                XCTFail("Unexpectedly returned bytes for offset \(offset)")
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
        }
    }

    func testMatroskaWithoutServerTranscodingCanReadOriginal() async throws {
        let file = try await server("original.invalid").stream(path: "movie.mkv")
        XCTAssertNil(file.videoSegments)
        let tail = try await file.read(offset: file.total - 4)
        XCTAssertEqual(tail, Data([1, 2, 3, 4]))
    }

    func testMatroskaProbeAndSegmentsUseTheStreamToken() async throws {
        let stream = try await server().stream(path: "movie.mkv")
        let segments = try XCTUnwrap(stream.videoSegments)
        XCTAssertEqual(segments.videoInfo,
                       VideoStreamInfo(durationMs: 12000, width: 1920, height: 1080))
        let ts = try await segments.segment(height: 720, index: 2)
        XCTAssertEqual(ts, Data([0x47, 0x40, 0x00, 0x10]))

        let mp4 = try await server().stream(path: "movie.mp4")
        XCTAssertNil(mp4.videoSegments)
    }
}

// A local encrypted peer, independent of the production Codable models.
private final class LibraryProtocol: URLProtocol, @unchecked Sendable {
    private let challenge = String(repeating: "a", count: 64)
    private let ticket = String(repeating: "b", count: 64)
    private let mkvTicket = String(repeating: "c", count: 64)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.httpMethod, "POST")
            var headers = ["Content-Type": "application/json"]
            let data: Data
            switch url.path {
            case "/prefix/v1/challenge":
                data = try JSONSerialization.data(withJSONObject: ["challenge": challenge])
            case "/prefix/v1/call":
                data = try respond(to: command(), host: url.host)
            case "/prefix/v1/data":
                let authorization = request.value(forHTTPHeaderField: "Authorization")
                if authorization == "Bearer " + mkvTicket {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Offset"), "0")
                    headers["X-Total"] = "261846"
                    headers["X-Version"] = "matroska"
                    if let height = request.value(forHTTPHeaderField: "X-Video-Height") {
                        XCTAssertEqual(height, "720")
                        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Video-Segment"), "2")
                        XCTAssertNil(request.value(forHTTPHeaderField: "X-Probe"))
                        headers["Content-Type"] = "video/mp2t"
                        data = Data([0x47, 0x40, 0x00, 0x10])
                    } else {
                        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Probe"), "1")
                        headers["X-Video-Hls"] = "1"
                        headers["X-Video-Duration-Ms"] = "12000"
                        headers["X-Video-Width"] = "1920"
                        headers["X-Video-Height"] = "1080"
                        data = Data()
                    }
                } else {
                    XCTAssertEqual(authorization, "Bearer " + ticket)
                    let total: Int64 = 13_809_745_920
                    let start = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Offset").flatMap(Int64.init))
                    let remaining = total - start
                    headers["X-Total"] = String(remaining == 1 ? total + 1 : total)
                    headers["X-Version"] = remaining == 3 ? "changed" : "initial"
                    if request.value(forHTTPHeaderField: "X-Probe") == "1" {
                        XCTAssertEqual(start, 0)
                        data = Data()
                    } else {
                        switch remaining {
                        case 4: data = Data([1, 2, 3, 4])
                        case 3: data = Data([2, 3, 4])
                        case 2: data = Data([3])
                        case 1: data = Data([4, 5])
                        default: throw URLError(.badURL)
                        }
                    }
                }
            default: throw URLError(.badURL)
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

    private func command() throws -> [String: Any] {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 512)
            while true {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(contentsOf: buffer.prefix(n))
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

    private func respond(to operation: [String: Any], host: String?) throws -> Data {
        let result: Any
        switch operation["op"] as? String {
        case "read":
            XCTAssertEqual(operation["path"] as? String, "movie.nfo")
            result = ["data": Data("<movie/>".utf8).base64EncodedString()]
        case "mkdir":
            XCTAssertTrue([".xingxun", ".xingxun/posters", SubtitleCache.directory]
                .contains(operation["path"] as? String ?? ""))
            result = true
        case "upload":
            let payload = try XCTUnwrap(operation["data"] as? String)
            let path = try XCTUnwrap(operation["path"] as? String)
            if path.hasPrefix(SubtitleCache.directory + "/") {
                XCTAssertEqual(Data(base64Encoded: payload), Data("WEBVTT\n\n".utf8))
                result = ["bytes": 8]
            } else {
                let remote = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg"))
                XCTAssertEqual(path, PosterCache.path(for: remote))
                XCTAssertEqual(Data(base64Encoded: payload), Data([0xff, 0xd8, 0xff, 0xd9]))
                result = ["bytes": 4]
            }
        case "list":
            let remote = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg"))
            XCTAssertEqual(operation["path"] as? String, PosterCache.directory)
            result = [["name": try XCTUnwrap(PosterCache.fileName(for: remote)), "kind": "file"]]
        case "thumbnail":
            XCTAssertEqual(operation["path"] as? String, "cover.png")
            result = ["data": Data([0x89, 0x50, 0x4e, 0x47]).base64EncodedString()]
        case "transfer":
            let file = try XCTUnwrap(operation["file"] as? [String: Any])
            let path = try XCTUnwrap(file["path"] as? String)
            XCTAssertEqual(file["direction"] as? String, "download")
            XCTAssertTrue(["movie.mp4", "movie.mkv"].contains(path))
            XCTAssertEqual(file["stream"] as? Bool, true)
            result = ["token": path == "movie.mkv" && host != "original.invalid" ? mkvTicket : ticket]
        default:
            XCTAssertEqual(operation["op"] as? String, "page")
            XCTAssertEqual(operation["hide_hidden"] as? Bool, true)
            XCTAssertEqual(operation["path"] as? String, ".")
            XCTAssertEqual(operation["after"] as? String, "第一部")
            result = ["next": "第二部.mp4", "entries": [["name": "第二部.mp4", "kind": "file"]]]
        }
        let plain = try JSONSerialization.data(withJSONObject: ["ok": result])
        let box = try AES.GCM.seal(plain, using: key("response"))
        var encrypted = box.ciphertext + box.tag
        if host == "ciphertext.invalid" { encrypted[encrypted.startIndex] ^= 1 }
        return try JSONSerialization.data(withJSONObject: [
            "challenge": host == "challenge.invalid" ? String(repeating: "c", count: 64) : challenge,
            "iv": Data(box.nonce).base64EncodedString(),
            "data": encrypted.base64EncodedString(),
        ])
    }
}
