import XCTest
import UIKit
@testable import XingxunPad

final class DesktopStateTests: XCTestCase {
    func testDesktopResourcesLoadFromAppBundle() {
        let assets = ["golden-gate-photo", "app_icon", "folder", "file", "config", "image", "archive", "code", "text"]
        for name in assets + DesktopPage.allCases.map(\.image) {
            XCTAssertNotNil(UIImage(named: name + ".png"), "Missing desktop asset \(name)")
        }
    }

    func testRestorePreservesZoomAndCloseClearsIt() {
        var state = DesktopState(.overview)
        state.show(.files)
        state.zoom(.shell)
        state.minimize(.shell)
        XCTAssertEqual(state.front, .files)
        state.show(.shell)
        XCTAssertEqual(state.front, .shell)
        XCTAssertTrue(state.zoomed.contains(.shell))
        XCTAssertEqual(state.windows.count, 3)
        state.minimizeAll()
        XCTAssertNil(state.front)
        state.show(.files)
        XCTAssertEqual(state.front, .files)
        state.close(.shell)
        state.show(.shell)
        XCTAssertFalse(state.zoomed.contains(.shell))
        XCTAssertFalse(state.minimized.contains(.shell))
        XCTAssertEqual(state.windows, [.overview, .files, .shell])
    }

    func testMoveResizeAndKeyboardKeepWindowsOnScreen() {
        let landscape = CGSize(width: 1194, height: 680)
        var layout = WindowPlacement(.overview)
        let original = layout.frame(for: .overview, in: landscape, zoomed: false)
        layout.move(CGPoint(x: -900, y: 4000), size: original.size, in: landscape)
        let moved = layout.frame(for: .overview, in: landscape, zoomed: false)
        XCTAssertEqual(moved.minX, 12)
        XCTAssertEqual(moved.maxY, landscape.height - 12, accuracy: 1)
        layout.resize(CGRect(origin: moved.origin, size: CGSize(width: 600, height: 400)), in: landscape)
        for size in [CGSize(width: 375, height: 280), CGSize(width: 744, height: 1150), landscape] {
            let bounds = CGRect(origin: .zero, size: size)
            XCTAssertTrue(bounds.contains(layout.frame(for: .overview, in: size, zoomed: false)))
            XCTAssertEqual(layout.frame(for: .overview, in: size, zoomed: true), bounds)
        }
        let restored = layout.frame(for: .overview, in: landscape, zoomed: false)
        XCTAssertEqual(restored.size.width, 600, accuracy: 1)
        XCTAssertEqual(restored.size.height, 400, accuracy: 1)
    }
}
