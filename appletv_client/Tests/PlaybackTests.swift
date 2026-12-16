import AVFoundation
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
}
