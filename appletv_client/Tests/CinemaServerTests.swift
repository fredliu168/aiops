import CryptoKit
import Foundation
import XCTest
@testable import XingxunTV

/// Exercises TVServer.cinema's encrypted request/response path with an
/// in-process implementation of the fields documented in docs/cinema-sync.md.
final class CinemaServerTests: XCTestCase {
    private let key = String(repeating: "ab", count: 32)

    private func server() throws -> TVServer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CinemaProtocol.self]
        return try TVServer(endpoint: try XCTUnwrap(URL(string: "https://cinema.invalid/prefix/")),
                            key: key, configuration: config)
    }

    func testCinemaActionsRoundTripThroughEncryptedServer() async throws {
        let server = try server()
        let profiles = try await server.cinemaProfileList()
        XCTAssertEqual(profiles.map(\.name), ["客厅"])
        XCTAssertTrue(profiles[0].hasPin)

        let auth = try await server.cinemaCreate(name: "卧室", pin: "1234")
        XCTAssertEqual(auth.profile.name, "客厅")
        XCTAssertEqual(auth.token, String(repeating: "12", count: 32))
        XCTAssertEqual(auth.revision, 5)

        let device = CinemaDeviceInfo(id: "tv-1", name: "客厅 Apple TV", kind: "tv")
        let sync = try await server.cinemaSync(token: auth.token, device: device, since: nil)
        XCTAssertTrue(sync.reset)
        XCTAssertEqual(sync.revision, 7)
        XCTAssertEqual(sync.progress.first?.title, "甲")
        XCTAssertEqual(sync.lists.first?.kind, "favorites")
        XCTAssertEqual(sync.lists.first?.item?.serverId, "lib")

        var update = CinemaProgressUpdate(key: "imdb:tt1", time: 42.5, duration: 600)
        update.title = "甲"
        update.serverId = "lib"
        update.path = "Movies/A.mkv"
        update.year = 2020
        let outcome = try await server.cinemaProgress(token: auth.token, deviceId: "tv-1", entries: [update])
        XCTAssertEqual(outcome.revision, 8)
        XCTAssertEqual(outcome.progress?.first?.time, 42.5)
        XCTAssertEqual(outcome.lists?.first?.kind, "watched")

        let list = try await server.cinemaSetList(token: auth.token, deviceId: "tv-1", kind: "favorites",
                                                   key: "imdb:tt1", value: false, item: nil)
        XCTAssertEqual(list.revision, 9)
        XCTAssertEqual(list.list?.removed, true)

        let beat = try await server.cinemaHeartbeat(token: auth.token, device: device, state: nil)
        XCTAssertEqual(beat.commands.map(\.action), ["seek"])
        XCTAssertEqual(beat.commands.first?.value, 50)

        let state = CinemaPlaybackState(key: "imdb:tt1", title: "甲", serverId: "lib",
                                        path: "Movies/A.mkv", time: 10, duration: 600, playing: true)
        _ = try await server.cinemaHeartbeat(token: auth.token, device: device, state: state)

        let command = try await server.cinemaCommand(token: auth.token, deviceId: "tv-1", command: "seek",
                                                      value: 90, key: nil, title: nil, serverId: nil, path: nil)
        XCTAssertEqual(command.action, "seek")
        XCTAssertEqual(command.value, 90)
        let acked = try await server.cinemaAck(token: auth.token, deviceId: "tv-1", ids: ["c1", "c2"])
        XCTAssertEqual(acked, 2)
    }
}

private final class CinemaProtocol: URLProtocol, @unchecked Sendable {
    private let challenge = String(repeating: "e", count: 64)
    private let token = String(repeating: "12", count: 32)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let data: Data
            switch url.path {
            case "/prefix/v1/challenge":
                data = try JSONSerialization.data(withJSONObject: ["challenge": challenge])
            case "/prefix/v1/call":
                data = try respond(to: command())
            default:
                throw URLError(.badURL)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                         headerFields: ["Content-Type": "application/json"]))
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

    private func respond(to operation: [String: Any]) throws -> Data {
        XCTAssertEqual(operation["op"] as? String, "cinema")
        let request = try XCTUnwrap(operation["request"] as? [String: Any])
        let action = try XCTUnwrap(request["action"] as? String)
        let profile: [String: Any] = [
            "id": "0123456789abcdef", "name": "客厅",
            "color": "#F2B24C", "has_pin": true,
            "created_at": 1, "updated_at": 2,
        ]
        let result: Any
        switch action {
        case "list_profiles":
            result = ["profiles": [profile]]
        case "create_profile":
            XCTAssertEqual(request["name"] as? String, "卧室")
            XCTAssertEqual(request["pin"] as? String, "1234")
            result = ["profile": profile, "token": token, "revision": 5]
        case "sync":
            XCTAssertEqual(request["token"] as? String, token)
            XCTAssertNil(request["since"])
            let device = try XCTUnwrap(request["device"] as? [String: Any])
            XCTAssertEqual(device["id"] as? String, "tv-1")
            XCTAssertEqual(device["kind"] as? String, "tv")
            result = [
                "profile": profile, "revision": 7, "reset": true,
                "progress": [["key": "imdb:tt1", "time": 42.5, "duration": 600, "completed": false,
                              "server_id": "lib", "path": "Movies/A.mkv", "title": "甲",
                              "updated_at": 1000, "removed": false]],
                "lists": [["key": "imdb:tt1", "kind": "favorites", "removed": false, "updated_at": 1000,
                           "item": ["title": "甲", "server_id": "lib", "path": "Movies/A.mkv"]]],
            ]
        case "update_progress":
            XCTAssertEqual(request["token"] as? String, token)
            XCTAssertEqual(request["device_id"] as? String, "tv-1")
            let entries = try XCTUnwrap(request["entries"] as? [[String: Any]])
            XCTAssertEqual(entries.first?["key"] as? String, "imdb:tt1")
            XCTAssertEqual(entries.first?["title"] as? String, "甲")
            XCTAssertEqual(entries.first?["server_id"] as? String, "lib")
            result = [
                "revision": 8,
                "progress": [["key": "imdb:tt1", "time": 42.5, "duration": 600, "completed": false,
                              "server_id": "lib", "path": "Movies/A.mkv", "title": "甲",
                              "updated_at": 2000, "removed": false]],
                "lists": [["key": "imdb:tt1", "kind": "watched", "removed": false, "updated_at": 2000,
                           "item": ["title": "甲", "server_id": "lib", "path": "Movies/A.mkv"]]],
            ]
        case "set_list":
            XCTAssertEqual(request["kind"] as? String, "favorites")
            XCTAssertEqual(request["value"] as? Bool, false)
            XCTAssertEqual(request["device_id"] as? String, "tv-1")
            result = ["revision": 9, "list": ["key": "imdb:tt1", "kind": "favorites",
                                               "removed": true, "updated_at": 3000, "item": [:]]]
        case "heartbeat":
            XCTAssertEqual(request["token"] as? String, token)
            XCTAssertTrue(request.keys.contains("state"))
            if let device = request["device"] as? [String: Any], device["id"] as? String == "tv-1" {
                if request["state"] is NSNull {
                    result = ["revision": 9, "server_time": 12345,
                              "commands": [["id": "c1", "action": "seek", "value": 50,
                                            "created_at": 1000, "expires_at": 21000]]]
                } else {
                    let state = try XCTUnwrap(request["state"] as? [String: Any])
                    XCTAssertEqual(state["server_id"] as? String, "lib")
                    XCTAssertEqual(state["playing"] as? Bool, true)
                    result = ["revision": 9, "server_time": 12346, "commands": []]
                }
            } else {
                result = ["revision": 9, "server_time": 12345, "commands": []]
            }
        case "command":
            XCTAssertEqual(request["command"] as? String, "seek")
            XCTAssertEqual(request["value"] as? Double, 90)
            XCTAssertEqual(request["device_id"] as? String, "tv-1")
            result = ["command": ["id": "c3", "action": "seek", "value": 90,
                                  "created_at": 1, "expires_at": 2]]
        case "ack":
            XCTAssertEqual(request["ids"] as? [String], ["c1", "c2"])
            result = ["acked": 2]
        default:
            XCTFail("Unexpected cinema action: \(action)")
            result = [:]
        }
        let plain = try JSONSerialization.data(withJSONObject: ["ok": result])
        let box = try AES.GCM.seal(plain, using: key("response"))
        return try JSONSerialization.data(withJSONObject: [
            "challenge": challenge,
            "iv": Data(box.nonce).base64EncodedString(),
            "data": (box.ciphertext + box.tag).base64EncodedString(),
        ])
    }
}
