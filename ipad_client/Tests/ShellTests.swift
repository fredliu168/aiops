import CryptoKit
import WebKit
import XCTest
@testable import XingxunPad

final class ShellTests: XCTestCase {
    func testCommandDirectoryAndHistory() async throws {
        var shell = ShellHistory()
        let cd = try await shell.execute("cd /tmp", api: nil)
        shell.append("cd /tmp", result: cd)
        let pwd = try await shell.execute("pwd", api: nil)
        XCTAssertEqual(pwd.stdout, "/tmp")
        for _ in 0..<44 { shell.append("pwd", result: pwd) }
        XCTAssertEqual(shell.entries.count, 40)
        shell.clear()
        XCTAssertTrue(shell.entries.isEmpty)
        XCTAssertEqual(shell.cwd, "/tmp")
        let unknown = try await shell.execute("not-a-sample", api: nil)
        XCTAssertFalse(unknown.stderr.isEmpty)
        XCTAssertNotEqual(unknown.code, 0)
    }

    func testShellTimeoutHasNoExitCode() throws {
        let reply = #"{"cwd":"/tmp","stdout":"first","stderr":"second","timed_out":true,"code":null}"#
        let result = try JSONDecoder().decode(ShellResult.self, from: Data(reply.utf8))
        XCTAssertEqual(result.status, "命令超时")
        XCTAssertEqual(result.stdout, "first")
        XCTAssertEqual(result.stderr, "second")
    }

    func testTerminalWireFormat() throws {
        // Interoperability vectors generated independently using Node's crypto module.
        let key = SymmetricKey(data: Data(0..<32))
        let salt = Data(32..<64)
        var send = TerminalChannel(secret: key, salt: salt, direction: .c2s)
        let hello = TerminalConnection.size(columns: 80, rows: 24, initial: true)
        XCTAssertEqual(try send.seal(hello).base64EncodedString(), "AAAAAAAAAAAAAAAAG3c0z27r8GldayWWMWSs23zUZLzt")
        let command = Data([1]) + Data("enter\r".utf8)
        XCTAssertEqual(try send.seal(command).base64EncodedString(), "AAAAAAAAAAAAAAABWNZ34e9TMekRY91K2dZkjtauFk59+SU=")
        XCTAssertEqual(TerminalConnection.size(columns: 0, rows: 65536), Data([2, 0, 1, 255, 255]))

        var receive = TerminalChannel(secret: key, salt: salt, direction: .s2c)
        let first = try XCTUnwrap(Data(base64Encoded: "AAAAAAAAAAAAAAAAiuxvYpOEd66FY8ysFcsdC4lbTyn6"))
        let second = try XCTUnwrap(Data(base64Encoded: "AAAAAAAAAAAAAAABbK6pGi6fdooa7GOzn7Ztp4Hc/Afu"))
        var tampered = first
        tampered[12] ^= 1
        XCTAssertThrowsError(try receive.open(Data()))
        XCTAssertThrowsError(try receive.open(second))
        XCTAssertThrowsError(try receive.open(tampered))
        XCTAssertEqual(try receive.open(first), Data([1]) + Data("🚀".utf8))
        XCTAssertThrowsError(try receive.open(first))
        XCTAssertEqual(try receive.open(second), Data([2, 0, 0, 0, 2]))
    }

    @MainActor
    func testBundledTerminalRendersSplitUTF8AndLiteralText() async throws {
        let controller = TerminalController()
        let view = controller.makeView()
        view.frame = CGRect(x: 0, y: 0, width: 750, height: 480)
        for _ in 0..<200 where !controller.ready && controller.phase == .connecting {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard controller.ready else {
            return XCTFail("终端资源加载失败，\(controller.phase)")
        }
        let text = #"hello '</script> 星巡"#
        let bytes = Data(text.utf8)
        try await controller.write(bytes.dropLast())
        try await controller.write(bytes.suffix(1))
        let result = try await view.evaluateJavaScript("selectedText()")
        XCTAssertEqual(result as? String, text)
        let initial = controller.columns
        _ = try await view.evaluateJavaScript("pty.style.width = '340px'; fitTerminal(); true")
        for _ in 0..<20 where controller.columns == initial {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertLessThan(controller.columns, initial)
    }
}
