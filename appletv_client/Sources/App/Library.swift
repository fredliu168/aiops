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
    static let cacheLifetime: TimeInterval = 30 * 60

    @Published private(set) var connection: Connection?
    @Published private(set) var server: TVServer?
    @Published private(set) var movies: [TVMovie] = []
    @Published private(set) var status = ""
    @Published private(set) var warning = ""
    @Published private(set) var lists = PersonalLists()
    private var listsKey: String { "lists." + (connection?.namespace ?? "") }
    private var scanDate = Date()

    func toggle(_ kind: PersonalLists.Kind, movie: TVMovie) {
        lists.toggle(kind, id: movie.listID)
        lists.save(listsKey)
    }

    @Published private(set) var history = [String: Position]()
    @Published private(set) var loading = false
    @Published private(set) var caching = false
    private var refreshTask: Task<Void, Never>?
    private var posterTask: Task<Void, Never>?
    private var keys = [String: String]()
    private var genreCounts = [String: Int]()
    private(set) var genres = [String]()
    private var lastScan = Date.distantPast
    private var provider: MovieMetadata?
    private(set) var art: ArtworkStore?
    private var scanGeneration = UUID()
    private var scanBuffer = [TVMovie]()
    private var scanFlushTask: Task<Void, Never>?
    private var historyKey: String { "positions." + (connection?.namespace ?? "") }

    func start() {
        guard connection == nil else { return }
        do {
            if let saved = try ConnectionVault.load() {
                use(saved, server: try saved.server())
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
        posterTask?.cancel()
        posterTask = nil
        scanFlushTask?.cancel()
        scanFlushTask = nil
        scanBuffer.removeAll()
        scanGeneration = UUID()
        loading = false
        caching = false
        status = ""
        warning = ""
        keys.removeAll()
        genres.removeAll()
        movies = []
        connection = value
        self.server = server
        provider = value.tmdbToken.isEmpty ? nil : MovieMetadata(token: value.tmdbToken)
        history = UserDefaults.standard.data(forKey: historyKey).flatMap {
            try? JSONDecoder().decode([String: Position].self, from: $0)
        } ?? [:]
        lists = PersonalLists.load(listsKey)
        art = ArtworkStore(server: server)
        if let snapshot = LibraryCache.load(namespace: value.namespace) {
            restore(snapshot)
            if snapshot.complete,
               Date().timeIntervalSince(snapshot.savedAt) < Self.cacheLifetime {
                return
            }
        } else {
            lastScan = .distantPast
        }
        refresh()
    }

    func restore(_ snapshot: LibrarySnapshot) {
        // Older snapshots stored the episode code in the display title only.
        replaceMovies(snapshot.movies.map { movie in
            var item = movie
            item.addedAt = movie.addedAt ?? snapshot.savedAt
            if movie.seriesTitle != nil && movie.episode == nil {
                let name = MovieName(stem: movie.title, directory: (movie.path as NSString).deletingLastPathComponent)
                item.episode = name.episode
                item.season = name.season
            }
            if let seen = history[movie.bookmark], lists.watched[movie.listID] == nil {
                lists.viewed(movie.listID, completed: false, now: seen.updated)
            }
            return item
        })
        lastScan = snapshot.savedAt
    }

    func disconnect() throws {
        let namespace = connection?.namespace
        try ConnectionVault.remove()
        refreshTask?.cancel()
        posterTask?.cancel()
        posterTask = nil
        scanFlushTask?.cancel()
        scanFlushTask = nil
        scanBuffer.removeAll()
        scanGeneration = UUID()
        caching = false
        UserDefaults.standard.removeObject(forKey: listsKey)
        lists = PersonalLists()
        UserDefaults.standard.removeObject(forKey: historyKey)
        if let namespace { try? LibraryCache.remove(namespace: namespace) }
        connection = nil
        server = nil
        provider = nil
        keys.removeAll()
        genres.removeAll()
        movies = []
        history = [:]
        status = ""
        warning = ""
        loading = false
        lastScan = .distantPast
        art = nil
    }

    func refreshIfNeeded() {
        guard !loading else { return }
        if Date().timeIntervalSince(lastScan) > Self.cacheLifetime { refresh() }
    }

    private static func sorted(_ list: [TVMovie]) -> [TVMovie] {
        list.sorted {
            $0.modified == $1.modified ?
                $0.title.localizedStandardCompare($1.title) == .orderedAscending : $0.modified > $1.modified
        }
    }

    private func replaceMovies(_ list: [TVMovie]) {
        let sorted = Self.sorted(list)
        movies = sorted
        keys = Dictionary(sorted.map { ($0.path, $0.bookmark) }, uniquingKeysWith: { _, new in new })
        genreCounts.removeAll()
        for movie in sorted {
            for category in movie.categories { genreCounts[category, default: 0] += 1 }
        }
        genres = genreCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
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
        posterTask?.cancel()
        posterTask = nil
        scanFlushTask?.cancel()
        scanFlushTask = nil
        scanBuffer.removeAll()
        caching = false
        let generation = UUID()
        scanGeneration = generation
        scanDate = Date()
        let namespace = connection.namespace
        status = "正在扫描影片"
        loading = true
        warning = ""
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.scanGeneration == generation, !Task.isCancelled {
                    self.loading = false
                    self.status = ""
                }
            }
            do {
                let result = try await MovieScanner(source: server).scan(
                    root: connection.folder,
                    onMovie: { [weak self] movie in
                        guard !Task.isCancelled else { return }
                        await self?.queueScanned(movie, generation: generation)
                    },
                    progress: { [weak self] count in
                        guard !Task.isCancelled else { return }
                        await self?.report(count, generation: generation)
                    }
                )
                guard self.scanGeneration == generation, !Task.isCancelled else { return }
                self.flushScanned(generation: generation)
                let metadata = await Self.serverMetadata(server: server)
                guard self.scanGeneration == generation, !Task.isCancelled else { return }
                let previous = Dictionary(self.movies.map { ($0.path, $0) }, uniquingKeysWith: { _, new in new })
                let scanned = result.movies.map { movie -> TVMovie in
                    var copy = movie
                    copy.addedAt = self.scanDate
                    guard let old = previous[movie.path], old.revision == movie.revision else { return copy }
                    copy.addedAt = old.addedAt ?? self.scanDate
                    copy.tmdbID = old.tmdbID
                    copy.imdbID = old.imdbID
                    copy.remotePoster = old.remotePoster
                    copy.remoteBackdrop = old.remoteBackdrop
                    return copy
                }
                self.replaceMovies(metadata.applying(to: scanned))
                self.lastScan = Date()
                self.warning = result.skippedFolders > 0
                    ? "有 \(result.skippedFolders) 个目录未完整读取，请检查访问权限。" : ""
                self.persist(namespace: namespace, complete: true, generation: generation)
                guard let provider = self.provider else { return }
                do {
                    try await self.match(provider, generation: generation)
                    self.persist(namespace: namespace, complete: true, generation: generation)
                    self.startPosterCache(generation: generation)
                } catch {
                    guard !Task.isCancelled, self.scanGeneration == generation else { return }
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                    self.warning = error is TVMessage
                        ? error.localizedDescription : "在线匹配失败，已保留本地影片信息。"
                    self.persist(namespace: namespace, complete: true, generation: generation)
                }
            } catch {
                guard !Task.isCancelled, self.scanGeneration == generation else { return }
                self.flushScanned(generation: generation)
                self.warning = error.localizedDescription
                self.persist(namespace: namespace, complete: false, generation: generation)
            }
        }
    }

    /// Matched artwork is copied to the NAS cache in the background so scanning
    /// and browsing stay responsive. A new refresh or connection cancels it.
    private func startPosterCache(generation: UUID) {
        posterTask?.cancel()
        guard let art else { return }
        let snapshot = movies
        guard snapshot.contains(where: { $0.remotePoster != nil || $0.remoteBackdrop != nil }) else { return }
        caching = true
        posterTask = Task { [weak self] in
            await art.prefetch(snapshot) { [weak self] done, total in
                await MainActor.run { [weak self] in
                    guard let self, self.scanGeneration == generation, !Task.isCancelled else { return }
                    self.status = "正在下载海报  \(done) / \(total)"
                }
            }
            await MainActor.run {
                guard let self, self.scanGeneration == generation, !Task.isCancelled else { return }
                self.caching = false
                if self.status.hasPrefix("正在下载海报") { self.status = "" }
            }
        }
    }

    private static func serverMetadata(server: TVServer) async -> ServerMetadata {
        do {
            let data = try await server.smallFile(path: ServerMetadata.path, limit: ServerMetadata.limit)
            return try JSONDecoder().decode(ServerMetadata.self, from: data)
        } catch {
            return ServerMetadata(version: nil, movies: nil)
        }
    }

    private func match(_ provider: MovieMetadata, generation: UUID) async throws {
        for index in movies.indices {
            try Task.checkCancellation()
            guard scanGeneration == generation else { return }
            let item = movies[index]
            if item.posterPath != nil && !item.genres.isEmpty && !item.overview.isEmpty &&
                item.rating != nil && item.actors != nil && item.directors != nil && item.collection != nil { continue }
            status = "正在匹配影片  \(index + 1) / \(movies.count)"
            let enriched = try await provider.supplement(item)
            try Task.checkCancellation()
            guard scanGeneration == generation else { return }
            if enriched != item {
                movies[index] = enriched
                if enriched.categories != item.categories {
                    updateCategories(adding: enriched.categories, removing: item.categories)
                }
            }
        }
    }

    private func persist(namespace: String, complete: Bool, generation: UUID) {
        guard generation == scanGeneration else { return }
        try? LibraryCache.save(movies, namespace: namespace, complete: complete)
    }

    private func queueScanned(_ movie: TVMovie, generation: UUID) {
        guard generation == scanGeneration, !Task.isCancelled else { return }
        scanBuffer.append(movie)
        if scanBuffer.count >= 24 {
            flushScanned(generation: generation)
        } else if scanFlushTask == nil {
            scanFlushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                self?.flushScanned(generation: generation)
            }
        }
    }

    private func flushScanned(generation: UUID) {
        guard generation == scanGeneration else { return }
        scanFlushTask?.cancel()
        scanFlushTask = nil
        guard !scanBuffer.isEmpty else { return }
        let batch = scanBuffer
        scanBuffer.removeAll(keepingCapacity: true)
        var updated = movies
        var updatedKeys = keys
        for var movie in batch {
            movie.addedAt = scanDate
            if let index = updated.firstIndex(where: { $0.path == movie.path }) {
                let old = updated[index]
                // Keep the enriched snapshot visible until the complete scan is merged.
                if old.revision == movie.revision { continue }
                if movie.categories != old.categories {
                    updateCategories(adding: movie.categories, removing: old.categories)
                }
                updated[index] = movie
            } else {
                updated.append(movie)
                updateCategories(adding: movie.categories)
            }
            updatedKeys[movie.path] = movie.bookmark
        }
        movies = Self.sorted(updated)
        keys = updatedKeys
    }

    private func report(_ count: Int, generation: UUID) {
        guard generation == scanGeneration, !Task.isCancelled else { return }
        status = "已发现 \(count) 部影片"
    }

    func position(_ movie: TVMovie) -> Position? { history[keys[movie.path] ?? movie.bookmark] }

    func record(_ movie: TVMovie, time: Double, duration: Double) {
        guard time.isFinite, time >= 0, duration.isFinite, duration > 0 else { return }
        let key = movie.bookmark
        let completed = time >= min(duration * 0.98, max(duration / 2, duration - 3))
        if time >= 3 || completed {
            lists.viewed(movie.listID, completed: completed)
            lists.save(listsKey)
        }
        if time < 3 || completed {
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
