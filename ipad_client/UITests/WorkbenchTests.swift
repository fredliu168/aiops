import XCTest

final class WorkbenchTests: XCTestCase {
    @MainActor
    func testCertificateExceptionResetsWhenServerChanges() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let address = app.textFields["connection.address"]
        let toggle = app.switches["connection.ignoreCertificate"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        XCTAssertFalse(toggle.isEnabled)
        address.tap()
        address.typeText("https://localhost")
        XCTAssertTrue(toggle.isEnabled)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(app.descendants(matching: .any)["connection.certificateWarning"].firstMatch.exists)
        address.tap()
        address.typeText(":8443")
        XCTAssertEqual(toggle.value as? String, "0")
    }

    @MainActor
    func testOfflineWorkspace() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        func tap(_ id: String) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 18), "Missing button \(id)")
            button.tap()
        }
        func check(_ text: String) {
            XCTAssertTrue(app.staticTexts[text].firstMatch.waitForExistence(timeout: 10), "Missing \(text)")
        }
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        XCTAssertTrue(app.buttons["connection.demo"].waitForExistence(timeout: 15))
        capture("Connect")
        tap("connection.submit")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "HTTPS")).firstMatch.exists)
        tap("connection.demo")
        check("网络流量")
        capture("Overview")
        let light = app.buttons["window.zoom.overview"]
        let windowX = light.frame.minX
        func waitForZoom(_ label: String, position: @escaping (CGFloat) -> Bool) {
            let settled = NSPredicate { _, _ in
                light.label == label && position(light.frame.minX)
            }
            let ready = expectation(for: settled, evaluatedWith: light)
            wait(for: [ready], timeout: 8)
        }
        tap("window.zoom.overview")
        waitForZoom("还原窗口") { $0 < windowX }
        tap("window.zoom.overview")
        waitForZoom("最大化") { abs($0 - windowX) <= 2 }
        tap("page.folder")
        check("README.md")
        tap("files.entry.config")
        tap("files.entry.gateway.json")
        XCTAssertTrue(app.staticTexts["files.text"].waitForExistence(timeout: 10))
        capture("Files")
        tap("page.shippingbox")
        check("gateway")
        capture("Docker")
        tap("gateway 容器操作")
        tap("停止")
        tap("确认停止")
        check("已停止 gateway")
        tap("page.terminal")
        tap("pwd")
        tap("shell.execute")
        check("退出码 0")
        capture("Shell")
        tap("servers.switch")
        tap("添加或管理服务器")
        XCTAssertTrue(app.buttons["connection.demo"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["退出码 0"].exists)
        XCTAssertEqual(app.switches["connection.remember"].firstMatch.value as? String, "0")
        tap("servers.switch")
        tap("离线演示")
        check("退出码 0")
        tap("window.minimize.shell")
        check("gateway")
        tap("page.terminal")
        check("退出码 0")
        tap("page.sparkles")
        tap("分析系统盘使用情况")
        tap("assistant.send")
        check("示例回复")
        capture("Assistant")
        tap("page.terminal")
        check("退出码 0")
        XCUIDevice.shared.orientation = .portrait
        tap("page.chart.xyaxis.line")
        check("网络流量")
        capture("Portrait")
        tap("window.close.overview")
        check("退出码 0")
        tap("disconnect")
        tap("确认退出")
        XCTAssertTrue(app.buttons["connection.demo"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testWindowGesturesAndAppearance() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        let demo = app.buttons["connection.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let title = app.descendants(matching: .any)["window.title.overview"].firstMatch
        let grip = app.descendants(matching: .any)["window.resize.overview"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertTrue(grip.waitForExistence(timeout: 10))
        func drag(_ element: XCUIElement, by vector: CGVector) {
            let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.2, thenDragTo: start.withOffset(vector))
        }
        let original = title.frame.midX
        drag(title, by: CGVector(dx: 60, dy: 0))
        XCTAssertGreaterThan(title.frame.midX, original + 20)
        let corner = grip.frame
        drag(grip, by: CGVector(dx: -110, dy: -90))
        XCTAssertLessThan(grip.frame.midX, corner.midX - 60)
        XCTAssertLessThan(grip.frame.midY, corner.midY - 40)
        app.buttons["desktop.view"].tap()
        app.buttons["深色"].firstMatch.tap()
        app.buttons["page.folder"].tap()
        XCTAssertTrue(app.staticTexts["README.md"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["图标视图"].firstMatch.tap()
        XCTAssertTrue(app.buttons["files.entry.config"].exists)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "DarkFinder"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
