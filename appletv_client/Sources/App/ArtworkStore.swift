import AVFoundation
import ImageIO
import UIKit

/// Only visible covers are loaded. Limit concurrent decoders and never build a full-size bitmap.
actor ArtworkStore {
    struct Request: Hashable {
        let movie: TVMovie
        let source: ObjectIdentifier?
    }

    private let server: TVServer
    private let cache = NSCache<NSString, UIImage>()
    private var pending: [String: Task<UIImage?, Never>] = [:]
    private var active = 0
    private var queue: [CheckedContinuation<Void, Never>] = []

    init(server: TVServer) {
        self.server = server
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func image(for movie: TVMovie, wide: Bool) async -> UIImage? {
        if wide, movie.backdropPath == nil, movie.remoteBackdrop == nil {
            return await image(for: movie, wide: false)
        }
        let path = wide ? movie.backdropPath : movie.posterPath
        let online = wide ? movie.remoteBackdrop : movie.remotePoster
        let id = (path ?? online?.absoluteString ?? "") + (wide ? ":wide" : ":cover:" + movie.revision)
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
            if let url = online, let (data, reply) = try? await URLSession.shared.data(from: url),
               (reply as? HTTPURLResponse)?.statusCode == 200,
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
