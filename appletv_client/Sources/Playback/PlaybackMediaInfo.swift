import Foundation

/// Video/audio probe data the NAS reports on the first (probe) response for a
/// playback stream via `x-video-*` and `x-audio-*` headers. Every field is
/// optional: older servers do not send them, and malformed values are ignored
/// so they can never break playback.
struct PlaybackMediaInfo: Sendable, Equatable {
    var videoCodec: String?
    var videoBitrate: Int?
    var videoPixelFormat: String?
    var videoBitDepth: Int?
    var colorPrimaries: String?
    var colorTransfer: String?
    /// Canonicalized HDR format (`hdr10`, `hdr10+`, `hlg`, `dolby-vision`, `sdr`)
    /// or the raw lowercased value when the server sent something else.
    var hdr: String?
    var doviProfile: Int?
    var toneMapped: Bool = false
    var audioCodec: String?
    var audioChannels: Int?
    var audioLayout: String?
    var audioBitrate: Int?
    var audioTrackCount: Int?
    /// Source dimensions, when the probe response includes them.
    var width: Int?
    var height: Int?
}

extension PlaybackMediaInfo {
    /// Headers that make up the probe description. Kept in sync with the server.
    static let headerNames: [String] = [
        "x-video-codec", "x-video-bitrate", "x-video-pix-fmt", "x-video-bit-depth",
        "x-video-color-primaries", "x-video-color-transfer", "x-video-hdr",
        "x-video-dovi-profile", "x-video-tonemap", "x-video-width", "x-video-height",
        "x-audio-codec", "x-audio-channels", "x-audio-layout", "x-audio-bitrate",
        "x-audio-track-count",
    ]

    static let hdrFormats: Set<String> = ["hdr10", "hdr10+", "hlg", "dolby-vision"]

    /// Transfer characteristics that imply HDR when `x-video-hdr` is absent or
    /// not recognized (PQ = HDR10/DV base, HLG = arib-std-b67).
    private static let hdrTransfers: Set<String> = [
        "smpte2084", "smpte-st-2084", "pq", "arib-std-b67", "hlg",
    ]

    private static let compatibleAudio: Set<String> = [
        "aac", "aaclc", "aache", "heaac", "mp4a", "ac3", "eac3", "ec3", "alac", "flac", "opus", "mp3",
    ]

    private static func integer(_ raw: String?, in range: ClosedRange<Int>) -> Int? {
        guard let raw else { return nil }
        guard let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(value) else { return nil }
        return value
    }

    private static func text(_ raw: String?, limit: Int = 64) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= limit else { return nil }
        return value
    }

    private static func canonicalHDR(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.lowercased().replacingOccurrences(of: " ", with: "")
        switch value {
        case "dolby-vision", "dolbyvision", "dovi", "dv": return "dolby-vision"
        case "hdr10plus", "hdr10+", "hdr10_plus": return "hdr10+"
        case "hdr10", "hdr": return "hdr10"
        case "hlg": return "hlg"
        case "sdr": return "sdr"
        default: return value
        }
    }

    /// Parses a `[header: value]` dictionary (names are matched case-insensitively).
    /// Returns nil when none of the probe headers are present.
    init?(headers: [String: String]) {
        var normalized: [String: String] = [:]
        for (key, value) in headers {
            let name = key.lowercased()
            if normalized[name] == nil { normalized[name] = value }
        }
        self.init { name in normalized[name] }
    }

    /// Parses an HTTP response by asking for each known header (HTTP header
    /// lookup is case-insensitive). Returns nil when no probe metadata exists.
    init?(response: HTTPURLResponse) {
        var values: [String: String] = [:]
        for name in Self.headerNames {
            if let value = response.value(forHTTPHeaderField: name) { values[name] = value }
        }
        self.init(headers: values)
    }

    private init?(lookup: (String) -> String?) {
        let videoCodec = Self.text(lookup("x-video-codec"), limit: 32)
        let videoBitrate = Self.integer(lookup("x-video-bitrate"), in: 1...1_000_000_000)
        let videoPixelFormat = Self.text(lookup("x-video-pix-fmt"), limit: 32)
        let videoBitDepth = Self.integer(lookup("x-video-bit-depth"), in: 6...16)
        let colorPrimaries = Self.text(lookup("x-video-color-primaries"), limit: 32)
        let colorTransfer = Self.text(lookup("x-video-color-transfer"), limit: 32)
        let hdr = Self.canonicalHDR(Self.text(lookup("x-video-hdr"), limit: 32))
        let doviProfile = Self.integer(lookup("x-video-dovi-profile"), in: 0...100)
        let toneRaw = Self.text(lookup("x-video-tonemap"), limit: 8)?.lowercased()
        let toneMapped = ["1", "true", "yes", "on"].contains(toneRaw)
        let audioCodec = Self.text(lookup("x-audio-codec"), limit: 32)
        let audioChannels = Self.integer(lookup("x-audio-channels"), in: 1...64)
        let audioLayout = Self.text(lookup("x-audio-layout"), limit: 64)
        let audioBitrate = Self.integer(lookup("x-audio-bitrate"), in: 1...100_000_000)
        let audioTrackCount = Self.integer(lookup("x-audio-track-count"), in: 1...1024)
        let width = Self.integer(lookup("x-video-width"), in: 1...16384)
        let height = Self.integer(lookup("x-video-height"), in: 1...16384)

        let hasAny = videoCodec != nil || videoBitrate != nil || videoPixelFormat != nil
            || videoBitDepth != nil || colorPrimaries != nil || colorTransfer != nil
            || hdr != nil || doviProfile != nil || toneRaw != nil
            || audioCodec != nil || audioChannels != nil || audioLayout != nil
            || audioBitrate != nil || audioTrackCount != nil || width != nil || height != nil
        guard hasAny else { return nil }

        self.init(
            videoCodec: videoCodec, videoBitrate: videoBitrate,
            videoPixelFormat: videoPixelFormat, videoBitDepth: videoBitDepth,
            colorPrimaries: colorPrimaries, colorTransfer: colorTransfer,
            hdr: hdr, doviProfile: doviProfile, toneMapped: toneMapped,
            audioCodec: audioCodec, audioChannels: audioChannels,
            audioLayout: audioLayout, audioBitrate: audioBitrate,
            audioTrackCount: audioTrackCount, width: width, height: height
        )
    }

    // MARK: Classification

    /// True for HDR10, HDR10+, HLG and Dolby Vision. Falls back to the transfer
    /// characteristic / DoVi profile when the server omitted `x-video-hdr`.
    var isHDR: Bool {
        if let hdr {
            if hdr == "sdr" { return false }
            if Self.hdrFormats.contains(hdr) { return true }
        }
        if doviProfile != nil { return true }
        let transfer = colorTransfer?.lowercased() ?? ""
        return Self.hdrTransfers.contains(transfer)
    }

    var isDolbyVision: Bool { hdr == "dolby-vision" }

    /// Whether the first audio track can be handled by AVPlayer on tvOS. A
    /// missing codec is treated as compatible; DTS, TrueHD, PCM and unknown
    /// codecs stay on the local decoder. The container probe still decides in
    /// the end, this only drives the HDR pipeline preference.
    var nativeAudioCompatible: Bool {
        guard let audioCodec else { return true }
        let normalized = audioCodec.lowercased()
            .filter { ![" ", "-", "_", "."].contains($0) }
        return Self.compatibleAudio.contains(normalized)
    }

    // MARK: Display

    static func videoCodecName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "hevc", "h265", "h.265": return "HEVC"
        case "h264", "avc", "avc1", "h.264": return "H.264"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "mpeg2video", "mpeg2": return "MPEG-2"
        case "vc1": return "VC-1"
        default: return raw.uppercased()
        }
    }

    static func audioCodecName(_ raw: String) -> String {
        let normalized = raw.lowercased().filter { ![" ", "-", "_", "."].contains($0) }
        switch normalized {
        case "aac", "aaclc", "aache", "heaac", "mp4a": return "AAC"
        case "eac3", "ec3": return "E-AC-3"
        case "ac3": return "AC-3"
        case "truehd": return "TrueHD"
        case "dts", "dtshd", "dtsx": return "DTS"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "alac": return "ALAC"
        case "mp3": return "MP3"
        default:
            if normalized.hasPrefix("pcm") { return "PCM" }
            return raw.uppercased()
        }
    }

    static func hdrDisplayName(_ raw: String) -> String? {
        switch canonicalHDR(raw) {
        case "dolby-vision": return "Dolby Vision"
        case "hdr10": return "HDR10"
        case "hdr10+": return "HDR10+"
        case "hlg": return "HLG"
        case "sdr": return "SDR"
        default: return nil
        }
    }

    var videoCodecDisplay: String? { videoCodec.map(Self.videoCodecName) }
    var audioCodecDisplay: String? { audioCodec.map(Self.audioCodecName) }
    var hdrDisplay: String? { hdr.flatMap(Self.hdrDisplayName) }
    var bitDepthDisplay: String? { videoBitDepth.map { "\($0)-bit" } }

    /// "HEVC · 10-bit · yuv420p10le · HDR10". Nil when nothing is known.
    var videoSummary: String? {
        var parts: [String] = []
        if let videoCodecDisplay { parts.append(videoCodecDisplay) }
        if let bitDepthDisplay { parts.append(bitDepthDisplay) }
        if let videoPixelFormat { parts.append(videoPixelFormat) }
        if let hdrDisplay { parts.append(hdrDisplay) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "E-AC-3 · 6 声道 · 5.1(side)". Nil when nothing is known.
    var audioSummary: String? {
        var parts: [String] = []
        if let audioCodecDisplay { parts.append(audioCodecDisplay) }
        if let audioChannels { parts.append("\(audioChannels) 声道") }
        if let audioLayout { parts.append(audioLayout) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
