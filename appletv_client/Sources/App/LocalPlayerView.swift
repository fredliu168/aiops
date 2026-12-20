import SwiftUI
import UIKit

private struct VideoSurface: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Keep the timeline focused even when the controls fade, so the remote can
/// seek and pause without an extra click. Down moves into the track menus.
struct LocalPlayerView: View {
    @ObservedObject var decoder: LocalDecoder
    let title: String
    let cues: [SubtitleCue]
    @Binding var captionsEnabled: Bool
    let qualities: [PlaybackQuality]
    let select: (PlaybackQuality) -> Void
    let close: () -> Void

    private enum Control { case timeline, playback }
    @FocusState private var focus: Control?
    private var onTimeline: Bool { focus == .timeline }
    @State private var visible = true
    @State private var interaction = 0
    @State private var lastMove = Date.distantPast
    @State private var repeatCount = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            VideoSurface(view: decoder.surface)
                .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
            if decoder.subtitleID == -2 && captionsEnabled {
                SubtitleOverlay(clock: { decoder.elapsed }, cues: cues)
                    .padding(.bottom, visible ? 155 : 0)
            }
            if decoder.buffering {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            VStack(spacing: 28) {
                HStack {
                    Text(title).font(.title3.bold()).lineLimit(1)
                    Spacer()
                    Text("原画 · 本地解码").font(.caption).foregroundStyle(Color.cinemaGold)
                }
                timeline
                HStack(spacing: 35) {
                    Button(decoder.paused ? "继续" : "暂停") { toggle() }
                        .focused($focus, equals: .playback)
                    Menu("音轨") {
                        ForEach(decoder.audio) { track in
                            Button { decoder.selectAudio(track.id) } label: {
                                option(track.title, selected: track.id == decoder.audioID)
                            }
                        }
                    }.disabled(decoder.audio.isEmpty)
                    Menu("字幕") {
                        Button { setSubtitle(-1) } label: { option("关闭", selected: decoder.subtitleID == -1) }
                        if !cues.isEmpty {
                            Button { setSubtitle(-2) } label: { option("外挂字幕", selected: decoder.subtitleID == -2) }
                        }
                        ForEach(decoder.subtitles) { track in
                            Button { setSubtitle(track.id) } label: {
                                option(track.title, selected: track.id == decoder.subtitleID)
                            }
                        }
                    }
                    if qualities.count > 1 {
                        Menu("清晰度") {
                            ForEach(qualities) { quality in
                                Button { select(quality) } label: {
                                    option(quality.title, selected: quality == .original)
                                }
                            }
                        }
                    }
                    Button("返回") { close() }
                }.font(.callout)
            }
            .padding(.horizontal, 110).padding(.top, 92).padding(.bottom, 72)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.84), .black], startPoint: .top, endPoint: .bottom))
            .opacity(visible ? 1 : 0.01)
            .animation(.easeInOut(duration: 0.22), value: visible)
        }
        .onAppear { focus = .timeline; reveal() }
        .onPlayPauseCommand { toggle() }
        .onExitCommand {
            if !onTimeline { focus = .timeline; reveal() }
            else { close() }
        }
        .onChange(of: decoder.ended) { _, ended in if ended { close() } }
        .onChange(of: onTimeline) { _, _ in reveal() }
        .onChange(of: cues.isEmpty, initial: true) { _, empty in
            if !captionsEnabled { decoder.selectSubtitle(-1, automatic: true) }
            else if !empty { decoder.selectSubtitle(-2, automatic: true) }
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled && onTimeline && !decoder.paused { visible = false }
        }
    }

    private var timeline: some View {
        Button { toggle() } label: {
            HStack(spacing: 24) {
                Image(systemName: decoder.paused ? "play.fill" : "pause.fill")
                Text(clock(decoder.elapsed))
                GeometryReader { bar in
                    let fraction = min(1, decoder.elapsed / max(1, decoder.duration))
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.35))
                        Capsule().fill(Color.cinemaGold).frame(width: bar.size.width * fraction)
                        Circle().fill(.white).frame(width: 22, height: 22)
                            .offset(x: (bar.size.width - 22) * fraction)
                    }
                }.frame(height: 10)
                Text(clock(decoder.duration))
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(onTimeline ? Color.cinemaGold : .white)
            .padding(.vertical, 16)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: .timeline)
        .onMoveCommand { direction in
            switch direction {
            case .left, .right:
                repeatCount = Date().timeIntervalSince(lastMove) < 0.45 ? repeatCount + 1 : 0
                lastMove = Date()
                let step = repeatCount < 4 ? 10.0 : (repeatCount < 12 ? 30.0 : 120.0)
                decoder.seek(to: decoder.elapsed + (direction == .right ? step : -step))
            case .down: focus = .playback
            default: break
            }
            reveal()
        }
    }

    @ViewBuilder private func option(_ name: String, selected: Bool) -> some View {
        if selected { Label(name, systemImage: "checkmark") } else { Text(name) }
    }

    private func setSubtitle(_ id: Int32) {
        captionsEnabled = id != -1
        decoder.selectSubtitle(id)
    }

    private func toggle() { decoder.toggle(); reveal() }
    private func reveal() { visible = true; interaction += 1 }

    private func clock(_ time: Double) -> String {
        let seconds = Int(max(0, time))
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}
