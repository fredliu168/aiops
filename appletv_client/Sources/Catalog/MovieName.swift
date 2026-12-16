import Foundation

struct MovieName {
    var title: String
    var year: Int?
    var genres = [String]()
    var series: String?
    var episodeTitle = ""
    var season: Int?
    var episode: Int?

    private static let tags = try! NSRegularExpression(pattern: #"[\[【(（]([^\]】)）]+)[\]】)）]"#)
    private static let release = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[\s._\-\[【(（])(?:2160[pi]|1080[pi]|720[pi]|480[pi]|[48]K|UHD|HDR10?\+?|HDR|Dolby[ .-]?Vision|Blu[ .-]?ray|BDRip|BRRip|DVDRip|WEB[ .-]?(?:DL|Rip)|HDTV|[hx]\.?26[45]|HEVC|AVC|AV1|Remux|AAC|DTS|Atmos|中英双字|中文字幕|国语中字)(?![a-z0-9]).*$"#
    )
    private static let date = try! NSRegularExpression(pattern: #"(?<!\d)(18[89]\d|19\d{2}|20\d{2})(?!\d)"#)
    private static let latestYear = Calendar(identifier: .gregorian).component(.year, from: Date()) + 1
    private static let episodePattern = try! NSRegularExpression(
        pattern: #"(?i)[\[【(（]?(?:(?:(?:S|第)(\d{1,3})季?[ ._-]*)?(?:(?<![a-z])EP?|第)(\d{1,4})(?:集|话)?(?![a-z\d季])|(?<!\d)(\d{1,2})x(\d{1,3})(?!\d))[\]】)）]?"#
    )
    private static let seasonPattern = try! NSRegularExpression(pattern: #"(?i)^(?:season[ ._-]*|S|第)(\d{1,3})季?$"#)

    init(stem: String, directory: String) {
        var text = stem
        let components = directory.split(separator: "/").map(String.init)
        let parent = components.last ?? ""
        let folderSeason = Self.seasonPattern.match(parent).flatMap { Int($0[1]) }
        let defaultSeries = folderSeason == nil ? parent : components.dropLast().last ?? ""

        // Remove known genre tags without losing a title or a parenthesized release year.
        for match in Self.tags.matches(in: stem, range: NSRange(stem.startIndex..., in: stem)).reversed() {
            guard let range = Range(match.range, in: stem), let label = Range(match.range(at: 1), in: stem) else { continue }
            let value = String(stem[label])
            let recognized = MovieGenres.recognized([value])
            if !recognized.isEmpty || Self.release.match(value) != nil {
                genres.insert(contentsOf: recognized, at: 0)
                text.replaceSubrange(range, with: " ")
            }
        }
        text = Self.release.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        // Prefixes such as “科幻_片名” and “Action - Title” are common in manually sorted libraries.
        for delimiter in [" - ", "_"] {
            guard let separator = text.range(of: delimiter) else { continue }
            let values = MovieGenres.recognized([String(text[..<separator.lowerBound])])
            if !values.isEmpty {
                genres += values
                text = String(text[separator.upperBound...])
            }
        }
        if let folderSeason, text.count <= 3, let number = Int(text), number >= 0 {
            season = folderSeason
            episode = number
            text = ""
        } else if let match = Self.episodePattern.match(text) {
            season = Int(match[1]) ?? Int(match[3]) ?? folderSeason ?? 1
            episode = Int(match[2]) ?? Int(match[4])
            if let range = text.range(of: match[0]) {
                episodeTitle = Self.clean(String(text[range.upperBound...]))
                text = String(text[..<range.lowerBound])
            }
        }
        if let match = Self.date.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
           let range = Range(match.range, in: text), let number = Int(text[range]),
           number <= Self.latestYear,
           !Self.clean(String(text[..<range.lowerBound])).isEmpty {
            year = number
            let suffix = Self.clean(String(text[range.upperBound...]))
            let values = MovieGenres.recognized([suffix])
            if values.isEmpty {
                text.replaceSubrange(range, with: " ")
            } else {
                genres += values
                text = String(text[..<range.lowerBound])
            }
        }
        let cleaned = Self.clean(text)
        title = cleaned.isEmpty ? stem : cleaned
        if episode != nil {
            let seriesName = cleaned.isEmpty ? Self.clean(defaultSeries) : cleaned
            if !seriesName.isEmpty { series = seriesName }
        }
    }

    private static func clean(_ text: String) -> String {
        let result = text.replacingOccurrences(of: #"[\[【(（]\s*[\]】)）]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[._\s]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        if let first = result.first, let last = result.last, "[【(（".contains(first) && "]】)）".contains(last) {
            return String(result.dropFirst().dropLast())
        }
        return result
    }
}

private extension NSRegularExpression {
    func match(_ text: String) -> [String]? {
        guard let match = firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}
