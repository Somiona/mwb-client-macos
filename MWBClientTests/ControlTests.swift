import XCTest

@testable import MWBClient

final class ControlTests: XCTestCase {
    let a = Machine(id: .random(), name: "Mac")
    let b = Machine(id: .random(), name: "B")
    let c = Machine(id: .random(), name: "C")

    func testCrossingSkipsOfflineSlotsAndWrapsOnlyWhenRequested() {
        var layout = Layout(["MAC", "B", "", "C"])
        let partial = ResolvedLayout(layout, online: [a, c])
        XCTAssertEqual(partial.neighbor(of: a.id, toward: .right), c.id)
        XCTAssertNil(partial.neighbor(of: a.id, toward: .left))
        layout.wrap = true
        let wrapped = ResolvedLayout(layout, online: [a, b, c])
        XCTAssertEqual(wrapped.neighbor(of: a.id, toward: .left), c.id)
        XCTAssertEqual(wrapped.neighbor(of: c.id, toward: .right), a.id)
    }

    func testTwoRowsUseIndependentNeighborsAndDoNotJumpDiagonally() {
        let layout = ResolvedLayout(Layout(["Mac", "B", "C", ""], oneRow: false, wrap: true), online: [a, b, c])
        XCTAssertEqual(layout.neighbor(of: a.id, toward: .top), c.id)
        XCTAssertEqual(layout.neighbor(of: a.id, toward: .right), b.id)
        XCTAssertNil(layout.neighbor(of: b.id, toward: .bottom))
    }

    func testMonitorSeamKeepsControlLocalAndOutsideEdgePreservesHeight() throws {
        let desktop = Desktop(displays: [
            CGRect(x: -1440, y: 0, width: 1440, height: 1080), CGRect(x: 0, y: 0, width: 1920, height: 1080),
        ])
        let layout = ResolvedLayout(Layout(["B", "Mac"]), online: [a, b])
        let routing = EdgeDetector(local: a, layout: layout, desktop: desktop)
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
