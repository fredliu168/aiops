import CoreMedia
import Foundation

/// How the current playback was produced, mirroring `PlaybackQuality`.
enum PlaybackMode: Equatable, Sendable {
    case system
    case local
    case transcode(height: Int)

    var title: String {
        switch self {
        case .system: return "原画 · 系统"
        case .local: return "原画 · 本地解码"
        case .transcode(let height): return "转码 \(height)p"
        }
    }
}

enum SystemPlaybackStatus: Equatable, Sendable {
    case playing
    case waiting
    case paused
}

enum PlaybackBufferState: Equatable, Sendable {
    /// `bufferedAhead` is the total loaded duration beyond the playhead.
    case system(SystemPlaybackStatus, bufferedAhead: Double?)
    /// VLC cannot report a precise ahead duration; only paused/buffering.
    case local(paused: Bool, buffering: Bool)
}

/// A single diagnostics sample rendered by the HUD. Pure value type so the
/// formatter can be tested without a player.
struct PlaybackStats: Equatable, Sendable {
    var mode: PlaybackMode = .system
    var videoCodec: String?
    var bitDepth: Int?
    var pixelFormat: String?
    var hdr: String?
    var resolution: String?
    /// Bits per second for the original video, or the target cap for transcodes.
    var videoBitrate: Int?
    var videoBitrateIsTarget: Bool = false
    var networkBytesPerSecond: Double?
    var audioCodec: String?
    var audioChannels: Int?
    var audioLayout: String?
    var audioBitrate: Int?
    var buffer: PlaybackBufferState?
    var toneMapped: Bool = false
}

enum PlaybackBufferAhead {
    /// Sums how many seconds of `ranges` lie after `time`. Discontiguous loaded
    /// ranges all count, matching AVPlayerItem.loadedTimeRanges.
    static func seconds(ranges: [CMTimeRange], at time: Double) -> Double {
        guard time.isFinite else { return 0 }
        var total = 0.0
        for range in ranges {
            let start = range.start.seconds
            let end = (range.start + range.duration).seconds
            guard start.isFinite, end.isFinite, end > start else { continue }
            let lower = max(start, time)
            if end > lower { total += end - lower }
        }
        return total
    }
}

/// Fixed, locale-independent formatting for the playback HUD.
enum PlaybackStatsFormatter {
    static let noValue = "—"
    static let unknown = "未知"

    static func lines(for stats: PlaybackStats) -> [String] {
        [
            "模式  \(modeText(for: stats))",
            "视频  \(videoText(for: stats))",
            "码率  \(bitrateText(for: stats))",
            "网络  \(networkText(for: stats))",
            "缓冲  \(bufferText(for: stats))",
            "音频  \(audioText(for: stats))",
        ]
    }

    static func modeText(for stats: PlaybackStats) -> String {
        stats.toneMapped ? "\(stats.mode.title) · HDR→SDR" : stats.mode.title
    }

    static func videoText(for stats: PlaybackStats) -> String {
        var parts: [String] = []
        if let videoCodec = stats.videoCodec {
            parts.append(PlaybackMediaInfo.videoCodecName(videoCodec))
        }
        if let bitDepth = stats.bitDepth { parts.append("\(bitDepth)-bit") }
        if let pixelFormat = stats.pixelFormat, !pixelFormat.isEmpty { parts.append(pixelFormat) }
        if let hdr = stats.hdr, let name = PlaybackMediaInfo.hdrDisplayName(hdr) { parts.append(name) }
        if let resolution = stats.resolution, !resolution.isEmpty { parts.append(resolution) }
        if parts.isEmpty {
            return stats.mode == .system ? "系统播放器" : unknown
        }
        return parts.joined(separator: " · ")
    }

    static func bitrateText(for stats: PlaybackStats) -> String {
        guard let bitrate = stats.videoBitrate, bitrate > 0 else { return unknown }
        if stats.videoBitrateIsTarget {
            return "≤ \(max(1, bitrate / 1000)) kbps"
        }
        return bitrateValue(bitrate)
    }

    static func bitrateValue(_ bitsPerSecond: Int) -> String {
        guard bitsPerSecond > 0 else { return unknown }
        if bitsPerSecond >= 1_000_000 {
            return fixed(Double(bitsPerSecond) / 1_000_000, digits: 2) + " Mbps"
        }
        return fixed(Double(bitsPerSecond) / 1000, digits: 0) + " kbps"
    }

    static func networkText(for stats: PlaybackStats) -> String {
        guard let bytes = stats.networkBytesPerSecond, bytes.isFinite, bytes >= 0 else {
            return noValue
        }
        let bitsPerSecond = bytes * 8
        if bitsPerSecond >= 1_000_000 {
            return fixed(bitsPerSecond / 1_000_000, digits: 1) + " Mbps"
        }
        return fixed(bytes / 1000, digits: 0) + " KB/s"
    }

    static func bufferText(for stats: PlaybackStats) -> String {
        guard let buffer = stats.buffer else { return noValue }
        switch buffer {
        case let .system(status, ahead):
            let state: String
            switch status {
            case .playing: state = "播放中"
            case .waiting: state = "缓冲中"
            case .paused: state = "已暂停"
            }
            let aheadText: String
            if let ahead, ahead.isFinite {
                aheadText = fixed(max(0, ahead), digits: 1) + "s"
            } else {
                aheadText = noValue
            }
            return "\(state) · 前方 \(aheadText)"
        case let .local(paused, buffering):
            return "\(paused ? "已暂停" : "播放中") · \(buffering ? "缓冲中" : "已就绪")"
        }
    }

    static func audioText(for stats: PlaybackStats) -> String {
        var parts: [String] = []
        if let audioCodec = stats.audioCodec {
            parts.append(PlaybackMediaInfo.audioCodecName(audioCodec))
        }
        if let audioChannels = stats.audioChannels { parts.append("\(audioChannels) 声道") }
        if let audioLayout = stats.audioLayout, !audioLayout.isEmpty { parts.append(audioLayout) }
        if parts.isEmpty { return unknown }
        return parts.joined(separator: " · ")
    }

    private static func fixed(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
