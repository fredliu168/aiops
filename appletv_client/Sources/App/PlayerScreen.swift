import AVKit
import SwiftUI

struct PlaybackChoice: Identifiable {
    let movie: TVMovie
    let start: Double
    var id: String { movie.id }
}

struct PlayerScreen: View {
    let choice: PlaybackChoice
    let server: TVServer
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = CinemaSession()
    @State private var attempt = 0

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
                SystemPlayer(player: player)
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
        .onDisappear { session.stop() }
        .onExitCommand { dismiss() }
    }
}

private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        return controller
    }
    func updateUIViewController(_ view: AVPlayerViewController, context: Context) {}
}

@MainActor
private final class CinemaSession: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var error: String?
    private var resource: MovieAsset?
    private var observation: NSKeyValueObservation?
    private var failure: NSObjectProtocol?
    private var ticker: Any?
    private var save: ((Double, Double) -> Void)?
    private var prepared = false
    private var retryStart: Double?

    func start(choice: PlaybackChoice, server: TVServer, save: @escaping (Double, Double) -> Void) async {
        stop()
        error = nil
        do {
            let start = retryStart ?? choice.start
            let stream = try await server.stream(path: choice.movie.path)
            try Task.checkCancellation()
            let resource: MovieAsset
            if choice.movie.container == "mkv" {
                resource = try await MovieAsset(hlsStream: stream, start: start)
            } else {
                resource = MovieAsset(stream: stream, fileExtension: choice.movie.container)
            }
            self.resource = resource
            self.save = save
            let item = AVPlayerItem(asset: resource.asset)
            item.preferredForwardBufferDuration = 8
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = choice.movie.title as NSString
            title.extendedLanguageTag = "und"
            item.externalMetadata = [title]
            let player = AVPlayer(playerItem: item)
            self.player = player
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
                        player.play()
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
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func checkpoint() {
        if prepared, let item = player?.currentItem {
            save?(item.currentTime().seconds, item.duration.seconds)
        }
    }

    private func fail(_ cause: Error?) {
        if prepared, let time = player?.currentTime().seconds, time.isFinite, time > 0 {
            retryStart = time
        }
        stop()
        error = cause?.localizedDescription ?? "请检查服务器连接和影片编码，或重新扫描影片库。"
    }

    func stop() {
        checkpoint()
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
        save = nil
    }
}
