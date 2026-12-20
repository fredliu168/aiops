import Foundation

/// Lookup uses only the parsed title, media type and year. No server URLs or credentials leave TVServer.
actor MovieMetadata {
    struct Match: Decodable {
        var id: Int?
        var title: String?
        var original_title: String?
        var name: String?
        var original_name: String?
        var release_date: String?
        var first_air_date: String?
        var poster_path: String?
        var backdrop_path: String?
        var genre_ids: [Int]?
        var overview: String?
        var vote_average: Double?

        var year: Int? { (release_date ?? first_air_date).flatMap { Int($0.prefix(4)) } }
        var titles: [String] { [title, original_title, name, original_name].compactMap { $0 } }
    }

    struct Details: Decodable {
        struct Person: Decodable { let name: String; let job: String? }
        struct Credits: Decodable { let cast: [Person]?; let crew: [Person]? }
        struct Collection: Decodable { let name: String }
        let credits: Credits?
        let belongs_to_collection: Collection?
        let vote_average: Double?

        func applying(to movie: TVMovie) -> TVMovie {
            var item = movie
            if item.rating == nil, let value = vote_average, value > 0 && value <= 10 { item.rating = value }
            if item.actors == nil, let cast = credits?.cast, !cast.isEmpty {
                item.actors = cast.prefix(16).map(\.name)
            }
            if item.directors == nil, let crew = credits?.crew {
                let names = crew.filter { $0.job == "Director" }.map(\.name)
                if !names.isEmpty { item.directors = names }
            }
            if item.collection == nil { item.collection = belongs_to_collection?.name }
            return item
        }
    }

    private var details = [URL: Details]()
    private struct Results: Decodable { let results: [Match] }
    private let token: String
    private var cache: [String: [Match]] = [:]
    private let session: URLSession

    init(token: String) {
        self.token = token
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 10
        settings.httpShouldSetCookies = false
        session = URLSession(configuration: settings)
    }

    func supplement(_ movie: TVMovie) async throws -> TVMovie {
        let series = movie.seriesTitle != nil
        let term = movie.seriesTitle ?? movie.title
        guard !token.isEmpty, !term.isEmpty else { return movie }
        var endpoint = URLComponents(string: "https://api.themoviedb.org/3/search/" + (series ? "tv" : "movie"))!
        var query = [URLQueryItem(name: "query", value: term),
                     URLQueryItem(name: "language", value: "zh-CN"),
                     URLQueryItem(name: "include_adult", value: "false")]
        if !series, let year = movie.year {
            query.append(URLQueryItem(name: "year", value: String(year)))
        }
        endpoint.queryItems = query
        guard let url = endpoint.url else { return movie }
        if cache[url.absoluteString] == nil {
            try await Task.sleep(for: .milliseconds(145))
            var request = URLRequest(url: url)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: break
            case 401, 403: throw TVMessage("TMDB 令牌无效，请在设置中检查。")
            default: throw TVMessage("TMDB 暂时无法访问，已保留本地影片信息。")
            }
            cache[url.absoluteString] = try JSONDecoder().decode(Results.self, from: data).results
        }
        let matched = Self.merge(movie, with: cache[url.absoluteString] ?? [])
        guard let id = matched.tmdbID, id > 0 else { return matched }
        let type = series ? "tv" : "movie"
        let detailURL = URL(string: "https://api.themoviedb.org/3/\(type)/\(id)?language=zh-CN&append_to_response=credits")!
        if details[detailURL] == nil {
            var request = URLRequest(url: detailURL)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            do {
                try await Task.sleep(for: .milliseconds(145))
                let (data, response) = try await session.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    details[detailURL] = try JSONDecoder().decode(Details.self, from: data)
                }
            } catch {
                try Task.checkCancellation()
                // A failed credits request must not discard the search result.
            }
        }
        return details[detailURL]?.applying(to: matched) ?? matched
    }

    static func merge(_ movie: TVMovie, with results: [Match]) -> TVMovie {
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                          locale: Locale(identifier: "en_US_POSIX")).filter { $0.isLetter || $0.isNumber }
        }
        func image(_ path: String?, size: String) -> URL? {
            guard let path, path.hasPrefix("/"), !path.dropFirst().contains("/"),
                  !path.contains(".."), !path.contains("?") else { return nil }
            return URL(string: "https://image.tmdb.org/t/p/" + size + path)
        }
        let query = normalized(movie.seriesTitle ?? movie.title)
        guard !query.isEmpty else { return movie }
        let matches = results.filter { item in
            item.titles.contains { normalized($0) == query } &&
            (movie.seriesTitle != nil || movie.year == nil || movie.year == item.year)
        }
        guard let best = matches.first else { return movie }
        var merged = movie
        merged.tmdbID = best.id
        if merged.rating == nil, let rating = best.vote_average, rating > 0 && rating <= 10 {
            merged.rating = rating
        }
        merged.remotePoster = image(best.poster_path, size: "w500")
        merged.remoteBackdrop = image(best.backdrop_path, size: "w1280")
        merged.year = movie.year ?? best.year
        if movie.overview.isEmpty { merged.overview = best.overview ?? "" }
        let ids = best.genre_ids ?? []
        let genres = ids.flatMap { genreNames[$0] ?? [] }
        if !genres.isEmpty {
            merged.genres = MovieGenres.normalized(movie.genres.filter { $0 != "未分类" } + genres)
        }
        return merged
    }

    private static let genreNames: [Int: [String]] = [
        28: ["动作"], 12: ["冒险"], 16: ["动画"], 35: ["喜剧"], 80: ["犯罪"],
        99: ["纪录片"], 18: ["剧情"], 10751: ["家庭"], 14: ["奇幻"], 36: ["历史"],
        27: ["恐怖"], 10402: ["音乐"], 9648: ["悬疑"], 10749: ["爱情"], 878: ["科幻"],
        10770: ["电视电影"], 53: ["惊悚"], 10752: ["战争"], 37: ["西部"],
        10759: ["动作", "冒险"], 10762: ["儿童"], 10763: ["新闻"], 10764: ["综艺"],
        10765: ["科幻", "奇幻"], 10766: ["连续剧"], 10767: ["访谈"], 10768: ["战争", "政治"]
    ]
}
