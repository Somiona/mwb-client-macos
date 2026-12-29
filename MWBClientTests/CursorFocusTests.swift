import AppKit
import XCTest

@testable import MWBClient

@MainActor
final class CursorFocusTests: XCTestCase {
    private var owner = "Editor"
    private var requests = 0
    private var restored: [String] = []
    private lazy var focus = CursorFocus<String>(
        frontmost: { [unowned self] in owner },
        isActive: { [unowned self] in owner == "MWB" },
        activate: { [unowned self] in requests += 1 },
        restore: { [unowned self] app in restored.append(app) })

    private func requestActivation() async throws {
        focus.begin()
        for _ in 0..<100 where requests == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(requests, 1)
    }

    func testOnlyTheParkingPanelCanBecomeKeyAndMain() async {
        let parking = CursorPanel(view: CursorView(), acceptsFocus: true)
        let drop = CursorPanel(view: CursorView(), side: 64)
        XCTAssertTrue(parking.canBecomeKey && parking.canBecomeMain)
        XCTAssertFalse(parking.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(drop.canBecomeKey || drop.canBecomeMain)
        XCTAssertTrue(drop.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(parking.isVisible || drop.isVisible)
    }

    func testDropPanelResizesItsContentAndKeepsTheSameDestination() async {
        let view = CursorView()
        let panel = CursorPanel(view: view, side: Desktop.fileDropSide)
        defer { panel.orderOut(nil) }
        // Keep the nonactivating panel outside the user's displays.
        let x = Desktop.current().bounds.minX - 2048
        let strip = CGRect(x: x, y: 100, width: 64, height: 880)
        panel.park(in: strip, hide: false)
        XCTAssertEqual(panel.frame.size, strip.size)
        XCTAssertEqual(view.bounds.size, strip.size)
        XCTAssertFalse(view.hidesPointer)
        let anchor = CGPoint(x: strip.maxX - 8, y: strip.maxY - 60)
        panel.park(at: anchor, hide: true)
        XCTAssertTrue(panel.contentView === view)
        XCTAssertEqual(view.bounds.size, CGSize(width: 64, height: 64))
        XCTAssertEqual(panel.frame.midX, anchor.x)
        XCTAssertEqual(panel.frame.midY, CGDisplayBounds(CGMainDisplayID()).height - anchor.y)
        XCTAssertTrue(view.hidesPointer)
        XCTAssertFalse(panel.isKeyWindow)
    }

    func testTemporaryFocusReturnsToOriginalApplicationOnce() async throws {
        try await requestActivation()
        owner = "MWB"
        focus.becameActive()
        focus.end()
        focus.end()
        XCTAssertEqual(restored, ["Editor"])
    }

    func testQuickReversalAndPreexistingFocusDoNotActivateAnotherWindow() async throws {
        focus.begin()
        focus.end()
        owner = "MWB"
        focus.begin()
        focus.end()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(restored.isEmpty)
    }

    func testUserSwitchBeforeOrAfterAcquisitionTakesPrecedence() async throws {
        focus.begin()
        owner = "Browser"
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests, 0)
        try await requestActivation()
        owner = "MWB"
        focus.becameActive()
        focus.resigned()
        owner = "Terminal"
        focus.end()
        owner = "MWB"
        focus.becameActive()
        XCTAssertTrue(restored.isEmpty)
    }

    func testActivationArrivingJustAfterReturnYieldsImmediately() async throws {
        try await requestActivation()
        focus.end()
        XCTAssertTrue(restored.isEmpty)
        owner = "MWB"
        focus.becameActive()
        XCTAssertEqual(restored, ["Editor"])
    }

    func testDeniedActivationDoesNotHijackALaterManualLaunch() async throws {
        try await requestActivation()
        focus.end()
        try await Task.sleep(for: .milliseconds(350))
        owner = "MWB"
        focus.becameActive()
        XCTAssertTrue(restored.isEmpty)
    }
}
