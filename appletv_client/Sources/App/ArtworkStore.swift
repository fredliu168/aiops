import AVFoundation
import ImageIO
import UIKit

/// Only visible covers are loaded. Limit concurrent decoders and never build a full-size bitmap.
actor ArtworkStore {
    struct Request: Hashable {
        let movie: TVMovie
        let source: ObjectIdentifier?
    }

    private let servers: [String: TVServer]
    private let fallback: TVServer?
    private let cache = NSCache<NSString, UIImage>()
    private var pending: [String: Task<UIImage?, Never>] = [:]
    private var active = 0
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var cachedNames: [ObjectIdentifier: Set<String>] = [:]

    init(server: TVServer) {
        self.servers = [:]
        self.fallback = server
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    init(servers: [String: TVServer]) {
        self.servers = servers
        self.fallback = servers.values.first
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    private func server(for movie: TVMovie) -> TVServer? {
        movie.sourceID.flatMap { servers[$0] } ?? fallback
    }

    func image(for movie: TVMovie, wide: Bool) async -> UIImage? {
        if wide, movie.backdropPath == nil, movie.remoteBackdrop == nil {
            return await image(for: movie, wide: false)
        }
        let path = wide ? movie.backdropPath : movie.posterPath
        let online = wide ? movie.remoteBackdrop : movie.remotePoster
        let id = (movie.sourceID ?? "") + ":" + (path ?? online?.absoluteString ?? "") +
            (wide ? ":wide" : ":cover:" + movie.revision)
        if let image = cache.object(forKey: id as NSString) { return image }
        if let task = pending[id] { return await task.value }
        if active >= 2 {
            await withCheckedContinuation { queue.append($0) }
        } else {
            active += 1
        }
        defer {
            if queue.isEmpty { active -= 1 } else { queue.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return nil }
        if let existing = cache.object(forKey: id as NSString) { return existing }
        if let existing = pending[id] { return await existing.value }
        guard let server = server(for: movie) else { return nil }
        let task = Task { [server] () -> UIImage? in
            let edge = wide ? 1600 : 660
            if let path {
                if wide, let data = try? await server.smallFile(path: path, limit: 8 * 1024 * 1024),
                   let image = Self.decode(data, edge: edge) { return image }
                if let data = try? await server.thumbnail(path: path),
                   let image = Self.decode(data, edge: edge) { return image }
                if !wide, let data = try? await server.smallFile(path: path, limit: 6 * 1024 * 1024),
                   let image = Self.decode(data, edge: edge) { return image }
            }
            if !wide, let data = try? await server.smallFile(path: PosterCache.sitePath(for: movie),
                                                              limit: PosterCache.maxBytes),
               let image = Self.decode(data, edge: edge) { return image }
            if let url = online, let data = await Self.remoteData(for: url, server: server),
               let image = Self.decode(data, edge: edge) { return image }
            // AVPlayer cannot parse Matroska metadata or frames without transcoding.
            guard !wide, !Task.isCancelled, movie.container != "mkv" else { return nil }
            guard let stream = try? await server.stream(path: movie.path) else { return nil }
            let resource = MovieAsset(stream: stream, fileExtension: movie.container)
            defer { resource.cancel() }
            let asset = resource.asset
            if let tags = try? await asset.load(.commonMetadata),
               let cover = AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .commonIdentifierArtwork).first,
               let data = try? await cover.load(.dataValue), let image = Self.decode(data, edge: edge) {
                return image
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = CGSize(width: 960, height: 720)
            generator.appliesPreferredTrackTransform = true
            let duration = try? await asset.load(.duration).seconds
            let seconds = min(25, max(0, (duration ?? 0) * 0.15))
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            if let frame = try? await generator.image(at: time) {
                return UIImage(cgImage: frame.image)
            }
            return nil
        }
        pending[id] = task
        let image = await task.value
        pending[id] = nil
        if let image, let cg = image.cgImage {
            cache.setObject(image, forKey: id as NSString, cost: cg.bytesPerRow * cg.height)
        }
        return image
    }

    /// Downloads posters and backdrops missing from the NAS cache in the
    /// background. Local sidecar files already cover those movies, and every
    /// failure is non-fatal because on-screen loading can still fetch TMDB.
    func prefetch(_ movies: [TVMovie], progress: @escaping @Sendable (Int, Int) async -> Void) async {
        // Poster cache entries live on each movie's own library server.
        let grouped = Dictionary(grouping: movies, by: { $0.sourceID ?? "" })
        for (_, items) in grouped {
            guard let server = server(for: items[0]) else { continue }
            await prefetch(items, on: server, progress: progress)
        }
    }

    private func prefetch(_ movies: [TVMovie], on server: TVServer,
                          progress: @escaping @Sendable (Int, Int) async -> Void) async {
        var unique = Set<String>()
        var remotes = [URL]()
        for movie in movies {
            if movie.posterPath == nil, let url = movie.remotePoster,
               PosterCache.path(for: url) != nil, unique.insert(url.absoluteString).inserted {
                remotes.append(url)
            }
            if movie.backdropPath == nil, let url = movie.remoteBackdrop,
               PosterCache.path(for: url) != nil, unique.insert(url.absoluteString).inserted {
                remotes.append(url)
            }
        }
        guard !remotes.isEmpty else { return }
        let existing = await cacheListing(server: server)
        let missing = remotes.filter { url in
            guard let name = PosterCache.fileName(for: url) else { return false }
            return !existing.contains(name)
        }
        guard !missing.isEmpty else { return }
        var failures = 0
        var processed = 0
        for (index, url) in missing.enumerated() {
            guard !Task.isCancelled else { return }
            await progress(index, missing.count)
            guard !Task.isCancelled, let data = await Self.downloadRemote(url),
                  Self.looksLikeImage(data) else {
                // A blocked or offline TMDB image host would otherwise keep
                // the status spinning for every movie in the library.
                failures += 1
                if failures >= 5 { break }
                continue
            }
            failures = 0
            if await Self.storeCached(data, for: url, server: server),
               let name = PosterCache.fileName(for: url) {
                cachedNames[ObjectIdentifier(server), default: []].insert(name)
            }
            processed = index + 1
        }
        await progress(processed, missing.count)
    }

    private func cacheListing(server: TVServer) async -> Set<String> {
        if let existing = cachedNames[ObjectIdentifier(server)] { return existing }
        let entries = (try? await server.list(path: PosterCache.directory)) ?? []
        let names = Set(entries.compactMap { $0.kind == "file" ? $0.name : nil })
        cachedNames[ObjectIdentifier(server)] = names
        return names
    }

    private static func cachedArtwork(for remote: URL, server: TVServer) async -> Data? {
        guard let path = PosterCache.path(for: remote) else { return nil }
        return try? await server.smallFile(path: path, limit: PosterCache.maxBytes)
    }

    private static func downloadRemote(_ remote: URL) async -> Data? {
        var request = URLRequest(url: remote)
        request.timeoutInterval = 20
        guard let (data, reply) = try? await URLSession.shared.data(for: request),
              (reply as? HTTPURLResponse)?.statusCode == 200,
              data.count <= PosterCache.maxBytes else { return nil }
        return data
    }

    private static func storeCached(_ data: Data, for remote: URL, server: TVServer) async -> Bool {
        if await server.cacheArtwork(data, for: remote) { return true }
        // Another Apple TV may have stored the same file in the meantime.
        return await cachedArtwork(for: remote, server: server) != nil
    }

    private static func remoteData(for remote: URL, server: TVServer) async -> Data? {
        if let data = await cachedArtwork(for: remote, server: server) { return data }
        guard let data = await downloadRemote(remote) else { return nil }
        _ = await storeCached(data, for: remote, server: server)
        return data
    }

    private static func looksLikeImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    private static func decode(_ data: Data, edge: Int) -> UIImage? {
        guard data.count <= 12 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
