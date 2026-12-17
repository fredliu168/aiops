import AVFoundation
import Foundation
import XCTest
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
    func testKnownUnsupportedMediaNamesPreferServerTranscoding() {
        XCTAssertTrue(DirectPlaybackPolicy.prefersTranscoding(
            path: "Movies/The.Odyssey.2026.2160p.UHD.BluRay.HEVC.DTS.中英字幕.mp4"))
        XCTAssertTrue(DirectPlaybackPolicy.prefersTranscoding(path: "Movies/Film.x265.mkv"))
        XCTAssertFalse(DirectPlaybackPolicy.prefersTranscoding(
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
