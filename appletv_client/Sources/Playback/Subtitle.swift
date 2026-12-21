import CryptoKit
import Foundation

struct SubtitleCue: Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

/// Downloaded subtitles are normalized to WebVTT and paired with the exact
/// movie revision, so replacing a movie file invalidates its cached subtitle.
enum SubtitleCache {
    static let directory = ".xingxun/subtitles"
    static let maxBytes = 3 * 1024 * 1024

    static func path(for movie: TVMovie) -> String {
        let digest = SHA256.hash(data: Data(movie.revision.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory + "/" + hex + ".vtt"
    }
}

/// Subtitle time-offset presets and formatting shared by the system and local
/// player menus. A positive delay means subtitles appear later.
enum SubtitleTiming {
    static let limit = 30.0
    static let menuSteps: [Double] = [-1, -0.5, -0.1, 0.1, 0.5, 1]

    /// Adds one step, clamping to ±30s and snapping to 0.1s to avoid drift.
    static func adjusted(_ delay: Double, by delta: Double) -> Double {
        guard delta.isFinite else { return delay.isFinite ? delay : 0 }
        let base = delay.isFinite ? delay : 0
        let value = base + delta
        guard value.isFinite else { return 0 }
        let clamped = min(max(value, -limit), limit)
        return (clamped * 10).rounded() / 10
    }

    /// "+0.5s" / "-0.3s" / "0.0s" for menus and the HUD.
    static func label(_ delay: Double) -> String {
        let value = delay.isFinite ? delay : 0
        let tenths = Int((value * 10).rounded())
        if tenths == 0 { return "0.0s" }
        let sign = tenths > 0 ? "+" : "-"
        let magnitude = abs(tenths)
        return String(format: "%@%d.%ds", sign, magnitude / 10, magnitude % 10)
    }

    /// "延后 0.5 秒" / "提前 1 秒" for menu actions.
    static func stepTitle(_ delta: Double) -> String {
        let amount = abs(delta)
        let number = amount == amount.rounded()
            ? String(format: "%.0f", amount) : String(format: "%.1f", amount)
        return "\(delta < 0 ? "提前" : "延后") \(number) 秒"
    }

    /// Microseconds for `VLCMediaPlayer.currentVideoSubTitleDelay`.
    static func microseconds(_ delay: Double) -> Int {
        let value = delay.isFinite ? min(max(delay, -limit), limit) : 0
        return Int((value * 1_000_000).rounded())
    }
}

enum SubtitleParser {
    static func cues(from data: Data, format: String?) -> [SubtitleCue] {
        guard let raw = decode(data) else { return [] }
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let known = ["vtt", "srt", "ass", "ssa"]
        let supplied = format?.lowercased()
        let kind = supplied.flatMap { known.contains($0) ? $0 : nil } ?? sniff(text)
        let cues = kind == "ass" || kind == "ssa" ? parseASS(text) : parseBlocks(text)
        return cues.sorted { $0.start < $1.start }
    }

    static func webVTT(from cues: [SubtitleCue]) -> String {
        var output = "WEBVTT\n\n"
        for cue in cues {
            output += stamp(cue.start) + " --> " + stamp(cue.end) + "\n"
            output += cue.text + "\n\n"
        }
        return output
    }

    static func cue(at time: Double, in cues: [SubtitleCue]) -> SubtitleCue? {
        guard time.isFinite, !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count - 1
        var found: SubtitleCue?
        while low <= high {
            let middle = (low + high) / 2
            let cue = cues[middle]
            if cue.start <= time {
                if time < cue.end { found = cue }
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return found
    }

    /// Looks up the cue for `clock` shifted by the user's subtitle delay:
    /// a positive delay makes subtitles appear later.
    static func cue(at clock: Double, delay: Double, in cues: [SubtitleCue]) -> SubtitleCue? {
        guard clock.isFinite else { return nil }
        let shift = delay.isFinite ? delay : 0
        return cue(at: clock - shift, in: cues)
    }

    private static func decode(_ data: Data) -> String? {
        var text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    private static func sniff(_ text: String) -> String {
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200).uppercased()
        if head.hasPrefix("WEBVTT") { return "vtt" }
        if text.contains("[Events]") || text.contains("Dialogue:") { return "ass" }
        return "srt"
    }

    private static func parseBlocks(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for rawBlock in text.components(separatedBy: "\n\n") {
            let block = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !block.isEmpty else { continue }
            let upper = block.uppercased()
            if upper.hasPrefix("NOTE") || upper.hasPrefix("STYLE") || upper.hasPrefix("REGION")
                || upper.hasPrefix("WEBVTT") { continue }
            let lines = block.components(separatedBy: "\n")
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }),
                  let (start, end) = timing(lines[timingIndex]) else { continue }
            let cleaned = clean(lines[(timingIndex + 1)...].joined(separator: "\n"))
            if !cleaned.isEmpty, end > start {
                cues.append(SubtitleCue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var fields: [String] = []
        var inEvents = false
        var cues: [SubtitleCue] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                fields = line.dropFirst("format:".count).split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces).lowercased()
                }
                continue
            }
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            if fields.isEmpty {
                fields = ["layer", "start", "end", "style", "name", "marginl",
                          "marginr", "marginv", "effect", "text"]
            }
            let body = String(line.dropFirst("dialogue:".count)).trimmingCharacters(in: .whitespaces)
            let parts = body.split(separator: ",", maxSplits: max(0, fields.count - 1),
                                   omittingEmptySubsequences: false).map(String.init)
            guard parts.count == fields.count,
                  let startIndex = fields.firstIndex(of: "start"),
                  let endIndex = fields.firstIndex(of: "end"),
                  let textIndex = fields.firstIndex(of: "text"),
                  let start = parseTime(parts[startIndex]),
                  let end = parseTime(parts[endIndex]) else { continue }
            let cleaned = clean(parts[textIndex])
            if !cleaned.isEmpty, end > start {
                cues.append(SubtitleCue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func timing(_ line: String) -> (Double, Double)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2, let start = parseTime(parts[0]), let end = parseTime(parts[1]) else {
            return nil
        }
        return (start, end)
    }

    private static func parseTime(_ raw: String) -> Double? {
        let token = raw.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        let parts = token.replacingOccurrences(of: ",", with: ".")
            .split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var values: [Double] = []
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            values.append(value)
        }
        return parts.count == 3 ? values[0] * 3600 + values[1] * 60 + values[2]
            : values[0] * 60 + values[1]
    }

    private static let tagPattern = try! NSRegularExpression(pattern: "<[^>]+>")

    private static func clean(_ raw: String) -> String {
        var text = raw
        // ASS override blocks and vector drawing commands.
        while let open = text.firstIndex(of: "{"), let close = text[text.index(after: open)...].firstIndex(of: "}") {
            text.removeSubrange(open...close)
        }
        text = text.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        text = tagPattern.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
        )
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stamp(_ seconds: Double) -> String {
        let total = max(0, Int((seconds * 1000).rounded()))
        let hours = total / 3_600_000
        let minutes = (total / 60_000) % 60
        let secs = (total / 1000) % 60
        let millis = total % 1000
        return String(format: "%02d:%02d:%02d.%03d", hours, minutes, secs, millis)
    }
}

/// Keyless lookups and downloads from The Subtitle Database
/// (https://thesubtitledb.org). Only the movie's title, year, file name and
/// TMDB id are sent; the server address and key never leave TVServer.
enum SubtitleOnline {
    static let baseURL = URL(string: "https://api.thesubtitledb.org")!
    static let client = "XingxunTV"

    struct Candidate: Decodable, Equatable, Sendable {
        let id: Int?
        let language: String?
        let format: String?
        let release_name: String?
        let download_url: String?
        let hearing_impaired: Bool?
        let bytes: Int?
    }

    private struct Title: Decodable {
        let name: String?
        let year: Int?
        let media_type: String?
    }

    private struct Bucket: Decodable {
        let items: [Candidate]
    }

    private struct Lookup: Decodable {
        let title: Title?
        let subtitles: Bucket?
    }

    static func lookupURLs(for movie: TVMovie, apiBase: URL = baseURL) -> [URL] {
        let drill = seasonEpisode(for: movie).map { "/season/\($0.0)/episode/\($0.1)" } ?? ""
        let isSeries = movie.seriesTitle != nil
        var tiers: [(path: String, query: [URLQueryItem])] = []
        if let imdb = movie.imdbID?.lowercased(),
           imdb.range(of: #"^tt\d{6,9}$"#, options: .regularExpression) != nil {
            tiers.append(("/v1/by-imdb/\(imdb)\(drill)", []))
        }
        if let tmdb = movie.tmdbID {
            let path = isSeries ? "/v1/by-tmdb/tv/\(tmdb)\(drill)" : "/v1/by-tmdb/movie/\(tmdb)"
            tiers.append((path, []))
        }
        let stem = ((movie.path as NSString).lastPathComponent as NSString).deletingPathExtension
        if !stem.isEmpty {
            tiers.append(("/v1/by-releasename\(drill)", [URLQueryItem(name: "release", value: stem)]))
        }
        let title = movie.seriesTitle ?? movie.title
        if !title.isEmpty {
            tiers.append(("/v1/by-title\(drill)", [URLQueryItem(name: "q", value: title)]))
        }
        var urls: [URL] = []
        // One request per language keeps Chinese ahead of English; a combined
        // lang list is sorted by the API and can fill the limit with English.
        for language in ["zh", "ze", "zt", "en"] {
            for tier in tiers {
                if let url = makeURL(apiBase, path: tier.path, query: paging(language: language) + tier.query) {
                    urls.append(url)
                }
            }
        }
        return urls
    }

    static func select(from data: Data, movie: TVMovie) -> Candidate? {
        guard let lookup = try? JSONDecoder().decode(Lookup.self, from: data),
              let title = lookup.title, let name = title.name, !name.isEmpty,
              let items = lookup.subtitles?.items else { return nil }
        guard titleMatches(name, movie: movie) else { return nil }
        let expected = movie.seriesTitle == nil ? "movie" : "tv"
        if let type = title.media_type?.lowercased(), type != expected { return nil }
        if let year = movie.year, let found = title.year, abs(year - found) > 1 { return nil }
        let formats = ["srt", "ass", "ssa", "vtt"]
        let tokens = keywords(movie)
        let ranked = items.filter {
            guard let format = $0.format?.lowercased(), formats.contains(format) else { return false }
            return downloadURL(for: $0) != nil
        }.map { item -> (Candidate, Int, Int, Int) in
            let release = item.release_name?.lowercased() ?? ""
            let overlap = tokens.filter { release.contains($0) }.count
            return (item, languageRank(item.language), item.hearing_impaired == true ? 1 : 0, -overlap)
        }
        let sorted = ranked.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
            if lhs.3 != rhs.3 { return lhs.3 < rhs.3 }
            return (lhs.0.bytes ?? 0) > (rhs.0.bytes ?? 0)
        }
        return sorted.first?.0
    }

    static func downloadURL(for candidate: Candidate) -> URL? {
        guard let raw = candidate.download_url, let url = URL(string: raw),
              url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host == "thesubtitledb.org" || host.hasSuffix(".thesubtitledb.org"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "client" }) {
            items.append(URLQueryItem(name: "client", value: client))
        }
        components.queryItems = items
        return components.url
    }

    static func seasonEpisode(for movie: TVMovie) -> (Int, Int)? {
        guard movie.seriesTitle != nil else { return nil }
        let source = (movie.path as NSString).lastPathComponent + " " + movie.title
        for pattern in [#"(?i)S(\d{1,2})[ ._-]?E(\d{1,3})"#, #"(?i)(\d{1,2})x(\d{1,3})"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
                  let seasonRange = Range(match.range(at: 1), in: source),
                  let episodeRange = Range(match.range(at: 2), in: source),
                  let season = Int(source[seasonRange]), let episode = Int(source[episodeRange]) else { continue }
            return (season, episode)
        }
        return nil
    }

    private static func paging(language: String) -> [URLQueryItem] {
        [URLQueryItem(name: "lang", value: language),
         URLQueryItem(name: "limit", value: "20"),
         URLQueryItem(name: "client", value: client)]
    }

    private static func makeURL(_ base: URL, path: String, query: [URLQueryItem]) -> URL? {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let parent = components?.path ?? ""
        components?.path = parent + path
        components?.queryItems = query
        return components?.url
    }

    private static func languageRank(_ code: String?) -> Int {
        switch code?.lowercased() ?? "" {
        case "zh": return 0
        case "ze": return 1
        case "zt": return 2
        case "zc": return 3
        case "en": return 4
        default: return 50
        }
    }

    private static func keywords(_ movie: TVMovie) -> Set<String> {
        let stem = ((movie.path as NSString).lastPathComponent as NSString).deletingPathExtension
        var tokens = Set<String>()
        var current = ""
        for character in stem.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                if current.count >= 2 { tokens.insert(current) }
                current = ""
            }
        }
        if current.count >= 2 { tokens.insert(current) }
        return tokens
    }

    private static let stopWords: Set<String> = [
        "the", "a", "an", "of", "and", "or", "in", "on", "to", "you", "i", "my", "your",
        "is", "for", "with", "at", "by", "from", "this", "that", "are", "it"
    ]

    private static func titleTokens(_ text: String) -> Set<String> {
        var tokens = Set<String>()
        var current = ""
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                if current.count >= 2 { tokens.insert(current) }
                current = ""
            }
        }
        if current.count >= 2 { tokens.insert(current) }
        return tokens
    }

    private static func compactTitle(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A release-name lookup can resolve to the wrong movie. Require the
    /// returned title to resemble the movie title or the file name before
    /// accepting its subtitles.
    private static func titleMatches(_ name: String, movie: TVMovie) -> Bool {
        let candidateCompact = compactTitle(name)
        let candidateTokens = titleTokens(name).subtracting(stopWords)
        guard candidateCompact.count >= 2 else { return false }
        let names = [
            movie.title,
            movie.seriesTitle ?? "",
            ((movie.path as NSString).lastPathComponent as NSString).deletingPathExtension
        ].filter { !$0.isEmpty }
        for known in names {
            let knownCompact = compactTitle(known)
            if knownCompact.count >= 2
                && (knownCompact.contains(candidateCompact) || candidateCompact.contains(knownCompact)) {
                return true
            }
            let knownTokens = titleTokens(known).subtracting(stopWords)
            if !knownTokens.isEmpty, !candidateTokens.isEmpty {
                let overlap = knownTokens.intersection(candidateTokens).count
                if overlap >= min(2, knownTokens.count) { return true }
            }
        }
        return false
    }
}
