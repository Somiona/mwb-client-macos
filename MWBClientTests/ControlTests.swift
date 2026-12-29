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

    func testFileInspectionUsesOnlyTheDepartureDisplayAndLeavesCornersFree() throws {
        let main = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let left = CGRect(x: -1200, y: -300, width: 1200, height: 1500)
        let desktop = Desktop(displays: [main, left])
        let cases: [(Edge, CGPoint, CGRect)] = [
            (.left, .init(x: -1200, y: 300), .init(x: -1200, y: -200, width: 64, height: 1300)),
            (.right, .init(x: 1599, y: 350), .init(x: 1536, y: 100, width: 64, height: 700)),
            (.top, .init(x: -800, y: -300), .init(x: -1100, y: -300, width: 1000, height: 64)),
            (.bottom, .init(x: -400, y: 1199), .init(x: -1100, y: 1136, width: 1000, height: 64)),
        ]
        for (edge, point, expected) in cases {
            let frame = try XCTUnwrap(desktop.dragInspectionFrame(at: point, crossing: edge))
            XCTAssertEqual(frame, expected)
            XCTAssertTrue(frame.contains(point))
        }
        XCTAssertNil(desktop.dragInspectionFrame(at: .init(x: 1599, y: 910), crossing: .right))
        XCTAssertNil(desktop.dragInspectionFrame(at: .init(x: -1180, y: -300), crossing: .top))
        XCTAssertNil(desktop.dragInspectionFrame(at: .init(x: 1599, y: 860), crossing: .right))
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
