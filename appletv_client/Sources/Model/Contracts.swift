import Foundation

struct FileEntry: Codable, Sendable {
    let name: String
    let kind: String
    var bytes: Int64? = nil
    var modified: Int64? = nil
}

struct FilePage: Codable, Sendable {
    let entries: [FileEntry]
    var next: String? = nil
}

protocol LibrarySource: Sendable {
    func page(path: String, after: String?) async throws -> FilePage
    func smallFile(path: String, limit: Int) async throws -> Data
    func thumbnail(path: String) async throws -> Data
}

protocol MovieStream: Sendable {
    var total: Int64 { get }
    /// Return the next min(4 MiB, total - offset) bytes.
    func read(offset: Int64) async throws -> Data
    /// Optional server transcoding for manual quality selection and decoder fallback.
    var videoSegments: (any VideoSegmentSource)? { get }
    /// Video/audio probe headers from the server, when the stream provides them.
    var mediaInfo: PlaybackMediaInfo? { get }
    /// Throughput of the bytes read for this stream; shared by the system and
    /// local pipelines so the HUD shows the same network meter for both.
    var networkMeter: NetworkMeter? { get }
}

extension MovieStream {
    var videoSegments: (any VideoSegmentSource)? { nil }
    var mediaInfo: PlaybackMediaInfo? { nil }
    var networkMeter: NetworkMeter? { nil }
}

struct VideoStreamInfo: Sendable, Equatable {
    let durationMs: Int
    let width: Int
    let height: Int
    var shortSide: Int { min(width, height) }
}

/// Transcodes one file into independently seekable MPEG-TS segments on the server.
protocol VideoSegmentSource: Sendable {
    var videoInfo: VideoStreamInfo { get }
    func segment(height: Int, index: Int) async throws -> Data
}

struct TVMovie: Identifiable, Hashable, Codable, Sendable {
    let path: String
    var title: String
    var year: Int? = nil
    var genres: [String] = []
    var overview = ""
    var posterPath: String? = nil
    var backdropPath: String? = nil
    var bytes: Int64 = 0
    var modified: Int64 = 0
    var seriesTitle: String? = nil
    var tmdbID: Int? = nil
    var imdbID: String? = nil
    var remotePoster: URL? = nil
    var remoteBackdrop: URL? = nil
    var season: Int?
    var episode: Int?
    var rating: Double?
    var actors: [String]?
    var directors: [String]?
    var collection: String?
    var skips: SkipMarkers?
    var addedAt: Date?
    /// The connection namespace this file was found on. Older cache snapshots
    /// omit it; Library fills it in when they are restored.
    var sourceID: String? = nil
    /// Canonical server origin hash (without the configured movie folder).
    /// Used as the last-resort content key so Mac and Apple TV can match a
    /// movie that has no NFO/TMDB metadata yet.
    var originID: String? = nil
    var id: String { sourceID.map { $0 + "\u{0}" + path } ?? path }
}

struct ScanResult: Sendable {
    var movies: [TVMovie]
    var skippedFolders: Int = 0
}
