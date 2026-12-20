import Foundation
import XCTest
@testable import XingxunTV

private actor CatalogSource: LibrarySource {
    let pages: [String: FilePage]
    let metadata: [String: String]
    var requests: [String] = []
    var reads: [String] = []
    var progress: [Int] = []

    init(_ pages: [String: FilePage], metadata: [String: String] = [:]) {
        self.pages = pages
        self.metadata = metadata
    }

    func page(path: String, after: String?) async throws -> FilePage {
        let key = path + (after.map { "|" + $0 } ?? "")
        requests.append(key)
        if path == "cancel" { throw CancellationError() }
        guard let page = pages[key] else { throw URLError(.noPermissionsToReadFile) }
        return page
    }

    func smallFile(path: String, limit: Int) async throws -> Data {
        reads.append(path)
        guard let xml = metadata[path], xml.utf8.count <= limit else { throw URLError(.cannotOpenFile) }
        return Data(xml.utf8)
    }

    func thumbnail(path: String) async throws -> Data {
        XCTFail("Scanning should only associate artwork paths, never fetch image bytes")
        return Data()
    }

    func record(_ count: Int) { progress.append(count) }
}

final class CatalogTests: XCTestCase {
    private func file(_ name: String, kind: String = "file") -> FileEntry {
        FileEntry(name: name, kind: kind, bytes: 4096, modified: 1_708_000_000)
    }

    func testPagedTraversalKeepsLaterSidecarsAndSkipsInvalidEntries() async throws {
        let source = CatalogSource([
            ".": .init(entries: [
                file("Action & Adventure", kind: "dir"), file("locked", kind: "dir"),
                file("hidden", kind: "other"), file(".cache", kind: "dir"), file(".secret.mp4"),
                file("../outside", kind: "dir"), file("/root.mp4"), file("sub\\file.mp4"),
                file("link.mov", kind: "symlink"), file("link.m4v", kind: "other"), file("text.txt")
            ], next: "page2"),
            ".|page2": .init(entries: [file("News.MOV"), file("News.MOV"), file("poster.png")]),
            "Action & Adventure": .init(entries: [file("Dune.Part.Two.2024.2160p.WEB-DL.MP4")], next: "next"),
            "Action & Adventure|next": .init(entries: [
                file("Dune.Part.Two.2024.2160p.WEB-DL-poster.JPG"),
                file("Dune.Part.Two.2024.2160p.WEB-DL-fanart.webp"),
                file("poster.png"), file("fanart.jpg"), file("科幻", kind: "dir")
            ]),
            "Action & Adventure/科幻": .init(entries: [file("银河护卫队 (2014) [喜剧].m4v")])
        ])
        let result = try await MovieScanner(source: source).scan(root: "") { await source.record($0) }
        XCTAssertEqual(result.skippedFolders, 1)
        XCTAssertEqual(result.movies.map(\.title), ["News", "Dune Part Two", "银河护卫队"])
        let dune = try XCTUnwrap(result.movies.first { $0.year == 2024 })
        XCTAssertEqual(dune.posterPath, "Action & Adventure/Dune.Part.Two.2024.2160p.WEB-DL-poster.JPG")
        XCTAssertEqual(dune.backdropPath, "Action & Adventure/Dune.Part.Two.2024.2160p.WEB-DL-fanart.webp")
        XCTAssertEqual(dune.bytes, 4096)
        XCTAssertEqual(dune.modified, 1_708_000_000)
        XCTAssertEqual(result.movies.last?.genres, ["动作", "冒险", "科幻", "喜剧"])
        XCTAssertEqual(result.movies.first?.posterPath, "poster.png")
        let counts = await source.progress
        let requests = await source.requests
        XCTAssertEqual(counts, [1, 2, 3])
        XCTAssertEqual(requests, [".", ".|page2", "Action & Adventure", "Action & Adventure|next", "Action & Adventure/科幻", "locked"])
    }

    func testMatroskaFilesAreCatalogued() async throws {
        let source = CatalogSource([
            "Movies": .init(entries: [
                file("Film (2024).mkv"), file("Film (2024).nfo"), file("poster.jpg")
            ])
        ], metadata: [
            "Movies/Film (2024).nfo": "<movie><title>MKV 影片</title></movie>"
        ])
        let result = try await MovieScanner(source: source).scan(root: "Movies") { _ in }
        let movie = try XCTUnwrap(result.movies.first)
        XCTAssertEqual(movie.title, "MKV 影片")
        XCTAssertEqual(movie.path, "Movies/Film (2024).mkv")
        XCTAssertEqual(movie.posterPath, "Movies/poster.jpg")
    }

    func testScannerPublishesMoviesWhileScanning() async throws {
        let source = CatalogSource([
            "Movies": .init(entries: [file("A.mkv"), file("Sub", kind: "dir")]),
            "Movies/Sub": .init(entries: [file("B.mp4")])
        ])
        let recorder = MovieRecorder()
        let result = try await MovieScanner(source: source).scan(
            root: "Movies",
            onMovie: { movie in await recorder.record(movie) },
            progress: { _ in }
        )
        let published = await recorder.titles
        XCTAssertEqual(published, ["A", "B"])
        XCTAssertEqual(result.movies.map(\.title), ["A", "B"])
    }

    func testScannerRetriesTransientPageErrors() async throws {
        let source = FlakySource()
        let result = try await MovieScanner(source: source).scan(root: "") { _ in }
        XCTAssertEqual(result.movies.map(\.title), ["Movie"])
        let attempts = await source.attempts
        XCTAssertEqual(attempts, 2)
    }

    func testNFOOverridesFilenameWithMultipleGenresAndLocalArtOnly() async throws {
        let source = CatalogSource([
            "影片/剧情": .init(entries: [
                file("Movie (2018).mp4"), file("movie (2018).NFO"), file("cover.png"),
                file("Custom.jpg"), file("Fanart.JPEG"), file("movie.nfo")
            ])
        ], metadata: [
            "影片/剧情/movie (2018).NFO": """
                <movie><title>山 &amp; 海</title><year>2019</year><plot><![CDATA[一段 <故事>]]></plot>
                <genre>Science Fiction / Adventure</genre><genre>科幻、奇幻</genre>
                <actor><name>Someone</name><thumb>cover.png</thumb></actor>
                <thumb aspect="poster">custom.jpg</thumb>
                <fanart><thumb>https://example.invalid/x.png</thumb></fanart></movie>
                """
        ])
        let result = try await MovieScanner(source: source).scan(root: "./影片/剧情/") { _ in }
        let movie = try XCTUnwrap(result.movies.first)
        XCTAssertEqual(movie.title, "山 & 海")
        XCTAssertEqual(movie.year, 2019)
        XCTAssertEqual(movie.overview, "一段 <故事>")
        XCTAssertEqual(movie.genres, ["科幻", "冒险", "奇幻", "剧情"])
        XCTAssertEqual(movie.posterPath, "影片/剧情/Custom.jpg")
        XCTAssertEqual(movie.backdropPath, "影片/剧情/Fanart.JPEG")
        XCTAssertNil(movie.remoteBackdrop)
        let reads = await source.reads
        XCTAssertEqual(reads, ["影片/剧情/movie (2018).NFO"])
    }

    func testEpisodeNumbersAndShowMetadataSurviveSeasonFolders() async throws {
        let source = CatalogSource([
            "剧集/三体": .init(entries: [file("tvshow.nfo"), file("poster.jpg"), file("Season 2", kind: "dir")]),
            "剧集/三体/Season 2": .init(entries: [
                file("E03.mov"), file("E03.nfo"), file("三体.S02E04.相遇.1080p.mp4"), file("三体.第2季第05集.m4v"),
                file("06.mp4")
            ])
        ], metadata: [
            "剧集/三体/tvshow.nfo": "<tvshow><title>三体</title><genre>Sci-Fi</genre></tvshow>",
            "剧集/三体/Season 2/E03.nfo": "<episodedetails><title>信号</title><plot>故事</plot></episodedetails>"
        ])
        let result = try await MovieScanner(source: source).scan(root: "剧集/三体") { _ in }
        XCTAssertEqual(result.movies.map(\.title), ["三体 S02E03 信号", "三体 S02E04 相遇", "三体 S02E05", "三体 S02E06"])
        XCTAssertTrue(result.movies.allSatisfy { $0.seriesTitle == "三体" && $0.posterPath == "剧集/三体/poster.jpg" })
        XCTAssertEqual(result.movies.first?.genres, ["科幻", "电视剧"])
        XCTAssertEqual(result.movies.first?.overview, "故事")
    }

    func testInvalidOrMissingNFOAndRepeatedSubfolderCursorDoNotLoseSiblings() async throws {
        let source = CatalogSource([
            ".": .init(entries: [
                file("broken", kind: "dir"), file("1917.2019.mp4"), file("1917.2019.nfo"),
                file("1917.2019.jpg"), file("Missing.mov"), file("Missing.nfo"),
                file("Large.mov"), FileEntry(name: "Large.nfo", kind: "file", bytes: 10_000_000)
            ]),
            "broken": .init(entries: [file("Keep.mov")], next: "loop"),
            "broken|loop": .init(entries: [], next: "loop")
        ], metadata: [
            "1917.2019.nfo": """
                <!DOCTYPE movie [<!ENTITY x SYSTEM "file:///not-a-movie">]>
                <movie><title>Ignore</title><plot>&x;</plot></movie>
                """
        ])
        let result = try await MovieScanner(source: source).scan(root: ".") { _ in }
        XCTAssertEqual(result.movies.map(\.title), ["1917", "Missing", "Large", "Keep"])
        XCTAssertEqual(result.movies.first?.year, 2019)
        XCTAssertEqual(result.movies.first?.posterPath, "1917.2019.jpg")
        XCTAssertEqual(result.skippedFolders, 1)
        let reads = await source.reads
        XCTAssertEqual(reads, ["1917.2019.nfo", "Missing.nfo"])
    }

    func testReleaseTagsAndGenresDoNotTurnMovieTitlesIntoEpisodeNumbers() async throws {
        let source = CatalogSource([
            "动作冒险电影": .init(entries: [
                file("Dune2.2024.Sci-Fi.1080p.x265.mp4"),
                file("科幻_流浪地球2.2023.4K.mov"),
                file("[Animation][Comedy]机器人总动员.2008.BluRay.m4v"),
                file("Blade.Runner.2049.2017.mp4")
            ])
        ])
        let result = try await MovieScanner(source: source).scan(root: "动作冒险电影") { _ in }
        XCTAssertTrue(result.movies.allSatisfy { $0.seriesTitle == nil })
        XCTAssertEqual(result.movies.map(\.title), ["Dune2", "流浪地球2", "机器人总动员", "Blade Runner 2049"])
        XCTAssertEqual(result.movies.map(\.year), [2024, 2023, 2008, 2017])
        XCTAssertEqual(result.movies.map(\.genres), [
            ["动作", "冒险", "科幻"], ["动作", "冒险", "科幻"], ["动作", "冒险", "动画", "喜剧"], ["动作", "冒险"]
        ])
    }

    func testSingleMovieFolderMetadataAndPrefixedYear() async throws {
        let source = CatalogSource([
            "Films": .init(entries: [
                file("【1080p】[2014] Interstellar.mp4"), file("movie.nfo"), file("poster.png"), file("fanart.jpg")
            ])
        ], metadata: [
            "Films/movie.nfo": """
                <movie><outline>Beyond Earth.</outline><genre>科幻</genre>
                <poster>../poster.jpg</poster><fanart>file:///fanart.jpg</fanart></movie>
                """
        ])
        let result = try await MovieScanner(source: source).scan(root: "Films") { _ in }
        let movie = try XCTUnwrap(result.movies.first)
        XCTAssertEqual(movie.title, "Interstellar")
        XCTAssertEqual(movie.year, 2014)
        XCTAssertEqual(movie.genres, ["科幻"])
        XCTAssertEqual(movie.overview, "Beyond Earth.")
        XCTAssertEqual(movie.posterPath, "Films/poster.png")
        XCTAssertEqual(movie.backdropPath, "Films/fanart.jpg")
    }

    func testInvalidRootsAndRootPageErrorsPropagate() async throws {
        let source = CatalogSource([:])
        for root in ["/etc", "Movies/../private", "Movies/.hidden", "C:\\TV", "missing"] {
            do {
                _ = try await MovieScanner(source: source).scan(root: root) { _ in }
                XCTFail("Expected invalid or unavailable root to throw")
            } catch {}
        }
        let requests = await source.requests
        XCTAssertEqual(requests, ["missing"])
    }

    func testCancellationFromCallerOrSubfolderIsNeverSwallowed() async throws {
        let source = CatalogSource([".": .init(entries: [file("cancel", kind: "dir")])])
        do {
            _ = try await MovieScanner(source: source).scan(root: ".") { _ in }
            XCTFail("Subfolder cancellation should interrupt the scan")
        } catch is CancellationError {}

        let pages = CatalogSource([".": .init(entries: [file("Film.mp4")], next: "more")])
        let task = Task {
            try await MovieScanner(source: pages).scan(root: ".") { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled scan should not request the next page")
        } catch is CancellationError {}
        let requests = await pages.requests
        XCTAssertEqual(requests, ["."])
    }
}

private actor MovieRecorder {
    private(set) var titles = [String]()

    func record(_ movie: TVMovie) {
        titles.append(movie.title)
    }
}

private actor FlakySource: LibrarySource {
    private(set) var attempts = 0

    func page(path: String, after: String?) async throws -> FilePage {
        attempts += 1
        if attempts == 1 { throw URLError(.timedOut) }
        return FilePage(entries: [FileEntry(name: "Movie.mp4", kind: "file", bytes: 10, modified: 2)])
    }

    func smallFile(path: String, limit: Int) async throws -> Data { Data() }
    func thumbnail(path: String) async throws -> Data { Data() }
}

extension CatalogTests {
    func testScannerReadsStructuredCreditsAndEpisodeMarkers() async throws {
        let source = CatalogSource([".": .init(entries: [file("Show.mkv"), file("Show.nfo")])],
                                   metadata: ["Show.nfo": """
                <episodedetails><showtitle>雨季</showtitle><season>0</season><episode>2</episode>
                <title>特别篇</title><director>李林</director><actor><name>林舟</name><role>侦探</role></actor>
                <ratings><rating><value>8.7</value></rating></ratings><introend>35</introend>
                <creditsstart>1250</creditsstart></episodedetails>
                """])
        let result = try await MovieScanner(source: source).scan(root: "") { _ in }
        let item = try XCTUnwrap(result.movies.first)
        XCTAssertEqual(item.season, 0)
        XCTAssertEqual(item.episode, 2)
        XCTAssertEqual(item.actors, ["林舟"])
        XCTAssertEqual(item.directors, ["李林"])
        XCTAssertEqual(item.rating, 8.7)
        XCTAssertEqual(item.skips?.introEnd, 35)
        XCTAssertEqual(item.skips?.creditsStart, 1250)
        XCTAssertEqual(MovieNFO.parse(Data("<movie><set><name>山海</name></set></movie>".utf8))?.collection, "山海")
    }
}
