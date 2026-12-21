import XCTest
@testable import XingxunTV

final class CinemaSyncTests: XCTestCase {
    func testCanonicalOriginMatchesAcrossEquivalentAddresses() {
        let key = String(repeating: "ab", count: 32)
        let first = Connection(address: " https://Example.COM:443/api/ ", key: key, folder: "Movies")
        let second = Connection(address: "https://example.com:443/api", key: key, folder: "Other")
        XCTAssertEqual(first.canonicalOrigin, "https://example.com:443/api")
        XCTAssertEqual(first.canonicalOrigin, second.canonicalOrigin)
        XCTAssertEqual(first.originID.count, 16)
        XCTAssertEqual(first.originID, second.originID)
        // The folder is intentionally excluded: the path fallback key should
        // match Mac, which only knows the server origin and the file path.
        XCTAssertNotEqual(first.namespace, second.namespace)
        XCTAssertEqual(TVMovie(path: "Movies/A.mkv", title: "", originID: first.originID).syncKey,
                       TVMovie(path: "Movies/A.mkv", title: "", originID: second.originID).syncKey)
    }

    func testSyncKeyMatchesMacPathIdentityAndMetadataDeduplicates() {
        var a = TVMovie(path: "Movies/Film.mkv", title: "群星尽头", year: 2026, sourceID: "server-a")
        // Metadata can differ between devices; the file's sync key must not.
        let sameFileOtherMetadata = TVMovie(path: "Movies/Film.mkv", title: "A different label",
                                            year: 2027, sourceID: "server-a")
        XCTAssertEqual(a.syncKey, sameFileOtherMetadata.syncKey)
        XCTAssertEqual(a.listID, sameFileOtherMetadata.listID)

        let b = TVMovie(path: "media/other-name.mp4", title: "群星尽头", year: 2026, sourceID: "server-b")
        XCTAssertNotEqual(a.syncKey, b.syncKey)
        XCTAssertEqual(a.dedupeKey, b.dedupeKey)
        XCTAssertEqual(a.syncKey, "path:server-a:" + String(a.syncKey.suffix(16)))

        a.imdbID = "tt1234567"
        var bWithIMDb = b
        bWithIMDb.imdbID = "TT1234567"
        XCTAssertEqual(a.dedupeKey, "imdb:tt1234567")
        XCTAssertEqual(a.dedupeKey, bWithIMDb.dedupeKey)
        // The sync key deliberately stays path-based, so Mac can derive it.
        XCTAssertTrue(a.syncKey.hasPrefix("path:server-a:"))

        let movie = TVMovie(path: "A.mkv", title: "A", tmdbID: 42, sourceID: "one")
        let other = TVMovie(path: "B.mkv", title: "A", tmdbID: 42, sourceID: "two")
        XCTAssertEqual(movie.dedupeKey, "tmdb:movie:42")
        XCTAssertEqual(movie.dedupeKey, other.dedupeKey)
        XCTAssertNotEqual(movie.syncKey, other.syncKey)
        XCTAssertNotEqual(movie.listID, other.listID)

        let episode = TVMovie(path: "show/s01e02.mkv", title: "剧名 S01E02", seriesTitle: "剧名",
                              season: 1, episode: 2, sourceID: "one")
        let sameOnOtherServer = TVMovie(path: "other/s01e02.mkv", title: "剧名 S01E02",
                                        seriesTitle: "剧名", season: 1, episode: 2, sourceID: "two")
        XCTAssertEqual(episode.dedupeKey, "series:剧名:s1e2")
        XCTAssertEqual(episode.dedupeKey, sameOnOtherServer.dedupeKey)
        XCTAssertNotEqual(episode.syncKey, sameOnOtherServer.syncKey)
        XCTAssertNotEqual(episode.listID, TVMovie(path: "show/s01e03.mkv", title: "剧名 S01E03",
                                                 seriesTitle: "剧名", season: 1, episode: 3).listID)

        // Shared test vector with desktop_client/test/cinema_sync_test.dart:
        // both clients must derive exactly this key for a metadata-free file.
        let connection = Connection(address: "https://cloud.example.com:8443/Library/",
                                    key: String(repeating: "ab", count: 32))
        var pathOnly = TVMovie(path: "Movies/三体 (2023).mkv", title: "三体", year: 2023)
        pathOnly.originID = connection.originID
        XCTAssertEqual(pathOnly.syncKey, "path:d997f9f62c7cee56:e312c53cd62d2f2d")

        let looseA = TVMovie(path: "Temp.mkv", title: "", sourceID: "one")
        let looseB = TVMovie(path: "Temp.mkv", title: "", sourceID: "two")
        XCTAssertNotEqual(looseA.syncKey, looseB.syncKey)
        XCTAssertTrue(looseA.syncKey.hasPrefix("path:one:"))
        XCTAssertEqual(looseA.dedupeKey, looseA.syncKey)
    }

    func testShelfIdentifiersFollowTheSourceFile() {
        let first = TVMovie(path: "A/Star.mkv", title: "星光", year: 2020, sourceID: "server")
        let moved = TVMovie(path: "B/Renamed.mkv", title: "星光", year: 2020, sourceID: "server")
        var lists = PersonalLists()
        lists.toggle(.favorites, id: first.listID)
        lists.toggle(.later, id: first.listID)
        lists.viewed(first.listID, completed: true)
        XCTAssertEqual(lists.movies(.favorites, in: [first]), [first])
        XCTAssertTrue(lists.movies(.favorites, in: [moved]).isEmpty)
        XCTAssertNotEqual(first.listID, moved.listID)
        XCTAssertTrue(lists.later.isEmpty)
        XCTAssertNotNil(lists.watched[first.listID])
    }

    func testLegacyShelfAndHistoryIdentifiersMigrateWithoutLosingEntries() {
        let movie = TVMovie(path: "Movies/Old.mkv", title: "旧片", year: 2019,
                            sourceID: "server")
        XCTAssertNotEqual(movie.legacyListID, movie.listID)
        var lists = PersonalLists()
        lists.toggle(.favorites, id: movie.legacyListID)
        lists.viewed(movie.legacyListID, completed: false)
        XCTAssertTrue(lists.migrate(from: movie.legacyListID, to: movie.listID))
        XCTAssertNotNil(lists.favorites[movie.listID])
        XCTAssertNil(lists.favorites[movie.legacyListID])
        XCTAssertNotNil(lists.watched[movie.listID])
        // Migrating again is a no-op.
        XCTAssertFalse(lists.migrate(from: movie.legacyListID, to: movie.listID))
    }

    func testCinemaRequestUsesDiscriminatorAndCommandField() throws {
        var request = CinemaRequest(action: "command")
        request.token = "token"
        request.deviceId = "tv-1"
        request.command = "seek"
        request.value = .number(123.5)
        request.key = "tmdb:movie:42"
        request.title = "Title"
        request.serverId = "lib"
        request.path = "Movies/Film.mkv"
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(object["action"] as? String, "command")
        XCTAssertEqual(object["command"] as? String, "seek")
        XCTAssertEqual(object["device_id"] as? String, "tv-1")
        XCTAssertEqual(object["server_id"] as? String, "lib")
        XCTAssertEqual(object["value"] as? Double, 123.5)
        XCTAssertNil(object["ids"])

        var list = CinemaRequest(action: "set_list")
        list.kind = "favorites"
        list.key = "imdb:tt1"
        list.value = .flag(true)
        let listObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(list)) as? [String: Any])
        XCTAssertEqual(listObject["value"] as? Bool, true)
        XCTAssertEqual(listObject["key"] as? String, "imdb:tt1")

        // A heartbeat without a player must send an explicit null so the phone
        // clears "now playing" instead of seeing the previous snapshot forever.
        let heartbeat = CinemaRequest(action: "heartbeat")
        let heartbeatObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(heartbeat)) as? [String: Any])
        XCTAssertTrue(heartbeatObject.keys.contains("state"))
        XCTAssertTrue(heartbeatObject["state"] is NSNull)

        var playing = CinemaRequest(action: "heartbeat")
        playing.state = CinemaPlaybackState(key: "k", title: "甲", serverId: "lib", path: "A.mkv",
                                            time: 3, duration: 10, playing: true)
        let playingObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(playing)) as? [String: Any])
        let state = try XCTUnwrap(playingObject["state"] as? [String: Any])
        XCTAssertEqual(state["server_id"] as? String, "lib")
        XCTAssertEqual(state["playing"] as? Bool, true)
    }

    func testSyncReplyAndHeartbeatDecodeServerShape() throws {
        let sync = Data("""
        {
          "profile": {"id":"abc","name":"客厅","color":"#F2B24C","has_pin":false,
                      "created_at":1,"updated_at":2},
          "revision": 7, "reset": true,
          "progress": [{"key":"imdb:tt1","time":120.5,"duration":600,"completed":false,
                         "server_id":"lib","path":"A.mkv","title":"甲","updated_at":3000,"removed":false}],
          "lists": [{"key":"imdb:tt1","kind":"favorites","removed":false,
                     "updated_at":4000,"item":{"title":"甲","year":2020,"server_id":"lib","path":"A.mkv"}},
                    {"key":"imdb:tt2","kind":"later","removed":true,"updated_at":5000}]
        }
        """.utf8)
        let reply = try JSONDecoder().decode(CinemaSyncReply.self, from: sync)
        XCTAssertEqual(reply.profile?.name, "客厅")
        XCTAssertEqual(reply.revision, 7)
        XCTAssertTrue(reply.reset)
        XCTAssertEqual(reply.progress.first?.time, 120.5)
        XCTAssertEqual(reply.lists.first?.item?.title, "甲")
        XCTAssertNil(reply.lists.last?.item)

        let heartbeat = Data("""
        {"revision":9,"server_time":123456,
         "commands":[{"id":"c1","action":"seek","value":50,"key":"imdb:tt1","title":"甲",
                      "server_id":"lib","path":"A.mkv","created_at":1000,"expires_at":21000},
                     {"id":"c2","action":"toggle","created_at":1001,"expires_at":21001}]}
        """.utf8)
        let beat = try JSONDecoder().decode(CinemaHeartbeatReply.self, from: heartbeat)
        XCTAssertEqual(beat.revision, 9)
        XCTAssertEqual(beat.serverTime, 123456)
        XCTAssertEqual(beat.commands.map(\.action), ["seek", "toggle"])
        XCTAssertEqual(beat.commands.first?.value, 50)
        XCTAssertNil(beat.commands.last?.value)

        let devices = Data("""
        {"server_time":5,"devices":[{"id":"tv","name":"客厅 Apple TV","kind":"tv",
         "last_seen":1,"online":true,"state":{"key":"k","title":"甲","server_id":"lib",
         "path":"A.mkv","time":10,"duration":100,"playing":true}}]}
        """.utf8)
        let list = try JSONDecoder().decode(CinemaDevicesReply.self, from: devices)
        XCTAssertTrue(try XCTUnwrap(list.devices.first).online)
        XCTAssertEqual(list.devices.first?.state?.playing, true)
        XCTAssertTrue(try XCTUnwrap(list.devices.first).isRemoteTarget)
    }

    @MainActor
    func testRemoteOpenFindsMovieByContentKeyAndRecordsStartPosition() async {
        let library = Library()
        let movie = TVMovie(path: "A.mkv", title: "遥控影片", year: 2024, sourceID: "lib1")
        library.restore(LibrarySnapshot(movies: [movie], savedAt: Date(), complete: true), sourceID: "lib1")
        let command = CinemaCommand(id: "c", action: "open", value: 42, key: movie.syncKey,
                                    title: movie.title, serverId: "lib1", path: movie.path,
                                    createdAt: 0, expiresAt: 100)
        let opened = await library.cinema.onOpenMovie?(command) ?? false
        XCTAssertTrue(opened)
        XCTAssertEqual(library.remoteOpen?.start, 42)
        XCTAssertEqual(library.remoteOpen?.movie.syncKey, movie.syncKey)
        XCTAssertEqual(library.remoteOpenToken, 1)
        library.consumeRemoteOpen()
        XCTAssertNil(library.remoteOpen)
    }

    @MainActor
    func testMultiServerSnapshotsDeduplicateIntoOneUnifiedLibrary() async {
        let library = Library()
        let a = TVMovie(path: "Movies/Film.mkv", title: "同一部电影", year: 2025, sourceID: "lib-a")
        var b = a
        b = TVMovie(path: "Other/Film.mp4", title: "同一部电影", year: 2025, sourceID: "lib-b")
        let bRecord = TVMovie(path: "Other/Extra.mkv", title: "另一部电影", year: 2024, sourceID: "lib-b")
        library.restore(LibrarySnapshot(movies: [a], savedAt: Date(), complete: true), sourceID: "lib-a")
        library.restore(LibrarySnapshot(movies: [b, bRecord], savedAt: Date(), complete: true), sourceID: "lib-b")
        XCTAssertEqual(library.movies.map(\.title).sorted(), ["另一部电影", "同一部电影"])
        XCTAssertEqual(library.genres, ["未分类"])
    }
}
