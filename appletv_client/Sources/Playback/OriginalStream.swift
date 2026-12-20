import Foundation
import Network

/// Implements a single HTTP byte range. Keep all arithmetic 64-bit, including
/// suffix requests for the index at the end of a multi-gigabyte Matroska file.
struct MovieRange {
    let bytes: Range<Int64>
    let partial: Bool

    init?(headers: [String], total: Int64) {
        guard total > 0 else { return nil }
        let ranges = headers.compactMap { line -> String? in
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, pair[0].lowercased() == "range" else { return nil }
            return pair[1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        partial = !ranges.isEmpty
        guard let range = ranges.first else { bytes = 0..<total; return }
        guard ranges.count == 1, range.hasPrefix("bytes=") else { return nil }
        let pair = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard pair.count == 2, pair.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if pair[0].isEmpty {
            guard let length = Int64(pair[1]), length > 0 else { return nil }
            bytes = max(0, total - length)..<total
        } else {
            guard let start = Int64(pair[0]), start < total else { return nil }
            if pair[1].isEmpty { bytes = start..<total; return }
            guard let last = Int64(pair[1]), last >= start else { return nil }
            bytes = start..<(min(last, total - 1) + 1)
        }
    }
}

/// A private URL lets libVLC seek without ever receiving the NAS address, path or credentials.
final class OriginalStream: Sendable {
    private let http: LoopbackHTTP
    private let cache: MovieByteCache
    private let total: Int64
    private let path: String

    init(stream: any MovieStream, container: String) throws {
        guard ["mkv", "mp4", "mov", "m4v"].contains(container), stream.total > 0 else {
            throw TVMessage("无法读取原画文件。")
        }
        http = try LoopbackHTTP()
        cache = MovieByteCache(stream: stream)
        total = stream.total
        path = "/\(UUID().uuidString).\(container)"
    }

    func start() async throws -> URL {
        var url = try await http.start { [cache, total, path] connection, target, head, headers in
            guard target.path == path else {
                await LoopbackHTTP.respondError(connection, status: "404 Not Found")
                return
            }
            guard let request = MovieRange(headers: headers, total: total) else {
                try await connection.write(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            let range = request.bytes
            var response = request.partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            if request.partial {
                response += "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)\r\n"
            }
            let type = path.hasSuffix(".mkv") ? "video/x-matroska" : (path.hasSuffix(".mov") ? "video/quicktime" : "video/mp4")
            response += "Content-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(range.count)\r\n"
            response += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            try await connection.write(Data(response.utf8))
            guard !head else { return }

            // Only read one block ahead. When VLC seeks, drop the old range's cache reader.
            let transfer = Task {
                var chunk = try await cache.read(range)
                var offset = range.lowerBound + Int64(chunk.count)
                while offset < range.upperBound {
                    let next = offset..<range.upperBound
                    async let ahead = cache.read(next)
                    try await connection.write(chunk)
                    chunk = try await ahead
                    offset += Int64(chunk.count)
                }
                try await connection.write(chunk)
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                transfer.cancel()
            }
            try await transfer.value
        }
        url.path = path
        guard let result = url.url else { throw URLError(.badURL) }
        return result
    }

    func close() {
        http.close()
        Task { [cache] in await cache.cancel() }
    }

    deinit { close() }
}

private extension NWConnection {
    func write(_ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            send(content: bytes, completion: .contentProcessed { error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume() }
            })
        }
    }
}
