import TVVLCKit
import UIKit
import Combine

struct MovieTrack: Identifiable, Equatable {
    let id: Int32
    let title: String

    static func available(indexes: [Any], names: [Any]) -> [MovieTrack] {
        zip(indexes, names).compactMap { index, name in
            guard let id = (index as? NSNumber)?.int32Value, id >= 0 else { return nil }
            return MovieTrack(id: id, title: (name as? String) ?? "轨道 \(id)")
        }
    }
}

/// VLC demuxes the original locally. Prefer VideoToolbox and allow software
/// decoding when the device doesn't support the codec or profile.
@MainActor
final class LocalDecoder: ObservableObject {
    let surface = UIView()
    @Published private(set) var elapsed: Double
    @Published private(set) var duration = 0.0
    @Published private(set) var paused: Bool
    @Published private(set) var buffering = true
    @Published private(set) var audio: [MovieTrack] = []
    @Published private(set) var subtitles: [MovieTrack] = []
    @Published private(set) var audioID: Int32 = -1
    @Published private(set) var subtitleID: Int32 = -1
    @Published private(set) var ended = false
    /// VLCAudio.passthrough: ask the audio output to pass multichannel
    /// bitstreams through when the device/receiver supports them.
    @Published private(set) var audioPassthrough: Bool
    /// Current embedded subtitle delay in seconds (positive = later).
    private(set) var subtitleDelay: Double = 0
    private let source: OriginalStream
    private let engine: VLCMediaPlayer
    var hasVideo: Bool { engine.hasVideoOut }
    var videoSize: CGSize { engine.videoSize }
    private var monitor: Task<Void, Never>?
    private var pendingSeek: Double?
    private(set) var chapterMarkers: SkipMarkers?
    var canSkip: Bool { started && !paused && pendingSeek == nil && engine.isSeekable }

    private func loadChapters() {
        guard chapterMarkers == nil, duration > 0 else { return }
        var markers = SkipMarkers()
        let chapters = engine.chapterDescriptions(ofTitle: engine.currentTitleIndex)
        for case let chapter as [String: Any] in chapters {
            guard let title = chapter[VLCChapterDescriptionName] as? String,
                  let offset = chapter[VLCChapterDescriptionTimeOffset] as? NSNumber,
                  let length = chapter[VLCChapterDescriptionDuration] as? NSNumber else { continue }
            let start = offset.doubleValue / 1000
            markers.addChapter(title, start: start, end: start + length.doubleValue / 1000)
        }
        chapterMarkers = markers
    }

    private var subtitleChosen = false
    private var started = false
    private var active = true
    private var lastProgress = Date()
    private var missingVideoSince: Date?
    private var lastSave = Date()
    private var onFailure: (() -> Void)?
    private var onCheckpoint: ((Double, Double) -> Void)?

    init(stream: any MovieStream, container: String, start: Double, autoplay: Bool,
         audioPassthrough: Bool = true) async throws {
        source = try OriginalStream(stream: stream, container: container)
        let url = try await source.start()
        try Task.checkCancellation()
        elapsed = start
        pendingSeek = start > 0 ? start : nil
        paused = !autoplay
        self.audioPassthrough = audioPassthrough
        engine = VLCMediaPlayer(options: ["--codec=videotoolbox,avcodec,all", "--no-video-title-show"])
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=1600")
        media.addOption(":no-sub-autodetect-file")
        surface.backgroundColor = .black
        engine.drawable = surface
        engine.media = media
        // passthrough only takes effect once the audio output exists; re-apply
        // in begin() in case VLC creates it lazily.
        engine.audio?.passthrough = audioPassthrough
    }

    func begin(checkpoint: @escaping (Double, Double) -> Void, failure: @escaping () -> Void) {
        guard active, monitor == nil else { return }
        onCheckpoint = checkpoint
        onFailure = failure
        lastProgress = Date()
        engine.audio?.passthrough = audioPassthrough
        engine.currentVideoSubTitleDelay = SubtitleTiming.microseconds(subtitleDelay)
        engine.play()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                self.update()
            }
        }
    }

    private func update() {
        guard active, !ended else { return }
        if engine.state == .error { onFailure?(); return }
        if engine.state == .ended || (started && engine.state == .stopped) {
            guard duration > 0, elapsed >= duration - 3 else { onFailure?(); return }
            ended = true
            elapsed = duration
            onCheckpoint?(duration, duration)
            return
        }
        let length = Double(engine.media?.length.intValue ?? 0) / 1000
        if length > 0, duration != length { duration = length }
        let current = Double(engine.time.intValue) / 1000
        if !started && (engine.isPlaying || current > 0) {
            started = true
            if paused { engine.pause() }
        }
        if started, let target = pendingSeek, engine.isSeekable, duration > 0 {
            pendingSeek = nil
            seek(to: target < duration ? target : 0)
            return
        }
        if pendingSeek == nil && current >= 0 && current != elapsed {
            elapsed = current
            lastProgress = Date()
        }
        if paused && started { lastProgress = Date() }
        let stalled = Date().timeIntervalSince(lastProgress)
        buffering = !started || (!paused && stalled > 2)
        if started && !paused && !hasVideo {
            if missingVideoSince == nil { missingVideoSince = Date() }
        } else {
            missingVideoSince = nil
        }
        if stalled > 35 || (missingVideoSince.map { Date().timeIntervalSince($0) > 12 } ?? false) {
            onFailure?()
            return
        }
        if started && Date().timeIntervalSince(lastSave) >= 10 {
            lastSave = Date()
            if duration > 0 { onCheckpoint?(elapsed, duration) }
        }
        guard started else { return }
        loadChapters()
        let voices = MovieTrack.available(indexes: engine.audioTrackIndexes, names: engine.audioTrackNames)
        let captions = MovieTrack.available(indexes: engine.videoSubTitlesIndexes, names: engine.videoSubTitlesNames)
        if voices != audio { audio = voices }
        if captions != subtitles { subtitles = captions }
        if audioID != engine.currentAudioTrackIndex { audioID = engine.currentAudioTrackIndex }
        // VLC can enable a default embedded track after the sidecar has loaded.
        if subtitleChosen && subtitleID < 0 && engine.currentVideoSubTitleIndex >= 0 {
            engine.currentVideoSubTitleIndex = -1
        } else if subtitleID != -2 && subtitleID != engine.currentVideoSubTitleIndex {
            subtitleID = engine.currentVideoSubTitleIndex
        }
    }

    func toggle() {
        paused.toggle()
        lastProgress = Date()
        if paused { engine.pause() } else { engine.play() }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, duration > 0, engine.isSeekable else { return }
        elapsed = min(max(0, seconds), max(0, duration - 0.5))
        lastProgress = Date()
        engine.position = Float(elapsed / duration)
    }

    func selectAudio(_ id: Int32) {
        guard audio.contains(where: { $0.id == id }) else { return }
        engine.currentAudioTrackIndex = id
        audioID = id
    }

    func selectSubtitle(_ id: Int32, automatic: Bool = false) {
        guard !automatic || !subtitleChosen else { return }
        guard id == -2 || id == -1 || subtitles.contains(where: { $0.id == id }) else { return }
        subtitleChosen = true
        subtitleID = id
        engine.currentVideoSubTitleIndex = max(-1, id)
    }

    /// Multichannel passthrough toggle. VLC keeps decoding itself when the
    /// receiver cannot accept the bitstream.
    func setAudioPassthrough(_ enabled: Bool) {
        audioPassthrough = enabled
        engine.audio?.passthrough = enabled
    }

    /// Applies the user's subtitle offset to VLC's embedded subtitle renderer
    /// (`currentVideoSubTitleDelay`, microseconds; positive = later).
    func setSubtitleDelay(_ delay: Double) {
        let applied = delay.isFinite ? min(max(delay, -SubtitleTiming.limit), SubtitleTiming.limit) : 0
        subtitleDelay = applied
        engine.currentVideoSubTitleDelay = SubtitleTiming.microseconds(applied)
    }

    func stop() {
        guard active else { return }
        active = false
        monitor?.cancel()
        monitor = nil
        onFailure = nil
        onCheckpoint = nil
        source.close()
        engine.stop()
        engine.drawable = nil
    }
}
