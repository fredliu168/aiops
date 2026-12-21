import AVKit
import SwiftUI
import UIKit

struct PlaybackChoice: Identifiable {
    let movie: TVMovie
    let start: Double
    /// Each request presents the player freshly, including remote "open"
    /// instructions that restart the same movie at a new position.
    private let requestID = UUID()
    var id: String { requestID.uuidString }
}

enum PlaybackQuality: Hashable, Identifiable {
    case system
    case original
    case transcode(Int)

    var id: Self { self }

    var title: String {
        switch self {
        case .system: return "原画 · 系统"
        case .original: return "原画 · 本地解码"
        case .transcode(let height): return "\(height)p"
        }
    }

    static func options(localOnly: Bool, heights: [Int]) -> [Self] {
        (localOnly ? [.original] : [.system, .original]) + heights.map(Self.transcode)
    }

    func fallback(in options: [Self]) -> Self? {
        switch self {
        case .system: return .original
        case .original:
            let heights = options.compactMap { item -> Int? in
                if case let .transcode(height) = item { return height }
                return nil
            }
            return (heights.first { $0 <= MovieHLSServer.preferredMaxHeight } ?? heights.last).map(Self.transcode)
        case .transcode: return nil
        }
    }
}

extension PlaybackMode {
    init(_ quality: PlaybackQuality) {
        switch quality {
        case .system: self = .system
        case .original: self = .local
        case .transcode(let height): self = .transcode(height: height)
        }
    }
}

struct PlayerScreen: View {
    let choice: PlaybackChoice
    let server: TVServer
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = CinemaSession()
    @AppStorage("cinema.autoSkip") private var autoSkip = true
    @AppStorage("cinema.subtitleSize") private var subtitleSize: Double = SubtitleSizeOption.standard.fontSize
    @AppStorage("cinema.subtitleColor") private var subtitleColor = SubtitleColorOption.white.rawValue
    @AppStorage("cinema.subtitlePosition") private var subtitlePosition = SubtitlePositionOption.low.rawValue
    @AppStorage("cinema.subtitleDelay") private var subtitleDelay = 0.0
    @AppStorage("cinema.audioPassthrough") private var audioPassthrough = true
    @AppStorage("cinema.showStats") private var showStats = false
    @State private var attempt = 0
    @State private var cues: [SubtitleCue] = []
    @State private var subtitlesEnabled = true
    @State private var stats: PlaybackStats?

    private var resolvedSize: SubtitleSizeOption { .resolve(subtitleSize) }
    private var resolvedColor: SubtitleColorOption { .resolve(subtitleColor) }
    private var resolvedPosition: SubtitlePositionOption { .resolve(subtitlePosition) }

    var body: some View {
        ZStack {
            Color.black
            if let message = session.error {
                VStack(spacing: 30) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 56))
                    Text("暂时无法播放").font(.title2.bold())
                    Text(message).font(.body).multilineTextAlignment(.center).frame(maxWidth: 1080)
                    HStack(spacing: 40) {
                        Button("重试") { attempt += 1 }.buttonStyle(CinemaButton(prominent: true))
                        Button("返回影片库") { dismiss() }.buttonStyle(CinemaButton())
                    }
                }
            } else if let local = session.local {
                LocalPlayerView(decoder: local, title: choice.movie.title, cues: cues,
                                captionsEnabled: $subtitlesEnabled, qualities: session.qualities,
                                select: session.selectQuality, close: { dismiss() },
                                subtitleSize: $subtitleSize, subtitleColor: $subtitleColor,
                                subtitlePosition: $subtitlePosition, subtitleDelay: $subtitleDelay,
                                audioPassthrough: $audioPassthrough, showStats: $showStats)
                    .id(ObjectIdentifier(local))
                    .onAppear { session.begin(local) }
            } else if let player = session.player {
                ZStack(alignment: .bottom) {
                    SystemPlayer(
                        player: player,
                        qualities: session.qualities,
                        selectedQuality: session.selectedQuality,
                        onSelect: { session.selectQuality($0) },
                        hasSubtitles: !cues.isEmpty,
                        subtitlesEnabled: subtitlesEnabled,
                        onToggleSubtitles: { subtitlesEnabled.toggle() },
                        subtitleSize: resolvedSize,
                        onSetSubtitleSize: { subtitleSize = $0.fontSize },
                        subtitleColor: resolvedColor,
                        onSetSubtitleColor: { subtitleColor = $0.rawValue },
                        subtitlePosition: resolvedPosition,
                        onSetSubtitlePosition: { subtitlePosition = $0.rawValue },
                        subtitleDelay: subtitleDelay,
                        onSetSubtitleDelay: { subtitleDelay = $0 },
                        showStats: showStats,
                        onToggleStats: { showStats.toggle() }
                    )
                    if subtitlesEnabled && !cues.isEmpty {
                        SubtitleOverlay(clock: { player.currentTime().seconds }, cues: cues,
                                        size: resolvedSize, color: resolvedColor,
                                        position: resolvedPosition, delay: subtitleDelay)
                    }
                }
            } else {
                ProgressView(choice.movie.title)
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .topLeading) {
            if showStats {
                PlayerStatsHUD(stats: stats)
                    .padding(.leading, 64)
                    .padding(.top, 56)
            }
        }
        .task(id: attempt) {
            await session.start(choice: choice, autoSkip: autoSkip, audioPassthrough: audioPassthrough, open: {
                try await server.stream(path: choice.movie.path)
            }) { time, duration in
                library.record(choice.movie, time: time, duration: duration)
            }
        }
        .task(id: showStats) {
            stats = nil
            guard showStats else { return }
            while !Task.isCancelled {
                stats = await session.diagnostics()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .onChange(of: audioPassthrough) { _, enabled in
            session.setAudioPassthrough(enabled)
        }
        .task(id: "subtitle-\(attempt)") {
            cues = []
            let loaded = await SubtitleService(server: server).load(for: choice.movie)
            guard !Task.isCancelled else { return }
            cues = loaded?.cues ?? []
        }
        .onChange(of: session.finished) { _, finished in if finished { dismiss() } }
        .onAppear {
            library.attachRemote { [weak session] command in
                guard let session else { return false }
                if command.action == "stop" {
                    session.stop()
                    dismiss()
                    return true
                }
                return session.apply(command)
            }
        }
        .task(id: "now-playing-\(attempt)") {
            let serverID = choice.movie.sourceID ?? library.connection?.namespace ?? ""
            while !Task.isCancelled {
                if let snapshot = session.playbackSnapshot {
                    library.updateNowPlaying(CinemaPlaybackState(
                        key: choice.movie.syncKey, title: choice.movie.title,
                        serverId: serverID, path: choice.movie.path,
                        time: snapshot.time, duration: snapshot.duration, playing: snapshot.playing
                    ))
                } else {
                    library.updateNowPlaying(nil)
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onDisappear {
            library.detachRemote()
            library.updateNowPlaying(nil)
            session.stop()
        }
        .onExitCommand { if session.local == nil { dismiss() } }
    }
}

private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let qualities: [PlaybackQuality]
    let selectedQuality: PlaybackQuality
    let onSelect: (PlaybackQuality) -> Void
    let hasSubtitles: Bool
    let subtitlesEnabled: Bool
    let onToggleSubtitles: () -> Void
    let subtitleSize: SubtitleSizeOption
    let onSetSubtitleSize: (SubtitleSizeOption) -> Void
    let subtitleColor: SubtitleColorOption
    let onSetSubtitleColor: (SubtitleColorOption) -> Void
    let subtitlePosition: SubtitlePositionOption
    let onSetSubtitlePosition: (SubtitlePositionOption) -> Void
    let subtitleDelay: Double
    let onSetSubtitleDelay: (Double) -> Void
    let showStats: Bool
    let onToggleStats: () -> Void

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.transportBarCustomMenuItems = menuItems()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        controller.transportBarCustomMenuItems = menuItems()
    }

    private func menuItems() -> [UIMenuElement] {
        var menus: [UIMenuElement] = []
        if qualities.count > 1 {
            let actions = qualities.map { quality in
                UIAction(
                    title: quality.title,
                    state: quality == selectedQuality ? .on : .off
                ) { _ in
                    onSelect(quality)
                }
            }
            menus.append(UIMenu(title: "清晰度", children: actions))
        }
        if hasSubtitles {
            menus.append(UIMenu(title: "字幕", children: [
                UIAction(title: "显示字幕", state: subtitlesEnabled ? .on : .off) { _ in
                    onToggleSubtitles()
                }
            ]))
        }
        // Flat single-level menus: tvOS transport-bar menus do not reliably
        // surface nested submenus, so prefix each option with its group.
        let sizeActions = SubtitleSizeOption.allCases.map { option in
            UIAction(title: "大小：\(option.title)", state: option == subtitleSize ? .on : .off) { _ in
                onSetSubtitleSize(option)
            }
        }
        let colorActions = SubtitleColorOption.allCases.map { option in
            UIAction(title: "颜色：\(option.title)", state: option == subtitleColor ? .on : .off) { _ in
                onSetSubtitleColor(option)
            }
        }
        let positionActions = SubtitlePositionOption.allCases.map { option in
            UIAction(title: "位置：\(option.title)", state: option == subtitlePosition ? .on : .off) { _ in
                onSetSubtitlePosition(option)
            }
        }
        menus.append(UIMenu(title: "字幕样式", children: sizeActions + colorActions + positionActions))

        var timing: [UIMenuElement] = [
            UIAction(title: "当前偏移 \(SubtitleTiming.label(subtitleDelay))", attributes: .disabled) { _ in }
        ]
        for step in SubtitleTiming.menuSteps {
            timing.append(UIAction(title: SubtitleTiming.stepTitle(step)) { _ in
                onSetSubtitleDelay(SubtitleTiming.adjusted(subtitleDelay, by: step))
            })
        }
        timing.append(UIAction(title: "重置偏移", state: abs(subtitleDelay) < 0.0001 ? .on : .off) { _ in
            onSetSubtitleDelay(0)
        })
        menus.append(UIMenu(title: "字幕时间", children: timing))

        menus.append(UIAction(title: showStats ? "隐藏信息" : "播放信息",
                              state: showStats ? .on : .off) { _ in
            onToggleStats()
        })
        return menus
    }
}

@MainActor
final class CinemaSession: ObservableObject {
    @Published private(set) var local: LocalDecoder?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var error: String?
    @Published private(set) var qualities: [PlaybackQuality] = []
    @Published private(set) var selectedQuality: PlaybackQuality = .system

    @Published private(set) var finished = false
    private var skipping: SkipSession?
    private var skipTask: Task<Void, Never>?
    private var chapterTask: Task<Void, Never>?
    private var resource: MovieAsset?
    private var stream: (any MovieStream)?
    private var segments: (any VideoSegmentSource)?
    private var container = ""
    private var title = ""
    private var observation: NSKeyValueObservation?
    private var failure: NSObjectProtocol?
    private var ticker: Any?
    private var save: ((Double, Double) -> Void)?
    private var prepared = false
    private var retryStart: Double?
    private var preferredQuality: PlaybackQuality?
    private var loadStart: Double = 0
    private var loadTask: Task<Void, Never>?
    private var loadingAutoplay = true
    private var fallingBack = false
    private var passthroughEnabled = true

    func start(choice: PlaybackChoice, autoSkip: Bool, audioPassthrough: Bool = true,
               open: () async throws -> any MovieStream,
               save: @escaping (Double, Double) -> Void) async {
        stop()
        error = nil
        self.save = save
        finished = false
        passthroughEnabled = audioPassthrough
        if autoSkip {
            skipping = SkipSession(choice.movie.skips ?? SkipMarkers())
            skipTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, let self else { return }
                    self.skipIfNeeded()
                }
            }
        }
        title = choice.movie.title
        container = choice.movie.container
        do {
            let stream = try await open()
            try Task.checkCancellation()
            let segments = stream.videoSegments
            self.stream = stream
            self.segments = segments
            let heights = segments.map {
                MovieHLSServer.availableHeights(shortSide: $0.videoInfo.shortSide)
            } ?? []
            // HDR10/HDR10+/HLG/Dolby Vision in a native container with audio the
            // system can decode goes to AVPlayer even when the file name hints
            // (HEVC/H265/DTS) would otherwise pick the local decoder. The
            // container probe below can still send the file back to local.
            var useLocal = DirectPlaybackPolicy.useLocalDecoder(
                container: container, media: stream.mediaInfo, path: choice.movie.path)
            var directResource: MovieAsset?
            if !useLocal {
                let probe = MovieAsset(stream: stream, fileExtension: container)
                useLocal = await probe.directPlaybackUnsupported()
                if useLocal { probe.cancel() } else { directResource = probe }
                try Task.checkCancellation()
            }
            let options = PlaybackQuality.options(localOnly: useLocal, heights: heights)
            qualities = options
            let quality = preferredQuality.flatMap { options.contains($0) ? $0 : nil } ?? options[0]
            selectedQuality = quality
            preferredQuality = quality
            if quality != .system {
                directResource?.cancel()
                directResource = nil
            }
            try await load(quality: quality, start: retryStart ?? choice.start, autoplay: true,
                           directResource: directResource)
        } catch {
            if !Task.isCancelled { fail(error) }
        }
    }

    func begin(_ decoder: LocalDecoder) {
        guard decoder === local else { return }
        decoder.begin(checkpoint: { [weak self] time, duration in
            self?.save?(time, duration)
        }, failure: { [weak self, weak decoder] in
            guard let self, let decoder, self.local === decoder else { return }
            self.fail(TVMessage("本地解码失败，请检查网络、文件编码或服务器转码能力。"))
        })
    }

    /// Keeps the session's audio preference in sync with the local player and
    /// with any later local reload (quality fallback / retry).
    func setAudioPassthrough(_ enabled: Bool) {
        passthroughEnabled = enabled
        local?.setAudioPassthrough(enabled)
    }

    /// One diagnostics snapshot for the HUD. Called about once a second while
    /// `cinema.showStats` is on. Uses the same stream meter as the player and
    /// never fabricates a buffer length for the local decoder.
    func diagnostics() async -> PlaybackStats {
        let info = stream?.mediaInfo
        var stats = PlaybackStats(mode: PlaybackMode(selectedQuality))
        stats.videoCodec = info?.videoCodec
        stats.bitDepth = info?.videoBitDepth
        stats.pixelFormat = info?.videoPixelFormat
        stats.hdr = info?.hdr
        stats.audioCodec = info?.audioCodec
        stats.audioChannels = info?.audioChannels
        stats.audioLayout = info?.audioLayout
        stats.audioBitrate = info?.audioBitrate
        stats.toneMapped = info?.toneMapped ?? false
        stats.networkBytesPerSecond = await stream?.networkMeter?.bytesPerSecond()

        switch selectedQuality {
        case .transcode(let height):
            // The HLS encoder caps video at a fixed target per height; show the
            // same table value the server uses instead of a guessed live rate.
            if let kbps = MovieHLSServer.targetBitrateKbps(height: height) {
                stats.videoBitrate = kbps * 1000
                stats.videoBitrateIsTarget = true
            }
            if let info, let width = info.width, let sourceHeight = info.height,
               width > 0, sourceHeight > 0 {
                let targetWidth = Int((Double(width) * Double(height) / Double(sourceHeight)).rounded())
                stats.resolution = targetWidth > 0 ? "\(targetWidth)×\(height)" : "\(height)p"
            } else {
                stats.resolution = "\(height)p"
            }
        default:
            stats.videoBitrate = info?.videoBitrate
        }

        if let local {
            stats.buffer = .local(paused: local.paused, buffering: local.buffering)
            if stats.resolution == nil {
                let size = local.videoSize
                if size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite {
                    stats.resolution = "\(Int(size.width.rounded()))×\(Int(size.height.rounded()))"
                }
            }
        } else if let player, let item = player.currentItem {
            let ahead = PlaybackBufferAhead.seconds(
                ranges: item.loadedTimeRanges.map(\.timeRangeValue),
                at: item.currentTime().seconds
            )
            stats.buffer = .system(Self.systemStatus(player.timeControlStatus), bufferedAhead: ahead)
            if stats.resolution == nil {
                let size = item.presentationSize
                if size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite {
                    stats.resolution = "\(Int(size.width.rounded()))×\(Int(size.height.rounded()))"
                }
            }
        }
        if stats.resolution == nil, let width = info?.width, let height = info?.height,
           width > 0, height > 0 {
            stats.resolution = "\(width)×\(height)"
        }
        return stats
    }

    private static func systemStatus(_ status: AVPlayer.TimeControlStatus) -> SystemPlaybackStatus {
        switch status {
        case .playing: return .playing
        case .waitingToPlayAtSpecifiedRate: return .waiting
        case .paused: return .paused
        @unknown default: return .paused
        }
    }

    private var position: Double {
        let time = local?.elapsed ?? player?.currentTime().seconds ?? .nan
        return time.isFinite && time > 0 ? time : loadStart
    }

    private var shouldPlay: Bool {
        if let local { return !local.paused }
        return prepared ? player?.timeControlStatus != .paused : loadingAutoplay
    }

    /// A consistent snapshot for the remote-control heartbeat. Missing values
    /// are reported as nil so the phone shows "loading" instead of 0:00.
    var playbackSnapshot: (time: Double, duration: Double, playing: Bool)? {
        if let local, local.duration.isFinite, local.duration > 0 {
            let time = local.elapsed.isFinite ? max(0, local.elapsed) : 0
            return (time, local.duration, !local.paused)
        }
        guard prepared, let item = player?.currentItem else { return nil }
        let duration = item.duration.seconds
        let time = item.currentTime().seconds
        guard duration.isFinite, duration > 0, time.isFinite else { return nil }
        return (max(0, time), duration, player?.timeControlStatus != .paused)
    }

    /// Applies one remote-control instruction. `open` and `stop` are handled by
    /// the surrounding PlayerScreen because they change the presented view.
    func apply(_ command: CinemaCommand) -> Bool {
        switch command.action {
        case "pause":
            setPlaying(false)
            return true
        case "play":
            setPlaying(true)
            return true
        case "toggle":
            setPlaying(!shouldPlay)
            return true
        case "seek":
            guard let value = command.value, value.isFinite else { return false }
            seekRemote(to: value)
            return true
        case "skip":
            guard let value = command.value, value.isFinite else { return false }
            seekRemote(to: position + value)
            return true
        default:
            return false
        }
    }

    private func setPlaying(_ playing: Bool) {
        if let local {
            if local.paused == playing { local.toggle() }
        } else if let player {
            if playing { player.play() } else { player.pause() }
        }
    }

    private func seekRemote(to seconds: Double) {
        let target = max(0, seconds)
        if let local {
            local.seek(to: target)
        } else if let player, let item = player.currentItem {
            let duration = item.duration.seconds
            let clamped = duration.isFinite && duration > 0 ? min(target, max(0, duration - 0.5)) : target
            player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func selectQuality(_ quality: PlaybackQuality) {
        guard quality != selectedQuality, qualities.contains(quality) else { return }
        switchTo(quality, start: position, autoplay: shouldPlay)
    }

    private func switchTo(_ quality: PlaybackQuality, start: Double, autoplay: Bool) {
        checkpoint()
        preferredQuality = quality
        selectedQuality = quality
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.load(quality: quality, start: start, autoplay: autoplay)
            } catch {
                guard !Task.isCancelled else { return }
                self.fail(error)
            }
        }
    }

    private func load(quality: PlaybackQuality, start: Double, autoplay: Bool,
                      directResource: MovieAsset? = nil) async throws {
        checkpoint()
        detach()
        error = nil
        loadStart = start
        loadingAutoplay = autoplay
        fallingBack = false
        let newResource: MovieAsset
        switch quality {
        case .original:
            guard let stream else { throw TVMessage("视频尚未准备好。") }
            let decoder = try await LocalDecoder(stream: stream, container: container, start: start,
                                                 autoplay: autoplay, audioPassthrough: passthroughEnabled)
            if Task.isCancelled {
                decoder.stop()
                throw CancellationError()
            }
            local = decoder
            return
        case .transcode(let height):
            directResource?.cancel()
            guard let segments else { throw TVMessage("无法读取视频分段信息。") }
            newResource = try await MovieAsset(segments: segments, start: start, height: height)
        case .system:
            guard let stream else { throw TVMessage("视频尚未准备好。") }
            newResource = directResource ?? MovieAsset(stream: stream, fileExtension: container)
        }
        if Task.isCancelled {
            newResource.cancel()
            throw CancellationError()
        }
        resource = newResource

        if skipping != nil && quality == .system {
            chapterTask = Task { [weak self] in
                let chapters = await SkipMarkers.read(from: newResource.asset)
                guard !Task.isCancelled else { return }
                self?.skipping?.markers.merge(chapters)
            }
        }
        let item = AVPlayerItem(asset: newResource.asset)
        item.preferredForwardBufferDuration = 8
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        titleItem.extendedLanguageTag = "und"
        item.externalMetadata = [titleItem]
        let player = AVPlayer(playerItem: item)
        self.player = player
        prepared = false
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item else { return }
                switch item.status {
                case .failed:
                    self.fail(item.error)
                case .readyToPlay where !self.prepared:
                    if start > 0 && start < item.duration.seconds {
                        _ = await player.seek(to: CMTime(seconds: start, preferredTimescale: 600))
                    }
                    guard self.player === player, self.error == nil else { return }
                    self.prepared = true
                    if autoplay { player.play() }
                default: break
                }
            }
        }
        failure = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item, queue: .main) { [weak self] event in
                let error = event.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                Task { @MainActor in
                    if self?.player === player { self?.fail(error) }
                }
            }
        ticker = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1),
                                                 queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkpoint() }
        }
    }

    private func skipIfNeeded() {
        guard !finished, !fallingBack else { return }
        let time: Double
        let duration: Double
        if let local, local.canSkip {
            if let chapters = local.chapterMarkers { skipping?.markers.merge(chapters) }
            time = local.elapsed
            duration = local.duration
        } else if prepared, let player, player.rate > 0, let item = player.currentItem {
            time = item.currentTime().seconds
            duration = item.duration.seconds
        } else { return }
        guard let target = skipping?.destination(at: time, duration: duration) else { return }
        if target >= duration {
            finished = true
            save?(duration, duration)
            save = nil
            player?.pause()
        } else if let local {
            local.seek(to: target)
        } else {
            player?.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    private func checkpoint() {
        if let local, local.duration > 0 {
            save?(local.elapsed, local.duration)
        } else if prepared, let item = player?.currentItem {
            save?(item.currentTime().seconds, item.duration.seconds)
        }
    }

    private func fail(_ cause: Error?) {
        guard !fallingBack else { return }
        if let next = selectedQuality.fallback(in: qualities), qualities.contains(next) {
            fallingBack = true
            switchTo(next, start: position, autoplay: local.map { !$0.paused } ?? loadingAutoplay)
            return
        }
        let time = position
        if time.isFinite && time > 0 { retryStart = time }
        stop()
        error = cause?.localizedDescription ?? "请检查服务器连接和影片编码，或重新扫描影片库。"
    }

    private func detach() {
        chapterTask?.cancel()
        chapterTask = nil
        local?.stop()
        local = nil
        prepared = false
        observation = nil
        if let failure { NotificationCenter.default.removeObserver(failure) }
        failure = nil
        if let ticker { player?.removeTimeObserver(ticker) }
        ticker = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        resource?.cancel()
        resource = nil
    }

    func stop() {
        skipTask?.cancel()
        skipTask = nil
        skipping = nil
        checkpoint()
        loadTask?.cancel()
        loadTask = nil
        detach()
        stream = nil
        segments = nil
        qualities = []
        fallingBack = false
        selectedQuality = .system
        save = nil
        container = ""
        title = ""
        loadStart = 0
    }
}
