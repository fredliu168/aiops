import Foundation

/// Optional categories kept in the server workspace, for example after
/// importing classifications from a scraper. A local NFO and TMDB matching
/// still contribute their own genres; this file only fills/extends them.
struct ServerMetadata: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let title: String?
        let imdb: String?
        let overview: String?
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
            guard let entry = movies[movie.path] else { return movie }
            var updated = movie
            if let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty, title.count <= 200,
               !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                updated.title = title
            }
            if let imdb = entry.imdb?.lowercased(),
               imdb.range(of: #"^tt\d{6,9}$"#, options: .regularExpression) != nil {
                updated.imdbID = imdb
            }
            if let overview = entry.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
               !overview.isEmpty {
                updated.overview = String(overview.prefix(4000))
            }
            if let genres = entry.genres, !genres.isEmpty {
                updated.genres = MovieGenres.normalized(movie.genres.filter { $0 != "未分类" } + genres)
            }
            return updated
        }
    }
}
