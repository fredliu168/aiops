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

/// One SMB/WebDAV source registered on the hub server, paired with the scoped
/// reader client and the stable identifiers used by caches and sync keys.
private struct ExternalTarget: Sendable {
    let source: ExternalSource
    let namespace: String
    let originID: String
    let server: TVServer
}

/// A scan target: either a local connection or an external source read
/// through a scoped client. External roots are applied by the server, so
/// `root` is always "" for them.
private struct ScanTarget: Sendable {
    let namespace: String
    let originID: String
    let root: String
    let title: String
    let tmdbToken: String
    let isExternal: Bool
}

@MainActor
final class Library: ObservableObject {
    static let cacheLifetime: TimeInterval = 30 * 60

    /// Every connected library server, in priority order. The first one is the
    /// hub for cinema profiles and the origin used by the local state keys.
    @Published private(set) var connections: [Connection] = []
    /// SMB/WebDAV sources reported by the hub server. May stay empty when the
    /// server predates the external gateway or is unreachable.
    @Published private(set) var externalSources: [ExternalSource] = []
    /// Friendly last error from loading/managing external sources. Local
    /// library behaviour is never blocked by it.
    @Published private(set) var externalError = ""
    @Published private(set) var movies: [TVMovie] = []
    @Published private(set) var status = ""
    @Published private(set) var warning = ""
    @Published private(set) var lists = PersonalLists()
    @Published private(set) var history = [String: Position]()
    @Published private(set) var loading = false
    @Published private(set) var caching = false
    @Published private(set) var remoteOpenToken = 0

    /// Shared multi-device cinema state. Views observe `Library`, whose
    /// initializer forwards changes from the coordinator.
    let cinema = CinemaCoordinator()
    private(set) var remoteOpen: PlaybackChoice?

    private var servers: [String: TVServer] = [:]
    private var sourceMovies: [String: [TVMovie]] = [:]
    private var externalTargets: [ExternalTarget] = []
    private var externalLoadGeneration = UUID()
    private var externalLoadTask: Task<Void, Never>?
    private var genreCounts = [String: Int]()
    private(set) var genres = [String]()
    private var lastScan = Date.distantPast
    private(set) var art: ArtworkStore?
    private var scanGeneration = UUID()
    private var scanBuffer = [TVMovie]()
    private var scanFlushTask: Task<Void, Never>?
    private var scanDate = Date()
    private var refreshTask: Task<Void, Never>?
    private var posterTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var pendingLegacyPush: (history: [String: Position], lists: PersonalLists)?

    var connection: Connection? { connections.first }
    var server: TVServer? { connections.first.flatMap { servers[$0.namespace] } }
    var hubServer: TVServer? { server }
    var hasExternalSources: Bool { !externalSources.isEmpty }

    private var stateNamespace: String { connections.first?.namespace ?? "" }
    private var profileSuffix: String { cinema.activeProfile.map { "." + $0.id } ?? "" }
    private var listsKey: String { "lists." + stateNamespace + profileSuffix }
    private var historyKey: String { "positions." + stateNamespace + profileSuffix }

    init() {
        cinema.onStateChange = { [weak self] in self?.applyCloudState() }
        cinema.onProfileChange = { [weak self] in self?.profileChanged() }
        cinema.onOpenMovie = { [weak self] command in self?.openFromRemote(command) ?? false }
        cinema.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
    }

    func server(for movie: TVMovie) -> TVServer? {
        movie.sourceID.flatMap { servers[$0] } ?? server
    }

    func start() {
        guard connections.isEmpty else { return }
        do {
            let saved = try ConnectionVault.loadList()
            guard !saved.isEmpty else { return }
            useAll(saved)
        } catch { warning = error.localizedDescription }
    }

    /// Add a library server, or update the connection identified by
    /// `replacing`. A failed check never changes the working configuration.
    func connect(_ draft: Connection, replacing oldNamespace: String? = nil) async throws {
        let value = try draft.normalized()
        let client = try value.server()
        _ = try await client.page(path: value.folder, after: nil)
        try Task.checkCancellation()
        var list = connections
        if let oldNamespace, let index = list.firstIndex(where: { $0.namespace == oldNamespace }) {
            list[index] = value
            if oldNamespace != value.namespace {
                try? LibraryCache.remove(namespace: oldNamespace)
                CinemaVault.remove(namespace: oldNamespace)
            }
        } else if let index = list.firstIndex(where: { $0.namespace == value.namespace }) {
            list[index] = value
        } else {
            list.append(value)
        }
        var seen = Set<String>()
        list = list.filter { seen.insert($0.namespace).inserted }
        try ConnectionVault.saveList(list)
        useAll(list)
    }

    /// Removes one source library. Other connected libraries and the cinema
    /// profile stay available. The last removal behaves like disconnect().
    func removeConnection(_ connection: Connection) {
        let remaining = connections.filter { $0.namespace != connection.namespace }
        try? LibraryCache.remove(namespace: connection.namespace)
        CinemaVault.remove(namespace: connection.namespace)
        let prefix = connection.namespace
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("lists." + prefix) || key.hasPrefix("positions." + prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        if remaining.isEmpty {
            try? disconnect()
            return
        }
        do { try ConnectionVault.saveList(remaining) } catch { warning = error.localizedDescription }
        useAll(remaining)
    }

    func disconnect() throws {
        let oldConnections = connections
        let oldNamespace = connections.first?.namespace
        try ConnectionVault.removeList()
        if let oldNamespace {
            for key in UserDefaults.standard.dictionaryRepresentation().keys
            where key.hasPrefix("lists." + oldNamespace) || key.hasPrefix("positions." + oldNamespace) ||
                key.hasPrefix("cinema.legacy") {
                UserDefaults.standard.removeObject(forKey: key)
            }
            CinemaVault.remove(namespace: oldNamespace)
        }
        for connection in oldConnections { try? LibraryCache.remove(namespace: connection.namespace) }
        cancelTasks()
        cancelExternalLoad()
        for target in externalTargets {
            try? LibraryCache.remove(namespace: target.namespace)
            removeLocalState(namespace: target.namespace)
        }
        cinema.stop()
        pendingLegacyPush = nil
        connections = []
        servers = [:]
        sourceMovies = [:]
        externalTargets = []
        externalSources = []
        externalError = ""
        movies = []
        history = [:]
        lists = PersonalLists()
        genres = []
        genreCounts = [:]
        remoteOpen = nil
        status = ""
        warning = ""
        pendingLegacyPush = nil
        loading = false
        caching = false
        lastScan = .distantPast
        art = nil
    }

    func refreshIfNeeded() {
        guard !loading, !connections.isEmpty else { return }
        if Date().timeIntervalSince(lastScan) > Self.cacheLifetime { refresh() }
    }

    // MARK: - Connection lifecycle

    private func cancelTasks() {
        refreshTask?.cancel(); refreshTask = nil
        posterTask?.cancel(); posterTask = nil
        scanFlushTask?.cancel(); scanFlushTask = nil
        scanBuffer.removeAll()
        scanGeneration = UUID()
        caching = false
        loading = false
    }

    /// Source-list loading is independent of a scan: `refresh()` must not
    /// cancel an in-flight management fetch (and vice versa).
    private func cancelExternalLoad() {
        externalLoadTask?.cancel()
        externalLoadTask = nil
        externalLoadGeneration = UUID()
    }

    private func useAll(_ list: [Connection]) {
        cancelTasks()
        cancelExternalLoad()
        cinema.stop()
        pendingLegacyPush = nil
        let previousHub = connections.first?.namespace
        let previousExternal = externalTargets
        var clients = [String: TVServer]()
        for value in list {
            do { clients[value.namespace] = try value.server() }
            catch { warning = error.localizedDescription; return }
        }
        status = ""
        warning = ""
        history = [:]
        lists = PersonalLists()
        remoteOpen = nil
        connections = list
        servers = clients
        externalTargets = []
        externalSources = []
        externalError = ""
        sourceMovies = [:]
        movies = []
        genres = []
        genreCounts = [:]
        lastScan = .distantPast
        art = ArtworkStore(servers: clients)
        if let previousHub, previousHub != list.first?.namespace {
            // The hub (and therefore every external namespace derived from it)
            // changed: drop the old external library caches and local state.
            for target in previousExternal {
                try? LibraryCache.remove(namespace: target.namespace)
                removeLocalState(namespace: target.namespace)
            }
        }

        var allFresh = true
        var oldestFresh = Date()
        for value in list {
            if let snapshot = LibraryCache.load(namespace: value.namespace) {
                let items = restoredMovies(from: snapshot, namespace: value.namespace,
                                           originID: value.originID)
                sourceMovies[value.namespace] = items
                if snapshot.complete, Date().timeIntervalSince(snapshot.savedAt) < Self.cacheLifetime {
                    oldestFresh = min(oldestFresh, snapshot.savedAt)
                } else {
                    allFresh = false
                }
            } else {
                allFresh = false
            }
        }
        rebuildMovies()
        reloadLocalState()
        if let first = list.first, let hub = clients[first.namespace] {
            cinema.start(server: hub, namespace: first.namespace)
        }
        if allFresh {
            lastScan = oldestFresh
        } else if !list.isEmpty {
            refresh()
        }
        if !list.isEmpty {
            scheduleExternalReload()
        }
    }

    private func removeLocalState(namespace: String) {
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("lists." + namespace) || key.hasPrefix("positions." + namespace) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Restores a cached scan for one namespace, filling in the identifiers a
    /// serialized TVMovie may predate.
    private func restoredMovies(from snapshot: LibrarySnapshot, namespace: String,
                                originID: String) -> [TVMovie] {
        snapshot.movies.map { movie -> TVMovie in
            var item = movie
            item.sourceID = namespace
            item.originID = originID
            item.addedAt = movie.addedAt ?? snapshot.savedAt
            if movie.seriesTitle != nil && movie.episode == nil {
                let name = MovieName(stem: movie.title, directory: (movie.path as NSString).deletingLastPathComponent)
                item.episode = name.episode
                item.season = name.season
            }
            return item
        }
    }

    private func reloadLocalState() {
        history = UserDefaults.standard.data(forKey: historyKey).flatMap {
            try? JSONDecoder().decode([String: Position].self, from: $0)
        } ?? [:]
        lists = PersonalLists.load(listsKey)
        migrateLegacyState()
    }

    private func persistState() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
        lists.save(listsKey)
    }

    // MARK: - SMB / WebDAV sources

    private func scheduleExternalReload() {
        externalLoadTask?.cancel()
        let generation = externalLoadGeneration
        externalLoadTask = Task { [weak self] in
            guard let self else { return }
            await self.loadExternalSources(generation: generation)
        }
    }

    /// Re-reads the hub's external source list (for example after returning
    /// from the management screen). Failures only set `externalError`; the
    /// local libraries keep working, and an old server simply reports the
    /// upgrade guidance.
    func reloadExternalSources() async {
        await loadExternalSources(generation: externalLoadGeneration)
    }

    /// Creates or updates an SMB/WebDAV source on the hub server, then reloads
    /// the list so its movies join the unified library. `password == nil`
    /// keeps a stored password, `""` clears it and any other value replaces it.
    @discardableResult
    func saveExternalSource(id: String? = nil, name: String, protocolName: String, url: String,
                            username: String, root: String, password: String?) async throws -> ExternalSource {
        guard let hub = server, let hubConnection = connection else {
            throw TVMessage("请先连接星巡服务器。")
        }
        let saved = try await hub.saveExternalSource(
            id: id, name: name, protocolName: protocolName, url: url,
            root: root, username: username, password: password)
        externalError = ""
        guard connections.first?.namespace == hubConnection.namespace else { return saved }
        await loadExternalSources(generation: externalLoadGeneration)
        return saved
    }

    func deleteExternalSource(_ id: String) async throws {
        guard let hub = server, let hubConnection = connection else {
            throw TVMessage("请先连接星巡服务器。")
        }
        try await hub.deleteExternalSource(id: id)
        guard connections.first?.namespace == hubConnection.namespace else { return }
        await loadExternalSources(generation: externalLoadGeneration)
    }

    private func loadExternalSources(generation: UUID) async {
        guard generation == externalLoadGeneration,
              let hubConnection = connections.first,
              let hub = servers[hubConnection.namespace] else { return }
        let hubNamespace = hubConnection.namespace
        do {
            let sources = try await hub.externalSources()
            guard !Task.isCancelled, generation == externalLoadGeneration,
                  stateNamespace == hubNamespace else { return }
            externalError = ""
            applyExternalSources(sources, hub: hubConnection)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == externalLoadGeneration,
                  stateNamespace == hubNamespace else { return }
            externalError = ExternalSupport.message(for: error)
        }
    }

    /// Reconciles the hub's source list with the scoped clients, cached scans
    /// and unified movie catalogue. Unchanged, fresh sources are left alone so
    /// an onAppear reload never triggers a scan loop.
    private func applyExternalSources(_ sources: [ExternalSource], hub: Connection) {
        var previousByID = [String: ExternalTarget]()
        for target in externalTargets { previousByID[target.source.id] = target }
        var next = [ExternalTarget]()
        var clients = servers
        var serversChanged = false
        var needsScan = false
        var removed = false
        var seen = Set<String>()
        for source in sources {
            seen.insert(source.id)
            let namespace = ExternalIdentity.namespace(hubNamespace: hub.namespace, sourceID: source.id)
            let originID = ExternalIdentity.originID(canonicalOrigin: hub.canonicalOrigin, sourceID: source.id)
            let old = previousByID[source.id]
            let client: TVServer
            if old != nil, let existing = servers[namespace] {
                client = existing
            } else {
                do {
                    client = try hub.externalServer(source.id)
                } catch {
                    externalError = error.localizedDescription
                    continue
                }
                clients[namespace] = client
                serversChanged = true
            }
            next.append(ExternalTarget(source: source, namespace: namespace,
                                       originID: originID, server: client))
            let contentChanged = old.map { previous in
                previous.source.updatedAt != source.updatedAt ||
                    previous.source.url != source.url || previous.source.root != source.root ||
                    previous.source.username != source.username ||
                    previous.source.protocolName != source.protocolName ||
                    previous.namespace != namespace || previous.originID != originID
            } ?? false
            if contentChanged {
                // The source now points somewhere else or its credentials
                // changed; its old scan no longer describes the content.
                sourceMovies[namespace] = nil
                try? LibraryCache.remove(namespace: namespace)
                needsScan = true
            } else if sourceMovies[namespace] == nil {
                if let snapshot = LibraryCache.load(namespace: namespace) {
                    sourceMovies[namespace] = restoredMovies(from: snapshot, namespace: namespace,
                                                             originID: originID)
                    if !Self.isFresh(snapshot) { needsScan = true }
                } else {
                    needsScan = true
                }
            } else if let snapshot = LibraryCache.load(namespace: namespace) {
                if !Self.isFresh(snapshot) { needsScan = true }
            } else {
                needsScan = true
            }
        }
        for target in externalTargets where !seen.contains(target.source.id) {
            sourceMovies[target.namespace] = nil
            clients[target.namespace] = nil
            try? LibraryCache.remove(namespace: target.namespace)
            removeLocalState(namespace: target.namespace)
            serversChanged = true
            removed = true
        }
        externalTargets = next
        externalSources = sources
        if serversChanged {
            servers = clients
            art = ArtworkStore(servers: clients)
        }
        rebuildMovies()
        if needsScan || (removed && loading) { refresh() }
    }

    private static func isFresh(_ snapshot: LibrarySnapshot) -> Bool {
        snapshot.complete && Date().timeIntervalSince(snapshot.savedAt) < cacheLifetime
    }

    private func profileChanged() {
        let hub = stateNamespace
        let legacyHistory = UserDefaults.standard.data(forKey: "positions." + hub).flatMap {
            try? JSONDecoder().decode([String: Position].self, from: $0)
        } ?? [:]
        let legacyLists = PersonalLists.load("lists." + hub)
        reloadLocalState()
        pendingLegacyPush = nil
        guard let profile = cinema.activeProfile,
              !legacyHistory.isEmpty || !legacyLists.favorites.isEmpty ||
                !legacyLists.later.isEmpty || !legacyLists.watched.isEmpty else { return }
        let adoptionKey = "cinema.legacyAdopted." + hub
        if let adoptedBy = UserDefaults.standard.string(forKey: adoptionKey), adoptedBy != profile.id { return }
        guard !UserDefaults.standard.bool(forKey: "cinema.legacyMigrated." + hub + "." + profile.id) else { return }
        UserDefaults.standard.set(profile.id, forKey: adoptionKey)
        // The first profile on a server adopts the pre-sync local record. It is
        // pushed to the NAS once the library scan has supplied content keys for
        // the movie files behind the old path/revision keys.
        for (key, value) in legacyHistory where history[key] == nil { history[key] = value }
        lists.mergeMissing(from: legacyLists)
        persistState()
        pendingLegacyPush = (legacyHistory, legacyLists)
    }

    /// Merge rows refreshed from the NAS into the on-device dictionaries used
    /// by the existing shelves. The phone and other Apple TVs therefore see
    /// the same progress, favorites and history without any extra UI model.
    private func applyCloudState() {
        guard cinema.activeProfile != nil else { return }
        var nextHistory = [String: Position]()
        for row in cinema.progress.values where !row.removed {
            nextHistory[Self.cloudID(row.key)] = Position(
                time: row.time, duration: row.duration,
                updated: Date(timeIntervalSince1970: Double(row.updatedAt) / 1000)
            )
        }
        if nextHistory.count > 200 {
            let keep = nextHistory.sorted { $0.value.updated > $1.value.updated }.prefix(200)
            nextHistory = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        history = nextHistory

        func dates(_ kind: String) -> [String: Date] {
            var result = [String: Date]()
            for entry in cinema.entries(kind) {
                result[Self.cloudID(entry.key)] = Date(timeIntervalSince1970: Double(entry.updatedAt) / 1000)
            }
            return result
        }
        lists = PersonalLists(favorites: dates("favorites"), later: dates("later"), watched: dates("watched"))
        persistState()
        flushLegacyPushIfNeeded()
    }

    private static func cloudID(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Uploads records that existed on this Apple TV before cinema sync was
    /// enabled. Runs after the profile's initial sync and after a scan has
    /// provided enough metadata to derive stable content keys.
    private func flushLegacyPushIfNeeded() {
        guard let pending = pendingLegacyPush, let profile = cinema.activeProfile, !movies.isEmpty else { return }
        pendingLegacyPush = nil
        let hub = stateNamespace
        UserDefaults.standard.set(true, forKey: "cinema.legacyMigrated." + hub + "." + profile.id)
        for movie in movies {
            if let position = pending.history[movie.listID] ?? pending.history[movie.bookmark] {
                let completed = position.time >= min(position.duration * 0.98,
                                                     max(position.duration / 2, position.duration - 3))
                var update = CinemaProgressUpdate(key: movie.syncKey, time: position.time, duration: position.duration)
                update.completed = completed
                update.title = movie.title
                update.serverId = movie.sourceID
                update.path = movie.path
                update.year = movie.year
                update.season = movie.season
                update.episode = movie.episode
                cinema.pushProgress(update)
            }
            let favorite = pending.lists.favorites[movie.listID] ?? pending.lists.favorites[movie.legacyListID]
            if favorite != nil {
                cinema.pushList(kind: "favorites", key: movie.syncKey, value: true, item: movie.syncItem)
            }
            let later = pending.lists.later[movie.listID] ?? pending.lists.later[movie.legacyListID]
            if later != nil {
                cinema.pushList(kind: "later", key: movie.syncKey, value: true, item: movie.syncItem)
            }
            let watched = pending.lists.watched[movie.listID] ?? pending.lists.watched[movie.legacyListID]
            if watched != nil {
                cinema.pushList(kind: "watched", key: movie.syncKey, value: true, item: movie.syncItem)
            }
        }
    }

    /// Upgrade pre-sync local keys (path-hash shelf IDs and revision bookmarks)
    /// to canonical content IDs. Safe to call repeatedly.
    private func migrateLegacyState() {
        guard !movies.isEmpty else { return }
        var changed = false
        for movie in movies {
            if let old = history[movie.bookmark] {
                history.removeValue(forKey: movie.bookmark)
                if history[movie.listID] == nil { history[movie.listID] = old }
                changed = true
            }
            if lists.migrate(from: movie.legacyListID, to: movie.listID) { changed = true }
        }
        if changed { persistState() }
    }

    func toggle(_ kind: PersonalLists.Kind, movie: TVMovie) {
        guard kind != .watched else { return }
        lists.toggle(kind, id: movie.listID)
        lists.save(listsKey)
        guard cinema.activeProfile != nil else { return }
        let name: String
        switch kind {
        case .favorites: name = "favorites"
        case .later: name = "later"
        case .watched: return
        }
        cinema.pushList(kind: name, key: movie.syncKey, value: lists.contains(kind, id: movie.listID), item: movie.syncItem)
    }

    // MARK: - Library scans

    private func rebuildMovies() {
        // Local connections first, in their priority order, then the external
        // sources in the order the hub listed them.
        let ordered = connections.map(\.namespace) + externalTargets.map(\.namespace)
        var flattened = [TVMovie]()
        for namespace in ordered { flattened += sourceMovies[namespace] ?? [] }
        for (namespace, items) in sourceMovies where !ordered.contains(namespace) {
            flattened += items
        }
        var seen = [String: Int]()
        var unique = [TVMovie]()
        for movie in flattened {
            let key = movie.dedupeKey
            if let index = seen[key] {
                let existing = unique[index]
                let existingHasPoster = existing.posterPath != nil || existing.remotePoster != nil
                let candidateHasPoster = movie.posterPath != nil || movie.remotePoster != nil
                if !existingHasPoster && candidateHasPoster { unique[index] = movie }
                continue
            }
            seen[key] = unique.count
            unique.append(movie)
        }
        let sorted = Self.sorted(unique)
        movies = sorted
        genreCounts.removeAll()
        for movie in sorted {
            for category in movie.categories { genreCounts[category, default: 0] += 1 }
        }
        genres = genreCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        migrateLegacyState()
    }

    func restore(_ snapshot: LibrarySnapshot, sourceID: String? = nil) {
        let namespace = sourceID ?? connection?.namespace ?? ""
        sourceMovies[namespace] = snapshot.movies.map { movie in
            var item = movie
            item.sourceID = namespace
            item.originID = connection?.originID
            item.addedAt = movie.addedAt ?? snapshot.savedAt
            if movie.seriesTitle != nil && movie.episode == nil {
                let name = MovieName(stem: movie.title, directory: (movie.path as NSString).deletingLastPathComponent)
                item.episode = name.episode
                item.season = name.season
            }
            return item
        }
        rebuildMovies()
        lastScan = snapshot.savedAt
    }

    static fileprivate func sorted(_ list: [TVMovie]) -> [TVMovie] {
        list.sorted {
            $0.modified == $1.modified ?
                $0.title.localizedStandardCompare($1.title) == .orderedAscending : $0.modified > $1.modified
        }
    }

    /// Local connections plus the external sources currently registered on the
    /// hub, in the same order `rebuildMovies` uses.
    private func scanTargets() -> [ScanTarget] {
        let hubToken = connections.first?.tmdbToken ?? ""
        var targets = connections.compactMap { value -> ScanTarget? in
            guard servers[value.namespace] != nil else { return nil }
            return ScanTarget(namespace: value.namespace, originID: value.originID,
                              root: value.folder, title: value.displayName,
                              tmdbToken: value.tmdbToken, isExternal: false)
        }
        targets += externalTargets.map { target in
            ScanTarget(namespace: target.namespace, originID: target.originID, root: "",
                       title: target.source.name, tmdbToken: hubToken, isExternal: true)
        }
        return targets
    }

    func refresh() {
        guard let first = connections.first, let hub = servers[first.namespace] else { return }
        if cinema.phase == .unavailable {
            cinema.start(server: hub, namespace: first.namespace)
        }
        cancelTasks()
        let generation = UUID()
        scanGeneration = generation
        scanDate = Date()
        scanBuffer.removeAll()
        posterTask?.cancel(); posterTask = nil
        caching = false
        status = "正在扫描影片"
        loading = true
        warning = ""
        let targets = scanTargets()
        let previous: [String: TVMovie] = sourceMovies.reduce(into: [:]) { result, entry in
            for movie in entry.value { result[entry.key + "\u{0}" + movie.path] = movie }
        }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.scanGeneration == generation, !Task.isCancelled {
                    self.loading = false
                    if self.status.hasPrefix("正在扫描") || self.status.hasPrefix("已发现") ||
                        self.status.hasPrefix("正在匹配") || self.status.hasPrefix("正在下载") {
                        self.status = ""
                    }
                }
            }
            var skipped = 0
            var failed = false
            for target in targets {
                guard !Task.isCancelled, self.scanGeneration == generation else { return }
                guard let source = self.servers[target.namespace] else { continue }
                do {
                    self.status = "正在扫描 \(target.title)"
                    let result = try await MovieScanner(source: source).scan(
                        root: target.root,
                        onMovie: { [weak self] movie in
                            guard !Task.isCancelled else { return }
                            var item = movie
                            item.sourceID = target.namespace
                            item.originID = target.originID
                            await self?.queueScanned(item, generation: generation)
                        },
                        progress: { [weak self] count in
                            guard !Task.isCancelled else { return }
                            await self?.report(count, generation: generation)
                        }
                    )
                    guard self.scanGeneration == generation, !Task.isCancelled else { return }
                    self.flushScanned(generation: generation)
                    // External sources have no `.xingxun/metadata.json`; only
                    // the local workspace API exposes that server-side file.
                    let metadata = target.isExternal
                        ? ServerMetadata(version: nil, movies: nil)
                        : await Self.serverMetadata(server: source)
                    guard self.scanGeneration == generation, !Task.isCancelled else { return }
                    let scanned = metadata.applying(to: result.movies).map { movie -> TVMovie in
                        var copy = movie
                        copy.sourceID = target.namespace
                        copy.originID = target.originID
                        copy.addedAt = self.scanDate
                        if let old = previous[target.namespace + "\u{0}" + movie.path], old.revision == movie.revision {
                            copy.addedAt = old.addedAt ?? self.scanDate
                            copy.tmdbID = old.tmdbID
                            copy.imdbID = old.imdbID
                            copy.remotePoster = old.remotePoster
                            copy.remoteBackdrop = old.remoteBackdrop
                        }
                        return copy
                    }
                    self.sourceMovies[target.namespace] = scanned
                    self.rebuildMovies()
                    self.persist(namespace: target.namespace, complete: true, generation: generation)
                    skipped += result.skippedFolders
                } catch {
                    guard !Task.isCancelled, self.scanGeneration == generation else { return }
                    self.flushScanned(generation: generation)
                    failed = true
                    self.warning = error.localizedDescription
                    self.persist(namespace: target.namespace, complete: false, generation: generation)
                }
            }
            guard self.scanGeneration == generation, !Task.isCancelled else { return }
            if !failed {
                self.lastScan = Date()
                self.warning = skipped > 0
                    ? "有 \(skipped) 个目录未完整读取，请检查访问权限。" : ""
            }

            for target in targets {
                guard !Task.isCancelled, self.scanGeneration == generation else { return }
                guard let provider = self.provider(for: target) else { continue }
                do {
                    try await self.match(provider, sourceID: target.namespace, generation: generation)
                    self.persist(namespace: target.namespace, complete: !failed, generation: generation)
                } catch {
                    guard !Task.isCancelled, self.scanGeneration == generation else { return }
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                    self.warning = error is TVMessage
                        ? error.localizedDescription : "在线匹配失败，已保留本地影片信息。"
                    self.persist(namespace: target.namespace, complete: !failed, generation: generation)
                }
            }
            guard self.scanGeneration == generation, !Task.isCancelled else { return }
            self.flushLegacyPushIfNeeded()
            self.startPosterCache(generation: generation)
        }
    }

    private func provider(for target: ScanTarget) -> MovieMetadata? {
        target.tmdbToken.isEmpty ? nil : MovieMetadata(token: target.tmdbToken)
    }

    /// Matched artwork is copied to each local library server in the
    /// background so scanning and browsing stay responsive. External sources
    /// must not receive server-side cache writes; their online posters still
    /// load on demand through ArtworkStore.
    private func startPosterCache(generation: UUID) {
        posterTask?.cancel()
        guard let art else { return }
        let snapshot = movies.filter { movie in
            guard let namespace = movie.sourceID, let server = servers[namespace] else { return false }
            return server.externalSourceID == nil
        }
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

    private func match(_ provider: MovieMetadata, sourceID: String, generation: UUID) async throws {
        guard var list = sourceMovies[sourceID] else { return }
        for index in list.indices {
            try Task.checkCancellation()
            guard scanGeneration == generation else { return }
            let item = list[index]
            if item.posterPath != nil && !item.genres.isEmpty && !item.overview.isEmpty &&
                item.rating != nil && item.actors != nil && item.directors != nil && item.collection != nil { continue }
            status = "正在匹配影片  \(index + 1) / \(list.count)"
            let enriched = try await provider.supplement(item)
            try Task.checkCancellation()
            guard scanGeneration == generation else { return }
            if enriched != item {
                list[index] = enriched
                sourceMovies[sourceID] = list
                rebuildMovies()
            }
        }
    }

    private func persist(namespace: String, complete: Bool, generation: UUID) {
        guard generation == scanGeneration else { return }
        try? LibraryCache.save(sourceMovies[namespace] ?? [], namespace: namespace, complete: complete)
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
        for movie in batch {
            guard let namespace = movie.sourceID else { continue }
            var list = sourceMovies[namespace] ?? []
            if let index = list.firstIndex(where: { $0.path == movie.path }) {
                if list[index].revision == movie.revision { continue }
                list[index] = movie
            } else {
                list.append(movie)
            }
            sourceMovies[namespace] = list
        }
        rebuildMovies()
    }

    private func report(_ count: Int, generation: UUID) {
        guard generation == scanGeneration, !Task.isCancelled else { return }
        status = "已发现 \(count) 部影片"
    }

    // MARK: - Playback state

    func position(_ movie: TVMovie) -> Position? {
        history[movie.listID] ?? history[movie.bookmark]
    }

    func record(_ movie: TVMovie, time: Double, duration: Double) {
        guard time.isFinite, time >= 0, duration.isFinite, duration > 0 else { return }
        let key = movie.listID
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

        guard cinema.activeProfile != nil else { return }
        var update = CinemaProgressUpdate(key: movie.syncKey, time: time, duration: duration)
        update.completed = completed
        update.remove = time < 3 && !completed
        update.title = movie.title
        update.serverId = movie.sourceID
        update.path = movie.path
        update.year = movie.year
        update.season = movie.season
        update.episode = movie.episode
        cinema.pushProgress(update)
    }

    /// PlayerScreen installs this while it is on screen so transport commands
    /// from the phone are applied to the active decoder or AVPlayer.
    func attachRemote(_ handler: @escaping (CinemaCommand) -> Bool) {
        cinema.attachTransport(handler)
    }

    func detachRemote() {
        cinema.detachTransport()
    }

    func updateNowPlaying(_ state: CinemaPlaybackState?) {
        cinema.updateNowPlaying(state)
    }

    func consumeRemoteOpen() {
        remoteOpen = nil
    }

    private func openFromRemote(_ command: CinemaCommand) -> Bool {
        guard let key = command.key else { return false }
        let candidates = movies.filter { $0.syncKey == key }
        let movie = candidates.first { command.serverId != nil && $0.sourceID == command.serverId } ?? candidates.first
        guard let movie else {
            warning = "手机遥控选择的影片不在当前片库中。"
            return false
        }
        remoteOpen = PlaybackChoice(movie: movie, start: max(0, command.value ?? 0))
        remoteOpenToken += 1
        return true
    }
}
