import Foundation
import Network

/// Serves one transcoded movie to AVPlayer as a local VOD HLS stream. AVPlayer
/// rejects MPEG-TS segments loaded through a custom URL scheme, so the playlist
/// and its segments are exposed on loopback HTTP. The server key and transfer
/// token never leave the app.
final class MovieHLSServer: @unchecked Sendable {
    static let segmentSeconds = 4
    static let maxDurationMs = 7 * 24 * 3600 * 1000
    static let preferredMaxHeight = 480
    private static let allowedHeights = [240, 360, 480, 720, 1080, 1440]
    /// Target max video bitrate (kbps) the server uses for each transcode height.
    private static let targetBitrates: [Int: Int] = [
        240: 400, 360: 750, 480: 1200, 720: 2400, 1080: 4500, 1440: 8000,
    ]

    private let http: LoopbackHTTP
    private let durationMs: Int
    private let height: Int
    private let segmentCount: Int
    private let cache: HLSSegmentCache

    /// Heights the server can transcode for a source of this size, best first.
    static func availableHeights(shortSide: Int) -> [Int] {
        allowedHeights.filter { $0 <= max(shortSide, 240) }.sorted(by: >)
    }

    /// Keep the default within what a small NAS can transcode comfortably.
    static func preferredHeight(shortSide: Int) -> Int {
        let heights = availableHeights(shortSide: shortSide)
        return heights.first { $0 <= preferredMaxHeight } ?? heights.last ?? 240
    }

    /// Target max video bitrate (kbps) the server caps a transcode stream at.
    /// Unknown heights fall back to the next lower known tier.
    static func targetBitrateKbps(height: Int) -> Int? {
        if let exact = targetBitrates[height] { return exact }
        guard let nearest = targetBitrates.keys.filter({ $0 <= height }).max() else { return nil }
        return targetBitrates[nearest]
    }

    init(segments: any VideoSegmentSource, height requestedHeight: Int? = nil) throws {
        let info = segments.videoInfo
        guard info.durationMs > 0, info.durationMs <= Self.maxDurationMs,
              info.width > 0, info.height > 0 else {
            throw TVMessage("无法读取 MKV 播放信息。请确认服务端已安装 FFmpeg 和 ffprobe，并升级到支持视频转码的版本。")
        }
        let heights = Self.availableHeights(shortSide: info.shortSide)
        let selected = requestedHeight.flatMap { heights.contains($0) ? $0 : nil }
            ?? Self.preferredHeight(shortSide: info.shortSide)
        http = try LoopbackHTTP()
        durationMs = info.durationMs
        height = selected
        segmentCount = (info.durationMs + Self.segmentSeconds * 1000 - 1) / (Self.segmentSeconds * 1000)
        cache = HLSSegmentCache(source: segments, height: height)
    }

    deinit { close() }

    func start(startMs: Int?) async throws -> URL {
        var components = try await http.start { [weak self] connection, url, head, _ in
            await self?.serve(connection, components: url, isHead: head)
        }
        let start = startMs.flatMap { $0 > 0 && $0 < durationMs ? $0 : nil }
        components.path = "/index.m3u8"
        if let start { components.queryItems = [URLQueryItem(name: "start", value: String(start))] }
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }

    func close() {
        http.close()
        let cache = cache
        Task { await cache.cancel() }
    }

    private func serve(_ connection: NWConnection, components: URLComponents, isHead: Bool) async {
        let path = components.path
        if path == "/index.m3u8" {
            let start = components.queryItems?.first { $0.name == "start" }?.value.flatMap { Int($0) }
            await LoopbackHTTP.respond(connection, status: "200 OK", contentType: "application/vnd.apple.mpegurl",
                          body: playlist(startMs: start), isHead: isHead)
        } else if path.hasPrefix("/seg/") && path.hasSuffix(".ts") {
            guard let index = Int(path.dropFirst(5).dropLast(3)),
                  index >= 0, index < segmentCount else {
                await LoopbackHTTP.respondError(connection, status: "404 Not Found")
                return
            }
            do {
                let body = try await cache.get(index)
                await LoopbackHTTP.respond(connection, status: "200 OK", contentType: "video/mp2t", body: body, isHead: isHead)
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .timedOut {
                await LoopbackHTTP.respondError(connection, status: "504 Gateway Timeout")
            } catch {
                await LoopbackHTTP.respondError(connection, status: "502 Bad Gateway")
            }
        } else {
            await LoopbackHTTP.respondError(connection, status: "404 Not Found")
        }
    }

    private func playlist(startMs: Int?) -> Data {
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-TARGETDURATION:\(Self.segmentSeconds)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
        ]
        if let startMs, startMs > 0, startMs < durationMs {
            lines.append("#EXT-X-START:TIME-OFFSET=\(String(format: "%.3f", Double(startMs) / 1000)),PRECISE=YES")
        }
        for index in 0..<segmentCount {
            let remaining = durationMs - index * Self.segmentSeconds * 1000
            let length = min(Self.segmentSeconds * 1000, remaining)
            lines.append("#EXTINF:\(String(format: "%.3f", Double(length) / 1000)),")
            lines.append("seg/\(index).ts")
        }
        lines.append("#EXT-X-ENDLIST")
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}

private actor HLSSegmentCache {
    private struct Entry {
        let id = UUID()
        let task: Task<Data, Error>
    }

    private let source: any VideoSegmentSource
    private let height: Int
    private let capacity = 6
    private var entries: [Int: Entry] = [:]
    private var order: [Int] = []
    private var closed = false

    init(source: any VideoSegmentSource, height: Int) {
        self.source = source
        self.height = height
    }

    func cancel() {
        closed = true
        for entry in entries.values { entry.task.cancel() }
        entries.removeAll()
        order.removeAll()
    }

    func get(_ index: Int) async throws -> Data {
        if closed { throw CancellationError() }
        if let entry = entries[index] {
            return try await entry.task.value
        }
        let source = source
        let height = height
        let task = Task<Data, Error> {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask { try await source.segment(height: height, index: index) }
                group.addTask {
                    try await Task.sleep(for: .seconds(35))
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                guard let data = try await group.next() else { throw URLError(.unknown) }
                return data
            }
        }
        let entry = Entry(task: task)
        entries[index] = entry
        order.append(index)
        if order.count > capacity {
            entries.removeValue(forKey: order.removeFirst())
        }
        do {
            let data = try await task.value
            guard !data.isEmpty, data.count <= 12 * 1024 * 1024 else {
                throw URLError(.badServerResponse)
            }
            return data
        } catch {
            if entries[index]?.id == entry.id {
                entries.removeValue(forKey: index)
                order.removeAll { $0 == index }
            }
            throw error
        }
    }
}
