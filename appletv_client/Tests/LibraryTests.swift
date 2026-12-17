import Foundation
import XCTest
@testable import XingxunTV

final class LibraryTests: XCTestCase {
    func testConnectionScopeAndValidation() throws {
        let connection = try Connection(address: " https://video.example.org/api/ ",
                                        key: String(repeating: "a", count: 64),
                                        folder: " Movies/./Sci-Fi/ ").normalized()
        XCTAssertEqual(connection.address, "https://video.example.org/api/")
        XCTAssertEqual(connection.folder, "Movies/Sci-Fi")
        XCTAssertNoThrow(try connection.server())
        XCTAssertThrowsError(try Connection(folder: "/etc").normalized())
        XCTAssertThrowsError(try Connection(folder: "Films/../Private").normalized())
        XCTAssertThrowsError(try Connection(folder: "Films\\Movies").normalized())
        XCTAssertNotEqual(connection.namespace, Connection(address: connection.address, folder: "Other").namespace)
    }

    func testPreservesLocalMetadataAndChecksMovieYear() throws {
        let data = Data("""
            [{"title":"银河","original_title":"The Galaxy","release_date":"2001-01-01","poster_path":"/wrong.jpg"},
             {"title":"银河","original_title":"The Galaxy","release_date":"2021-01-01","poster_path":"/right.jpg",
              "backdrop_path":"/art.jpg","genre_ids":[878,12,28],"overview":"在线简介"}]
            """.utf8)
        let matches = try JSONDecoder().decode([MovieMetadata.Match].self, from: data)
        let source = TVMovie(path: "film.mp4", title: "The Galaxy", year: 2021,
                             genres: ["冒险"], overview: "本地简介", posterPath: "film.jpg")
        let result = MovieMetadata.merge(source, with: matches)
        XCTAssertEqual(result.posterPath, "film.jpg")
        XCTAssertEqual(result.overview, "本地简介")
        XCTAssertEqual(result.remotePoster?.absoluteString, "https://image.tmdb.org/t/p/w500/right.jpg")
        XCTAssertEqual(result.genres, ["冒险", "科幻", "动作"])
        XCTAssertEqual(MovieMetadata.merge(source, with: [matches[0]]), source)
        var other = source
        other.title = "Other"
        XCTAssertEqual(MovieMetadata.merge(other, with: matches), other)
    }

    func testEpisodeAndUnknownCategory() {
        let episode = TVMovie(path: "S02E03.mp4", title: "星海 S02E03", seriesTitle: "星海")
        XCTAssertEqual(episode.categories, ["未分类"])
        let match = MovieMetadata.Match(name: "星海", first_air_date: "2020-03-01",
                                        poster_path: "/../remote", genre_ids: [10765, 16])
        let result = MovieMetadata.merge(episode, with: [match])
        XCTAssertNil(result.remotePoster)
        XCTAssertEqual(result.year, 2020)
        XCTAssertEqual(result.categories, ["科幻", "奇幻", "动画"])
        var changed = episode
        changed.modified = 100
        XCTAssertNotEqual(changed.bookmark, episode.bookmark)
    }

    func testPosterCachePathsAreStableAndRestrictedToTMDB() throws {
        let remote = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/right.jpg"))
        let name = try XCTUnwrap(PosterCache.fileName(for: remote))
        XCTAssertEqual(PosterCache.path(for: remote), ".xingxun/posters/" + name)
        XCTAssertEqual(name, PosterCache.fileName(for: remote))
        XCTAssertEqual(name.count, 68)
        XCTAssertTrue(name.hasSuffix(".jpg"))
        XCTAssertTrue(name.dropLast(4).allSatisfy(\.isHexDigit))
        let png = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/right.png"))
        XCTAssertTrue(try XCTUnwrap(PosterCache.fileName(for: png)).hasSuffix(".png"))
        let plain = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/right"))
        XCTAssertTrue(try XCTUnwrap(PosterCache.fileName(for: plain)).hasSuffix(".jpg"))
        let backdrop = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w1280/right.jpg"))
        XCTAssertNotEqual(name, PosterCache.fileName(for: backdrop))
        for invalid in ["http://image.tmdb.org/t/p/w500/right.jpg",
                        "https://image.tmdb.org.evil.example/right.jpg",
                        "https://evil.example/right.jpg"] {
            XCTAssertNil(PosterCache.path(for: try XCTUnwrap(URL(string: invalid))))
        }
    }

    func testSitePosterCacheNameFollowsMoviePath() {
        let movie = TVMovie(path: "Multimedia/Movie/Film.mkv", title: "Film")
        let name = PosterCache.siteFileName(for: movie)
        XCTAssertEqual(name.count, 68)
        XCTAssertTrue(name.hasSuffix(".jpg"))
        XCTAssertTrue(name.dropLast(4).allSatisfy(\.isHexDigit))
        XCTAssertEqual(PosterCache.sitePath(for: movie), ".xingxun/posters/" + name)
        var retitled = movie
        retitled.title = "Another Title"
        XCTAssertEqual(PosterCache.siteFileName(for: retitled), name)
        let moved = TVMovie(path: "Multimedia/Movie/Other.mkv", title: "Film")
        XCTAssertNotEqual(PosterCache.siteFileName(for: moved), name)
    }

    func testServerMetadataAddsGenresByMoviePath() throws {
        let data = Data("""
            {"version":1,"movies":{
              "Movies/A.mkv":{"title":"星际穿越 Interstellar","overview":"一支探险队穿越虫洞寻找新家园。","genres":["电影","剧情","科幻"]},
              "Movies/B.mkv":{"genres":["动作"]},
              "Movies/C.mkv":{"genres":[]},
              "Movies/D.mkv":{"title":"只有片名"}
            }}
            """.utf8)
        let metadata = try JSONDecoder().decode(ServerMetadata.self, from: data)
        let a = TVMovie(path: "Movies/A.mkv", title: "A", genres: ["未分类"])
        let b = TVMovie(path: "Movies/B.mkv", title: "B", genres: ["电视剧"])
        let c = TVMovie(path: "Movies/C.mkv", title: "C")
        let d = TVMovie(path: "Movies/D.mkv", title: "D", genres: ["动作"])
        let other = TVMovie(path: "Movies/Other.mkv", title: "Other")
        let result = metadata.applying(to: [a, b, c, d, other])
        XCTAssertEqual(result[0].title, "星际穿越 Interstellar")
        XCTAssertEqual(result[0].overview, "一支探险队穿越虫洞寻找新家园。")
        XCTAssertEqual(result[0].genres, ["电影", "剧情", "科幻"])
        XCTAssertEqual(result[1].genres, ["电视剧", "动作"])
        XCTAssertEqual(result[2].genres, [])
        XCTAssertEqual(result[3].title, "只有片名")
        XCTAssertEqual(result[3].genres, ["动作"])
        XCTAssertEqual(result[4].title, "Other")
        let future = try JSONDecoder().decode(ServerMetadata.self,
                                              from: Data(#"{"version":99,"movies":{"Movies/A.mkv":{"genres":["动作"]}}}"#.utf8))
        XCTAssertEqual(future.applying(to: [a]), [a])
    }

    func testLibraryCacheRoundTripAndRemoval() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let movies = [
            TVMovie(path: "Movies/Old.mkv", title: "旧片", genres: ["科幻"], bytes: 10, modified: 20),
            TVMovie(path: "Movies/New.mp4", title: "新片",
                    remotePoster: URL(string: "https://example.invalid/poster.jpg")!)
        ]
        let savedAt = Date(timeIntervalSince1970: 1234)

        try LibraryCache.save(movies, namespace: "scope", complete: true, savedAt: savedAt, to: base)
        let snapshot = try XCTUnwrap(LibraryCache.load(namespace: "scope", from: base))
        XCTAssertEqual(snapshot.movies, movies)
        XCTAssertTrue(snapshot.complete)
        XCTAssertEqual(snapshot.savedAt.timeIntervalSince1970, 1234, accuracy: 0.001)
        XCTAssertNil(LibraryCache.load(namespace: "other", from: base))

        try LibraryCache.save([], namespace: "scope", complete: false,
                              savedAt: Date(timeIntervalSince1970: 5678), to: base)
        let partial = try XCTUnwrap(LibraryCache.load(namespace: "scope", from: base))
        XCTAssertFalse(partial.complete)
        XCTAssertTrue(partial.movies.isEmpty)

        try LibraryCache.remove(namespace: "scope", from: base)
        XCTAssertNil(LibraryCache.load(namespace: "scope", from: base))
    }

    func testLibraryCacheDefaultLocationIsWritable() throws {
        let namespace = "test-\(UUID().uuidString)"
        let movie = TVMovie(path: "Movies/Test.mkv", title: "测试")
        try LibraryCache.save([movie], namespace: namespace, complete: true)
        defer { try? LibraryCache.remove(namespace: namespace) }
        let snapshot = try XCTUnwrap(LibraryCache.load(namespace: namespace))
        XCTAssertEqual(snapshot.movies, [movie])
    }
}
