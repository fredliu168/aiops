import XCTest
@testable import XingxunPad

final class ServerSessionsTests: XCTestCase {
    private let first = SavedServer(address: "https://ops.example/team1", name: "生产")
    private let second = SavedServer(address: "https://ops.example/team2", name: "测试")
    private let key1 = String(repeating: "A7", count: 32)
    private let key2 = String(repeating: "B6", count: 32)

    func testSwitchPreservesIndependentDesktopsAndCertificatePolicies() throws {
        var sessions = ServerSessions()
        let api1 = try PadAPI(address: first.address, key: key1, allowInvalidCertificate: true)
        let api2 = try PadAPI(address: second.address, key: key2)
        let one = Workspace(api: api1, initial: nil, name: first.name)
        let two = Workspace(api: api2, initial: nil, name: second.name)
        sessions.open(one)
        sessions.desktop.zoom(.shell)
        sessions.desktop.minimize(.overview)
        sessions.showConnection()
        XCTAssertNil(sessions.current)
        XCTAssertEqual(sessions.desktop.windows, [.connect])
        sessions.open(two)
        XCTAssertEqual(sessions.desktop.windows, [.overview])
        XCTAssertFalse(try XCTUnwrap(sessions.current?.api).allowInvalidCertificate)
        sessions.desktop.show(.assistant)
        sessions.select(one)
        XCTAssertTrue(sessions.current?.api === api1)
        XCTAssertTrue(try XCTUnwrap(sessions.current?.api).allowInvalidCertificate)
        XCTAssertEqual(sessions.desktop.front, .shell)
        XCTAssertTrue(sessions.desktop.zoomed.contains(.shell))
        XCTAssertTrue(sessions.desktop.minimized.contains(.overview))
        sessions.open(Workspace(api: api2, initial: nil, name: "重复"))
        XCTAssertEqual(sessions.items.count, 2)
        XCTAssertEqual(sessions.desktop.front, .assistant)
        sessions.disconnect()
        XCTAssertTrue(sessions.current?.api === api1)
        XCTAssertEqual(sessions.desktop.front, .shell)
        sessions.disconnect()
        XCTAssertTrue(sessions.items.isEmpty)
        XCTAssertEqual(sessions.desktop.front, .connect)
    }

    func testChangingTargetInvalidatesSavedCredentialAndTLSException() {
        var form = ServerForm()
        form.select(first)
        XCTAssertTrue(form.key.isEmpty)
        form.allowInvalidCertificate = true
        form.key = key2
        form.address = second.address
        XCTAssertNil(form.selected)
        XCTAssertFalse(form.remember)
        XCTAssertFalse(form.allowInvalidCertificate)
        XCTAssertTrue(form.key.isEmpty)
        XCTAssertTrue(form.name.isEmpty)
        form.allowInvalidCertificate = true
        form.select(first)
        XCTAssertFalse(form.allowInvalidCertificate)
    }

    func testKeychainReloadUpdateAndRemoveOneServer() async throws {
        let service = "com.xingxun.aiops.pad.tests.\(UUID().uuidString)"
        let store = ServerStore(service: service)
        let a = first, b = second
        addTeardownBlock {
            try await store.remove(a)
            try await store.remove(b)
        }
        try await store.save(first, key: key1)
        try await store.save(second, key: key2)
        let reloaded = ServerStore(service: service)
        let saved = try await reloaded.list()
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.contains(first))
        XCTAssertTrue(saved.contains(second))
        var form = ServerForm()
        form.select(first)
        let savedKey = try await form.credential(from: reloaded)
        XCTAssertEqual(savedKey, key1)
        form.address = second.address
        let cleared = try await form.credential(from: reloaded)
        XCTAssertTrue(cleared.isEmpty)
        let updated = SavedServer(address: first.address, name: "更新")
        try await reloaded.save(updated, key: key2)
        let after = try await store.list()
        XCTAssertEqual(after.count, 2)
        XCTAssertTrue(after.contains(updated))
        let replacement = try await store.key(for: updated)
        XCTAssertEqual(replacement, key2)
        try await store.remove(updated)
        let remaining = try await reloaded.list()
        XCTAssertEqual(remaining, [second])
        let other = try await reloaded.key(for: second)
        XCTAssertEqual(other, key2)
        do {
            _ = try await reloaded.key(for: first)
            XCTFail("A deleted profile must not supply credentials")
        } catch {}
    }
}
