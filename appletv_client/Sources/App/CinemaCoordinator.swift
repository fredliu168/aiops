import Foundation
import UIKit

/// Coordinates the cinema profile, cloud progress/favorites and the remote
/// control channel for the Apple TV. One coordinator follows the primary
/// connected library; the movie library can still aggregate several servers.
@MainActor
final class CinemaCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case needsProfile
        case ready
        case unavailable
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var profiles: [CinemaProfile] = []
    @Published private(set) var activeProfile: CinemaProfile?
    @Published private(set) var progress: [String: CinemaProgressRow] = [:]
    @Published private(set) var listRows: [String: CinemaListRow] = [:]
    @Published private(set) var revision = 0
    @Published private(set) var error: String?
    @Published private(set) var busy = false

    /// Library callbacks. `onStateChange` fires after progress/list deltas were
    /// merged; `onProfileChange` fires when the active local state should be
    /// reloaded (including while switching to the profile picker).
    var onStateChange: (() -> Void)?
    var onProfileChange: (() -> Void)?
    var onOpenMovie: ((CinemaCommand) -> Bool)?

    /// Installed by PlayerScreen while it can execute transport commands.
    var transportHandler: ((CinemaCommand) -> Bool)?
    /// Set by PlayerScreen; sent in the next heartbeat so the phone can show
    /// what is playing even when the user has paused.
    var nowPlaying: CinemaPlaybackState?

    private var server: TVServer?
    private var namespace = ""
    private var token: String?
    private var generation = UUID()
    private var loops: Task<Void, Never>?
    private var chain: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var executedCommands = Set<String>()

    private let deviceId: String
    private let deviceName: String

    init() {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "cinema.device.id"), !saved.isEmpty {
            deviceId = saved
        } else {
            let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            defaults.set(generated, forKey: "cinema.device.id")
            deviceId = generated
        }
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceName = String((name.isEmpty ? "Apple TV" : name).prefix(32))
    }

    private var device: CinemaDeviceInfo {
        CinemaDeviceInfo(id: deviceId, name: deviceName, kind: "tv")
    }

    var visibleProgress: [CinemaProgressRow] {
        progress.values.filter { !$0.removed }.sorted { $0.updatedAt > $1.updatedAt }
    }

    func entries(_ kind: String) -> [CinemaListRow] {
        listRows.values.filter { !$0.removed && $0.kind == kind }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Called when the primary connection changes. The old profile token is not
    /// silently reused for a different server namespace.
    func start(server: TVServer, namespace: String) {
        stop()
        self.server = server
        self.namespace = namespace
        phase = .checking
        let current = UUID()
        generation = current
        Task { [weak self] in await self?.bootstrap(current) }
    }

    func stop() {
        loops?.cancel(); loops = nil
        chain?.cancel(); chain = nil
        retry?.cancel(); retry = nil
        generation = UUID()
        server = nil
        namespace = ""
        token = nil
        activeProfile = nil
        profiles = []
        progress = [:]
        listRows = [:]
        revision = 0
        nowPlaying = nil
        transportHandler = nil
        error = nil
        busy = false
        phase = .idle
        executedCommands.removeAll()
    }

    private func bootstrap(_ current: UUID) async {
        guard current == generation, let server else { return }
        do {
            let list = try await server.cinemaProfileList()
            guard current == generation else { return }
            profiles = list
            if let saved = CinemaVault.load(namespace: namespace),
               let profile = list.first(where: { $0.id == saved.profileId }) {
                token = saved.token
                activeProfile = profile
                revision = 0
                progress = [:]
                listRows = [:]
                phase = .ready
                error = nil
                onProfileChange?()
                await sync(current, reset: true)
                guard current == generation, token != nil, phase == .ready else { return }
                startLoops()
            } else {
                phase = .needsProfile
            }
        } catch {
            guard current == generation else { return }
            if Self.isUnsupported(error) {
                phase = .unavailable
                self.error = nil
            } else {
                // The server may just be waking up. Keep the local library
                // usable and retry quietly while this connection stays active.
                self.error = error.localizedDescription
                phase = .unavailable
                retry?.cancel()
                retry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    guard !Task.isCancelled, let self, self.generation == current else { return }
                    self.phase = .checking
                    await self.bootstrap(current)
                }
            }
        }
    }

    private static func isUnsupported(_ error: Error) -> Bool {
        let message = error.localizedDescription
        return message.contains("请求格式无效") || message.contains("unknown variant")
    }

    private static func isAuthFailure(_ error: Error) -> Bool {
        if let error = error as? ServerError, error.retryable { return false }
        let message = error.localizedDescription
        return message.contains("令牌") || message.contains("重新解锁") || message.contains("PIN")
    }

    private func sync(_ current: UUID, reset: Bool) async {
        guard current == generation, let server, let token else { return }
        do {
            let reply = try await server.cinemaSync(token: token, device: device, since: reset ? nil : revision)
            guard current == generation, self.token == token else { return }
            if let profile = reply.profile { activeProfile = profile }
            apply(reply)
            error = nil
        } catch {
            guard current == generation else { return }
            if Self.isUnsupported(error) {
                phase = .unavailable
                self.error = nil
            } else if Self.isAuthFailure(error) {
                CinemaVault.remove(namespace: namespace)
                self.token = nil
                activeProfile = nil
                loops?.cancel(); loops = nil
                progress = [:]
                listRows = [:]
                revision = 0
                phase = .needsProfile
                self.error = "观影档案已失效，请重新解锁。"
                onProfileChange?()
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    private func apply(_ reply: CinemaSyncReply) {
        if reply.reset {
            progress.removeAll()
            listRows.removeAll()
        }
        for row in reply.progress {
            if row.removed { progress.removeValue(forKey: row.key) } else { progress[row.key] = row }
        }
        for row in reply.lists {
            if row.removed { listRows.removeValue(forKey: row.id) } else { listRows[row.id] = row }
        }
        revision = max(revision, reply.revision)
        onStateChange?()
    }

    private func apply(_ reply: CinemaMutationReply) {
        for row in reply.progress ?? [] {
            if row.removed { progress.removeValue(forKey: row.key) } else { progress[row.key] = row }
        }
        for row in (reply.lists ?? []) + (reply.list.map { [$0] } ?? []) {
            if row.removed { listRows.removeValue(forKey: row.id) } else { listRows[row.id] = row }
        }
        revision = max(revision, reply.revision)
        onStateChange?()
    }

    private func startLoops() {
        loops?.cancel()
        let current = generation
        loops = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                guard let self, self.generation == current, self.token != nil else { return }
                let ahead = await self.heartbeat(current)
                if Task.isCancelled { return }
                if ahead { await self.sync(current, reset: false) }
                ticks += 1
                if ticks % 5 == 0 { await self.sync(current, reset: false) }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    /// Returns true when the server revision is ahead of the last applied sync.
    private func heartbeat(_ current: UUID) async -> Bool {
        guard current == generation, let server, let token else { return false }
        do {
            let reply = try await server.cinemaHeartbeat(token: token, device: device, state: nowPlaying)
            guard current == generation, self.token == token else { return false }
            error = nil
            await handle(reply.commands, current)
            return reply.revision > revision
        } catch {
            guard current == generation else { return false }
            if Self.isAuthFailure(error) {
                await sync(current, reset: true)
            } else {
                self.error = error.localizedDescription
            }
            return false
        }
    }

    private func handle(_ commands: [CinemaCommand], _ current: UUID) async {
        guard !commands.isEmpty else { return }
        var acknowledged = [String]()
        for command in commands {
            if executedCommands.contains(command.id) {
                acknowledged.append(command.id)
                continue
            }
            if command.action == "open" {
                // The library may still be scanning the source movie. Leave the
                // open instruction pending so a later heartbeat can retry it
                // until the server-side expiry, instead of silently dropping it.
                guard onOpenMovie?(command) == true else { continue }
                executedCommands.insert(command.id)
                acknowledged.append(command.id)
            } else {
                // Transport commands belong to whatever is playing right now.
                // If the player just closed, acknowledge and ignore them rather
                // than applying them to a future movie.
                executedCommands.insert(command.id)
                _ = transportHandler?(command)
                acknowledged.append(command.id)
            }
        }
        guard !acknowledged.isEmpty else { return }
        let ids = acknowledged
        if ids.count > 200 { executedCommands.removeAll() }
        guard let server, let token else { return }
        do {
            _ = try await server.cinemaAck(token: token, deviceId: deviceId, ids: ids)
        } catch {
            // The next heartbeat will include the command again. It is already
            // in executedCommands, so only the acknowledgement is retried.
            if commandErrorIsAuth(error) { self.error = error.localizedDescription }
        }
    }

    private func commandErrorIsAuth(_ error: Error) -> Bool {
        Self.isAuthFailure(error)
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    /// Persist the latest playhead through the encrypted API. Calls are
    /// serialized so a delayed request cannot overwrite a newer position.
    func pushProgress(_ update: CinemaProgressUpdate) {
        enqueue { [weak self] in
            guard let self, let server = self.server, let token = self.token else { return }
            let current = self.generation
            do {
                let reply = try await server.cinemaProgress(token: token, deviceId: self.deviceId, entries: [update])
                guard current == self.generation, self.token == token else { return }
                self.apply(reply)
                self.error = nil
            } catch {
                guard current == self.generation else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func pushList(kind: String, key: String, value: Bool, item: CinemaItem) {
        enqueue { [weak self] in
            guard let self, let server = self.server, let token = self.token else { return }
            let current = self.generation
            do {
                let reply = try await server.cinemaSetList(
                    token: token, deviceId: self.deviceId, kind: kind, key: key, value: value, item: item
                )
                guard current == self.generation, self.token == token else { return }
                self.apply(reply)
                self.error = nil
            } catch {
                guard current == self.generation else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func refreshProfiles() async {
        guard let server else { return }
        do {
            let list = try await server.cinemaProfileList()
            profiles = list
            if let profile = activeProfile, let updated = list.first(where: { $0.id == profile.id }) {
                activeProfile = updated
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Unlocks a profile and makes it the active choice. Returns an error
    /// message for the picker, or nil on success.
    func unlock(profileId: String, pin: String?) async -> String? {
        guard let server else { return "服务器尚未连接" }
        busy = true
        defer { busy = false }
        do {
            let auth = try await server.cinemaUnlock(id: profileId, pin: pin?.isEmpty == true ? nil : pin)
            await activate(auth, server: server)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func create(name: String, pin: String?) async -> String? {
        guard let server else { return "服务器尚未连接" }
        busy = true
        defer { busy = false }
        do {
            let auth = try await server.cinemaCreate(name: name, pin: pin?.isEmpty == true ? nil : pin)
            await activate(auth, server: server)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func activate(_ auth: CinemaAuthReply, server: TVServer) async {
        loops?.cancel(); loops = nil
        self.server = server
        token = auth.token
        activeProfile = auth.profile
        revision = auth.revision
        progress = [:]
        listRows = [:]
        error = nil
        phase = .ready
        executedCommands.removeAll()
        CinemaVault.save(profileId: auth.profile.id, token: auth.token, namespace: namespace)
        onProfileChange?()
        await sync(generation, reset: true)
        guard token != nil, phase == .ready else { return }
        startLoops()
    }

    /// Clears the selected profile on this TV so the picker can be shown.
    /// Used for "切换档案"; the new profile replaces the stored token.
    func signOut() {
        loops?.cancel(); loops = nil
        chain?.cancel(); chain = nil
        if !namespace.isEmpty { CinemaVault.remove(namespace: namespace) }
        token = nil
        activeProfile = nil
        progress = [:]
        listRows = [:]
        revision = 0
        error = nil
        phase = .needsProfile
        onProfileChange?()
    }

    func attachTransport(_ handler: @escaping (CinemaCommand) -> Bool) {
        transportHandler = handler
    }

    func detachTransport() {
        transportHandler = nil
        nowPlaying = nil
    }

    func updateNowPlaying(_ state: CinemaPlaybackState?) {
        nowPlaying = state
    }
}
