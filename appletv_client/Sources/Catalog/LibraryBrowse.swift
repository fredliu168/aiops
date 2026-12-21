import CryptoKit
import Foundation

extension TVMovie {
    /// Identity used to merge duplicate copies across library servers in the
    /// unified catalogue. IMDb/TMDB identifiers win; otherwise a normalised
    /// name/year (plus episode) is used.
    var dedupeKey: String {
        let episodic = seriesTitle != nil || season != nil || episode != nil
        let episodeSuffix = episodic ? ":s\(season ?? 1)e\(episode ?? 0)" : ""
        if let imdb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines), !imdb.isEmpty {
            return "imdb:" + imdb.lowercased() + episodeSuffix
        }
        if let tmdbID {
            return "tmdb:" + (seriesTitle == nil ? "movie" : "tv") + ":\(tmdbID)" + episodeSuffix
        }
        let name = (seriesTitle ?? title).cinemaKeyName
        if !name.isEmpty, let year, year > 0 {
            return "title:\(name):\(year)\(episodeSuffix)"
        }
        if !name.isEmpty, episodic {
            return "series:\(name)" + episodeSuffix
        }
        return pathKey
    }

    /// Stable per-file key shared with Mac and stored by the NAS. Mac only
    /// knows the server and relative file path, so the synchronized identity
    /// must be path-based even when Apple TV also has TMDB/NFO metadata.
    var syncKey: String { pathKey }

    private var pathKey: String {
        let scope = originID ?? sourceID ?? ""
        let pathDigest = SHA256.hash(data: Data(path.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        return "path:\(scope):\(pathDigest)"
    }

    var listID: String {
        SHA256.hash(data: Data(syncKey.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The key used by releases before multi-device sync. It is only needed to
    /// migrate on-device history and shelves to canonical content keys.
    var legacyListID: String {
        SHA256.hash(data: Data(path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    var syncItem: CinemaItem {
        CinemaItem(title: title, year: year, season: season, episode: episode,
                   serverId: sourceID, path: path)
    }

    var score: String? {
        guard let rating, rating > 0, rating <= 10 else { return nil }
        return String(format: "★ %.1f", rating)
    }

    func matches(_ query: String) -> Bool {
        let fields = [title, seriesTitle, collection, year.map(String.init), path, overview, imdbID]
        let text = (fields.compactMap { $0 } + categories + (actors ?? []) + (directors ?? [])).joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }
}

private extension String {
    var cinemaKeyName: String {
        let folded = folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                             locale: Locale(identifier: "en_US_POSIX"))
        return folded.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

struct PersonalLists: Codable, Equatable {
    enum Kind { case favorites, later, watched }
    private(set) var favorites = [String: Date]()
    private(set) var later = [String: Date]()
    private(set) var watched = [String: Date]()

    init(favorites: [String: Date] = [:], later: [String: Date] = [:], watched: [String: Date] = [:]) {
        self.favorites = favorites
        self.later = later
        self.watched = watched
    }

    mutating func toggle(_ kind: Kind, id: String, now: Date = Date()) {
        switch kind {
        case .favorites: favorites[id] = favorites[id] == nil ? now : nil
        case .later: later[id] = later[id] == nil ? now : nil
        case .watched: break
        }
    }

    mutating func viewed(_ id: String, completed: Bool, now: Date = Date()) {
        watched[id] = now
        if completed { later[id] = nil }
        if watched.count > 200, let oldest = watched.min(by: { $0.value < $1.value }) {
            watched[oldest.key] = nil
        }
    }

    func contains(_ kind: Kind, id: String) -> Bool {
        switch kind {
        case .favorites: return favorites[id] != nil
        case .later: return later[id] != nil
        case .watched: return watched[id] != nil
        }
    }

    /// Moves entries written under a legacy identifier without discarding a
    /// canonical entry that already exists.
    @discardableResult
    mutating func migrate(from old: String, to new: String) -> Bool {
        guard old != new else { return false }
        var moved = false
        if let value = favorites[old] {
            if favorites[new] == nil { favorites[new] = value }
            favorites[old] = nil
            moved = true
        }
        if let value = later[old] {
            if later[new] == nil { later[new] = value }
            later[old] = nil
            moved = true
        }
        if let value = watched[old] {
            if watched[new] == nil { watched[new] = value }
            watched[old] = nil
            moved = true
        }
        return moved
    }

    /// Fills in entries this device has locally but that have not reached the
    /// NAS yet. Existing canonical entries always win.
    mutating func mergeMissing(from other: PersonalLists) {
        for (id, date) in other.favorites where favorites[id] == nil { favorites[id] = date }
        for (id, date) in other.later where later[id] == nil { later[id] = date }
        for (id, date) in other.watched where watched[id] == nil { watched[id] = date }
    }

    func movies(_ kind: Kind, in library: [TVMovie]) -> [TVMovie] {
        let dates: [String: Date]
        switch kind {
        case .favorites: dates = favorites
        case .later: dates = later
        case .watched: dates = watched
        }
        return library.compactMap { item in dates[item.listID].map { (item, $0) } }
            .sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    static func load(_ key: String, defaults: UserDefaults = .standard) -> Self {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(_ key: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }
}

struct LibraryGroup: Identifiable {
    enum Kind: String, Hashable { case series = "剧集", collection = "系列合集" }
    struct Key: Hashable {
        let kind: Kind
        let name: String
    }
    let id: Key
    let items: [TVMovie]

    var seasons: [Int] { Array(Set(items.map { $0.season ?? 1 })).sorted() }

    static func groups(_ kind: Kind, in movies: [TVMovie]) -> [Self] {
        var buckets: [String: [TVMovie]] = [:]
        var names: [String: String] = [:]
        var numbered = Set<String>()
        for movie in movies {
            let name: String
            if kind == .series {
                guard let title = movie.seriesTitle else { continue }
                name = title
            } else {
                guard movie.seriesTitle == nil else { continue }
                if let set = movie.collection, !set.isEmpty { name = set }
                else {
                    let base = movie.title.replacingOccurrences(
                        of: #"(?i)(?:\s+(?:part\s+)?(?:ii|iii|iv|v|vi|vii|viii|ix|x)|\s*(?:第\s*)?[0-9]{1,2}部?)(?:\s*[:：·-].*)?$"#,
                        with: "", options: .regularExpression)
                    guard base.count >= 2, base.last?.isNumber != true else { continue }
                    name = base
                    if base != movie.title { numbered.insert(normalize(base)) }
                }
            }
            let key = normalize(name)
            guard !key.isEmpty else { continue }
            names[key] = name.trimmingCharacters(in: .whitespacesAndNewlines)
            buckets[key, default: []].append(movie)
        }
        var result = [Self]()
        for (key, members) in buckets {
            guard let name = names[key] else { continue }
            if kind == .collection {
                guard members.count > 1, numbered.contains(key) || members.contains(where: { $0.collection != nil }) else { continue }
            }
            let sorted = members.sorted { lhs, rhs in
                if kind == .series {
                    let l = (lhs.season ?? 1, lhs.episode ?? Int.max)
                    let r = (rhs.season ?? 1, rhs.episode ?? Int.max)
                    if l != r { return l < r }
                } else if lhs.year != rhs.year {
                    return (lhs.year ?? Int.max) < (rhs.year ?? Int.max)
                }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            result.append(Self(id: Key(kind: kind, name: name), items: sorted))
        }
        return result.sorted { $0.id.name.localizedStandardCompare($1.id.name) == .orderedAscending }
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
