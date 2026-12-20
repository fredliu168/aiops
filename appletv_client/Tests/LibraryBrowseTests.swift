import XCTest
@testable import XingxunTV

final class LibraryBrowseTests: XCTestCase {
    func testSearchMatchesMultipleFieldsWithoutSendingQueries() {
        let movie = TVMovie(path: "影片/Orion.mkv", title: "北方", year: 2020, genres: ["冒险"], actors: ["André"],
                            directors: ["苏舟"], collection: "星图")
        XCTAssertTrue(movie.matches("  北方    2020   ANDRE "))
        XCTAssertTrue(movie.matches("星图 冒险 苏舟 orion"))
        XCTAssertFalse(movie.matches("北方 2021"))
        XCTAssertTrue(movie.matches(""))
    }

    func testListsSurviveRelaunchAreScopedAndKeepCompletedFilms() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let movie = TVMovie(path: "星光.mkv", title: "星光")
        var lists = PersonalLists()
        lists.toggle(.favorites, id: movie.listID)
        lists.toggle(.later, id: movie.listID)
        lists.viewed(movie.listID, completed: false)
        XCTAssertEqual(lists.movies(.later, in: [movie]), [movie])
        lists.viewed(movie.listID, completed: true)
        XCTAssertTrue(lists.later.isEmpty)
        XCTAssertEqual(lists.movies(.watched, in: [movie]), [movie])
        lists.save("serverA", defaults: defaults)
        let reloaded = PersonalLists.load("serverA", defaults: defaults)
        XCTAssertEqual(lists, reloaded)
        XCTAssertTrue(PersonalLists.load("serverB", defaults: defaults).favorites.isEmpty)
        var revised = movie
        revised.modified = 200
        XCTAssertEqual(reloaded.movies(.favorites, in: [revised]), [revised])
        lists.toggle(.favorites, id: movie.listID)
        XCTAssertTrue(lists.favorites.isEmpty)
    }

    func testSeasonsSpecialsAndNaturalEpisodeOrder() throws {
        let numbers: [(Int, Int)] = [(2, 2), (1, 11), (0, 1), (1, 3)]
        let episodes = numbers.map { season, episode in
            TVMovie(path: "\(season)-\(episode).mp4", title: "测试", seriesTitle: "北方", season: season, episode: episode)
        }
        let group = try XCTUnwrap(LibraryGroup.groups(.series, in: episodes).first)
        XCTAssertEqual(group.seasons, [0, 1, 2])
        XCTAssertEqual(group.items.compactMap(\.episode), [1, 3, 11, 2])
        XCTAssertTrue(LibraryGroup.groups(.collection, in: episodes).isEmpty)
    }

    func testCollectionsFromMetadataAndNumberedSequels() {
        let movies = [TVMovie(path: "1", title: "星海2", year: 2007),
                      TVMovie(path: "2", title: "星海", year: 2004),
                      TVMovie(path: "3", title: "旧城", year: 2020, collection: "旅行"),
                      TVMovie(path: "4", title: "远方", year: 2010, collection: "旅行"),
                      TVMovie(path: "5", title: "同名"), TVMovie(path: "6", title: "同名"),
                      TVMovie(path: "7", title: "独立影片")]
        let groups = LibraryGroup.groups(.collection, in: movies)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first { $0.id.name == "星海" }?.items.map(\.path), ["2", "1"])
        XCTAssertEqual(groups.first { $0.id.name == "旅行" }?.items.map(\.path), ["4", "3"])
    }

    func testServerDetailsAndTMDBFillGaps() throws {
        let movie = TVMovie(path: "A", title: "A")
        let metadata = try JSONDecoder().decode(ServerMetadata.self, from: Data("""
        {"movies":{"A":{"rating":8.6,"actors":["陈星"],"directors":"bad field","skips":{"introEnd":60}},
        "B":{"overview":"仍能读取"}}}
        """.utf8))
        let updated = metadata.applying(to: [movie, TVMovie(path: "B", title: "B")])
        XCTAssertEqual(updated[1].overview, "仍能读取")
        let details = try JSONDecoder().decode(MovieMetadata.Details.self, from: Data("""
        {"vote_average":7,"belongs_to_collection":{"name":"银河"},
        "credits":{"cast":[{"name":"Lee"}],"crew":[{"name":"Li","job":"Writer"},{"name":"Xu","job":"Director"}]}}
        """.utf8))
        let result = details.applying(to: updated[0])
        XCTAssertEqual(result.directors, ["Xu"])
        XCTAssertEqual(result.actors, ["陈星"])
        XCTAssertEqual(result.rating, 8.6)
        XCTAssertEqual(result.collection, "银河")
        XCTAssertEqual(result.skips?.introEnd, 60)
    }

    func testSkipsOnlyKnownIntervalsOnceAndPreservesAfterCredits() {
        var markers = SkipMarkers()
        markers.addChapter("Chapter 1", start: 0, end: 70)
        markers.addChapter("片头曲", start: 10, end: 40)
        markers.addChapter("End Credits", start: 450, end: 490)
        var session = SkipSession(markers)
        XCTAssertNil(session.destination(at: 0, duration: 500))
        XCTAssertEqual(session.destination(at: 11, duration: 500), 40)
        XCTAssertNil(session.destination(at: 11, duration: 500))
        XCTAssertEqual(session.destination(at: 450, duration: 500), 490)
        XCTAssertNil(session.destination(at: 495, duration: 500))
        var manual = SkipSession(SkipMarkers(introEnd: 90, creditsStart: 420))
        manual.markers.merge(markers)
        XCTAssertEqual(manual.destination(at: 0, duration: 500), 90)
        XCTAssertEqual(manual.destination(at: 428, duration: 500), 500)
        var invalid = SkipSession(SkipMarkers(introEnd: 9000, creditsStart: -1))
        XCTAssertNil(invalid.destination(at: 5, duration: 500))
    }

    @MainActor
    func testOldSnapshotRestoresEpisodeNumbersAndDiscoveryDate() async throws {
        let library = Library()
        let movie = TVMovie(path: "show.mp4", title: "星空 S02E05", seriesTitle: "星空")
        let date = Date(timeIntervalSince1970: 100)
        library.restore(LibrarySnapshot(movies: [movie], savedAt: date, complete: true))
        let item = try XCTUnwrap(library.movies.first)
        XCTAssertEqual(item.season, 2)
        XCTAssertEqual(item.episode, 5)
        XCTAssertEqual(item.addedAt, date)
    }
}
