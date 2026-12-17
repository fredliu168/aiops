import AVKit
import SwiftUI
import UIKit

struct PlaybackChoice: Identifiable {
    let movie: TVMovie
    let start: Double
    var id: String { movie.id }
}

struct PlaybackQuality: Identifiable, Hashable {
    /// Zero plays the original file; positive values are server-transcoded heights.
    let height: Int
    let title: String
    var id: Int { height }
}

struct PlayerScreen: View {
    let choice: PlaybackChoice
    let server: TVServer
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = CinemaSession()
    @State private var attempt = 0
    @State private var cues: [SubtitleCue] = []
    @State private var subtitlesEnabled = true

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
            } else if let player = session.player {
                ZStack(alignment: .bottom) {
                    SystemPlayer(
                        player: player,
                        qualities: session.qualities,
                        selectedQuality: session.selectedQuality,
                        onSelect: { session.selectQuality($0) },
                        hasSubtitles: !cues.isEmpty,
                        subtitlesEnabled: subtitlesEnabled,
                        onToggleSubtitles: { subtitlesEnabled.toggle() }
                    )
                    if subtitlesEnabled && !cues.isEmpty {
                        SubtitleOverlay(player: player, cues: cues)
                    }
                }
            } else {
                ProgressView(choice.movie.title)
            }
        }
        .ignoresSafeArea()
        .task(id: attempt) {
            await session.start(choice: choice, server: server) { time, duration in
                library.record(choice.movie, time: time, duration: duration)
            }
        }
        .task(id: "subtitle-\(attempt)") {
            cues = []
            let loaded = await SubtitleService(server: server).load(for: choice.movie)
            guard !Task.isCancelled else { return }
            cues = loaded?.cues ?? []
        }
        .onDisappear { session.stop() }
        .onExitCommand { dismiss() }
    }
}

private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let qualities: [PlaybackQuality]
    let selectedQuality: Int
    let onSelect: (Int) -> Void
    let hasSubtitles: Bool
    let subtitlesEnabled: Bool
    let onToggleSubtitles: () -> Void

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
                    state: quality.height == selectedQuality ? .on : .off
                ) { _ in
                    onSelect(quality.height)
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
        return menus
    }
}

@MainActor
private final class CinemaSession: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var error: String?
    @Published private(set) var qualities: [PlaybackQuality] = []
    @Published private(set) var selectedQuality = 0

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
    private var preferredQuality: Int?
    private var loadStart: Double = 0
    private var loadTask: Task<Void, Never>?
    private var autoFallbackTried = false

    private enum DirectCompatibility {
        case supported, hinted, unsupported
    }

    func start(choice: PlaybackChoice, server: TVServer, save: @escaping (Double, Double) -> Void) async {
        stop()
        error = nil
        self.save = save
        title = choice.movie.title
        container = choice.movie.container
        do {
            let stream = try await server.stream(path: choice.movie.path)
            try Task.checkCancellation()
            let segments = stream.videoSegments
            self.stream = stream
            self.segments = segments
            let heights = segments.map {
                MovieHLSServer.availableHeights(shortSide: $0.videoInfo.shortSide)
            } ?? []
            let isMKV = choice.movie.container == "mkv"
            let canTranscode = !heights.isEmpty
            var compatibility = DirectCompatibility.supported
            var directResource: MovieAsset?
            if !isMKV, segments != nil {
                let probe = MovieAsset(stream: stream, fileExtension: choice.movie.container)
                let unsupported = await probe.directPlaybackUnsupported()
                let hint = DirectPlaybackPolicy.prefersTranscoding(path: choice.movie.path)
                if unsupported || hint {
                    probe.cancel()
                    compatibility = unsupported ? .unsupported : .hinted
                } else {
                    directResource = probe
                }
                try Task.checkCancellation()
            }
            var options: [PlaybackQuality] = []
            if !isMKV && (compatibility != .unsupported || !canTranscode) {
                options.append(PlaybackQuality(height: 0, title: "原画"))
            }
            options.append(contentsOf: heights.map { PlaybackQuality(height: $0, title: "\($0)p") })
            qualities = options
            let hlsInitial = heights.first { $0 <= MovieHLSServer.preferredMaxHeight } ?? heights.last ?? 0
            let initial = isMKV || (compatibility != .supported && canTranscode) ? hlsInitial : 0
            let quality = preferredQuality.flatMap { value in
                options.contains { $0.height == value } ? value : nil
            } ?? initial
            selectedQuality = quality
            preferredQuality = quality
            autoFallbackTried = false
            if quality != 0 {
                directResource?.cancel()
                directResource = nil
            }
            try await load(quality: quality, start: retryStart ?? choice.start, autoplay: true,
                           directResource: directResource)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func selectQuality(_ quality: Int) {
        guard quality != selectedQuality,
              qualities.contains(where: { $0.height == quality }) else { return }
        let current = player?.currentTime().seconds ?? .nan
        let start = current.isFinite && current > 0 ? current : (retryStart ?? 0)
        let autoplay = !prepared || (player?.timeControlStatus ?? .paused) != .paused
        checkpoint()
        preferredQuality = quality
        selectedQuality = quality
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.load(quality: quality, start: start, autoplay: autoplay)
            } catch is CancellationError {
                // A newer quality selection superseded this load.
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func load(quality: Int, start: Double, autoplay: Bool,
                      directResource: MovieAsset? = nil) async throws {
        checkpoint()
        detach()
        error = nil
        loadStart = start
        let newResource: MovieAsset
        if quality > 0 {
            directResource?.cancel()
            guard let segments else { throw TVMessage("无法读取视频分段信息。") }
            newResource = try await MovieAsset(segments: segments, start: start, height: quality)
        } else {
            guard let stream else { throw TVMessage("视频尚未准备好。") }
            newResource = directResource ?? MovieAsset(stream: stream, fileExtension: container)
        }
        if Task.isCancelled {
            newResource.cancel()
            throw CancellationError()
        }
        resource = newResource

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

    private func checkpoint() {
        if prepared, let item = player?.currentItem {
            save?(item.currentTime().seconds, item.duration.seconds)
        }
    }

    private func fail(_ cause: Error?) {
        if selectedQuality == 0, !autoFallbackTried, segments != nil,
           let quality = Self.fallbackHeight(in: qualities) {
            autoFallbackTried = true
            let current = player?.currentTime().seconds ?? .nan
            let time = current.isFinite && current > 0 ? current : loadStart
            selectedQuality = quality
            preferredQuality = quality
            loadTask?.cancel()
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.load(quality: quality, start: time, autoplay: true)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
            }
            return
        }
        let current = player?.currentTime().seconds ?? .nan
        let time = current.isFinite && current > 0 ? current : loadStart
        if time.isFinite && time > 0 { retryStart = time }
        stop()
        error = cause?.localizedDescription ?? "请检查服务器连接和影片编码，或重新扫描影片库。"
    }

    private static func fallbackHeight(in qualities: [PlaybackQuality]) -> Int? {
        let heights = qualities.map(\.height).filter { $0 > 0 }
        return heights.first { $0 <= MovieHLSServer.preferredMaxHeight } ?? heights.last
    }

    private func detach() {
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
        checkpoint()
        loadTask?.cancel()
        loadTask = nil
        detach()
        stream = nil
        segments = nil
        qualities = []
        selectedQuality = 0
        save = nil
        container = ""
        title = ""
        loadStart = 0
    }
}
