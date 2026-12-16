import Combine
import CryptoKit
import Foundation

extension TVMovie {
    var container: String { (path as NSString).pathExtension.lowercased() }
    var categories: [String] { genres.isEmpty ? ["未分类"] : genres }
    var revision: String { "\(path)\n\(bytes)\n\(modified)" }
    var bookmark: String { SHA256.hash(data: Data(revision.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() }
}

struct Position: Codable {
    let time: Double
    let duration: Double
    var updated = Date()
}

@MainActor
final class Library: ObservableObject {
    @Published private(set) var connection: Connection?
    @Published private(set) var server: TVServer?
    @Published private(set) var movies: [TVMovie] = []
    @Published private(set) var status = ""
    @Published private(set) var warning = ""
    @Published private(set) var history = [String: Position]()
    @Published private(set) var loading = false
    private var refreshTask: Task<Void, Never>?
    private var keys = [String: String]()
    private var genreCounts = [String: Int]()
    private(set) var genres = [String]()
    private var lastScan = Date.distantPast
    private var provider: MovieMetadata?
    private(set) var art: ArtworkStore?
    private var historyKey: String { "positions." + (connection?.namespace ?? "") }

    func start() {
        guard connection == nil else { return }
        do {
            if let saved = try ConnectionVault.load() {
                try use(saved, server: saved.server())
            }
        } catch { warning = error.localizedDescription }
    }

    func connect(_ draft: Connection) async throws {
        let value = try draft.normalized()
        let client = try value.server()
        // Validate before replacing a working connection or saving its credentials.
        _ = try await client.page(path: value.folder, after: nil)
        try Task.checkCancellation()
        try ConnectionVault.save(value)
        use(value, server: client)
    }

    private func use(_ value: Connection, server: TVServer) {
        refreshTask?.cancel()
        keys.removeAll()
        genres.removeAll()
        movies = []
        connection = value
        self.server = server
        provider = value.tmdbToken.isEmpty ? nil : MovieMetadata(token: value.tmdbToken)
        history = UserDefaults.standard.data(forKey: historyKey).flatMap {
            try? JSONDecoder().decode([String: Position].self, from: $0)
        } ?? [:]
        refresh()
    }

    func disconnect() throws {
        try ConnectionVault.remove()
        refreshTask?.cancel()
        UserDefaults.standard.removeObject(forKey: historyKey)
        connection = nil
        server = nil
        provider = nil
        keys.removeAll()
        genres.removeAll()
        movies = []
        history = [:]
        status = ""
        warning = ""
        art = nil
        loading = false
    }

    func refreshIfNeeded() {
        if !loading && Date().timeIntervalSince(lastScan) > 60 { refresh() }
    }

    private func updateCategories(adding new: [String], removing old: [String] = []) {
        for label in old {
            genreCounts[label, default: 0] -= 1
            if genreCounts[label] == 0 { genreCounts.removeValue(forKey: label) }
        }
        for label in new { genreCounts[label, default: 0] += 1 }
        genres = genreCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func refresh() {
        guard let server, let connection else { return }
        refreshTask?.cancel()
        status = "正在扫描影片"
        loading = true
        warning = ""
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.loading = false
                    self.status = ""
                }
            }
            var matching = false
            do {
                let result = try await MovieScanner(source: server).scan(root: connection.folder) { [weak self] count in
                    await self?.report(count)
                }
                try Task.checkCancellation()
                self.art = ArtworkStore(server: server)
                self.movies = result.movies.sorted {
                    $0.modified == $1.modified ?
                        $0.title.localizedStandardCompare($1.title) == .orderedAscending : $0.modified > $1.modified
                }
                self.keys = Dictionary(uniqueKeysWithValues: self.movies.map { ($0.path, $0.bookmark) })
                self.genreCounts.removeAll()
                self.updateCategories(adding: self.movies.flatMap(\.categories))
                self.lastScan = Date()
                if result.skippedFolders > 0 {
                    self.warning = "有 \(result.skippedFolders) 个目录未完整读取，请检查访问权限。"
                }
                guard let provider = self.provider else { return }
                matching = true
                for index in self.movies.indices {
                    try Task.checkCancellation()
                    let item = self.movies[index]
                    if item.posterPath != nil && !item.genres.isEmpty && !item.overview.isEmpty { continue }
                    self.status = "正在匹配影片  \(index + 1) / \(self.movies.count)"
                    let enriched = try await provider.supplement(item)
                    try Task.checkCancellation()
                    if enriched != item {
                        self.movies[index] = enriched
                        if enriched.categories != item.categories {
                            self.updateCategories(adding: enriched.categories, removing: item.categories)
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.warning = matching && !(error is TVMessage)
                    ? "在线匹配失败，已保留本地影片信息。" : error.localizedDescription
            }
        }
    }

    private func report(_ count: Int) {
        if !Task.isCancelled { status = "已发现 \(count) 部影片" }
    }

    func position(_ movie: TVMovie) -> Position? { history[keys[movie.path] ?? movie.bookmark] }

    func record(_ movie: TVMovie, time: Double, duration: Double) {
        guard time.isFinite, time >= 0, duration.isFinite, duration > 0 else { return }
        let key = movie.bookmark
        if time < 3 || time >= min(duration * 0.98, duration - 3) {
            history.removeValue(forKey: key)
        } else {
            history[key] = Position(time: time, duration: duration)
        }
        if history.count > 200, let oldest = history.min(by: { $0.value.updated < $1.value.updated }) {
            history.removeValue(forKey: oldest.key)
        }
        if let data = try? JSONEncoder().encode(history) { UserDefaults.standard.set(data, forKey: historyKey) }
    }
}
