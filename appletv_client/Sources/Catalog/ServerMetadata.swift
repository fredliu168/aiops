import Foundation

/// Optional categories kept in the server workspace, for example after
/// importing classifications from a scraper. A local NFO and TMDB matching
/// still contribute their own genres; this file only fills/extends them.
struct ServerMetadata: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let genres: [String]?
    }

    static let path = ".xingxun/metadata.json"
    static let limit = 1024 * 1024
    static let currentVersion = 1

    let version: Int?
    let movies: [String: Entry]?

    var supported: Bool {
        version == nil || version == Self.currentVersion
    }

    func applying(to list: [TVMovie]) -> [TVMovie] {
        guard supported, let movies else { return list }
        return list.map { movie in
            guard let genres = movies[movie.path]?.genres, !genres.isEmpty else { return movie }
            var updated = movie
            updated.genres = MovieGenres.normalized(movie.genres.filter { $0 != "未分类" } + genres)
            return updated
        }
    }
}
