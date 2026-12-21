import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

/// File names that usually mean AVPlayer cannot render the original MP4
/// directly on Apple TV (for example HEVC tag `hev1` or DTS-HD audio).
enum DirectPlaybackPolicy {
    private static let hints = ["HEVC", "H265", "H.265", "X265", "DTS", "TRUEHD", "HEV1"]
    /// Containers AVPlayer can open directly from the byte-range stream.
    static let systemContainers: Set<String> = ["mp4", "mov", "m4v"]

    static func prefersLocalDecoder(path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.uppercased()
        return hints.contains { name.contains($0) }
    }

    /// HDR10 / HDR10+ / HLG / Dolby Vision in a native container with audio the
    /// system player can decode: prefer AVPlayer even when the file name hints
    /// (HEVC/H265/DTS…) would otherwise choose the local decoder. DTS, TrueHD
    /// and other non-native audio keep the local decoder as before.
    static func useSystemForHDR(container: String, media: PlaybackMediaInfo?, path: String) -> Bool {
        let ext = container.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard systemContainers.contains(ext), let media, media.isHDR else { return false }
        return media.nativeAudioCompatible
    }

    /// The container/hint decision used by CinemaSession before the container
    /// probe runs. Non-HDR files behave exactly as before.
    static func useLocalDecoder(container: String, media: PlaybackMediaInfo?, path: String) -> Bool {
        let ext = container.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if ext == "mkv" { return true }
        guard prefersLocalDecoder(path: path) else { return false }
        return !useSystemForHDR(container: container, media: media, path: path)
    }
}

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

    /// AVPlayer plays the server's transcoded segments through loopback HLS while
    /// the original download token stays private.
    init(segments: any VideoSegmentSource, start: Double, height: Int? = nil) async throws {
        let server = try MovieHLSServer(segments: segments, height: height)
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

    /// Some MP4s use codecs AVPlayer can open as tracks but cannot render
    /// (for example HEVC tagged `hev1` or DTS-HD audio), leaving a black
    /// screen with no sound. Route these to the local decoder before considering HLS.
    func directPlaybackUnsupported() async -> Bool {
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !videoTracks.isEmpty else { return true }
        var supportedVideo = false
        for track in videoTracks {
            let formats = (try? await track.load(.formatDescriptions)) ?? []
            for format in formats {
                let subtype = CMFormatDescriptionGetMediaSubType(format)
                if Self.supportedVideo.contains(subtype) { supportedVideo = true }
                else { return true }
            }
        }
        guard supportedVideo else { return true }
        for track in audioTracks {
            let formats = (try? await track.load(.formatDescriptions)) ?? []
            for format in formats {
                if !Self.supportedAudio.contains(CMFormatDescriptionGetMediaSubType(format)) { return true }
            }
        }
        return false
    }

    static func fourCC(_ value: String) -> FourCharCode {
        value.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    /// `dvh1`/`dvhe` carry Dolby Vision in MP4/MOV; the container probe must not
    /// reject them outright. Profiles that still cannot be rendered fall back
    /// through the existing quality path.
    static let supportedVideo: Set<FourCharCode> = [
        fourCC("avc1"), fourCC("avc3"), fourCC("hvc1"), fourCC("dvh1"), fourCC("dvhe"), fourCC("mp4v")
    ]
    private static let supportedAudio: Set<FourCharCode> = [
        fourCC("mp4a"), fourCC("alac"), fourCC("ac-3"), fourCC("ec-3"),
        fourCC("Opus"), fourCC("fLaC"), fourCC("mp3 ")
    ]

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
