import XCTest

@testable import MWBClient

final class ControlTests: XCTestCase {
    let a = Machine(id: .random(), name: "Mac")
    let b = Machine(id: .random(), name: "B")
    let c = Machine(id: .random(), name: "C")

    func testCrossingSkipsOfflineSlotsAndWrapsOnlyWhenRequested() {
        var layout = Layout(["MAC", "B", "", "C"])
        XCTAssertEqual(layout.neighbor(of: a.name, toward: .right, online: [a, c]), c)
        XCTAssertNil(layout.neighbor(of: a.name, toward: .left, online: [a, b, c]))
        layout.wrap = true
        XCTAssertEqual(layout.neighbor(of: a.name, toward: .left, online: [a, b, c]), c)
        XCTAssertEqual(layout.neighbor(of: c.name, toward: .right, online: [a, b, c]), a)
    }

    func testTwoRowsUseIndependentNeighborsAndDoNotJumpDiagonally() {
        let layout = Layout(["Mac", "B", "C", ""], oneRow: false, wrap: true)
        XCTAssertEqual(layout.neighbor(of: "Mac", toward: .top, online: [a, b, c]), c)
        XCTAssertEqual(layout.neighbor(of: "Mac", toward: .right, online: [a, b, c]), b)
        XCTAssertNil(layout.neighbor(of: "B", toward: .bottom, online: [a, b, c]))
    }

    func testMonitorSeamKeepsControlLocalAndOutsideEdgePreservesHeight() throws {
        let desktop = Desktop(displays: [
            CGRect(x: -1440, y: 0, width: 1440, height: 1080), CGRect(x: 0, y: 0, width: 1920, height: 1080),
        ])
        var routing = EdgeDetector(local: a, layout: Layout(["B", "Mac"]), desktop: desktop)
        routing.peers = [b]
        XCTAssertNil(routing.crossing(at: CGPoint(x: 0, y: 300), blockCorners: false))
        let landing = try XCTUnwrap(routing.crossing(at: CGPoint(x: -1440, y: 300), blockCorners: false))
        XCTAssertEqual(landing.id, b.id)
        XCTAssertEqual(desktop.quartz(landing.point).y, 300, accuracy: 1)
        XCTAssertNil(routing.crossing(at: CGPoint(x: -1440, y: 15), blockCorners: true))
    }

    func testRelativeModeSupportsClickScrollAndSideButtonsWithoutMovingThePointer() {
        let desktop = Desktop(displays: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        func event(_ message: UInt32, _ wheel: Int32 = 0) -> PointerAction? {
            PointerAction(
                MouseData(x: 100_003, y: -100_007, wheelDelta: wheel, dwFlags: message),
                at: CGPoint(x: 60, y: 40), desktop: desktop)
        }
        XCTAssertEqual(event(0x200), .move(CGPoint(x: 63, y: 33)))
        XCTAssertEqual(event(0x201), .button(0, true))
        XCTAssertEqual(event(0x20E, 120), .scroll(120, true))
        XCTAssertEqual(event(0x20B, 2), .button(4, true))
    }
}
