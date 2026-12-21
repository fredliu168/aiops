import AVFoundation
import Foundation
import XCTest
import UIKit
import SwiftUI
@testable import XingxunTV

private let blockSize: Int64 = 4 * 1024 * 1024

private actor SampleStream: MovieStream {
    let total: Int64
    private let delay: UInt64
    private var truncateFirst: Bool
    private(set) var reads: [Int64] = []

    init(total: Int64, delay: UInt64 = 0, truncateFirst: Bool = false) {
        self.total = total
        self.delay = delay
        self.truncateFirst = truncateFirst
    }

    func read(offset: Int64) async throws -> Data {
        reads.append(offset)
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        let count = Int(min(blockSize, total - offset))
        if truncateFirst {
            truncateFirst = false
            return Data(count: count - 1)
        }
        // Exercise non-zero Data.startIndex as well as 64-bit file offsets.
        var bytes = Data(repeating: 0, count: count + 1)
        bytes[1] = UInt8(truncatingIfNeeded: offset)
        bytes[count] = 0xff
        return bytes.dropFirst()
    }
}

final class PlaybackTests: XCTestCase {
    func testKnownUnsupportedMediaNamesPreferLocalDecoding() {
        XCTAssertTrue(DirectPlaybackPolicy.prefersLocalDecoder(
            path: "Movies/The.Odyssey.2026.2160p.UHD.BluRay.HEVC.DTS.中英字幕.mp4"))
        XCTAssertTrue(DirectPlaybackPolicy.prefersLocalDecoder(path: "Movies/Film.x265.mkv"))
        XCTAssertFalse(DirectPlaybackPolicy.prefersLocalDecoder(
            path: "Movies/Avatar.The.Way.of.Water.2022.1080p.mp4"))
    }

    func testNativeContainersUsePrivateAssetURLs() {
        let source = SampleStream(total: 128)
        for ext in ["mp4", ".MOV", "m4v"] {
            let movie = MovieAsset(stream: source, fileExtension: ext)
            XCTAssertEqual(movie.asset.url.scheme, "xingxun-movie")
            XCTAssertEqual(movie.asset.url.pathExtension, ext.lowercased().split(separator: ".").last.map(String.init))
            movie.cancel()
        }
    }

    func testLargeSeekAndHeaderReuse() async throws {
        let length: Int64 = 13_170 * 1024 * 1024
        let source = SampleStream(total: length)
        let cache = MovieByteCache(stream: source)
        let head = try await cache.read(0..<2)
        let tail = try await cache.read((length - 3)..<length)
        let header = try await cache.read(0..<2)
        let reads = await source.reads
        XCTAssertEqual(head, header)
        XCTAssertEqual(tail, Data([253, 0, 255]))
        XCTAssertEqual(reads, [0, length - 3])
    }

    func testCrossBlockResponseStopsAtEachBoundary() async throws {
        let source = SampleStream(total: blockSize + 5)
        let cache = MovieByteCache(stream: source)
        _ = try await cache.read(0..<2)
        let prefix = try await cache.read((blockSize - 1)..<source.total)
        let suffix = try await cache.read(blockSize..<source.total)
        XCTAssertEqual(prefix, Data([255]))
        XCTAssertEqual(suffix.count, 5)
        let reads = await source.reads
        XCTAssertEqual(reads, [0, blockSize])
    }

    func testSimultaneousReadersShareOneFetch() async throws {
        let source = SampleStream(total: 2048, delay: 20_000_000)
        let cache = MovieByteCache(stream: source)
        async let small = cache.read(0..<2)
        async let large = cache.read(0..<1024)
        let (header, body) = try await (small, large)
        XCTAssertEqual(header, body.prefix(2))
        let reads = await source.reads
        XCTAssertEqual(reads, [0])
    }

    func testShortReadIsNotCachedAndCanBeRetried() async throws {
        let source = SampleStream(total: 9, truncateFirst: true)
        let cache = MovieByteCache(stream: source)
        do {
            _ = try await cache.read(0..<2)
            XCTFail("Truncated block should have failed")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        let retry = try await cache.read(0..<2)
        XCTAssertEqual(retry.count, 2)
        let reads = await source.reads
        XCTAssertEqual(reads, [0, 0])
    }

    func testCancelStopsReadsAndReleasesCache() async throws {
        let source = SampleStream(total: 128, delay: 5_000_000_000)
        let cache = MovieByteCache(stream: source)
        let pending = Task { try await cache.read(0..<2) }
        while await source.reads.isEmpty { await Task.yield() }
        await cache.cancel()
        do {
            _ = try await pending.value
            XCTFail("Cancelled load unexpectedly returned data")
        } catch is CancellationError {}
        do {
            _ = try await cache.read(0..<2)
            XCTFail("Closed asset unexpectedly restarted")
        } catch is CancellationError {}
        let reads = await source.reads
        XCTAssertEqual(reads, [0])
    }

    func testLocalHLSPlaylistAndSegments() async throws {
        let fixture = VideoFixture(
            videoInfo: VideoStreamInfo(durationMs: 9000, width: 1920, height: 1080),
            data: Data(repeating: 0x47, count: 188)
        )
        let server = try MovieHLSServer(segments: fixture)
        defer { server.close() }

        let playlistURL = try await server.start(startMs: 2000)
        let (playlist, response) = try await URLSession.shared.data(from: playlistURL)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((response as? HTTPURLResponse)?.mimeType, "application/vnd.apple.mpegurl")
        let text = String(decoding: playlist, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("#EXTM3U\n"))
        XCTAssertTrue(text.contains("#EXT-X-START:TIME-OFFSET=2.000,PRECISE=YES"))
        XCTAssertTrue(text.contains("#EXTINF:4.000,\nseg/0.ts"))
        XCTAssertTrue(text.contains("#EXTINF:4.000,\nseg/1.ts"))
        XCTAssertTrue(text.contains("#EXTINF:1.000,\nseg/2.ts"))

        var components = try XCTUnwrap(URLComponents(url: playlistURL, resolvingAgainstBaseURL: false))
        components.path = "/seg/1.ts"
        components.queryItems = nil
        let (segment, segmentResponse) = try await URLSession.shared.data(from: try XCTUnwrap(components.url))
        XCTAssertEqual((segmentResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((segmentResponse as? HTTPURLResponse)?.mimeType, "video/mp2t")
        XCTAssertEqual(segment, Data(repeating: 0x47, count: 188))

        let calls = await fixture.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.height, 480)
        XCTAssertEqual(calls.first?.index, 1)
    }

    func testExplicitHLSHeightIsUsed() async throws {
        let fixture = VideoFixture(
            videoInfo: VideoStreamInfo(durationMs: 9000, width: 1920, height: 1080),
            data: Data(repeating: 0x47, count: 188)
        )
        let server = try MovieHLSServer(segments: fixture, height: 360)
        defer { server.close() }

        let playlistURL = try await server.start(startMs: nil)
        var components = try XCTUnwrap(URLComponents(url: playlistURL, resolvingAgainstBaseURL: false))
        components.path = "/seg/0.ts"
        components.queryItems = nil
        _ = try await URLSession.shared.data(from: try XCTUnwrap(components.url))
        let calls = await fixture.requests
        XCTAssertEqual(calls.first?.height, 360)
    }

    func testQualityOptionsFollowSourceHeight() {
        XCTAssertEqual(MovieHLSServer.availableHeights(shortSide: 2160),
                       [1440, 1080, 720, 480, 360, 240])
        XCTAssertEqual(MovieHLSServer.availableHeights(shortSide: 1080),
                       [1080, 720, 480, 360, 240])
        XCTAssertEqual(MovieHLSServer.availableHeights(shortSide: 100), [240])
        XCTAssertEqual(MovieHLSServer.preferredHeight(shortSide: 2160), 480)
        XCTAssertEqual(MovieHLSServer.preferredHeight(shortSide: 100), 240)
    }

    @MainActor
    func testAVPlayerLoadsTranscodedHLSSegment() async throws {
        let server = try MovieHLSServer(segments: VideoFixture(
            videoInfo: VideoStreamInfo(durationMs: 600, width: 160, height: 120),
            data: try sampleTS()
        ))
        defer { server.close() }

        let url = try await server.start(startMs: nil)
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        let deadline = Date().addingTimeInterval(15)
        while item.status == .unknown && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(item.status, .readyToPlay, item.error?.localizedDescription ?? "尚未就绪")
        XCTAssertGreaterThan(item.duration.seconds, 0.5)
        player.pause()
    }

    private func sampleTS() throws -> Data {
        let bundle = Bundle(for: PlaybackTests.self)
        let url = bundle.url(forResource: "sample", withExtension: "ts", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "sample", withExtension: "ts")
        return try Data(contentsOf: try XCTUnwrap(url))
    }
}

private actor VideoFixture: VideoSegmentSource {
    let videoInfo: VideoStreamInfo
    let data: Data
    private(set) var requests: [(height: Int, index: Int)] = []

    init(videoInfo: VideoStreamInfo, data: Data) {
        self.videoInfo = videoInfo
        self.data = data
    }

    func segment(height: Int, index: Int) async throws -> Data {
        requests.append((height, index))
        return data
    }
}

private struct MatroskaFixture: MovieStream {
    let bytes: Data
    var total: Int64 { Int64(bytes.count) }
    func read(offset: Int64) async throws -> Data {
        bytes.dropFirst(Int(offset)).prefix(Int(blockSize))
    }
}

extension PlaybackTests {
    func testQualityFallbackDoesNotLoop() {
        let all = PlaybackQuality.options(localOnly: false, heights: [1080, 720, 480, 360])
        XCTAssertEqual(all.first, .system)
        XCTAssertEqual(PlaybackQuality.system.fallback(in: all), .original)
        XCTAssertEqual(PlaybackQuality.original.fallback(in: all), .transcode(480))
        XCTAssertNil(PlaybackQuality.transcode(480).fallback(in: all))
        let local = PlaybackQuality.options(localOnly: true, heights: [])
        XCTAssertEqual(local, [.original])
        XCTAssertNil(PlaybackQuality.original.fallback(in: local))
    }

    func testRangesForLargeOriginals() {
        let size: Int64 = 13_810_000_000
        func range(_ value: String) -> Range<Int64>? {
            MovieRange(headers: ["rAnGe: bytes=\(value)"], total: size)?.bytes
        }
        XCTAssertEqual(range("-256"), (size - 256)..<size)
        XCTAssertEqual(range("12000000000-"), 12_000_000_000..<size)
        XCTAssertEqual(range("0-9223372036854775807"), 0..<size)
        XCTAssertEqual(range("3-3"), 3..<4)
        for value in ["-", "-0", "0-1,3-5", "20-9", "1--2", "13810000000-", "x-"] {
            XCTAssertNil(range(value))
        }
        XCTAssertNil(MovieRange(headers: ["Range: bytes=0-1", "Range: bytes=3-4"], total: size))
    }

    func testOriginalHTTPSeekAndHead() async throws {
        let source = SampleStream(total: 13_810_000_000)
        let proxy = try OriginalStream(stream: source, container: "mkv")
        defer { proxy.close() }
        let url = try await proxy.start()
        XCTAssertEqual(url.host, "127.0.0.1")
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let (head, response) = try await URLSession.shared.data(for: request)
        XCTAssertTrue(head.isEmpty)
        XCTAssertEqual(response.expectedContentLength, source.total)
        let reads = await source.reads
        XCTAssertTrue(reads.isEmpty)
        request.httpMethod = "GET"
        request.setValue("bytes=-4096", forHTTPHeaderField: "Range")
        let (bytes, partial) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((partial as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(bytes.count, 4096)
        XCTAssertEqual(bytes.last, 255)
        request.setValue("bytes=13810000000-", forHTTPHeaderField: "Range")
        let (_, invalid) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((invalid as? HTTPURLResponse)?.statusCode, 416)
        let (_, unknown) = try await URLSession.shared.data(from: url.appendingPathComponent("other"))
        XCTAssertEqual((unknown as? HTTPURLResponse)?.statusCode, 404)
    }

    func testOriginalPrefetchCrossesBlocksAndReusesBytes() async throws {
        let source = SampleStream(total: 4 * blockSize)
        let proxy = try OriginalStream(stream: source, container: "mp4")
        defer { proxy.close() }
        var request = URLRequest(url: try await proxy.start())
        request.setValue("bytes=0-4194335", forHTTPHeaderField: "Range")
        let (data, _) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(data.count, Int(blockSize) + 32)
        XCTAssertEqual(data[Int(blockSize) - 1], 255)
        request.setValue("bytes=4194300-4194310", forHTTPHeaderField: "Range")
        let (replayed, _) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(replayed, data[4194300...4194310])
        let offsets = await source.reads
        XCTAssertEqual(offsets, [0, blockSize])
    }

    @MainActor
    func testCinemaSessionAutomaticallySkipsMarkedChapters() async throws {
        let bundle = Bundle(for: PlaybackTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "tracks", withExtension: "mkv"))
        let fixture = MatroskaFixture(bytes: try Data(contentsOf: url))
        let session = CinemaSession()
        var savedTime: Double?
        var savedDuration: Double?
        let choice = PlaybackChoice(movie: TVMovie(path: "sample.mkv", title: "章节测试"), start: 0)
        await session.start(choice: choice, autoSkip: true, open: { fixture }) { time, duration in
            savedTime = time
            savedDuration = duration
        }
        let decoder = try XCTUnwrap(session.local)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = decoder.surface
        window.rootViewController = controller
        window.isHidden = false
        defer { session.stop(); window.isHidden = true }
        session.begin(decoder)
        let deadline = Date().addingTimeInterval(15)
        while !decoder.canSkip && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertGreaterThanOrEqual(decoder.elapsed, 1.5)
        decoder.seek(to: 7.55)
        // The 300ms skip loop and VLC's asynchronous seek can take longer than
        // 800ms on a loaded CI simulator. Wait for the observable outcome
        // instead of asserting on a fixed delay.
        let finishDeadline = Date().addingTimeInterval(5)
        while !session.finished && Date() < finishDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(session.finished)
        XCTAssertNotNil(savedTime)
        XCTAssertEqual(savedTime, savedDuration)
        XCTAssertNil(session.error)
    }

    @MainActor
    func testOriginalHEVCWithTracks() async throws {
        let bundle = Bundle(for: PlaybackTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "tracks", withExtension: "mkv"))
        let movie = MatroskaFixture(bytes: try Data(contentsOf: url))
        let decoder = try await LocalDecoder(stream: movie, container: "mkv", start: 0, autoplay: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let screen = UIHostingController(rootView: LocalPlayerView(
            decoder: decoder, title: "本地原画测试", cues: [], captionsEnabled: .constant(true),
            qualities: [.original, .transcode(480)], select: { _ in }, close: {}
        ).ignoresSafeArea())
        window.rootViewController = screen
        window.isHidden = false
        defer {
            decoder.stop()
            window.isHidden = true
            window.rootViewController = nil
        }
        var failed = false
        decoder.begin(checkpoint: { _, _ in }, failure: { failed = true })
        let deadline = Date().addingTimeInterval(14)
        while !failed && Date() < deadline && (decoder.elapsed < 0.2 || decoder.audio.count < 2 || !decoder.hasVideo) {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertFalse(failed)
        XCTAssertTrue(decoder.hasVideo)
        XCTAssertTrue(decoder.surface.window === window)
        XCTAssertGreaterThan(decoder.surface.bounds.width, 0)
        XCTAssertEqual(decoder.audio.count, 2)
        XCTAssertGreaterThan(decoder.duration, 8)
        XCTAssertEqual(decoder.chapterMarkers?.introEnd, 1.5)
        XCTAssertEqual(decoder.chapterMarkers?.creditsStart, 7.5)
        let track = try XCTUnwrap(decoder.audio.first { $0.id != decoder.audioID })
        let subtitle = try XCTUnwrap(decoder.subtitles.first)
        decoder.toggle()
        XCTAssertTrue(decoder.paused)
        decoder.toggle()
        XCTAssertFalse(decoder.paused)
        decoder.selectAudio(track.id)
        decoder.selectSubtitle(subtitle.id)
        decoder.seek(to: 4)
        try await Task.sleep(for: .milliseconds(1600))
        XCTAssertEqual(decoder.audioID, track.id)
        XCTAssertEqual(decoder.subtitleID, subtitle.id)
        XCTAssertGreaterThan(decoder.elapsed, 4)
        decoder.selectSubtitle(-1)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(decoder.subtitleID, -1)
        XCTAssertFalse(failed)
    }
}
