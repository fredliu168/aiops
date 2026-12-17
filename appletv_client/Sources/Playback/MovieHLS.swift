import Foundation
import Network

/// Serves one transcoded movie to AVPlayer as a local VOD HLS stream. AVPlayer
/// rejects MPEG-TS segments loaded through a custom URL scheme, so the playlist
/// and its segments are exposed on loopback HTTP. The server key and transfer
/// token never leave the app.
final class MovieHLSServer: @unchecked Sendable {
    static let segmentSeconds = 4
    static let maxDurationMs = 7 * 24 * 3600 * 1000
    static let preferredMaxHeight = 480
    private static let allowedHeights = [240, 360, 480, 720, 1080, 1440]

    private let listener: NWListener
    private let queue = DispatchQueue(label: "xingxun.hls")
    private let durationMs: Int
    private let height: Int
    private let segmentCount: Int
    private let cache: HLSSegmentCache
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var closed = false
    private var started = false

    /// Heights the server can transcode for a source of this size, best first.
    static func availableHeights(shortSide: Int) -> [Int] {
        allowedHeights.filter { $0 <= max(shortSide, 240) }.sorted(by: >)
    }

    /// Keep the default within what a small NAS can transcode comfortably.
    static func preferredHeight(shortSide: Int) -> Int {
        let heights = availableHeights(shortSide: shortSide)
        return heights.first { $0 <= preferredMaxHeight } ?? heights.last ?? 240
    }

    init(segments: any VideoSegmentSource, height requestedHeight: Int? = nil) throws {
        let info = segments.videoInfo
        guard info.durationMs > 0, info.durationMs <= Self.maxDurationMs,
              info.width > 0, info.height > 0 else {
            throw TVMessage("无法读取 MKV 播放信息。请确认服务端已安装 FFmpeg 和 ffprobe，并升级到支持视频转码的版本。")
        }
        let heights = Self.availableHeights(shortSide: info.shortSide)
        let selected = requestedHeight.flatMap { heights.contains($0) ? $0 : nil }
            ?? Self.preferredHeight(shortSide: info.shortSide)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters, on: .any)
        durationMs = info.durationMs
        height = selected
        segmentCount = (info.durationMs + Self.segmentSeconds * 1000 - 1) / (Self.segmentSeconds * 1000)
        cache = HLSSegmentCache(source: segments, height: height)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    deinit { close() }

    func start(startMs: Int?) async throws -> URL {
        guard !beginStart() else { throw URLError(.cannotConnectToHost) }

        let port = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<NWEndpoint.Port, Error>) in
            let ready = ReadyGate(continuation)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = self?.listener.port {
                        ready.resume(.success(port))
                    } else {
                        ready.resume(.failure(URLError(.cannotConnectToHost)))
                    }
                case .failed(let error):
                    ready.resume(.failure(error))
                case .cancelled:
                    ready.resume(.failure(CancellationError()))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        let start = startMs.flatMap { $0 > 0 && $0 < durationMs ? $0 : nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port.rawValue)
        components.path = "/index.m3u8"
        if let start { components.queryItems = [URLQueryItem(name: "start", value: String(start))] }
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }

    func close() {
        let (alreadyClosed, open) = takeConnectionsToClose()
        guard !alreadyClosed else { return }
        listener.cancel()
        for connection in open { connection.cancel() }
        let cache = cache
        Task { await cache.cancel() }
    }

    private func beginStart() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let unavailable = started || closed
        started = true
        return unavailable
    }

    private func takeConnectionsToClose() -> (alreadyClosed: Bool, open: [NWConnection]) {
        lock.lock()
        defer { lock.unlock() }
        if closed { return (true, []) }
        closed = true
        let open = Array(connections.values)
        connections.removeAll()
        return (false, open)
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        if closed {
            lock.unlock()
            connection.cancel()
            return
        }
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.remove(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        Task { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.serve(connection)
            self.remove(connection)
            connection.cancel()
        }
    }

    private func remove(_ connection: NWConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    private func serve(_ connection: NWConnection) async {
        do {
            let request = try await readRequest(connection)
            guard !isClosed else { return }
            guard let end = request.range(of: Data("\r\n\r\n".utf8))?.lowerBound,
                  let head = String(data: request[..<end], encoding: .utf8),
                  let line = head.components(separatedBy: "\r\n").first else {
                await respondError(connection, status: "400 Bad Request")
                return
            }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else {
                await respondError(connection, status: "400 Bad Request")
                return
            }
            let method = String(parts[0])
            let target = String(parts[1])
            guard method == "GET" || method == "HEAD" else {
                await respondError(connection, status: "405 Method Not Allowed")
                return
            }
            guard let components = URLComponents(string: target) else {
                await respondError(connection, status: "400 Bad Request")
                return
            }
            let path = components.path
            let isHead = method == "HEAD"
            if path == "/index.m3u8" {
                let start = components.queryItems?.first { $0.name == "start" }?.value.flatMap { Int($0) }
                await respond(connection, status: "200 OK", contentType: "application/vnd.apple.mpegurl",
                              body: playlist(startMs: start), isHead: isHead)
            } else if path.hasPrefix("/seg/") && path.hasSuffix(".ts") {
                guard let index = Int(path.dropFirst(5).dropLast(3)),
                      index >= 0, index < segmentCount else {
                    await respondError(connection, status: "404 Not Found")
                    return
                }
                do {
                    let body = try await cache.get(index)
                    guard !isClosed else { return }
                    await respond(connection, status: "200 OK", contentType: "video/mp2t", body: body, isHead: isHead)
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .timedOut {
                    await respondError(connection, status: "504 Gateway Timeout")
                } catch {
                    await respondError(connection, status: "502 Bad Gateway")
                }
            } else {
                await respondError(connection, status: "404 Not Found")
            }
        } catch {
            // The player can close a probe or segment connection at any time.
            connection.cancel()
        }
    }

    private func readRequest(_ connection: NWConnection) async throws -> Data {
        var data = Data()
        let terminator = Data("\r\n\r\n".utf8)
        while true {
            let chunk = try await receive(connection, maximumLength: 8192)
            guard !chunk.isEmpty else { throw URLError(.networkConnectionLost) }
            data.append(chunk)
            if data.range(of: terminator) != nil { return data }
            if data.count > 16 * 1024 { throw URLError(.badServerResponse) }
        }
    }

    private func receive(_ connection: NWConnection, maximumLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) {
                data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data ?? Data())
                }
            }
        }
    }

    private func playlist(startMs: Int?) -> Data {
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-TARGETDURATION:\(Self.segmentSeconds)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
        ]
        if let startMs, startMs > 0, startMs < durationMs {
            lines.append("#EXT-X-START:TIME-OFFSET=\(String(format: "%.3f", Double(startMs) / 1000)),PRECISE=YES")
        }
        for index in 0..<segmentCount {
            let remaining = durationMs - index * Self.segmentSeconds * 1000
            let length = min(Self.segmentSeconds * 1000, remaining)
            lines.append("#EXTINF:\(String(format: "%.3f", Double(length) / 1000)),")
            lines.append("seg/\(index).ts")
        }
        lines.append("#EXT-X-ENDLIST")
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private func respond(_ connection: NWConnection, status: String, contentType: String,
                         body: Data, isHead: Bool) async {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if !isHead { payload.append(body) }
        await withCheckedContinuation { continuation in
            connection.send(content: payload, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
        connection.cancel()
    }

    private func respondError(_ connection: NWConnection, status: String) async {
        await respond(connection, status: status, contentType: "text/plain; charset=utf-8",
                      body: Data(), isHead: false)
    }
}

private final class ReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NWEndpoint.Port, Error>?

    init(_ continuation: CheckedContinuation<NWEndpoint.Port, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<NWEndpoint.Port, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        switch result {
        case .success(let port): continuation?.resume(returning: port)
        case .failure(let error): continuation?.resume(throwing: error)
        }
    }
}

private actor HLSSegmentCache {
    private struct Entry {
        let id = UUID()
        let task: Task<Data, Error>
    }

    private let source: any VideoSegmentSource
    private let height: Int
    private let capacity = 6
    private var entries: [Int: Entry] = [:]
    private var order: [Int] = []
    private var closed = false

    init(source: any VideoSegmentSource, height: Int) {
        self.source = source
        self.height = height
    }

    func cancel() {
        closed = true
        for entry in entries.values { entry.task.cancel() }
        entries.removeAll()
        order.removeAll()
    }

    func get(_ index: Int) async throws -> Data {
        if closed { throw CancellationError() }
        if let entry = entries[index] {
            return try await entry.task.value
        }
        let source = source
        let height = height
        let task = Task<Data, Error> {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask { try await source.segment(height: height, index: index) }
                group.addTask {
                    try await Task.sleep(for: .seconds(35))
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                guard let data = try await group.next() else { throw URLError(.unknown) }
                return data
            }
        }
        let entry = Entry(task: task)
        entries[index] = entry
        order.append(index)
        if order.count > capacity {
            entries.removeValue(forKey: order.removeFirst())
        }
        do {
            let data = try await task.value
            guard !data.isEmpty, data.count <= 12 * 1024 * 1024 else {
                throw URLError(.badServerResponse)
            }
            return data
        } catch {
            if entries[index]?.id == entry.id {
                entries.removeValue(forKey: index)
                order.removeAll { $0 == index }
            }
            throw error
        }
    }
}
