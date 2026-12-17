import Foundation

/// Picks other movies that share at least one category with the current one.
/// More shared categories rank first, then newer files and finally titles.
enum MovieRecommendations {
    static func related(to movie: TVMovie, in movies: [TVMovie]) -> [TVMovie] {
        let categories = Set(movie.categories)
        return movies
            .filter { $0.id != movie.id }
            .compactMap { candidate -> (movie: TVMovie, shared: Int)? in
                let shared = categories.intersection(candidate.categories).count
                return shared > 0 ? (candidate, shared) : nil
            }
            .sorted { lhs, rhs in
                if lhs.shared != rhs.shared { return lhs.shared > rhs.shared }
                if lhs.movie.modified != rhs.movie.modified {
                    return lhs.movie.modified > rhs.movie.modified
                }
                return lhs.movie.title.localizedStandardCompare(rhs.movie.title) == .orderedAscending
            }
            .map(\.movie)
    }
}
