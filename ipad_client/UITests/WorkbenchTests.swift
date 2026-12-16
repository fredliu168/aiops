import XCTest

final class WorkbenchTests: XCTestCase {
    @MainActor
    func testOfflineWorkspace() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        func tap(_ id: String) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing button \(id)")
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
        tap("page.sparkles")
        tap("分析系统盘使用情况")
        tap("assistant.send")
        check("示例回复")
        capture("Assistant")
        tap("page.terminal")
        check("退出码 0")
        XCUIDevice.shared.orientation = .portrait
        if !app.buttons["page.chart.xyaxis.line"].exists { tap("sidebar.toggle") }
        tap("page.chart.xyaxis.line")
        check("网络流量")
        capture("Portrait")
        if !app.buttons["disconnect"].exists { tap("sidebar.toggle") }
        tap("disconnect")
        tap("确认退出")
        XCTAssertTrue(app.buttons["connection.demo"].waitForExistence(timeout: 10))
    }
}
