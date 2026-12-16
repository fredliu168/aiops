import Foundation

enum MovieGenres {
    private static let aliases: [String: String] = {
        let groups = [
            "动作": ["action", "动作片", "動作"],
            "冒险": ["adventure", "冒险片", "冒險"],
            "动画": ["animation", "anime", "cartoons", "动画片", "动漫", "卡通", "動畫"],
            "喜剧": ["comedy", "喜剧片", "搞笑", "喜劇"],
            "犯罪": ["crime", "犯罪片", "警匪"],
            "纪录片": ["documentary", "documentaries", "纪录", "记录片", "纪实", "紀錄片"],
            "剧情": ["drama", "剧情片", "劇情"],
            "家庭": ["family", "家庭片", "亲子"],
            "儿童": ["kids", "children", "儿童片"],
            "奇幻": ["fantasy", "奇幻片", "魔幻", "玄幻"],
            "历史": ["history", "historical", "历史片", "歷史"],
            "恐怖": ["horror", "恐怖片"],
            "音乐": ["music", "musical", "音乐片", "歌舞", "音樂"],
            "悬疑": ["mystery", "悬疑片", "推理", "懸疑"],
            "爱情": ["romance", "romantic", "爱情片", "言情", "愛情"],
            "科幻": ["sci-fi", "sci fi", "scifi", "science-fiction", "science fiction", "科幻片"],
            "惊悚": ["thriller", "惊悚片", "驚悚"],
            "战争": ["war", "战争片", "戰爭"],
            "西部": ["western", "西部片"],
            "武侠": ["martial arts", "武侠片", "功夫"],
            "传记": ["biography", "biopic", "传记片"],
            "运动": ["sport", "sports", "运动片", "体育"],
            "古装": ["古装片"], "综艺": ["reality", "真人秀"],
            "电视剧": ["tv shows", "tv series", "series", "剧集", "连续剧", "美剧", "日剧", "韩剧", "国产剧"]
        ]
        var lookup = [String: String]()
        for (genre, synonyms) in groups {
            for label in [genre] + synonyms { lookup[label] = genre }
        }
        return lookup
    }()
    private static let prefixes = aliases.keys.sorted { $0.count > $1.count }

    /// NFO and provider labels may contain more specific genres than our built-in list.
    static func normalized(_ labels: [String]) -> [String] {
        parse(labels, keepUnknown: true)
    }

    /// Never turn arbitrary folder names or release tags into categories.
    static func recognized(_ labels: [String]) -> [String] {
        parse(labels, keepUnknown: false)
    }

    private static func parse(_ labels: [String], keepUnknown: Bool) -> [String] {
        var result = [String]()
        var seen = Set<String>()
        for label in labels {
            for part in label.split(whereSeparator: { "/,，、;；|&+·".contains($0) }) {
                let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = text.lowercased().replacingOccurrences(of: "_", with: " ")
                let matches = categories(for: key)
                if matches.isEmpty && keepUnknown && !text.isEmpty && seen.insert(key).inserted {
                    result.append(text)
                }
                for genre in matches where seen.insert(genre).inserted {
                    result.append(genre)
                }
            }
        }
        return result
    }

    // A folder such as “动作冒险电影” or “Sci-Fi Thriller” can represent two categories.
    private static func categories(for key: String) -> [String] {
        if let exact = aliases[key] { return [exact] }
        guard key.utf8.count <= 128 && key.contains(where: { $0.isLetter }) else { return [] }
        var rest = key[...]
        for suffix in [" movies", " films", "电影", "合集"] where rest.hasSuffix(suffix) {
            rest = rest.dropLast(suffix.count)
        }
        var matches = [String]()
        while !rest.isEmpty {
            guard let prefix = prefixes.first(where: { rest.hasPrefix($0) }), let genre = aliases[prefix] else { return [] }
            matches.append(genre)
            rest = rest.dropFirst(prefix.count).drop(while: { " .-".contains($0) })
        }
        return matches
    }
}
