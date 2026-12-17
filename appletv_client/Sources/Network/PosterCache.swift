import CryptoKit
import Foundation

/// Matched artwork is copied into a hidden folder in the server workspace so
/// every Apple TV using this library reuses it instead of downloading from
/// TMDB again. The name is derived from the remote URL, which keeps the cache
/// index-free and lets a fresh install find existing files.
enum PosterCache {
    static let root = ".xingxun"
    static let directory = root + "/posters"
    /// Bytes larger than this are not uploaded; the direct TMDB image still displays.
    static let maxBytes = 3 * 1024 * 1024
    private static let extensions = ["jpg", "jpeg", "png", "webp"]

    static func fileName(for remote: URL) -> String? {
        guard remote.scheme?.lowercased() == "https",
              remote.host?.lowercased() == "image.tmdb.org" else { return nil }
        let digest = SHA256.hash(data: Data(remote.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let ext = remote.pathExtension.lowercased()
        return hex + "." + (extensions.contains(ext) ? ext : "jpg")
    }

    static func path(for remote: URL) -> String? {
        guard let fileName = fileName(for: remote) else { return nil }
        return directory + "/" + fileName
    }

    /// Posters imported from another source can be dropped into the same cache
    /// folder and named by the movie path. The movie file does not need to
    /// change for the poster to be found, and the cache is shared per server.
    static func siteFileName(for movie: TVMovie) -> String {
        let digest = SHA256.hash(data: Data(movie.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return hex + ".jpg"
    }

    static func sitePath(for movie: TVMovie) -> String {
        directory + "/" + siteFileName(for: movie)
    }
}
