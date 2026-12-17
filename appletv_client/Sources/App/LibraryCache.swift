import Foundation

struct LibrarySnapshot: Codable, Sendable {
    static let currentVersion = 1

    var version = currentVersion
    var movies: [TVMovie]
    var savedAt: Date
    var complete: Bool

    init(movies: [TVMovie], savedAt: Date, complete: Bool) {
        self.movies = movies
        self.savedAt = savedAt
        self.complete = complete
    }
}

/// Keeps each server and movie directory's last scan in the app's caches. Movie
/// titles, paths and cover URLs are local metadata; the connection key is not stored here.
enum LibraryCache {
    private static let directoryName = "LibraryCache"

    private static func root(_ base: URL?) -> URL {
        base ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private static func directory(_ base: URL?) -> URL {
        root(base).appendingPathComponent(directoryName, isDirectory: true)
    }

    private static func fileName(_ namespace: String) -> String {
        "library-\(namespace).json"
    }

    static func load(namespace: String, from base: URL? = nil) -> LibrarySnapshot? {
        let url = directory(base).appendingPathComponent(fileName(namespace))
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(LibrarySnapshot.self, from: data),
              snapshot.version == LibrarySnapshot.currentVersion else { return nil }
        return snapshot
    }

    static func save(_ movies: [TVMovie], namespace: String, complete: Bool,
                     savedAt: Date = Date(), to base: URL? = nil) throws {
        let folder = directory(base)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let snapshot = LibrarySnapshot(movies: movies, savedAt: savedAt, complete: complete)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: folder.appendingPathComponent(fileName(namespace)), options: .atomic)
    }

    static func remove(namespace: String, from base: URL? = nil) throws {
        let url = directory(base).appendingPathComponent(fileName(namespace))
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
