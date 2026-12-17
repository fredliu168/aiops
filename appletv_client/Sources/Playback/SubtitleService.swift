import Foundation

/// Loads the best subtitle for a movie: a cached WebVTT from the NAS, then a
/// sidecar in the movie folder, then a matching subtitle from The Subtitle
/// Database. Online results are normalized to WebVTT and cached back to the NAS.
actor SubtitleService {
    enum Source: String, Sendable {
        case cache, local, online
    }

    struct Loaded: Sendable {
        let cues: [SubtitleCue]
        let source: Source
        let language: String?
    }

    private let server: TVServer
    private let session: URLSession
    private let apiBase: URL

    init(server: TVServer, apiBase: URL = SubtitleOnline.baseURL, session: URLSession? = nil) {
        self.server = server
        self.apiBase = apiBase
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 12
            configuration.timeoutIntervalForResource = 30
            configuration.httpShouldSetCookies = false
            self.session = URLSession(configuration: configuration)
        }
    }

    func load(for movie: TVMovie) async -> Loaded? {
        if let data = try? await server.smallFile(path: SubtitleCache.path(for: movie),
                                                  limit: SubtitleCache.maxBytes) {
            let cues = SubtitleParser.cues(from: data, format: "vtt")
            if !cues.isEmpty {
                return Loaded(cues: cues, source: .cache, language: nil)
            }
        }
        if let local = await loadLocal(for: movie) { return local }
        return await loadOnline(for: movie)
    }

    private func loadLocal(for movie: TVMovie) async -> Loaded? {
        let path = movie.path as NSString
        let directory = path.deletingLastPathComponent
        let stem = (path.lastPathComponent as NSString).deletingPathExtension
        guard !stem.isEmpty else { return nil }
        let entries = await directoryEntries(path: directory)
        let videos = entries.filter {
            $0.kind == "file" && ["mp4", "m4v", "mov", "mkv"].contains(($0.name as NSString).pathExtension.lowercased())
        }
        let singleVideo = videos.count == 1 && videos[0].name == path.lastPathComponent
        var candidates: [(FileEntry, Int)] = []
        for entry in entries where entry.kind == "file" {
            let ext = (entry.name as NSString).pathExtension.lowercased()
            guard ["srt", "ass", "ssa", "vtt"].contains(ext),
                  let score = localScore(name: entry.name, videoStem: stem, singleVideo: singleVideo) else { continue }
            candidates.append((entry, score))
        }
        candidates.sort { $0.1 > $1.1 }
        for (entry, _) in candidates {
            guard !Task.isCancelled else { return nil }
            let filePath = directory.isEmpty ? entry.name : directory + "/" + entry.name
            guard let data = try? await server.smallFile(path: filePath, limit: SubtitleCache.maxBytes) else {
                continue
            }
            let format = (entry.name as NSString).pathExtension.lowercased()
            let cues = SubtitleParser.cues(from: data, format: format)
            if !cues.isEmpty {
                return Loaded(cues: cues, source: .local, language: nil)
            }
        }
        return nil
    }

    private func directoryEntries(path: String) async -> [FileEntry] {
        var entries: [FileEntry] = []
        var after: String?
        var seen = Set<String>()
        for _ in 0..<10 {
            guard !Task.isCancelled else { break }
            guard let page = try? await server.page(path: path.isEmpty ? "." : path, after: after) else { break }
            entries.append(contentsOf: page.entries)
            guard let next = page.next, seen.insert(next).inserted else { break }
            after = next
            if entries.count >= 1000 { break }
        }
        return entries
    }

    private func localScore(name: String, videoStem: String, singleVideo: Bool) -> Int? {
        let base = (name as NSString).deletingPathExtension.lowercased()
        let stem = videoStem.lowercased()
        if base == stem { return 1000 }
        if singleVideo && ["movie", "subtitle", "subtitles", "sub"].contains(base) { return 10 }
        for separator in [".", "_", "-", " "] {
            let prefix = stem + separator
            guard base.hasPrefix(prefix) else { continue }
            let remainder = base.dropFirst(prefix.count)
            let tokens = remainder.split(whereSeparator: {
                $0 == "." || $0 == "_" || $0 == "-" || $0 == " " || $0 == "&"
            }).map(String.init)
            if let score = languageScore(tokens: tokens) { return score }
        }
        return nil
    }

    private func languageScore(tokens: [String]) -> Int? {
        guard !tokens.isEmpty else { return nil }
        let known: Set<String> = [
            "zh", "zho", "chi", "chs", "cht", "zh-cn", "zh-hans", "zh-hant", "zh-tw", "zh-hk",
            "cn", "tw", "hk", "hans", "hant", "gb", "big5", "chinese", "中文", "中字", "简体",
            "繁体", "繁體", "简中", "繁中", "中英", "双語", "双语", "雙語", "中英双字",
            "中英雙字", "ze", "en", "eng", "english", "forced", "sdh", "default"
        ]
        guard tokens.allSatisfy({ known.contains($0) }) else { return nil }
        var score = 100
        if tokens.contains(where: { ["zh", "zho", "chi", "chs", "zh-cn", "zh-hans", "cn",
                                     "中文", "中字", "简体", "简中"].contains($0) }) {
            score += 50
        }
        if tokens.contains(where: { ["ze", "中英", "双语", "雙語", "中英双字", "中英雙字", "gb"].contains($0) }) {
            score += 40
        }
        return score
    }

    private func loadOnline(for movie: TVMovie) async -> Loaded? {
        for url in SubtitleOnline.lookupURLs(for: movie, apiBase: apiBase) {
            guard !Task.isCancelled else { return nil }
            do {
                let data = try await get(url, limit: 4 * 1024 * 1024, accept: "application/json")
                guard let candidate = SubtitleOnline.select(from: data, movie: movie),
                      let download = SubtitleOnline.downloadURL(for: candidate),
                      let format = candidate.format else { continue }
                let bytes = try await get(download, limit: SubtitleCache.maxBytes, accept: "*/*")
                let cues = SubtitleParser.cues(from: bytes, format: format)
                guard !cues.isEmpty else { continue }
                let cached = Data(SubtitleParser.webVTT(from: cues).utf8)
                if cached.count <= SubtitleCache.maxBytes {
                    _ = await server.cacheFile(cached, at: SubtitleCache.path(for: movie),
                                               limit: SubtitleCache.maxBytes)
                }
                return Loaded(cues: cues, source: .online, language: candidate.language)
            } catch {
                if Task.isCancelled || error is CancellationError
                    || (error as? URLError)?.code == .cancelled { return nil }
                continue
            }
        }
        return nil
    }

    private func get(_ url: URL, limit: Int, accept: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count <= limit else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
