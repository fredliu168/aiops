import XCTest
@testable import XingxunTV

final class MovieDetailTests: XCTestCase {
    func testRelatedMoviesPreferMoreSharedCategories() {
        let current = TVMovie(path: "current.mkv", title: "Current",
                              genres: ["科幻", "动作"], modified: 30)
        let both = TVMovie(path: "both.mkv", title: "Both",
                           genres: ["动作", "科幻"], modified: 1)
        let sharedOld = TVMovie(path: "old.mkv", title: "Old",
                                genres: ["科幻"], modified: 10)
        let sharedNew = TVMovie(path: "new.mkv", title: "New",
                                genres: ["科幻"], modified: 20)
        let unrelated = TVMovie(path: "other.mkv", title: "Other",
                                genres: ["喜剧"], modified: 100)

        let related = MovieRecommendations.related(to: current,
                                                    in: [current, both, sharedOld, sharedNew, unrelated])
        XCTAssertEqual(related.map(\.id), [both.id, sharedNew.id, sharedOld.id])
    }

    func testRelatedMoviesTreatUnclassifiedAsCategory() {
        let current = TVMovie(path: "a.mkv", title: "A", modified: 1)
        let other = TVMovie(path: "b.mkv", title: "B", modified: 2)
        let typed = TVMovie(path: "c.mkv", title: "C", genres: ["科幻"], modified: 3)

        let related = MovieRecommendations.related(to: current, in: [current, other, typed])
        XCTAssertEqual(related.map(\.id), [other.id])
    }

    func testRelatedMoviesAreEmptyWithoutAMatch() {
        let current = TVMovie(path: "a.mkv", title: "A", genres: ["科幻"], modified: 1)
        XCTAssertTrue(MovieRecommendations.related(to: current, in: [current]).isEmpty)
    }
}
