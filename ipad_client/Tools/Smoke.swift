import Foundation

@main
enum Smoke {
    @MainActor static func main() async throws {
        let work = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let key = try String(contentsOf: work.appending(path: "key"), encoding: .utf8)
        let tls = ProcessInfo.processInfo.environment["TEST_HTTPS_URL"]
        let address = tls ?? CommandLine.arguments[1]
        func checkStrictTrust() async throws {
            let strict = try PadAPI(address: address, key: key)
            defer { strict.close() }
            do {
                try await strict.execute(["op": "page", "path": "."])
                fatalError("Default session accepted a self-signed certificate")
            } catch let error as URLError where [.serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                                                   .secureConnectionFailed].contains(error.code) {}
        }
        if tls != nil { try await checkStrictTrust() }
        let api = try PadAPI(address: address, key: key, allowInvalidCertificate: tls != nil)
        defer { api.close() }

        let wrong = try PadAPI(address: address, key: String(repeating: "0", count: 64),
                               allowInvalidCertificate: tls != nil)
        do {
            try await wrong.execute(["op": "page", "path": "."])
            fatalError("Invalid key was accepted")
        } catch PadError.authentication {}
        wrong.close()

        struct Output: Decodable { let stdout: String }
        let output = try await api.call(["op": "shell", "command": "printf ipad"], as: Output.self)
        precondition(output.stdout == "ipad")
        let containers = try await api.call(["op": "docker", "action": "containers"], as: [[String: String]].self)
        precondition(containers.first?["Names"] == "pad-sample")

        let file = work.appending(path: "跨块校验.dat")
        let data = Data(repeating: 0xe7, count: WorkspaceFiles.block + 37)
        try data.write(to: file)
        let files = WorkspaceFiles(api: api)
        try await files.upload(file, to: []) { _, _ in }
        let page = try await files.page(in: [], after: nil)
        guard let entry = page.entries.first, entry.name == file.lastPathComponent else { fatalError("Missing upload") }
        let download = try await files.download(entry, in: []) { _, _ in }
        let downloaded = try Data(contentsOf: download.url)
        precondition(downloaded == data)

        let (input, sender) = AsyncStream<Data>.makeStream()
        var transcript = Data()
        _ = try await TerminalConnection.run(
            api: api, columns: 80, rows: 24, input: input,
            connected: {
                sender.yield(TerminalConnection.size(columns: 110, rows: 37))
                sender.yield(Data([1]) + Data("printf 'PAD:%s:' ok; stty size; exit 0\r".utf8))
            },
            output: { transcript.append($0) }
        )
        precondition(String(decoding: transcript, as: UTF8.self).contains("PAD:ok:37 110"))

        try await api.execute(["op": "playground_save_config", "endpoint": "https://example.invalid/v1",
                               "key": "test", "model": "sample", "models": ["sample"]])
        var events = [String]()
        let reply = try await api.diagnose([ChatTurn(role: .user, text: "检查主机")]) { events.append($0.type) }
        precondition(reply == "诊断完成" && events == ["begin", "tool", "delta"])
        if tls != nil {
            api.close()
            try await checkStrictTrust()
            print("Passed self-signed HTTPS and WSS, strict trust before and after disconnection.")
        }
        print("Passed encrypted API, file transfer, Docker fixture, shell, PTY and diagnostic stream checks.")
    }
}
