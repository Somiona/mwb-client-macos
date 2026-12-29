import AppKit
import XCTest
import os

@testable import MWBClient

// All input is constructed in memory. Never install a tap or move the system cursor.
final class PointerRoutingTests: XCTestCase {
    private let pc = Machine(id: .random(), name: "PC")
    private let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private let right = CGPoint(x: 1919, y: 270)
    private let output = OSAllocatedUnfairLock(initialState: [MWBPacket]())

    private func router(relative: Bool = false, wrap: Bool = false, files: Bool = true) -> InputRouter {
        var options = Preferences()
        options.name = "Mac"
        options.relative = relative
        options.layout = Layout(["Mac", pc.name], wrap: wrap)
        options.clipboard.files = files
        var result = InputRouter(options: options, desktop: Desktop(displays: [screen])) { [output] command in
            switch command {
            case .enter(let packet), .send(let packet): output.withLock { $0.append(packet) }
            default: break
            }
        }
        result.update([pc], layout: options.layout)
        return result
    }

    private func drain() -> [MWBPacket] {
        output.withLock { packets in
            defer { packets.removeAll() }
            return packets
        }
    }

    private func move(_ point: CGPoint, _ x: Int, _ y: Int = 0, cursor: CGPoint? = nil) -> CapturedInput {
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)!
        event.setIntegerValueField(.eventUnacceleratedPointerMovementX, value: Int64(x))
        event.setIntegerValueField(.eventUnacceleratedPointerMovementY, value: Int64(y))
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(cursor?.x ?? CGFloat(x)))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(cursor?.y ?? CGFloat(y)))
        return CapturedInput(.mouseMoved, event)
    }

    private func button(_ number: Int, down: Bool) -> CapturedInput {
        let type: CGEventType
        switch number {
        case 0: type = down ? .leftMouseDown : .leftMouseUp
        case 1: type = down ? .rightMouseDown : .rightMouseUp
        default: type = down ? .otherMouseDown : .otherMouseUp
        }
        let event = CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: right,
            mouseButton: CGMouseButton(rawValue: UInt32(number)) ?? .center)!
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
        return CapturedInput(type, event)
    }

    func testEdgeContactAllowsClickSlideAndReversal() {
        var state = router(wrap: true)
        let start = ContinuousClock.Instant.now
        _ = state.physical(move(CGPoint(x: 1914, y: 270), 3), now: start)
        XCTAssertEqual(state.physical(move(right, 5), now: start + .milliseconds(1)), .pass)
        XCTAssertEqual(state.physical(button(0, down: true), now: start + .milliseconds(3)), .pass)
        XCTAssertEqual(state.physical(button(0, down: false), now: start + .milliseconds(5)), .pass)
        for (index, dx) in [0, -1, 0].enumerated() {
            _ = state.physical(move(right, dx, 4), now: start + .milliseconds(120 + index))
        }
        XCTAssertFalse(state.route.remote)
        XCTAssertTrue(drain().isEmpty)
    }

    func testCursorOnlySourceCannotLockItselfOutAtTheEdge() {
        var state = router(wrap: true)
        let start = ContinuousClock.Instant.now
        for index in 0..<20 {
            let point = index == 0 ? CGPoint(x: 1915, y: 270) : right
            let move = move(point, 0, cursor: CGPoint(x: 8, y: 0))
            XCTAssertEqual(state.physical(move, now: start + .milliseconds(index * 5)), .pass)
        }
        XCTAssertEqual(state.physical(button(0, down: true)), .pass)
        XCTAssertEqual(state.physical(button(0, down: false)), .pass)
        XCTAssertFalse(state.route.remote)
        XCTAssertTrue(drain().isEmpty)
    }

    func testReversingInsideWindowsUsesOnlyHardwareTravelEvenOutsideTheParkingPanel() {
        for relative in [false, true] {
            for wrap in [false, true] {
                var state = router(relative: relative, wrap: wrap)
                let t = ContinuousClock.Instant.now
                _ = state.physical(move(CGPoint(x: 1913, y: 270), 3), now: t)
                _ = state.physical(move(right, 10), now: t + .milliseconds(2))
                let entry = state.route.location
                _ = state.takeActions()
                for i in 0..<90 {
                    let dx = i < 60 ? 5 : -5
                    let drift = CGPoint(x: i < 60 ? 1919 : 1912 - 5 * (i - 59), y: 270)
                    let sample = move(drift, dx, cursor: CGPoint(x: -1800, y: 900))
                    XCTAssertEqual(state.physical(sample, now: t + .milliseconds(5 + 4 * i)), .consume)
                }
                XCTAssertEqual(state.route.destination, pc.id)
                XCTAssertTrue(state.takeActions().isEmpty)
                let moves = drain().map(MouseData.init(from:))
                XCTAssertEqual(moves.count, 91)
                if relative {
                    XCTAssertEqual(moves.compactMap(\.relativeDelta).reduce(0) { $0 + $1.x }, 150)
                    XCTAssertTrue(moves.compactMap(\.relativeDelta).allSatisfy { $0.y == 0 })
                } else {
                    XCTAssertEqual(state.route.location.x, entry.x + 150 * 65535 / screen.width, accuracy: 0.01)
                    XCTAssertEqual(state.route.location.y, entry.y)
                }
            }
        }
    }

    func testAbsoluteMotionExcludesParkingAndCanReturnQuickly() throws {
        for wrap in [false, true] {
            var state = router(wrap: wrap)
            let t = ContinuousClock.Instant.now
            state.switchTo(pc.id, at: CGPoint(x: 68, y: 16384), departure: right, edge: .right, now: t)
            let anchor = try XCTUnwrap(state.takeActions().compactMap { action -> CGPoint? in
                if case .capture(let point) = action { return point }
                return nil
            }.first)
            XCTAssertGreaterThan(anchor.x, screen.maxX - 100)
            XCTAssertLessThan(anchor.x, right.x)
            XCTAssertEqual(anchor.y, right.y)
            _ = state.physical(move(anchor, 4, cursor: CGPoint(x: -955, y: 270)), now: t + .milliseconds(3))
            let entry = try XCTUnwrap(drain().last)
            XCTAssertEqual(MouseData(from: entry).y, 16384)
            XCTAssertEqual(MouseData(from: entry).x, 204, accuracy: 1)
            _ = state.physical(move(anchor, -10), now: t + .milliseconds(20))
            XCTAssertFalse(state.route.remote)
            XCTAssertEqual(drain().map(\.packageType), [.hideMouse])
            _ = state.physical(move(right, 0, 4), now: t + .milliseconds(125))
            XCTAssertFalse(state.route.remote)
        }
    }

    func testButtonReleaseStaysWithItsOriginalPeer() {
        for files in [false, true] {
            for number in 0...4 {
                var state = router(files: files)
                let t = ContinuousClock.Instant.now
                state.switchTo(pc.id, now: t)
                XCTAssertEqual(state.physical(button(number, down: true), now: t), .consume)
                _ = state.physical(move(right, -2000), now: t + .milliseconds(150))
                XCTAssertFalse(state.route.remote)
                XCTAssertEqual(state.physical(button(number, down: false), now: t + .milliseconds(160)), .consume)
                let packets = drain()
                let buttons = packets.filter { $0.packageType == .mouse }.map(MouseData.init(from:))
                    .filter { $0.wmMessage != .mouseMove }
                XCTAssertEqual(buttons.map(\.dwFlags), [
                    [0x201, 0x202], [0x204, 0x205], [0x207, 0x208], [0x20B, 0x20C], [0x20B, 0x20C],
                ][number])
                XCTAssertEqual(buttons.map(\.wheelDelta), Array(repeating: Int32(max(0, number - 2)), count: 2))
                XCTAssertTrue(packets.allSatisfy { $0.des == pc.id })
                XCTAssertEqual(packets.last?.packageType, .hideMouse)
            }
        }
    }

    func testUnsolicitedWrappedNextMachineCannotEndANewVisit() {
        var state = router(relative: true, wrap: true)
        let start = ContinuousClock.Instant.now
        let mac = state.options.local.id
        let old = MouseData(x: 68, y: 24000, wheelDelta: Int32(bitPattern: mac.rawValue))
        state.switchTo(pc.id, edge: .right, now: start)
        state.switchTo(mac, now: start + .milliseconds(150))
        state.switchTo(pc.id, edge: .right, now: start + .milliseconds(300))
        state.nextMachine(old, from: pc, flags: [], now: start + .milliseconds(425))
        XCTAssertTrue(state.route.remote)
    }

    func testPendingLandingIsReprojectedOnScreenRemoval() throws {
        var state = router()
        let side = CGRect(x: screen.maxX, y: 0, width: 1440, height: 900)
        state.displaysChanged(Desktop(displays: [screen, side]))
        state.switchTo(pc.id)
        _ = state.takeActions()
        state.switchTo(state.options.local.id, at: CGPoint(x: 65466, y: 30000), edge: .left)
        state.displaysChanged(Desktop(displays: [screen]))
        let landing = try XCTUnwrap(state.takeActions().compactMap { action -> CGPoint? in
            if case .land(let point) = action { return point }
            return nil
        }.first)
        XCTAssertTrue(screen.contains(landing))
        XCTAssertGreaterThan(landing.x, screen.maxX - 10)
    }

    func testLatePacketsCannotStealTheNextClick() {
        for relative in [false, true] {
            for wrap in [false, true] {
                var state = router(relative: relative, wrap: wrap)
                let start = ContinuousClock.Instant.now
                state.switchTo(pc.id, edge: .right, now: start)
                for input in [InputRouter.IncomingInput.release, .scroll, .press, .move] {
                    XCTAssertFalse(state.accept(input, from: pc.id, at: start + .milliseconds(45)))
                }
                XCTAssertTrue(state.route.remote)
                for number in 0...2 {
                    XCTAssertEqual(state.physical(button(number, down: true)), .consume)
                    XCTAssertFalse(state.accept(.release, from: pc.id, at: start + .milliseconds(50)))
                    XCTAssertEqual(state.physical(button(number, down: false)), .consume)
                }
                let packets = drain()
                XCTAssertEqual(packets.map { MouseData(from: $0).dwFlags }, [
                    0x200, 0x201, 0x202, 0x204, 0x205, 0x207, 0x208,
                ])
                XCTAssertTrue(packets.allSatisfy { $0.des == pc.id })
            }
        }
    }

    func testNewIncomingControlRequiresFreshInputAndSurvivesAnOldHide() {
        var state = router()
        let t = ContinuousClock.Instant.now
        state.switchTo(pc.id, now: t)
        state.announce(pc.id, at: t - .milliseconds(1))
        XCTAssertFalse(state.accept(.press, from: pc.id, at: t + .milliseconds(15)))
        state.announce(pc.id, at: t + .milliseconds(20))
        XCTAssertFalse(state.accept(.move, from: pc.id, at: t - .milliseconds(2)))
        XCTAssertFalse(state.accept(.scroll, from: pc.id, at: t + .milliseconds(21)))
        XCTAssertTrue(state.accept(.move, from: pc.id, at: t + .milliseconds(22)))
        XCTAssertFalse(state.route.remote)
        XCTAssertEqual(drain().map(\.packageType), [.mouse, .hideMouse])
        state.switchTo(pc.id, now: t + .milliseconds(40))
        XCTAssertFalse(state.accept(.move, from: pc.id, at: t + .milliseconds(55)))
        state.endIncoming(pc.id)
        XCTAssertFalse(state.accept(.move, from: pc.id, at: t + .milliseconds(60)))
        XCTAssertTrue(state.accept(.move, from: pc.id, at: t + .milliseconds(64)))
    }

    func testHideFencesUnseenMousePacketsAcrossIDWrap() {
        var ids = PackageDeduplicator()
        XCTAssertTrue(ids.accept(.max - 5, type: .mouse))
        XCTAssertTrue(ids.accept(.max - 2, type: .hideMouse))
        XCTAssertFalse(ids.accept(.max - 3, type: .mouse))
        XCTAssertFalse(ids.accept(.max - 4, type: .nextMachine))
        XCTAssertTrue(ids.accept(1, type: .mouse))
        XCTAssertFalse(ids.accept(.max, type: .hideMouse))
        XCTAssertTrue(ids.accept(0, type: .mouse))
        XCTAssertFalse(ids.accept(1, type: .mouse))
        XCTAssertTrue(ids.accept(2, type: .hideMouse))
        XCTAssertFalse(ids.accept(2, type: .hideMouse))
    }

    func testParkedPointerIgnoresWarpAndPreservesMeasuredTravel() throws {
        var state = router()
        let t = ContinuousClock.Instant.now
        _ = state.physical(move(CGPoint(x: 1909, y: 270), 1), now: t)
        _ = state.physical(move(CGPoint(x: 1913, y: 270), 2, cursor: CGPoint(x: 4, y: 0)), now: t + .milliseconds(1))
        _ = state.physical(move(right, 6, cursor: CGPoint(x: 12, y: 0)), now: t + .milliseconds(2))
        let start = state.route.location
        XCTAssertTrue(state.route.remote)
        _ = state.physical(move(right, 0, cursor: CGPoint(x: -950, y: 250)), now: t + .milliseconds(3))
        XCTAssertEqual(state.route.location, start)
        _ = state.physical(move(right, 3, cursor: CGPoint(x: 900, y: -270)), now: t + .milliseconds(4))
        XCTAssertEqual(state.route.location.x, start.x + 6 * 65535 / screen.width, accuracy: 0.1)
        XCTAssertEqual(state.route.location.y, start.y)
    }

    func testChangingModesResetsGainAndReturnEvidence() throws {
        var state = router(wrap: true)
        let t = ContinuousClock.Instant.now
        _ = state.physical(move(CGPoint(x: 100, y: 100), 1), now: t)
        _ = state.physical(move(CGPoint(x: 104, y: 100), 2, cursor: CGPoint(x: 4, y: 0)), now: t + .milliseconds(1))
        state.switchTo(pc.id, now: t + .milliseconds(2))
        _ = state.physical(move(right, -3), now: t + .milliseconds(3))
        XCTAssertEqual(state.route.location.x, 32768 - 6 * 65535 / screen.width, accuracy: 0.01)

        var settings = state.options
        settings.relative = true
        state.configure(settings)
        XCTAssertFalse(state.route.remote)
        state.switchTo(pc.id, now: t + .milliseconds(10))
        let landing = MouseData(x: 65465, y: 32768, wheelDelta: Int32(bitPattern: settings.local.id.rawValue))
        state.nextMachine(landing, from: pc, flags: [], now: t + .milliseconds(30))
        XCTAssertTrue(state.route.remote)
        _ = state.physical(move(right, -3), now: t + .milliseconds(31))
        let last = try XCTUnwrap(drain().last)
        XCTAssertEqual(MouseData(from: last).relativeDelta, CGPoint(x: -3, y: 0))

        settings.relative = false
        state.configure(settings)
        XCTAssertFalse(state.route.remote)
        state.switchTo(pc.id, now: t + .milliseconds(40))
        _ = state.physical(move(right, 3), now: t + .milliseconds(41))
        XCTAssertEqual(state.route.location.x, 32768 + 3 * 65535 / screen.width, accuracy: 0.01)
    }

    func testHeldChordIsReleasedBeforeHideAndNeverReplayedOnTheMac() {
        var state = router()
        state.switchTo(pc.id)
        for n in 0...4 { _ = state.physical(button(n, down: true)) }
        state.restore()
        state.restore()
        let packets = drain()
        XCTAssertEqual(packets.last?.packageType, .hideMouse)
        XCTAssertEqual(packets.dropLast().map { MouseData(from: $0).dwFlags }, [
            0x200, 0x201, 0x204, 0x207, 0x20B, 0x20B, 0x202, 0x205, 0x208, 0x20C, 0x20C,
        ])
        for n in 0...4 { XCTAssertEqual(state.physical(button(n, down: false)), .consume) }
        XCTAssertTrue(drain().isEmpty)
        XCTAssertEqual(state.physical(button(1, down: true)), .pass)
        XCTAssertEqual(state.physical(button(1, down: false)), .pass)
    }

    func testSlowPushAndImmediateReturnInEveryDirection() {
        let cases: [(Edge, CGPoint, Int, Int)] = [
            (.left, CGPoint(x: 0, y: 440), -1, 0), (.right, right, 1, 0),
            (.top, CGPoint(x: 720, y: 0), 0, -1), (.bottom, CGPoint(x: 720, y: 1079), 0, 1),
        ]
        for (edge, point, x, y) in cases {
            for wrap in [false, true] {
                var state = router()
                let t = ContinuousClock.Instant.now
                let mac = state.options.local.id
                let slots: [String]
                switch edge {
                case .left: slots = ["PC", "Mac"]
                case .right: slots = ["Mac", "PC"]
                case .top: slots = ["PC", "", "Mac"]
                case .bottom: slots = ["Mac", "", "PC"]
                }
                state.update([pc], layout: Layout(slots, oneRow: y == 0, wrap: wrap))
                let inner = CGPoint(x: point.x - CGFloat(x), y: point.y - CGFloat(y))
                _ = state.physical(move(inner, x, y), now: t)
                XCTAssertEqual(state.physical(move(point, x, y), now: t + .milliseconds(1)), .pass)
                XCTAssertEqual(state.physical(move(point, x, y), now: t + .milliseconds(3)), .pass)
                XCTAssertEqual(state.physical(move(point, x, y), now: t + .milliseconds(12)), .consume)
                XCTAssertEqual(state.route.destination, pc.id)
                _ = state.physical(move(point, -x * 8, -y * 8), now: t + .milliseconds(32))
                XCTAssertEqual(state.route.destination, mac)
                XCTAssertEqual(drain().map(\.packageType), [.mouse, .hideMouse])
            }
        }
    }

    func testWrapReachesOppositeEdgeEvenWhenBothNeighborsAreTheSamePC() {
        for relative in [true, false] {
            var state = router(relative: relative, wrap: true)
            let t = ContinuousClock.Instant.now
            let mac = state.options.local.id
            state.switchTo(pc.id, at: CGPoint(x: 68, y: 30000), edge: .right, now: t)
            _ = state.physical(move(right, 1930), now: t + .milliseconds(25))
            if relative {
                XCTAssertTrue(state.route.remote)
                let landing = MouseData(x: 68, y: 30000, wheelDelta: Int32(bitPattern: mac.rawValue))
                state.nextMachine(landing, from: pc, flags: [], now: t + .milliseconds(32))
            }
            XCTAssertEqual(state.route.destination, mac)
            XCTAssertLessThan(state.route.location.x, 100)
        }
    }

    func testCurrentVisitRejectsOldQueuedReturnAfterPhysicalReversal() {
        var state = router(relative: true)
        let t = ContinuousClock.Instant.now
        let mac = state.options.local.id
        state.switchTo(pc.id, edge: .right, now: t)
        let landing = MouseData(x: 65467, y: 30000, wheelDelta: Int32(bitPattern: mac.rawValue))
        _ = state.physical(move(right, -8), now: t + .milliseconds(20))
        _ = state.physical(move(right, 6), now: t + .milliseconds(30))
        state.nextMachine(landing, from: pc, flags: [], now: t + .milliseconds(25))
        XCTAssertTrue(state.route.remote)
        _ = state.physical(move(right, -8), now: t + .milliseconds(35))
        state.nextMachine(landing, from: pc, flags: [], now: t + .milliseconds(40))
        XCTAssertFalse(state.route.remote)
    }

    func testClickCancelsPendingNextMachineAndInterruptedTapFinishesTheButtonOnce() {
        var state = router(relative: true)
        let t = ContinuousClock.Instant.now
        let mac = state.options.local.id
        state.switchTo(pc.id, edge: .right, now: t)
        let landing = MouseData(x: 65467, y: 30000, wheelDelta: Int32(bitPattern: mac.rawValue))
        _ = state.physical(move(right, -8), now: t + .milliseconds(20))
        _ = state.physical(button(1, down: true), now: t + .milliseconds(22))
        state.nextMachine(landing, from: pc, flags: [], now: t + .milliseconds(24))
        XCTAssertTrue(state.route.remote)
        _ = state.physical(.interrupted)
        XCTAssertFalse(state.route.remote)
        XCTAssertEqual(state.physical(button(1, down: false)), .consume)
        XCTAssertEqual(state.physical(button(1, down: true)), .pass)
        XCTAssertEqual(state.physical(button(1, down: false)), .pass)
        let sent = drain()
        XCTAssertEqual(sent.last?.packageType, .hideMouse)
        XCTAssertEqual(sent.dropLast().map { MouseData(from: $0).dwFlags }, [0x200, 0x200, 0x204, 0x205])
    }

    func testRepeatedCursorOnlyMotionCannotMoveThePeerOrSwitchBack() {
        for relative in [true, false] {
            var state = router(relative: relative)
            let t = ContinuousClock.Instant.now
            state.switchTo(pc.id, now: t)
            _ = state.physical(move(right, 3), now: t + .milliseconds(3))
            let location = state.route.location
            for index in 0..<64 {
                let warp = CGPoint(x: index == 0 ? -950 : -1919, y: 900)
                let jump = move(right, 0, cursor: warp)
                XCTAssertEqual(state.physical(jump, now: t + .milliseconds(4 + index)), .consume)
            }
            XCTAssertTrue(state.route.remote)
            XCTAssertEqual(state.route.location, location)
            _ = state.physical(move(right, -2), now: t + .milliseconds(70))
            let moves = drain().map(MouseData.init(from:))
            XCTAssertEqual(moves.count, 3)
            if relative {
                XCTAssertEqual(moves.compactMap(\.relativeDelta).map(\.x), [3, -2])
            } else {
                XCTAssertEqual(Set(moves.map(\.y)), [32768])
                XCTAssertEqual(state.route.location.x, 32768 + 65535 / screen.width, accuracy: 0.1)
            }
        }
    }

    func testEdgeParkingRespectsVisibleAreaAndDoesNotEnterNeighbors() {
        let secondary = CGRect(x: -1200, y: -400, width: 1200, height: 1800)
        let free = CGRect(x: -1130, y: -365, width: 1130, height: 1765)
        let desktop = Desktop(displays: [screen, secondary], usable: [screen, free])
        let parked = desktop.parkingPoint(near: CGPoint(x: -1200, y: -399), crossing: .left)
        XCTAssertTrue(free.contains(parked))
        XCTAssertGreaterThan(parked.x, free.minX)
        XCTAssertLessThan(parked.x, free.minX + 24)
        XCTAssertGreaterThan(parked.y, free.minY + 32)
        XCTAssertNil(desktop.edge(at: parked, blockCorners: false))
    }
}
