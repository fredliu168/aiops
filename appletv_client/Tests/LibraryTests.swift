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
}
