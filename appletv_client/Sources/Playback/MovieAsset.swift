import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Keep this object alive while its player item is in use. AVFoundation only
/// holds a weak reference to the resource loader delegate.
final class MovieAsset {
    let asset: AVURLAsset
    private let loader: MovieResourceLoader?
    private let hls: MovieHLSServer?

    init(stream: any MovieStream, fileExtension: String) {
        let ext = fileExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let type = UTType(filenameExtension: ext) ?? .movie
        // The URL is only an opaque per-playback identifier, never a path or token.
        let url = URL(string: "xingxun-movie://local/\(UUID().uuidString)")!
            .appendingPathExtension(type.preferredFilenameExtension ?? "mp4")
        asset = AVURLAsset(url: url)
        let loader = MovieResourceLoader(stream: stream, url: url, type: type)
        self.loader = loader
        hls = nil
        asset.resourceLoader.setDelegate(loader, queue: .main)
    }

    /// Matroska cannot be parsed by AVPlayer, so the server transcodes it into
    /// loopback HLS segments while the original download token stays private.
    init(hlsStream: any MovieStream, start: Double) async throws {
        guard let segments = hlsStream.videoSegments else {
            throw TVMessage("无法读取 MKV 播放信息。请确认服务端已安装 FFmpeg 和 ffprobe，并升级到支持视频转码的版本。")
        }
        let server = try MovieHLSServer(segments: segments)
        let seconds = start.isFinite && start > 0 ? start : 0
        let startMs = seconds > 0
            ? Int(min(seconds * 1000, Double(segments.videoInfo.durationMs))) : nil
        let url = try await server.start(startMs: startMs)
        asset = AVURLAsset(url: url)
        loader = nil
        hls = server
    }

    func cancel() {
        loader?.cancel()
        hls?.close()
    }

    deinit { cancel() }
}

// Both delegate methods are dispatched on the main queue by setDelegate above.
// Cancellation can be called from any thread and is serialized on that same queue.
private final class MovieResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let url: URL
    private let type: UTType
    private let total: Int64
    private let cache: MovieByteCache
    // Delegate callbacks and AVFoundation request mutations run on the main
    // queue. All fetching and cache management run outside the main actor.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false

    init(stream: any MovieStream, url: URL, type: UTType) {
        self.url = url
        self.type = type
        self.total = stream.total
        self.cache = MovieByteCache(stream: stream)
    }

    func cancel() {
        Task { @MainActor [self] in
            guard !stopped else { return }
            stopped = true
            for task in tasks.values { task.cancel() }
            tasks.removeAll()
            await cache.cancel()
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !stopped, request.request.url == url else { return false }
        if let info = request.contentInformationRequest {
            if let allowed = info.allowedContentTypes, !allowed.isEmpty, !allowed.contains(type.identifier) {
                return false
            }
            info.contentType = type.identifier
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return true
        }
        guard total > 0, data.requestedOffset >= 0, data.requestedOffset <= total,
              data.requestedLength >= 0 else {
            request.finishLoading(with: URLError(.badServerResponse))
            return true
        }
        // An open-ended request can report NSIntegerMax even for a short film.
        let end = data.requestsAllDataToEndOfResource ? total :
            data.requestedOffset + min(total - data.requestedOffset, Int64(data.requestedLength))
        let id = ObjectIdentifier(request)
        tasks[id] = Task { @MainActor [weak self, cache] in
            defer { self?.tasks[id] = nil }
            do {
                var offset = max(data.currentOffset, data.requestedOffset)
                while offset < end {
                    try Task.checkCancellation()
                    let bytes = try await cache.read(offset..<end)
                    try Task.checkCancellation()
                    guard !request.isCancelled else { return }
                    data.respond(with: bytes)
                    offset += Int64(bytes.count)
                }
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel request: AVAssetResourceLoadingRequest
    ) {
        tasks.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }
}

/// Fetch at the exact missing position, including moov boxes near the end of
/// multi-gigabyte files. Each call returns the available prefix of the range.
actor MovieByteCache {
    private struct Fetch {
        let task: Task<Data, Error>
        var users: Set<UUID> = []
    }

    private let stream: any MovieStream
    private let chunk: Int64 = 4 * 1024 * 1024
    private var pending: [Int64: Fetch] = [:]
    private var recent: [(start: Int64, bytes: Data)] = []
    private var stopped = false

    init(stream: any MovieStream) {
        self.stream = stream
    }

    func cancel() {
        stopped = true
        for fetch in pending.values { fetch.task.cancel() }
        pending.removeAll()
        recent.removeAll()
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let offset = range.lowerBound
        guard offset >= 0, range.upperBound <= stream.total, !range.isEmpty else {
            throw URLError(.badServerResponse)
        }
        let block: (start: Int64, bytes: Data)
        if let hit = recent.lastIndex(where: {
            offset >= $0.start && offset - $0.start < Int64($0.bytes.count)
        }) {
            block = recent.remove(at: hit)
            recent.append(block)
        } else {
            let start = pending.keys.first { offset >= $0 && offset - $0 < chunk } ?? offset
            block = (start, try await load(start))
        }
        let lower = block.bytes.startIndex + Int(offset - block.start)
        let count = min(Int64(block.bytes.endIndex - lower), range.upperBound - offset)
        return block.bytes[lower..<(lower + Int(count))]
    }

    private func load(_ start: Int64) async throws -> Data {
        let id = UUID()
        var fetch = pending[start] ?? Fetch(task: Task { [stream, chunk] in
            let bytes = try await stream.read(offset: start)
            guard bytes.count == min(chunk, stream.total - start) else {
                throw URLError(.badServerResponse)
            }
            return bytes
        })
        fetch.users.insert(id)
        pending[start] = fetch
        let result = await withTaskCancellationHandler {
            await fetch.task.result
        } onCancel: {
            Task { await self.removeReader(id, at: start) }
        }
        if pending[start]?.users.contains(id) == true {
            pending[start] = nil
            if case let .success(bytes) = result {
                if recent.count == 4 { recent.removeFirst() }
                recent.append((start, bytes))
            }
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        return try result.get()
    }

    private func removeReader(_ id: UUID, at start: Int64) {
        pending[start]?.users.remove(id)
        if pending[start]?.users.isEmpty == true {
            pending.removeValue(forKey: start)?.task.cancel()
        }
    }
}
