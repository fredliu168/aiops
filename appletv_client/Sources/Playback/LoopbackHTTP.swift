import Foundation
import Network

/// One per playback, listening only on loopback. Never forwards request paths to the NAS.
final class LoopbackHTTP: @unchecked Sendable {
    typealias Handler = @Sendable (NWConnection, URLComponents, Bool, [String]) async throws -> Void
    private var handler: Handler?
    private let listener: NWListener
    private let queue = DispatchQueue(label: "xingxun.movie")
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var closed = false
    private var started = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    deinit { close() }

    func start(handler: @escaping Handler) async throws -> URLComponents {
        guard !beginStart() else { throw URLError(.cannotConnectToHost) }

        self.handler = handler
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
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port.rawValue)
        return components
    }

    func close() {
        let (alreadyClosed, open) = takeConnectionsToClose()
        guard !alreadyClosed else { return }
        listener.cancel()
        for connection in open { connection.cancel() }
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
        if closed || connections.count >= 12 {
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
                await Self.respondError(connection, status: "400 Bad Request")
                return
            }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else {
                await Self.respondError(connection, status: "400 Bad Request")
                return
            }
            let method = String(parts[0])
            let target = String(parts[1])
            guard method == "GET" || method == "HEAD" else {
                await Self.respondError(connection, status: "405 Method Not Allowed")
                return
            }
            guard let components = URLComponents(string: target) else {
                await Self.respondError(connection, status: "400 Bad Request")
                return
            }
            let headers = Array(head.components(separatedBy: "\r\n").dropFirst())
            try await handler?(connection, components, method == "HEAD", headers)
        } catch {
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

    static func respond(_ connection: NWConnection, status: String, contentType: String,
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

    static func respondError(_ connection: NWConnection, status: String) async {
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
