import CryptoKit
import Foundation

enum TerminalFailure: LocalizedError {
    case invalidFrame, interrupted, renderer, busy
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidFrame: "终端数据校验失败"
        case .interrupted: "终端连接中断，请检查网络和 WebSocket 配置"
        case .renderer: "终端显示组件载入失败"
        case .busy: "输入过快，终端已断开，以免执行不完整的命令"
        case .server(let message): message
        }
    }
}

// Each direction uses a separate key and strictly increasing 96-bit nonce.
struct TerminalChannel {
    enum Direction: String { case c2s, s2c }

    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(secret: SymmetricKey, salt: Data, direction: Direction) {
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: secret, salt: salt,
            info: Data("api-ssh/v1/term/\(direction.rawValue)".utf8),
            outputByteCount: 32
        )
    }

    private var nonce: Data {
        Data(repeating: 0, count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) }
    }

    mutating func seal(_ data: Data) throws -> Data {
        let box = try AES.GCM.seal(data, using: key, nonce: AES.GCM.Nonce(data: nonce))
        guard let frame = box.combined else { throw TerminalFailure.invalidFrame }
        counter += 1
        return frame
    }

    mutating func open(_ frame: Data) throws -> Data {
        guard frame.count >= 29, frame.starts(with: nonce),
              let box = try? AES.GCM.SealedBox(combined: frame),
              let plain = try? AES.GCM.open(box, using: key)
        else { throw TerminalFailure.invalidFrame }
        counter += 1
        return plain
    }
}

enum TerminalConnection {
    private struct Ticket: Decodable {
        let session: String
        let salt: String
    }

    static func size(columns: Int, rows: Int, initial: Bool = false) -> Data {
        var frame = Data([initial ? 0 : 2])
        for value in [columns, rows] {
            withUnsafeBytes(of: UInt16(clamping: max(value, 1)).bigEndian) {
                frame.append(contentsOf: $0)
            }
        }
        return frame
    }

    static func run(
        api: PadAPI, columns: Int, rows: Int, input: AsyncStream<Data>,
        connected: @MainActor () -> Void,
        output: @MainActor (Data) async throws -> Void
    ) async throws -> Int32? {
        let ticket = try await api.call(["op": "terminal"], as: Ticket.self)
        try Task.checkCancellation()
        let salt = try PadAPI.decodeKey(ticket.salt)
        let socket = try api.webSocket(path: "/v1/term", queryItems: [
            URLQueryItem(name: "s", value: ticket.session)
        ])
        socket.maximumMessageSize = 64 * 1024

        return try await withTaskCancellationHandler {
            socket.resume()
            defer { socket.cancel(with: .normalClosure, reason: nil) }
            var incoming = TerminalChannel(secret: api.secret, salt: salt, direction: .s2c)
            var outgoing = TerminalChannel(secret: api.secret, salt: salt, direction: .c2s)
            do {
                try await socket.send(.data(outgoing.seal(size(columns: columns, rows: rows, initial: true))))
                try Task.checkCancellation()
                await connected()

                // Serialize resize events and keyboard input in the same order as the nonces.
                let writer = Task {
                    do {
                        for await message in input {
                            try Task.checkCancellation()
                            try await socket.send(.data(outgoing.seal(message)))
                        }
                    } catch { socket.cancel() }
                }
                let keepAlive = Task {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(25))
                        socket.sendPing { error in
                            if error != nil { socket.cancel() }
                        }
                    }
                }
                defer {
                    writer.cancel()
                    keepAlive.cancel()
                }

                while true {
                    guard case .data(let frame) = try await socket.receive() else {
                        throw TerminalFailure.invalidFrame
                    }
                    let message = try incoming.open(frame)
                    switch message.first {
                    case 1:
                        // xterm handles UTF-8 characters split across multiple PTY reads.
                        try await output(message.dropFirst())
                    case 2 where message.count == 5:
                        let code = message.dropFirst().reduce(Int32(0)) { ($0 << 8) | Int32($1) }
                        return code == -1 ? nil : code
                    case 3:
                        throw TerminalFailure.server(String(decoding: message.dropFirst(), as: UTF8.self))
                    default:
                        throw TerminalFailure.invalidFrame
                    }
                }
            } catch let failure as TerminalFailure {
                throw failure
            } catch {
                // WebSocket errors may include the one-time ticket in the failing URL.
                try Task.checkCancellation()
                throw TerminalFailure.interrupted
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}
