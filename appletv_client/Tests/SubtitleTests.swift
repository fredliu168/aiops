import Foundation
import XCTest
@testable import XingxunTV

final class SubtitleTests: XCTestCase {
    func testParsesSRTAndVTTAndASS() {
        let srt = """
        1
        00:00:01,000 --> 00:00:03,500
        <i>Hello</i> &amp; welcome

        2
        00:01:02,250 --> 00:01:04,000
        第二行
        """
        let srtCues = SubtitleParser.cues(from: Data(srt.utf8), format: "srt")
        XCTAssertEqual(srtCues.count, 2)
        XCTAssertEqual(srtCues[0].start, 1, accuracy: 0.001)
        XCTAssertEqual(srtCues[0].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(srtCues[0].text, "Hello & welcome")
        XCTAssertEqual(srtCues[1].start, 62.25, accuracy: 0.001)
        XCTAssertEqual(srtCues[1].text, "第二行")

        let vtt = """
        WEBVTT

        NOTE ignored

        cue-1
        00:00:01.000 --> 00:00:02.500 align:start
        <v Speaker>Hi there</v>

        00:00:04.000 --> 00:00:05.000
        <c.gold>Second</c>
        """
        let vttCues = SubtitleParser.cues(from: Data(vtt.utf8), format: nil)
        XCTAssertEqual(vttCues.map(\.text), ["Hi there", "Second"])
        XCTAssertEqual(vttCues[0].end, 2.5, accuracy: 0.001)

        let ass = """
        [Script Info]
        Title: test
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\an8}第一行\\N第二行
        Dialogue: 0,0:00:04.00,0:00:05.00,Default,,0,0,0,,{\\i1}Italic{\\i0}
        """
        let assCues = SubtitleParser.cues(from: Data(ass.utf8), format: "ass")
        XCTAssertEqual(assCues.count, 2)
        XCTAssertEqual(assCues[0].start, 1, accuracy: 0.001)
        XCTAssertEqual(assCues[0].end, 3, accuracy: 0.001)
        XCTAssertEqual(assCues[0].text, "第一行\n第二行")
        XCTAssertEqual(assCues[1].text, "Italic")
    }

    func testWebVTTRoundTripAndCueLookup() {
        let cues = [
            SubtitleCue(start: 1, end: 2.5, text: "One"),
            SubtitleCue(start: 4, end: 6, text: "Two\nLines"),
        ]
        let vtt = SubtitleParser.webVTT(from: cues)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n"))
        let parsed = SubtitleParser.cues(from: Data(vtt.utf8), format: "vtt")
        XCTAssertEqual(parsed, cues)
        XCTAssertEqual(SubtitleParser.cue(at: 1.5, in: cues)?.text, "One")
        XCTAssertNil(SubtitleParser.cue(at: 3, in: cues))
        XCTAssertEqual(SubtitleParser.cue(at: 5, in: cues)?.text, "Two\nLines")
        XCTAssertNil(SubtitleParser.cue(at: .nan, in: cues))
    }

    func testSubtitleCacheKeyTracksMovieRevision() {
        let movie = TVMovie(path: "Movies/Film.mkv", title: "Film", bytes: 10, modified: 20)
        let path = SubtitleCache.path(for: movie)
        XCTAssertTrue(path.hasPrefix(".xingxun/subtitles/"))
        XCTAssertTrue(path.hasSuffix(".vtt"))
        XCTAssertEqual(path, SubtitleCache.path(for: movie))
        var changed = movie
        changed.modified = 21
        XCTAssertNotEqual(path, SubtitleCache.path(for: changed))
    }

    func testOnlineLookupPathsAndCandidateSelection() throws {
        let movie = TVMovie(path: "Movies/The.Matrix.1999.1080p.BluRay.x264.mkv",
                            title: "The Matrix", year: 1999, bytes: 1, modified: 2, tmdbID: 603)
        let urls = SubtitleOnline.lookupURLs(for: movie)
        XCTAssertEqual(urls.count, 12)
        XCTAssertEqual(urls[0].path, "/v1/by-tmdb/movie/603")
        XCTAssertEqual(urls[1].path, "/v1/by-releasename")
        XCTAssertEqual(urls[2].path, "/v1/by-title")
        XCTAssertEqual(urls[3].path, "/v1/by-tmdb/movie/603")
        for (index, language) in ["zh", "ze", "zt", "en"].enumerated() {
            let query = try XCTUnwrap(URLComponents(url: urls[index * 3], resolvingAgainstBaseURL: false)?
                .queryItems)
            XCTAssertEqual(query.first { $0.name == "lang" }?.value, language)
        }
        let release = try XCTUnwrap(URLComponents(url: urls[1], resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(release.first { $0.name == "release" }?.value, "The.Matrix.1999.1080p.BluRay.x264")
        XCTAssertEqual(release.first { $0.name == "lang" }?.value, "zh")
        let title = try XCTUnwrap(URLComponents(url: urls[2], resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(title.first { $0.name == "q" }?.value, "The Matrix")

        let response = """
        {"title":{"name":"The Matrix","year":1999,"media_type":"movie"},
         "subtitles":{"items":[
          {"id":1,"language":"en","format":"srt","release_name":"The.Matrix.1999.BluRay","download_url":"https://api.thesubtitledb.org/get/1","hearing_impaired":false,"bytes":100},
          {"id":2,"language":"zh","format":"srt","release_name":"The.Matrix.1999.WEB-DL","download_url":"https://api.thesubtitledb.org/get/2","hearing_impaired":false,"bytes":80},
          {"id":3,"language":"zh","format":"sub","release_name":"The.Matrix.1999","download_url":"https://api.thesubtitledb.org/get/3","hearing_impaired":false,"bytes":80}
         ]}}
        """
        let selected = try XCTUnwrap(SubtitleOnline.select(from: Data(response.utf8), movie: movie))
        XCTAssertEqual(selected.id, 2)
        let download = try XCTUnwrap(SubtitleOnline.downloadURL(for: selected))
        XCTAssertEqual(URLComponents(url: download, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "client" }?.value, "XingxunTV")

        let wrongYear = """
        {"title":{"name":"Other","year":1980,"media_type":"movie"},"subtitles":{"items":[]}}
        """
        XCTAssertNil(SubtitleOnline.select(from: Data(wrongYear.utf8), movie: movie))
        let wrongType = """
        {"title":{"name":"The Matrix","year":1999,"media_type":"tv"},"subtitles":{"items":[]}}
        """
        XCTAssertNil(SubtitleOnline.select(from: Data(wrongType.utf8), movie: movie))
        let untrusted = SubtitleOnline.Candidate(
            id: 1, language: "zh", format: "srt", release_name: nil,
            download_url: "https://example.invalid/get/1", hearing_impaired: false, bytes: 1
        )
        XCTAssertNil(SubtitleOnline.downloadURL(for: untrusted))
    }

    func testEpisodeLookupUsesSeasonAndEpisode() {
        let movie = TVMovie(path: "Movies/Breaking.Bad.S01E02.mkv",
                            title: "Breaking Bad S01E02 Pilot", year: 2008,
                            bytes: 1, modified: 2, seriesTitle: "Breaking Bad", tmdbID: 1396)
        XCTAssertEqual(SubtitleOnline.seasonEpisode(for: movie)?.0, 1)
        XCTAssertEqual(SubtitleOnline.seasonEpisode(for: movie)?.1, 2)
        let urls = SubtitleOnline.lookupURLs(for: movie)
        XCTAssertEqual(urls.count, 12)
        XCTAssertEqual(urls[0].path, "/v1/by-tmdb/tv/1396/season/1/episode/2")
        XCTAssertEqual(urls[1].path, "/v1/by-releasename/season/1/episode/2")
        XCTAssertEqual(urls[2].path, "/v1/by-title/season/1/episode/2")
    }

    func testIMDbLookupAndRejectsWrongTitle() throws {
        let movie = TVMovie(path: "Movies/You.Are.on.My.Mind.2022.WEB-DL.mkv",
                            title: "你在我心上", year: 2022, bytes: 1, modified: 2,
                            imdbID: "tt22757470")
        let urls = SubtitleOnline.lookupURLs(for: movie)
        XCTAssertEqual(urls.count, 12)
        XCTAssertEqual(urls[0].path, "/v1/by-imdb/tt22757470")
        XCTAssertEqual(urls[1].path, "/v1/by-releasename")
        let wrong = """
        {"title":{"name":"May-December-January","year":2022,"media_type":"movie"},
         "subtitles":{"items":[
          {"id":1,"language":"en","format":"srt","release_name":"May.December.January.2022","download_url":"https://api.thesubtitledb.org/get/1","hearing_impaired":false,"bytes":10}
         ]}}
        """
        XCTAssertNil(SubtitleOnline.select(from: Data(wrong.utf8), movie: movie))
        let right = """
        {"title":{"name":"You Are on My Mind","year":2022,"media_type":"movie"},
         "subtitles":{"items":[
          {"id":2,"language":"zh","format":"srt","release_name":"You.Are.on.My.Mind.2022","download_url":"https://api.thesubtitledb.org/get/2","hearing_impaired":false,"bytes":10}
         ]}}
        """
        XCTAssertEqual(SubtitleOnline.select(from: Data(right.utf8), movie: movie)?.id, 2)
    }
}
