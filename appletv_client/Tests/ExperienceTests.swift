import CoreMedia
import Foundation
import XCTest
@testable import XingxunTV

private struct TracksStream: MovieStream {
    let bytes: Data
    var total: Int64 { Int64(bytes.count) }
    func read(offset: Int64) async throws -> Data {
        let start = Int(offset)
        guard start >= 0, start < bytes.count else { return Data() }
        return bytes.subdata(in: start..<min(start + 4 * 1024 * 1024, bytes.count))
    }
}

/// A MovieStream that implements only the pre-P3 requirements: the protocol
/// defaults must keep such fixtures (and external clients) compiling.
private struct LegacyStream: MovieStream {
    let total: Int64 = 1
    func read(offset: Int64) async throws -> Data { Data([1]) }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double

    init(_ value: Double = 0) { self.value = value }

    func now() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ delta: Double) {
        lock.lock()
        defer { lock.unlock() }
        value += delta
    }
}

final class ExperienceTests: XCTestCase {
    // MARK: - Probe headers

    func testParsesProbeHeaders() throws {
        let headers = [
            "X-Video-Codec": "hevc",
            "x-video-bitrate": "28450000",
            "x-video-pix-fmt": "yuv420p10le",
            "x-video-bit-depth": "10",
            "x-video-color-primaries": "bt2020",
            "x-video-color-transfer": "smpte2084",
            "x-video-hdr": "dolby-vision",
            "x-video-dovi-profile": "5",
            "x-video-tonemap": "0",
            "x-video-width": "3840",
            "x-video-height": "2160",
            "x-audio-codec": "eac3",
            "x-audio-channels": "6",
            "x-audio-layout": "5.1(side)",
            "x-audio-bitrate": "640000",
            "x-audio-track-count": "3",
        ]
        let info = try XCTUnwrap(PlaybackMediaInfo(headers: headers))
        XCTAssertEqual(info.videoCodec, "hevc")
        XCTAssertEqual(info.videoBitrate, 28_450_000)
        XCTAssertEqual(info.videoPixelFormat, "yuv420p10le")
        XCTAssertEqual(info.videoBitDepth, 10)
        XCTAssertEqual(info.colorPrimaries, "bt2020")
        XCTAssertEqual(info.colorTransfer, "smpte2084")
        XCTAssertEqual(info.hdr, "dolby-vision")
        XCTAssertEqual(info.doviProfile, 5)
        XCTAssertFalse(info.toneMapped)
        XCTAssertEqual(info.width, 3840)
        XCTAssertEqual(info.height, 2160)
        XCTAssertEqual(info.audioCodec, "eac3")
        XCTAssertEqual(info.audioChannels, 6)
        XCTAssertEqual(info.audioLayout, "5.1(side)")
        XCTAssertEqual(info.audioBitrate, 640_000)
        XCTAssertEqual(info.audioTrackCount, 3)
        XCTAssertTrue(info.isHDR)
        XCTAssertTrue(info.isDolbyVision)
        XCTAssertTrue(info.nativeAudioCompatible)
        XCTAssertEqual(info.videoCodecDisplay, "HEVC")
        XCTAssertEqual(info.audioCodecDisplay, "E-AC-3")
        XCTAssertEqual(info.videoSummary, "HEVC · 10-bit · yuv420p10le · Dolby Vision")
        XCTAssertEqual(info.audioSummary, "E-AC-3 · 6 声道 · 5.1(side)")

        var toneMapped = info
        toneMapped.toneMapped = true
        XCTAssertTrue(toneMapped.toneMapped)
    }

    func testIgnoresMissingAndMalformedProbeHeaders() throws {
        XCTAssertNil(PlaybackMediaInfo(headers: [:]))
        XCTAssertNil(PlaybackMediaInfo(headers: ["content-type": "video/mp4", "x-total": "123"]))
        let headers = [
            "x-video-codec": "  ",
            "x-video-bitrate": "-12",
            "x-video-bit-depth": "lots",
            "x-video-dovi-profile": "999",
            "x-video-hdr": "something-odd",
            "x-video-tonemap": "maybe",
            "x-audio-channels": "0",
            "x-audio-track-count": "many",
            "x-audio-bitrate": "0",
            "x-video-width": "0",
        ]
        let info = try XCTUnwrap(PlaybackMediaInfo(headers: headers))
        XCTAssertNil(info.videoCodec)
        XCTAssertNil(info.videoBitrate)
        XCTAssertNil(info.videoBitDepth)
        XCTAssertNil(info.doviProfile)
        XCTAssertEqual(info.hdr, "something-odd")
        XCTAssertFalse(info.isHDR)
        XCTAssertFalse(info.toneMapped)
        XCTAssertNil(info.audioChannels)
        XCTAssertNil(info.audioTrackCount)
        XCTAssertNil(info.audioBitrate)
        XCTAssertNil(info.width)
        XCTAssertNil(info.videoSummary)
        XCTAssertNil(info.audioSummary)
    }

    func testParsesProbeHeadersFromHTTPResponse() throws {
        let url = try XCTUnwrap(URL(string: "https://nas.example.test/v1/data"))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: [
                "X-Video-Hdr": "hdr10", "X-Video-Codec": "hevc",
                "X-Audio-Codec": "dts", "Content-Type": "video/mp4",
            ]
        ))
        let info = try XCTUnwrap(PlaybackMediaInfo(response: response))
        XCTAssertEqual(info.hdr, "hdr10")
        XCTAssertTrue(info.isHDR)
        XCTAssertFalse(info.nativeAudioCompatible)
        let plain = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["X-Total": "123"]
        ))
        XCTAssertNil(PlaybackMediaInfo(response: plain))
    }

    func testHDRClassification() throws {
        for value in ["hdr10", "HDR10+", "hlg", "dolby-vision", "Dolby Vision", "dv"] {
            let info = try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-hdr": value]))
            XCTAssertTrue(info.isHDR, value)
        }
        for value in ["sdr", "SDR", "garbage"] {
            let info = try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-hdr": value]))
            XCTAssertFalse(info.isHDR, value)
        }
        // Transfer characteristics identify HDR when x-video-hdr is missing.
        XCTAssertTrue(try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-color-transfer": "smpte2084"])).isHDR)
        XCTAssertTrue(try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-color-transfer": "arib-std-b67"])).isHDR)
        XCTAssertFalse(try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-color-transfer": "bt709"])).isHDR)
        // An explicit SDR label wins over a PQ transfer characteristic.
        XCTAssertFalse(try XCTUnwrap(PlaybackMediaInfo(headers: [
            "x-video-hdr": "sdr", "x-video-color-transfer": "smpte2084",
        ])).isHDR)
        // A DoVi profile alone implies HDR.
        XCTAssertTrue(try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-dovi-profile": "8"])).isHDR)
        XCTAssertFalse(try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-hdr": "hdr10"])).isDolbyVision)
    }

    func testNativeAudioCompatibility() throws {
        XCTAssertTrue(try XCTUnwrap(PlaybackMediaInfo(headers: ["x-video-codec": "hevc"])).nativeAudioCompatible)
        for codec in ["aac", "AAC", "eac3", "E-AC-3", "ac-3", "ec-3", "alac", "flac", "opus", "mp3"] {
            let info = try XCTUnwrap(PlaybackMediaInfo(headers: ["x-audio-codec": codec]))
            XCTAssertTrue(info.nativeAudioCompatible, codec)
        }
        for codec in ["dts", "dts-hd", "DTSHD", "truehd", "TrueHD", "pcm_s16le", "something"] {
            let info = try XCTUnwrap(PlaybackMediaInfo(headers: ["x-audio-codec": codec]))
            XCTAssertFalse(info.nativeAudioCompatible, codec)
        }
    }

    // MARK: - HDR pipeline policy

    private func media(hdr: String = "hdr10", audio: String? = "eac3") -> PlaybackMediaInfo {
        var info = PlaybackMediaInfo()
        info.videoCodec = "hevc"
        info.hdr = hdr
        info.audioCodec = audio
        return info
    }

    func testHDRPrefersSystemPipelineEvenWithLocalFilenameHints() {
        let path = "Movies/The.Odyssey.2026.2160p.UHD.BluRay.HEVC.DTS.HDR10.mp4"
        XCTAssertTrue(DirectPlaybackPolicy.prefersLocalDecoder(path: path))
        XCTAssertTrue(DirectPlaybackPolicy.useSystemForHDR(container: "mp4", media: media(), path: path))
        XCTAssertFalse(DirectPlaybackPolicy.useLocalDecoder(container: "mp4", media: media(), path: path))

        for hdr in ["hdr10", "hdr10+", "hlg", "dolby-vision"] {
            XCTAssertTrue(
                DirectPlaybackPolicy.useSystemForHDR(container: "MP4", media: media(hdr: hdr, audio: "aac"),
                                                     path: "Clip.HEVC.mp4"),
                hdr
            )
        }
        // No audio track at all is the common case for video-only HDR samples.
        XCTAssertTrue(DirectPlaybackPolicy.useSystemForHDR(container: "mov", media: media(audio: nil),
                                                          path: "NoAudio.HEVC.mov"))
        XCTAssertTrue(DirectPlaybackPolicy.useSystemForHDR(container: "m4v", media: media(audio: "ac3"),
                                                          path: "Show.HEVC.m4v"))
    }

    func testHDRKeepsLocalForDTSOrTrueHDOrNonNativeContainer() {
        for audio in ["dts", "dts-hd", "truehd"] {
            let info = media(audio: audio)
            XCTAssertFalse(info.nativeAudioCompatible, audio)
            XCTAssertFalse(DirectPlaybackPolicy.useSystemForHDR(container: "mp4", media: info,
                                                                path: "Film.HEVC.DTS.mp4"), audio)
            XCTAssertTrue(DirectPlaybackPolicy.useLocalDecoder(container: "mp4", media: info,
                                                               path: "Film.HEVC.DTS.mp4"), audio)
        }
        let hdr = media()
        XCTAssertFalse(DirectPlaybackPolicy.useSystemForHDR(container: "mkv", media: hdr,
                                                           path: "Film.HEVC.HDR10.mkv"))
        XCTAssertTrue(DirectPlaybackPolicy.useLocalDecoder(container: "mkv", media: hdr,
                                                          path: "Film.HEVC.HDR10.mkv"))
    }

    func testNonHDRKeepsExistingFilenamePolicy() {
        let path = "Movies/The.Odyssey.HEVC.DTS.mp4"
        let sdr = media(hdr: "sdr", audio: "eac3")
        XCTAssertFalse(sdr.isHDR)
        XCTAssertFalse(DirectPlaybackPolicy.useSystemForHDR(container: "mp4", media: sdr, path: path))
        XCTAssertTrue(DirectPlaybackPolicy.useLocalDecoder(container: "mp4", media: sdr, path: path))
        XCTAssertTrue(DirectPlaybackPolicy.useLocalDecoder(container: "mp4", media: nil, path: path))
        // Compatible MP4 with no hints still uses the system player.
        XCTAssertFalse(DirectPlaybackPolicy.useLocalDecoder(container: "mp4", media: sdr, path: "Film.1080p.mp4"))
        XCTAssertFalse(DirectPlaybackPolicy.useLocalDecoder(container: "mp4", media: nil, path: "Film.1080p.mp4"))
        // MKV never gets the HDR override.
        XCTAssertTrue(DirectPlaybackPolicy.useLocalDecoder(container: "mkv", media: nil, path: "Film.1080p.mkv"))
    }

    func testContainerProbeAcceptsDolbyVisionFourCCs() {
        XCTAssertTrue(MovieAsset.supportedVideo.contains(MovieAsset.fourCC("dvh1")))
        XCTAssertTrue(MovieAsset.supportedVideo.contains(MovieAsset.fourCC("dvhe")))
        XCTAssertTrue(MovieAsset.supportedVideo.contains(MovieAsset.fourCC("hvc1")))
        XCTAssertFalse(MovieAsset.supportedVideo.contains(MovieAsset.fourCC("hev1")))
    }

    func testPlaybackModeTitles() {
        XCTAssertEqual(PlaybackMode(.system).title, "原画 · 系统")
        XCTAssertEqual(PlaybackMode(.original).title, "原画 · 本地解码")
        XCTAssertEqual(PlaybackMode(.transcode(720)).title, "转码 720p")
    }

    // MARK: - Subtitles

    func testSubtitleDelayShiftsCueLookup() {
        let cues = [
            SubtitleCue(start: 10, end: 12, text: "第一句"),
            SubtitleCue(start: 20, end: 22, text: "第二句"),
        ]
        // Positive delay makes subtitles appear later.
        XCTAssertNil(SubtitleParser.cue(at: 10.3, delay: 0.5, in: cues))
        XCTAssertEqual(SubtitleParser.cue(at: 10.6, delay: 0.5, in: cues)?.text, "第一句")
        XCTAssertEqual(SubtitleParser.cue(at: 12.4, delay: 0.5, in: cues)?.text, "第一句")
        XCTAssertNil(SubtitleParser.cue(at: 12.6, delay: 0.5, in: cues))
        // Negative delay makes subtitles appear earlier.
        XCTAssertEqual(SubtitleParser.cue(at: 9.6, delay: -0.5, in: cues)?.text, "第一句")
        XCTAssertNil(SubtitleParser.cue(at: 9.4, delay: -0.5, in: cues))
        // Non-finite values never show a random cue.
        XCTAssertEqual(SubtitleParser.cue(at: 10.3, delay: .nan, in: cues)?.text, "第一句")
        XCTAssertNil(SubtitleParser.cue(at: .nan, delay: 0, in: cues))
        // The overlay applies clock - delay before the binary search.
        XCTAssertEqual(SubtitleParser.cue(at: 10.6 - 0.5, in: cues)?.text, "第一句")
        XCTAssertEqual(SubtitleParser.cue(at: 20.6, delay: 0.5, in: cues)?.text, "第二句")
        XCTAssertNil(SubtitleParser.cue(at: 20.2, delay: 0.5, in: cues))
    }

    func testSubtitleOffsetHelpers() {
        XCTAssertEqual(SubtitleTiming.menuSteps, [-1, -0.5, -0.1, 0.1, 0.5, 1])
        XCTAssertEqual(SubtitleTiming.adjusted(0, by: 0.1), 0.1, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(0.1, by: 0.1), 0.2, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(0.2, by: 0.1), 0.3, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(0, by: -1), -1, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(30, by: 1), 30, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(-30, by: -1), -30, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(0.5, by: .nan), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SubtitleTiming.adjusted(.nan, by: 0.5), 0.5, accuracy: 0.0001)

        XCTAssertEqual(SubtitleTiming.label(0), "0.0s")
        XCTAssertEqual(SubtitleTiming.label(0.5), "+0.5s")
        XCTAssertEqual(SubtitleTiming.label(1), "+1.0s")
        XCTAssertEqual(SubtitleTiming.label(-0.3), "-0.3s")
        XCTAssertEqual(SubtitleTiming.label(.nan), "0.0s")

        XCTAssertEqual(SubtitleTiming.stepTitle(0.5), "延后 0.5 秒")
        XCTAssertEqual(SubtitleTiming.stepTitle(1), "延后 1 秒")
        XCTAssertEqual(SubtitleTiming.stepTitle(-0.1), "提前 0.1 秒")

        XCTAssertEqual(SubtitleTiming.microseconds(0.5), 500_000)
        XCTAssertEqual(SubtitleTiming.microseconds(-0.3), -300_000)
        XCTAssertEqual(SubtitleTiming.microseconds(.infinity), 0)
    }

    func testSubtitleAppearancePresets() {
        XCTAssertEqual(SubtitleSizeOption.allCases.map(\.fontSize), [30, 38, 48, 62])
        XCTAssertEqual(SubtitleSizeOption.allCases.map(\.title), ["小", "标准", "大", "特大"])
        XCTAssertEqual(SubtitleSizeOption.resolve(38), .standard)
        XCTAssertEqual(SubtitleSizeOption.resolve(30), .small)
        XCTAssertEqual(SubtitleSizeOption.resolve(60), .extraLarge)
        XCTAssertEqual(SubtitleSizeOption.resolve(0), .standard)
        XCTAssertEqual(SubtitleSizeOption.resolve(.nan), .standard)

        XCTAssertEqual(SubtitleColorOption.allCases.map(\.rawValue),
                       ["white", "yellow", "cyan", "green", "orange"])
        XCTAssertEqual(SubtitleColorOption.allCases.map(\.title), ["白", "黄", "青", "绿", "橙"])
        XCTAssertEqual(SubtitleColorOption.resolve("yellow"), .yellow)
        XCTAssertEqual(SubtitleColorOption.resolve("purple"), .white)

        XCTAssertEqual(SubtitlePositionOption.allCases.map(\.bottomPadding), [110, 170, 240, 320])
        XCTAssertEqual(SubtitlePositionOption.allCases.map(\.rawValue), ["low", "medium", "high", "top"])
        XCTAssertEqual(SubtitlePositionOption.allCases.map(\.title), ["低", "中", "高", "顶部"])
        XCTAssertEqual(SubtitlePositionOption.resolve("high"), .high)
        XCTAssertEqual(SubtitlePositionOption.resolve("bottom"), .low)
    }

    // MARK: - Diagnostics formatting

    func testStatsFormatterOriginalPlayback() {
        var stats = PlaybackStats(mode: .system)
        stats.videoCodec = "hevc"
        stats.bitDepth = 10
        stats.pixelFormat = "yuv420p10le"
        stats.hdr = "hdr10"
        stats.resolution = "3840×2160"
        stats.videoBitrate = 28_450_000
        stats.networkBytesPerSecond = 6_000_000
        stats.audioCodec = "eac3"
        stats.audioChannels = 6
        stats.audioLayout = "5.1(side)"
        stats.buffer = .system(.playing, bufferedAhead: 8.26)

        XCTAssertEqual(PlaybackStatsFormatter.modeText(for: stats), "原画 · 系统")
        XCTAssertEqual(PlaybackStatsFormatter.videoText(for: stats),
                       "HEVC · 10-bit · yuv420p10le · HDR10 · 3840×2160")
        XCTAssertEqual(PlaybackStatsFormatter.bitrateText(for: stats), "28.45 Mbps")
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "48.0 Mbps")
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: stats), "播放中 · 前方 8.3s")
        XCTAssertEqual(PlaybackStatsFormatter.audioText(for: stats), "E-AC-3 · 6 声道 · 5.1(side)")
        let lines = PlaybackStatsFormatter.lines(for: stats)
        XCTAssertEqual(lines.count, 6)
        XCTAssertEqual(lines.first, "模式  原画 · 系统")
        XCTAssertEqual(lines[1], "视频  HEVC · 10-bit · yuv420p10le · HDR10 · 3840×2160")
        XCTAssertEqual(lines[2], "码率  28.45 Mbps")
        XCTAssertEqual(lines[3], "网络  48.0 Mbps")
        XCTAssertEqual(lines[4], "缓冲  播放中 · 前方 8.3s")
        XCTAssertEqual(lines[5], "音频  E-AC-3 · 6 声道 · 5.1(side)")
    }

    func testStatsFormatterTranscodeAndLocal() {
        var stats = PlaybackStats(mode: .transcode(height: 720))
        stats.videoCodec = "h264"
        stats.resolution = "1280×720"
        stats.videoBitrate = 2_400_000
        stats.videoBitrateIsTarget = true
        stats.networkBytesPerSecond = 80_000
        stats.audioCodec = "aac"
        stats.audioChannels = 2
        stats.toneMapped = true
        stats.buffer = .system(.waiting, bufferedAhead: 0)

        XCTAssertEqual(PlaybackStatsFormatter.modeText(for: stats), "转码 720p · HDR→SDR")
        XCTAssertEqual(PlaybackStatsFormatter.videoText(for: stats), "H.264 · 1280×720")
        XCTAssertEqual(PlaybackStatsFormatter.bitrateText(for: stats), "≤ 2400 kbps")
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "80 KB/s")
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: stats), "缓冲中 · 前方 0.0s")
        XCTAssertEqual(PlaybackStatsFormatter.audioText(for: stats), "AAC · 2 声道")

        var local = PlaybackStats(mode: .local)
        local.buffer = .local(paused: false, buffering: true)
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: local), "播放中 · 缓冲中")
        XCTAssertEqual(PlaybackStatsFormatter.videoText(for: local), "未知")
        XCTAssertEqual(PlaybackStatsFormatter.audioText(for: local), "未知")
        XCTAssertEqual(PlaybackStatsFormatter.bitrateText(for: local), "未知")
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: local), "—")
        local.buffer = .local(paused: true, buffering: false)
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: local), "已暂停 · 已就绪")
        local.buffer = .local(paused: false, buffering: false)
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: local), "播放中 · 已就绪")
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: PlaybackStats(mode: .local)), "—")

        var system = PlaybackStats(mode: .system)
        XCTAssertEqual(PlaybackStatsFormatter.videoText(for: system), "系统播放器")
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: system), "—")
        system.buffer = .system(.paused, bufferedAhead: nil)
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: system), "已暂停 · 前方 —")
        system.buffer = .system(.waiting, bufferedAhead: -3)
        XCTAssertEqual(PlaybackStatsFormatter.bufferText(for: system), "缓冲中 · 前方 0.0s")
    }

    func testStatsBitrateAndNetworkFormatting() {
        XCTAssertEqual(PlaybackStatsFormatter.bitrateValue(640_000), "640 kbps")
        XCTAssertEqual(PlaybackStatsFormatter.bitrateValue(1_000_000), "1.00 Mbps")
        XCTAssertEqual(PlaybackStatsFormatter.bitrateValue(0), "未知")
        XCTAssertEqual(PlaybackStatsFormatter.bitrateValue(-5), "未知")

        var stats = PlaybackStats()
        stats.networkBytesPerSecond = 100_000
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "100 KB/s")
        stats.networkBytesPerSecond = 125_000
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "1.0 Mbps")
        stats.networkBytesPerSecond = 0
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "0 KB/s")
        stats.networkBytesPerSecond = .nan
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "—")
        stats.networkBytesPerSecond = -1
        XCTAssertEqual(PlaybackStatsFormatter.networkText(for: stats), "—")
    }

    func testTranscodeTargetBitrateTable() {
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 240), 400)
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 360), 750)
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 480), 1200)
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 720), 2400)
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 1080), 4500)
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 1440), 8000)
        XCTAssertEqual(MovieHLSServer.targetBitrateKbps(height: 900), 2400)
        XCTAssertNil(MovieHLSServer.targetBitrateKbps(height: 100))
    }

    func testBufferedAheadSumsLoadedRangesBeyondPlayhead() {
        let ranges = [
            CMTimeRange(start: CMTime(seconds: 0, preferredTimescale: 600),
                        duration: CMTime(seconds: 10, preferredTimescale: 600)),
            CMTimeRange(start: CMTime(seconds: 20, preferredTimescale: 600),
                        duration: CMTime(seconds: 5, preferredTimescale: 600)),
        ]
        XCTAssertEqual(PlaybackBufferAhead.seconds(ranges: ranges, at: 8), 7, accuracy: 0.01)
        XCTAssertEqual(PlaybackBufferAhead.seconds(ranges: ranges, at: 12), 5, accuracy: 0.01)
        XCTAssertEqual(PlaybackBufferAhead.seconds(ranges: ranges, at: 26), 0, accuracy: 0.01)
        XCTAssertEqual(PlaybackBufferAhead.seconds(ranges: [], at: 1), 0, accuracy: 0.01)
        XCTAssertEqual(PlaybackBufferAhead.seconds(ranges: ranges, at: .nan), 0, accuracy: 0.01)
    }

    // MARK: - Network meter

    func testNetworkMeterSlidingWindow() async throws {
        let clock = TestClock(100)
        let meter = NetworkMeter(window: 4, now: { clock.now() })
        let idle = await meter.bytesPerSecond()
        XCTAssertNil(idle)
        await meter.record(bytes: 0)
        let stillIdle = await meter.bytesPerSecond()
        XCTAssertNil(stillIdle)

        await meter.record(bytes: 500_000)
        let burst = await meter.bytesPerSecond()
        // A single burst is averaged over the minimum span, not divided by zero.
        XCTAssertEqual(try XCTUnwrap(burst), 2_000_000, accuracy: 1)

        clock.advance(1)
        let afterOneSecond = await meter.bytesPerSecond()
        XCTAssertEqual(try XCTUnwrap(afterOneSecond), 500_000, accuracy: 1)

        await meter.record(bytes: 500_000)
        clock.advance(1)
        let steady = await meter.bytesPerSecond()
        XCTAssertEqual(try XCTUnwrap(steady), 500_000, accuracy: 1)

        // At t+4 the oldest sample has expired; the last read still counts and
        // the elapsed span is capped at the 4s window.
        clock.advance(3)
        let decayed = await meter.bytesPerSecond()
        XCTAssertEqual(try XCTUnwrap(decayed), 125_000, accuracy: 1)

        // More than one window without a read: the HUD should show "—".
        clock.advance(1.2)
        let expired = await meter.bytesPerSecond()
        XCTAssertNil(expired)

        // A fresh read after idling starts reporting again.
        await meter.record(bytes: 1_000_000)
        let resumed = await meter.bytesPerSecond()
        XCTAssertEqual(try XCTUnwrap(resumed), 4_000_000, accuracy: 1)
    }

    // MARK: - Protocol defaults and the local decoder

    func testMovieStreamDefaultsKeepLegacyDoublesWorking() async throws {
        let stream = LegacyStream()
        XCTAssertNil(stream.mediaInfo)
        XCTAssertNil(stream.networkMeter)
        XCTAssertNil(stream.videoSegments)
        let bytes = try await stream.read(offset: 0)
        XCTAssertEqual(bytes, Data([1]))
    }

    @MainActor
    func testLocalDecoderPassthroughAndSubtitleDelay() async throws {
        let bundle = Bundle(for: ExperienceTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "tracks", withExtension: "mkv"))
        let stream = TracksStream(bytes: try Data(contentsOf: url))
        let decoder = try await LocalDecoder(stream: stream, container: "mkv", start: 0, autoplay: false)
        defer { decoder.stop() }
        XCTAssertTrue(decoder.audioPassthrough)
        decoder.setAudioPassthrough(false)
        XCTAssertFalse(decoder.audioPassthrough)
        decoder.setAudioPassthrough(true)
        XCTAssertTrue(decoder.audioPassthrough)

        XCTAssertEqual(decoder.subtitleDelay, 0)
        decoder.setSubtitleDelay(0.5)
        XCTAssertEqual(decoder.subtitleDelay, 0.5, accuracy: 0.0001)
        decoder.setSubtitleDelay(-0.25)
        XCTAssertEqual(decoder.subtitleDelay, -0.25, accuracy: 0.0001)
        decoder.setSubtitleDelay(.nan)
        XCTAssertEqual(decoder.subtitleDelay, 0, accuracy: 0.0001)
        decoder.setSubtitleDelay(99)
        XCTAssertEqual(decoder.subtitleDelay, SubtitleTiming.limit, accuracy: 0.0001)
    }

    @MainActor
    func testLocalDecoderRespectsInitialPassthroughValue() async throws {
        let bundle = Bundle(for: ExperienceTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "tracks", withExtension: "mkv"))
        let stream = TracksStream(bytes: try Data(contentsOf: url))
        let decoder = try await LocalDecoder(stream: stream, container: "mkv", start: 0, autoplay: false,
                                             audioPassthrough: false)
        defer { decoder.stop() }
        XCTAssertFalse(decoder.audioPassthrough)
    }
}
