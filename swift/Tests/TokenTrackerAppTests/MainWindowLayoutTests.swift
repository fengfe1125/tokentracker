import AppKit
import SwiftUI
import XCTest
@testable import TokenTrackerApp

@MainActor
final class MainWindowLayoutTests: XCTestCase {
    func testSequoiaCoalescesRepeatedRequestsButDeliversTheLastUpdate() async throws {
        _ = NSApplication.shared
        let size = NSSize(width: 1080, height: 720)
        let controller = MainWindowController.contentController(
            rootView: Text("TokenTracker"), size: size, macOSMajorVersion: 15
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(size)
        window.layoutIfNeeded()
        let host = try XCTUnwrap(controller.view as? NSHostingView<Text>)
        XCTAssertTrue(window.contentView === host)
        XCTAssertTrue(host.window === window)
        XCTAssertEqual(host.sizingOptions, [.minSize])
        XCTAssertEqual(host.sceneBridgingOptions, [.toolbars])
        await nextMainQueueTurn()

        // 模拟 AppKit 清除标记后，SwiftUI 在同一轮显示周期又要求更新约束。
        window.updateConstraintsIfNeeded()
        var synchronousUpdates = 0
        for _ in 0..<420 {
            host.needsUpdateConstraints = true
            if host.needsUpdateConstraints {
                synchronousUpdates += 1
                window.updateConstraintsIfNeeded()
            }
        }
        XCTAssertGreaterThan(synchronousUpdates, 1)
        XCTAssertLessThan(synchronousUpdates, 32)
        XCTAssertFalse(host.needsUpdateConstraints)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                XCTAssertTrue(host.needsUpdateConstraints)
                window.updateConstraintsIfNeeded()
                continuation.resume()
            }
        }
        await nextMainQueueTurn()
        XCTAssertFalse(host.needsUpdateConstraints)
        window.orderOut(nil)
    }

    func testOtherSystemsKeepNativeHostingController() {
        _ = NSApplication.shared
        for version in [14, 26, 27] {
            let controller = MainWindowController.contentController(
                rootView: Text("TokenTracker"), size: NSSize(width: 820, height: 520),
                macOSMajorVersion: version
            )
            XCTAssertTrue(controller is NSHostingController<Text>)
        }
    }

    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
