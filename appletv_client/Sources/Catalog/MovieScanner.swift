import Foundation

struct MovieScanner: Sendable {
    let source: any LibrarySource

    func scan(
        root: String,
        onMovie: @Sendable @escaping (TVMovie) async -> Void = { _ in },
        progress: @Sendable @escaping (Int) async -> Void
    ) async throws -> ScanResult {
        let components = root.split(separator: "/").map(String.init).filter { $0 != "." }
        guard !root.hasPrefix("/"), components.allSatisfy(Self.safeName) else { throw ScanError.invalidRoot }
        let start = components.joined(separator: "/")
        var pending = [Folder(path: start, genres: MovieGenres.recognized(components))]
        var result = ScanResult(movies: [])

        // Process one directory at a time. A sidecar can sort onto a later page than its video.
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            var files = Directory(path: folder.path)
            var after: String?
            var cursors = Set<String>()
            do {
                repeat {
                    try Task.checkCancellation()
                    let listing = try await page(path: folder.path.isEmpty ? "." : folder.path, after: after)
                    try Task.checkCancellation()
                    let previous = files.videos.count
                    for file in listing.entries where Self.safeName(file.name) { files.add(file) }
                    if files.videos.count != previous { await progress(result.movies.count + files.videos.count) }
                    after = listing.next
                    if let after, !cursors.insert(after).inserted { throw ScanError.repeatedCursor }
                } while after != nil
            } catch {
                try checkCancellation(error)
                if folder.path == start { throw error }
                // Keep any successfully listed pages and continue with sibling folders.
                result.skippedFolders += 1
            }

            try Task.checkCancellation()
            var show = folder.show
            if let entry = files.sidecars["tvshow.nfo"], let nfo = try await readNFO(entry, in: files) {
                show = Show(metadata: nfo, title: nfo.title, genres: nfo.genres, year: nfo.year,
                            poster: files.image(named: nfo.poster, stems: ["poster", "folder"]),
                            backdrop: files.image(named: nfo.fanart, stems: ["fanart", "backdrop"]))
            }
            for video in files.videos {
                try Task.checkCancellation()
                let movie = try await describe(video, in: files, genres: folder.genres, show: show)
                result.movies.append(movie)
                await onMovie(movie)
            }
            for name in files.folders.reversed() {
                pending.append(Folder(path: files.pathFor(name), genres: folder.genres + MovieGenres.recognized([name]), show: show))
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func page(path: String, after: String?) async throws -> FilePage {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await source.page(path: path, after: after)
            } catch {
                try checkCancellation(error)
                attempt += 1
                guard attempt < 3, Self.retryable(error) else { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    private static func retryable(_ error: Error) -> Bool {
        if let error = error as? ServerError { return error.retryable }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .resourceUnavailable:
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.first != "." &&
            !name.unicodeScalars.contains { $0 == "/" || $0 == "\\" || CharacterSet.controlCharacters.contains($0) }
    }

    private func checkCancellation(_ error: Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func readNFO(_ entry: FileEntry, in files: Directory) async throws -> MovieNFO? {
        guard (entry.bytes ?? 0) <= MovieNFO.byteLimit else { return nil }
        do {
            let data = try await source.smallFile(path: files.pathFor(entry.name), limit: MovieNFO.byteLimit)
            try Task.checkCancellation()
            return MovieNFO.parse(data)
        } catch {
            try checkCancellation(error)
            return nil
        }
    }

    private func describe(_ video: FileEntry, in files: Directory, genres: [String], show: Show?) async throws -> TVMovie {
        let stem = String(video.name.dropLast(4))
        let key = stem.lowercased()
        let name = MovieName(stem: stem, directory: files.path)
        let directoryName = files.path.split(separator: "/").last?.lowercased() ?? ""
        var nfo: MovieNFO?
        let fallback = files.videos.count == 1 ? files.sidecars["movie.nfo"] ?? files.sidecars[directoryName + ".nfo"] : nil
        if let entry = files.sidecars[key + ".nfo"] ?? fallback {
            nfo = try await readNFO(entry, in: files)
        }
        var movie = TVMovie(path: files.pathFor(video.name), title: nfo?.title ?? name.title)
        movie.year = nfo?.year ?? name.year ?? show?.year
        movie.genres = MovieGenres.normalized((nfo?.genres ?? []) + (show?.genres ?? []) + genres + name.genres)
        movie.overview = nfo?.plot ?? nfo?.outline ?? ""
        movie.rating = [nfo?.rating, show?.metadata.rating].compactMap { $0 }.first { $0 > 0 && $0 <= 10 }
        movie.actors = [nfo?.actors, show?.metadata.actors].compactMap { $0 }.first { !$0.isEmpty }
        movie.directors = [nfo?.directors, show?.metadata.directors].compactMap { $0 }.first { !$0.isEmpty }
        movie.collection = nfo?.collection
        if let markers = nfo?.skips, markers != SkipMarkers() { movie.skips = markers }
        movie.bytes = video.bytes ?? 0
        movie.modified = video.modified ?? 0
        movie.seriesTitle = nfo?.showTitle ?? show?.title ?? name.series
        if movie.seriesTitle != nil && !movie.genres.contains("电视剧") { movie.genres.append("电视剧") }
        if let episode = nfo?.episode ?? name.episode {
            let season = nfo?.season ?? name.season ?? 1
            movie.episode = episode
            movie.season = season
            let code = String(format: "S%02dE%02d", season, episode)
            let caption = nfo?.title ?? name.episodeTitle
            movie.title = [movie.seriesTitle ?? "", code, caption].filter { !$0.isEmpty }.joined(separator: " ")
        }
        let posters = [key + "-poster", key + ".poster", key, "poster", "folder", "cover"]
        let backgrounds = [key + "-fanart", key + ".fanart", key + "-backdrop", "fanart", "backdrop"]
        movie.posterPath = files.image(named: nfo?.poster, stems: posters) ?? show?.poster
        movie.backdropPath = files.image(named: nfo?.fanart, stems: backgrounds) ?? show?.backdrop
        return movie
    }
}

private struct Show {
    let metadata: MovieNFO
    let title: String?
    let genres: [String]
    let year: Int?
    let poster: String?
    let backdrop: String?
}

private struct Folder {
    let path: String
    let genres: [String]
    var show: Show?
}

private struct Directory {
    static let images = ["jpg", "jpeg", "png", "webp", "heic", "avif"]
    let path: String
    var folders = [String]()
    var videos = [FileEntry]()
    var sidecars = [String: FileEntry]()
    var seen = Set<String>()

    func pathFor(_ name: String) -> String { path.isEmpty ? name : path + "/" + name }

    mutating func add(_ entry: FileEntry) {
        guard seen.insert(entry.name).inserted else { return }
        if entry.kind == "dir" { folders.append(entry.name); return }
        guard entry.kind == "file", let dot = entry.name.lastIndex(of: ".") else { return }
        let ext = entry.name[entry.name.index(after: dot)...].lowercased()
        if ["mp4", "m4v", "mov", "mkv"].contains(ext) {
            videos.append(entry)
        } else if ext == "nfo" || Self.images.contains(ext) {
            sidecars[entry.name.lowercased()] = entry
        }
    }

    // Only resolve exact names enumerated by the server, even when NFO contains a path or URL.
    func image(named: String?, stems: [String]) -> String? {
        guard !sidecars.isEmpty else { return nil }
        if let named, let image = sidecars[named.lowercased()], !image.name.lowercased().hasSuffix(".nfo") {
            return pathFor(image.name)
        }
        for stem in stems {
            for ext in Self.images {
                if let image = sidecars[stem + "." + ext] { return pathFor(image.name) }
            }
        }
        return nil
    }
}

private enum ScanError: LocalizedError {
    case invalidRoot, repeatedCursor

    var errorDescription: String? {
        switch self {
        case .invalidRoot: return "请选择工作区内的相对目录。"
        case .repeatedCursor: return "目录分页游标重复，请重新扫描。"
        }
    }
}
