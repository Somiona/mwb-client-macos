import CoreGraphics
import XCTest
import os

@testable import MWBClient

// Construct events without installing a tap or posting input to the system.
final class HandoffTests: XCTestCase {
    private let windows = Machine(id: .random(), name: "PC")
    private let desktop = Desktop(displays: [
        CGRect(x: 1600, y: -450, width: 900, height: 1440),
        CGRect(x: 0, y: 0, width: 1600, height: 1000),
        CGRect(x: -1280, y: 350, width: 1280, height: 800),
        CGRect(x: 0, y: 1000, width: 1200, height: 900),
    ])
    private let edge = CGPoint(x: 2499, y: 480)
    private let commands = OSAllocatedUnfairLock(initialState: [NodeCommand]())

    private func session(_ layout: Layout = Layout(["Mac", "PC"]), relative: Bool = false) -> InputRouter {
        var options = Preferences()
        options.name = "Mac"
        options.layout = layout
        options.relative = relative
        var router = InputRouter(options: options, desktop: desktop) { [commands] command in
            commands.withLock { $0.append(command) }
        }
        router.update([windows], layout: layout)
        return router
    }

    private func pointer(
        _ type: CGEventType, at point: CGPoint, dx: Int64 = 0, dy: Int64 = 0,
        stamp: UInt64? = nil, cursorDelta: CGPoint? = nil
    ) -> CapturedInput {
        let event = CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)!
        event.setIntegerValueField(.mouseEventDeltaX, value: cursorDelta.map { Int64($0.x) } ?? dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: cursorDelta.map { Int64($0.y) } ?? dy)
        event.setIntegerValueField(.eventUnacceleratedPointerMovementX, value: dx)
        event.setIntegerValueField(.eventUnacceleratedPointerMovementY, value: dy)
        if let stamp { event.timestamp = stamp }
        return CapturedInput(type, event)
    }

    // Touching an edge with no device travel must leave clicks on this Mac.
    // Model an actual approach followed by a push through the last pixel.
    @discardableResult
    private func depart(
        _ session: inout InputRouter, at point: CGPoint? = nil, now: ContinuousClock.Instant = .now
    ) -> InputDisposition {
        let position = point ?? edge
        let top = position.y == desktop.bounds.minY
        let inside = CGPoint(x: position.x - (top ? 0 : 4), y: position.y + (top ? 4 : 0))
        _ = session.physical(pointer(.mouseMoved, at: inside, dx: top ? 0 : 2, dy: top ? -2 : 0), now: now)
        return session.physical(pointer(.mouseMoved, at: position, dx: top ? 0 : 8, dy: top ? -8 : 0), now: now)
    }

    private var forwarded: [MouseData] {
        commands.withLock {
            $0.compactMap { command in
                switch command {
                case .enter(let packet), .send(let packet):
                    return packet.packageType == .mouse ? MouseData(from: packet) : nil
                default: return nil
                }
            }
        }
    }

    private func cursorPositions(_ actions: [InputAction]) -> [CGPoint] {
        actions.compactMap {
            switch $0 {
            case .capture(let point), .land(let point): point
            default: nil
            }
        }
    }

    func testSmallMovementsDriveOnlyWindowsAndKeepTheMacPointerOnItsDisplay() throws {
        var session = session(relative: true)
        depart(&session)
        let parked = try XCTUnwrap(cursorPositions(session.takeActions()).first)
        XCTAssertTrue(desktop.screen(at: edge).contains(parked))

        let drift = CGPoint(x: parked.x + 1, y: parked.y)
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: drift, dx: 1)), .consume)
        XCTAssertTrue(cursorPositions(session.takeActions()).isEmpty)

        // When AppKit is busy, each delta still belongs to Windows.
        for dx: Int64 in [3, 2, -1] {
            XCTAssertEqual(session.physical(pointer(.mouseMoved, at: drift, dx: dx)), .consume)
        }
        XCTAssertTrue(cursorPositions(session.takeActions()).isEmpty)
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: parked, dx: 4)), .consume)
        XCTAssertTrue(cursorPositions(session.takeActions()).isEmpty)
        XCTAssertEqual(forwarded.compactMap { $0.relativeDelta?.x }, [1, 3, 2, -1, 4])
    }

    func testRemoteMotionIgnoresPhysicalDriftAndConsumesTheCrossingMove() throws {
        var session = session()
        let start = ContinuousClock.Instant.now
        XCTAssertEqual(depart(&session, now: start), .consume)
        let entry = try XCTUnwrap(forwarded.first)
        let drift = CGPoint(x: -810, y: 500)
        XCTAssertEqual(
            session.physical(pointer(.mouseMoved, at: drift, dx: 800), now: start + .milliseconds(120)), .consume)
        let moved = try XCTUnwrap(forwarded.last)
        XCTAssertEqual(Double(moved.x - entry.x), 65535 / 2, accuracy: 1)
        XCTAssertEqual(moved.y, entry.y)
        XCTAssertEqual(
            session.physical(pointer(.mouseMoved, at: drift, dx: -900), now: start + .milliseconds(130)), .consume)
        let landing = try XCTUnwrap(
            session.takeActions().compactMap { action -> CGPoint? in
                if case .land(let point) = action { return point }
                return nil
            }.first)
        XCTAssertGreaterThan(landing.x, edge.x - 10)
        XCTAssertEqual(landing.y, edge.y, accuracy: 1)
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: landing), now: start + .milliseconds(131)), .pass)
    }

    func testCrossingBetweenTwoWindowsMachinesLeavesTheMacPointerParked() throws {
        let second = Machine(id: .random(), name: "PC2")
        var session = session()
        session.update([windows, second], layout: Layout(["Mac", "PC", "PC2"]))
        let start = ContinuousClock.Instant.now
        depart(&session, now: start)
        let parked = try XCTUnwrap(cursorPositions(session.takeActions()).first)
        XCTAssertTrue(desktop.screen(at: edge).contains(parked))
        let crossing = pointer(.mouseMoved, at: edge, dx: 1800)
        XCTAssertEqual(session.physical(crossing, now: start + .milliseconds(150)), .consume)
        XCTAssertTrue(cursorPositions(session.takeActions()).isEmpty)
        let destinations = commands.withLock { queue in
            queue.compactMap { command -> MachineID? in
                if case .enter(let packet) = command { return packet.des }
                return nil
            }
        }
        XCTAssertEqual(destinations, [windows.id, second.id])
    }

    func testReturnImmediatelyAllowsHoverWindowDragScrollAndAnotherCrossing() throws {
        var session = session()
        let start = ContinuousClock.Instant.now
        let inside = CGPoint(x: 400, y: 200)
        let scroll = try XCTUnwrap(
            CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                wheel1: 1, wheel2: 0, wheel3: 0))
        for cycle in 0..<4 {
            let departure = start + .seconds(cycle)
            let back = departure + .milliseconds(150)
            XCTAssertEqual(depart(&session, now: departure), .consume)
            XCTAssertEqual(session.physical(pointer(.mouseMoved, at: inside, dx: -400), now: back), .consume)

            // Local controls stay usable even before AppKit services its queue.
            let immediate = back + .milliseconds(1)
            XCTAssertEqual(session.physical(pointer(.mouseMoved, at: edge, stamp: 0), now: immediate), .pass)
            XCTAssertEqual(session.physical(pointer(.leftMouseDown, at: inside), now: immediate), .pass)
            for stamp: UInt64 in [80, 75, 0, 1] {
                let drag = pointer(.leftMouseDragged, at: inside, dx: 2, stamp: stamp)
                XCTAssertEqual(session.physical(drag, now: immediate), .pass)
            }
            XCTAssertEqual(session.physical(pointer(.leftMouseUp, at: inside), now: immediate), .pass)
            XCTAssertEqual(session.physical(CapturedInput(.scrollWheel, scroll), now: immediate), .pass)
            _ = session.takeActions()
            XCTAssertEqual(
                session.physical(
                    pointer(.mouseMoved, at: inside, stamp: 0),
                    now: back + .milliseconds(200)), .pass)
        }
        XCTAssertEqual(forwarded.count, 4)
    }

    func testQuickRoundTripsLandAtTheLatestEdgeWithoutReparkingTheCursor() throws {
        var session = session()
        let start = ContinuousClock.Instant.now
        depart(&session, now: start)
        _ = session.takeActions()
        _ = session.physical(pointer(.mouseMoved, at: edge, dx: 1), now: start + .milliseconds(5))
        _ = session.physical(pointer(.mouseMoved, at: edge, dx: -400), now: start + .milliseconds(130))
        let lower = CGPoint(x: edge.x, y: 715)
        depart(&session, at: lower, now: start + .milliseconds(260))
        _ = session.physical(pointer(.mouseMoved, at: lower, dx: -400), now: start + .milliseconds(390))
        let positions = cursorPositions(session.takeActions())
        XCTAssertEqual(positions.count, 1)
        let final = try XCTUnwrap(positions.last)
        XCTAssertGreaterThan(final.x, edge.x - 10)
        XCTAssertEqual(final.y, lower.y, accuracy: 1)
    }

    func testEscapeImmediatelyReturnsControlWithAButtonDownOnWindows() {
        var session = session()
        let inside = CGPoint(x: 270, y: 340)
        depart(&session)
        _ = session.physical(pointer(.leftMouseDown, at: inside))
        let escape = CapturedInput.key(.keyDown, 0x35, [.maskControl, .maskAlternate])
        XCTAssertEqual(session.physical(escape), .consume)
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: inside, stamp: 0)), .pass)
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: inside)), .moveLocally)
        XCTAssertEqual(session.physical(pointer(.leftMouseUp, at: inside)), .consume)
        XCTAssertEqual(forwarded.compactMap(\.wmMessage), [.mouseMove, .lButtonDown, .lButtonUp])
        XCTAssertEqual(session.physical(pointer(.leftMouseDown, at: inside)), .pass)
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: inside, dx: 4)), .pass)
        XCTAssertEqual(session.physical(pointer(.leftMouseUp, at: inside)), .pass)
    }

    func testRefreshWithoutHeldButtonsNeverManufacturesAClick() {
        for relative in [false, true] {
            commands.withLock { $0.removeAll() }
            var state = session(relative: relative)
            XCTAssertEqual(depart(&state), .consume)
            state.refreshConnections()
            state.update([windows], layout: state.options.layout)
            XCTAssertEqual(depart(&state), .consume)
            XCTAssertEqual(forwarded.compactMap(\.wmMessage), [.mouseMove, .mouseMove])
        }
    }

    func testRefreshReleasesOnlyHeldButtonsAndPreventsReentryBeforeReconnect() {
        for hotkey in [false, true] {
            var state = session()
            depart(&state)
            _ = state.physical(pointer(.leftMouseDown, at: edge))
            _ = state.physical(pointer(.rightMouseDown, at: edge))
            commands.withLock { $0.removeAll() }
            if hotkey {
                let refresh = CapturedInput.key(.keyDown, 0x0F, [.maskControl, .maskAlternate, .maskCommand])
                XCTAssertEqual(state.physical(refresh), .consume)
            } else {
                state.refreshConnections()
            }
            XCTAssertFalse(state.route.remote)
            XCTAssertEqual(state.physical(pointer(.leftMouseUp, at: edge)), .consume)
            XCTAssertEqual(state.physical(pointer(.rightMouseUp, at: edge)), .consume)
            XCTAssertEqual(depart(&state), .pass)
            let order = commands.withLock { values in
                values.compactMap { command -> String? in
                    switch command {
                    case .send(let p) where p.packageType == .mouse: return String(MouseData(from: p).dwFlags, radix: 16)
                    case .send(let p) where p.packageType == .hideMouse: return "hide"
                    case .refresh: return "refresh"
                    default: return nil
                    }
                }
            }
            XCTAssertEqual(order, ["202", "205", "hide", "refresh"])
            commands.withLock { $0.removeAll() }
            state.update([windows], layout: state.options.layout)
            XCTAssertEqual(depart(&state), .consume)
            _ = state.physical(pointer(.leftMouseDown, at: edge))
            _ = state.physical(pointer(.leftMouseUp, at: edge))
            XCTAssertEqual(forwarded.compactMap(\.wmMessage), [.mouseMove, .lButtonDown, .lButtonUp])
        }
    }

    func testVerticalReturnInAGapLandsOnTheEnteringSide() throws {
        var session = session(Layout(["PC", "", "Mac", ""], oneRow: false))
        let start = ContinuousClock.Instant.now
        let top = CGPoint(x: 2000, y: -450)
        XCTAssertEqual(depart(&session, at: top, now: start), .consume)
        XCTAssertEqual(
            session.physical(
                pointer(.mouseMoved, at: top, dx: -800, dy: 100),
                now: start + .milliseconds(120)), .consume)
        let landing = try XCTUnwrap(
            session.takeActions().compactMap { action -> CGPoint? in
                if case .land(let point) = action { return point }
                return nil
            }.first)
        XCTAssertTrue(desktop.displays.contains(where: { $0.contains(landing) }))
        XCTAssertLessThan(landing.y, top.y + 10)
        XCTAssertGreaterThanOrEqual(landing.x, 1600)
    }

    func testFinderCanSlideAlongTheEdgeWhileInspectionIsPending() throws {
        let item = try file()
        // The two missed Finder drags started 52 and 50 points from the
        // old panel's centre and reached 221 and 282 points before timeout.
        for offsets in [[52, 221], [-50, -282]] {
            var state = session()
            _ = state.physical(pointer(.leftMouseDown, at: edge))
            _ = state.physical(pointer(.leftMouseDragged, at: edge))
            let id = state.inspectionID
            let frame = try XCTUnwrap(state.inspectionFrame(for: id))
            var last = edge
            for dy in offsets {
                last.y = edge.y + CGFloat(dy)
                XCTAssertTrue(frame.contains(last))
                XCTAssertEqual(state.physical(pointer(.leftMouseDragged, at: last, dy: 2)), .pass)
                XCTAssertEqual(state.inspectionFrame(for: id), frame)
                XCTAssertFalse(state.route.remote)
            }
            let inspections = state.takeActions().compactMap { action -> UInt64? in
                if case .inspect(_, let request) = action { return request }
                return nil
            }
            XCTAssertEqual(inspections, [id])
            XCTAssertTrue(state.inspected(item, for: windows.id, request: id))
            XCTAssertNil(state.inspectionFrame(for: id))
            XCTAssertEqual(state.route.location.y, desktop.normalized(last).y, accuracy: 0.01)
            XCTAssertEqual(cursorPositions(state.takeActions()), [desktop.parkingPoint(near: last, crossing: .right)])
        }
    }

    func testFileCornersCancelInspectionAndTimeoutDoesNotRetry() throws {
        var state = session()
        let corner = CGPoint(x: edge.x, y: desktop.displays[0].minY + 10)
        _ = state.physical(pointer(.leftMouseDown, at: corner))
        _ = state.physical(pointer(.leftMouseDragged, at: corner))
        XCTAssertEqual(state.inspectionID, 0)
        _ = state.physical(pointer(.leftMouseDragged, at: edge))
        let first = state.inspectionID
        XCTAssertNotNil(state.inspectionFrame(for: first))
        _ = state.physical(pointer(.leftMouseDragged, at: corner))
        XCTAssertNil(state.inspectionFrame(for: first))
        XCTAssertFalse(state.inspected(try file(), for: windows.id, request: first))
        _ = state.physical(pointer(.leftMouseDragged, at: edge))
        let second = state.inspectionID
        XCTAssertNotEqual(first, second)
        XCTAssertNil(state.inspectionFrame(for: first))
        XCTAssertFalse(state.inspected(nil, for: windows.id, request: second))
        for x in [edge.x - 100, edge.x, edge.x] {
            _ = state.physical(pointer(.leftMouseDragged, at: CGPoint(x: x, y: edge.y)))
        }
        XCTAssertEqual(state.inspectionID, second)
        XCTAssertEqual(state.physical(pointer(.leftMouseUp, at: edge)), .pass)
        XCTAssertTrue(forwarded.isEmpty)
        // Reserving the file strip's ends does not enable general corner blocking.
        XCTAssertEqual(depart(&state, at: corner), .consume)
    }

    func testOnlyConfirmedFileDragsCrossAndTheirMotionIsExclusive() throws {
        var session = session()
        XCTAssertEqual(session.physical(pointer(.leftMouseDown, at: edge)), .pass)
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: edge)), .pass)
        XCTAssertFalse(session.inspected(nil, for: windows.id, request: session.inspectionID))
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: edge)), .pass)
        XCTAssertEqual(session.physical(pointer(.leftMouseUp, at: edge)), .pass)
        XCTAssertTrue(forwarded.isEmpty)
        let item = try file()
        _ = session.physical(pointer(.leftMouseDown, at: edge))
        _ = session.physical(pointer(.leftMouseDragged, at: edge))
        XCTAssertTrue(session.inspected(item, for: windows.id, request: session.inspectionID))
        let parked = try XCTUnwrap(cursorPositions(session.takeActions()).first)
        let drift = CGPoint(x: parked.x, y: parked.y - 1)
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: drift, dy: -1)), .consume)
        XCTAssertTrue(cursorPositions(session.takeActions()).isEmpty)
        let release = session.physical(pointer(.leftMouseUp, at: edge))
        guard case .finishDrag(let anchor) = release else { return XCTFail("Native drag did not finish") }
        XCTAssertEqual(anchor, parked)
        XCTAssertTrue(desktop.screen(at: edge).contains(anchor))
        XCTAssertNotEqual(anchor, edge)
        XCTAssertEqual(forwarded.compactMap(\.wmMessage), [.mouseMove, .mouseMove, .lButtonUp])
        let offered = commands.withLock { values in
            values.compactMap { command -> MachineID? in
                if case .clipboard(.drag(_, let id)) = command { return id }
                return nil
            }
        }
        XCTAssertEqual(offered, [windows.id])
    }

    private func file() throws -> FileOffer {
        let item = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("example".utf8).write(to: item)
        defer { try? FileManager.default.removeItem(at: item) }
        return try FileOffer(item)
    }

    func testLateDragConfirmationCannotTakeControlAfterMouseUp() throws {
        var session = session()
        _ = session.physical(pointer(.leftMouseDown, at: edge))
        _ = session.physical(pointer(.leftMouseDragged, at: edge))
        _ = session.physical(pointer(.leftMouseUp, at: edge))
        XCTAssertFalse(session.inspected(try file(), for: windows.id, request: session.inspectionID))
        XCTAssertTrue(forwarded.isEmpty)
    }

    func testLateInspectionForTheSamePeerAndLayoutChangeCannotRedirectANewDrag() throws {
        var session = session()
        let item = try file()
        _ = session.physical(pointer(.leftMouseDown, at: edge))
        _ = session.physical(pointer(.leftMouseDragged, at: edge))
        let old = session.inspectionID
        _ = session.physical(pointer(.leftMouseUp, at: edge))
        _ = session.physical(pointer(.leftMouseDown, at: edge))
        _ = session.physical(pointer(.leftMouseDragged, at: edge))
        XCTAssertNotEqual(old, session.inspectionID)
        XCTAssertFalse(session.inspected(item, for: windows.id, request: old))
        session.update([windows], layout: Layout(["PC", "Mac"]))
        XCTAssertFalse(session.inspected(item, for: windows.id, request: session.inspectionID))
        XCTAssertFalse(session.route.remote)
        XCTAssertTrue(forwarded.isEmpty)
    }

    func testRetreatingFromTheEdgeBeforeFileValidationKeepsTheDragOnMac() throws {
        var session = session()
        _ = session.physical(pointer(.leftMouseDown, at: edge))
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: edge)), .pass)
        _ = session.physical(pointer(.leftMouseDragged, at: edge))
        let inside = CGPoint(x: edge.x - 70, y: edge.y)
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: inside)), .pass)
        XCTAssertFalse(session.inspected(try file(), for: windows.id, request: session.inspectionID))
        XCTAssertEqual(session.physical(pointer(.leftMouseUp, at: inside)), .pass)
        XCTAssertTrue(forwarded.isEmpty)
    }

    func testCaptureInterruptionAndDisplayRemovalBothRestoreALiveMacDisplay() throws {
        let replacement = Desktop(displays: [CGRect(x: 0, y: 0, width: 830, height: 1210)])
        for interrupted in [false, true] {
            var session = session()
            depart(&session)
            if interrupted {
                _ = session.physical(.interrupted)
            } else {
                session.displaysChanged(replacement)
            }
            let displays = (interrupted ? desktop : replacement).displays
            let returns = session.takeActions().compactMap { action -> CGPoint? in
                if case .land(let point) = action { return point }
                return nil
            }
            XCTAssertEqual(returns.count, 1)
            let point = try XCTUnwrap(returns.first)
            XCTAssertTrue(displays.contains(where: { $0.contains(point) }))
            XCTAssertEqual(session.physical(pointer(.mouseMoved, at: .init(x: 40, y: 170))), .pass)
        }
    }

    func testReturningWithAFileCancelsTheOldDropAndAllowsAnotherCrossing() throws {
        var session = session()
        let item = try file()
        let start = ContinuousClock.Instant.now
        _ = session.physical(pointer(.leftMouseDown, at: edge))
        _ = session.physical(pointer(.leftMouseDragged, at: edge))
        XCTAssertTrue(session.inspected(item, for: windows.id, request: session.inspectionID, now: start))
        _ = session.physical(pointer(.leftMouseDragged, at: edge, dx: -100), now: start + .milliseconds(150))
        _ = session.physical(pointer(.leftMouseDragged, at: edge), now: start + .milliseconds(300))
        XCTAssertTrue(session.inspected(item, for: windows.id, request: session.inspectionID, now: start + .milliseconds(310)))
        _ = session.physical(pointer(.leftMouseUp, at: edge))
        let sequence = commands.withLock { items in
            items.compactMap { command -> String? in
                switch command {
                case .clipboard(.drag): return "offer"
                case .clipboard(.cancelDrag): return "cancel"
                case .send(let packet)
                where packet.packageType == .mouse
                    && MouseData(from: packet).wmMessage == .lButtonUp:
                    return "release"
                default: return nil
                }
            }
        }
        XCTAssertEqual(sequence, ["offer", "cancel", "offer", "release"])
    }

    func testRelativeModeLeavesEdgeDecisionsToWindowsAndDisconnectReturnsControl() throws {
        var session = session(relative: true)
        let start = ContinuousClock.Instant.now
        depart(&session, now: start)
        let sample = pointer(.mouseMoved, at: edge, dx: -5000, dy: -243)
        XCTAssertEqual(session.physical(sample, now: start + .seconds(1)), .consume)
        XCTAssertEqual(forwarded.last?.relativeDelta, CGPoint(x: -5000, y: -243))
        session.update([], layout: Layout(["Mac"]))
        let returns = session.takeActions().compactMap { action -> CGPoint? in
            if case .land(let point) = action { return point }
            return nil
        }
        XCTAssertEqual(returns.count, 1)
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: .init(x: 300, y: 300))), .pass)
    }

    func testRelativeMotionSendsOnlyDeviceTravelWhenTheMacCursorIsRepositioned() {
        var session = session(relative: true)
        depart(&session)
        let center = desktop.parkingPoint(near: edge)
        let warp = CGPoint(x: center.x - edge.x + 4, y: center.y - edge.y + 2)
        _ = session.physical(pointer(.mouseMoved, at: center, dx: 4, dy: 2, cursorDelta: warp))
        _ = session.physical(pointer(.mouseMoved, at: center, cursorDelta: CGPoint(x: -4, y: -2)))
        _ = session.physical(pointer(.leftMouseDown, at: center))
        _ = session.physical(pointer(.leftMouseDragged, at: center, dx: 9, dy: -3, cursorDelta: .zero))
        _ = session.physical(pointer(.leftMouseUp, at: center))
        XCTAssertEqual(
            forwarded.compactMap(\.wmMessage), [.mouseMove, .mouseMove, .lButtonDown, .mouseMove, .lButtonUp])
        XCTAssertEqual(
            forwarded.filter { $0.wmMessage == .mouseMove }.compactMap(\.relativeDelta),
            [CGPoint(x: 4, y: 2), CGPoint(x: 9, y: -3)])
    }

    func testConfirmedFinderDragUsesTheSameMovementPacketsAsAnEmptyPointer() throws {
        let item = try file()
        for relative in [false, true] {
            var baseline = [SIMD4<UInt32>]()
            for dragging in [false, true] {
                commands.withLock { $0.removeAll() }
                var state = session(relative: relative)
                let type: CGEventType = dragging ? .leftMouseDragged : .mouseMoved
                let start = ContinuousClock.Instant.now
                let inside = CGPoint(x: edge.x - 8, y: edge.y)
                if dragging { _ = state.physical(pointer(.leftMouseDown, at: inside), now: start) }
                // Both gestures approach with two points per device count.
                for x in [inside.x, inside.x + 4] {
                    let move = pointer(type, at: CGPoint(x: x, y: edge.y), dx: 2, cursorDelta: CGPoint(x: 4, y: 0))
                    XCTAssertEqual(state.physical(move, now: start), .pass)
                }
                let hit = state.physical(pointer(type, at: edge, dx: 8), now: start)
                XCTAssertEqual(hit, dragging ? .pass : .consume)
                if dragging {
                    // A 1 kHz mouse can fill the motion history while Finder
                    // validates the file. These reports are clamped at the edge.
                    for tick in 1...32 {
                        let push = pointer(type, at: edge, dx: 3)
                        XCTAssertEqual(state.physical(push, now: start + .milliseconds(tick)), .pass)
                    }
                    XCTAssertTrue(
                        state.inspected(item, for: windows.id, request: state.inspectionID, now: start + .milliseconds(35)))
                }
                let anchor = try XCTUnwrap(cursorPositions(state.takeActions()).first)
                let entry = state.route.location
                for dx: Int64 in [3, 0, 2, -1, 8] {
                    let move = pointer(type, at: anchor, dx: dx, cursorDelta: CGPoint(x: -900, y: 600))
                    XCTAssertEqual(state.physical(move, now: start + .milliseconds(36)), .consume)
                    XCTAssertTrue(state.actions.isEmpty)
                }
                if !relative {
                    XCTAssertEqual(state.route.location.x, entry.x + 24 * 65535 / desktop.primary.width, accuracy: 0.01)
                }
                let packets = commands.withLock { values in
                    values.compactMap { command -> SIMD4<UInt32>? in
                        switch command {
                        case .enter(let p), .send(let p): return p.fields
                        default: return nil
                        }
                    }
                }
                XCTAssertEqual(packets.count, 5)
                if dragging {
                    XCTAssertEqual(packets, baseline)
                    XCTAssertEqual(state.physical(pointer(.leftMouseUp, at: anchor)), .finishDrag(at: anchor))
                    XCTAssertEqual(forwarded.last?.wmMessage, .lButtonUp)
                } else {
                    baseline = packets
                }
            }
        }
    }

    func testParkedDragsKeepBothButtonPairsAndIgnoreRepeatedCursorCorrections() {
        for relative in [false, true] {
            commands.withLock { $0.removeAll() }
            var state = session(relative: relative)
            state.switchTo(windows.id, departure: edge, edge: .right)
            let point = desktop.parkingPoint(near: edge)
            for left in [true, false] {
                let down: CGEventType = left ? .leftMouseDown : .rightMouseDown
                let drag: CGEventType = left ? .leftMouseDragged : .rightMouseDragged
                let up: CGEventType = left ? .leftMouseUp : .rightMouseUp
                let correction = CGPoint(x: -2200, y: 1200)
                XCTAssertEqual(state.physical(pointer(down, at: point)), .consume)
                for _ in 0..<8 {
                    XCTAssertEqual(state.physical(pointer(drag, at: point, cursorDelta: correction)), .consume)
                }
                let move = pointer(drag, at: point, dx: 6, dy: -3, cursorDelta: correction)
                XCTAssertEqual(state.physical(move), .consume)
                XCTAssertEqual(state.physical(pointer(up, at: point)), .consume)
            }
            XCTAssertTrue(state.route.remote)
            XCTAssertEqual(forwarded.compactMap(\.wmMessage), [
                .mouseMove, .lButtonDown, .mouseMove, .lButtonUp, .rButtonDown, .mouseMove, .rButtonUp,
            ])
            if relative {
                XCTAssertEqual(forwarded.filter { $0.wmMessage == .mouseMove }.compactMap(\.relativeDelta),
                    Array(repeating: CGPoint(x: 6, y: -3), count: 2))
            } else {
                XCTAssertEqual(state.route.location.x, 32768 + 12 * 65535 / desktop.primary.width, accuracy: 0.01)
                XCTAssertEqual(state.route.location.y, 32768 - 6 * 65535 / desktop.primary.height, accuracy: 0.01)
            }
        }
    }

    func testAnEarlyReturnRequestCannotBounceControlBetweenMachines() {
        var session = session(relative: true)
        let start = ContinuousClock.Instant.now
        depart(&session, now: start)
        let local = session.options.local.id
        let back = MouseData(x: 65466, y: 31200, wheelDelta: Int32(bitPattern: local.rawValue))
        _ = session.physical(pointer(.mouseMoved, at: edge, dx: -1), now: start + .milliseconds(6))
        session.nextMachine(back, from: windows, flags: [], now: start + .milliseconds(12))
        XCTAssertEqual(
            session.physical(pointer(.mouseMoved, at: edge, dx: -2), now: start + .milliseconds(95)), .consume)
        session.nextMachine(back, from: windows, flags: [], now: start + .milliseconds(112))
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: edge), now: start + .milliseconds(113)), .pass)
        XCTAssertEqual(forwarded.compactMap(\.relativeDelta).map(\.x), [-1, -2])
    }

    func testSlidingAlongTheEntryEdgeKeepsControlOnWindowsUntilTheMouseTurnsBack() {
        let layout = Layout(["Mac", "PC"], oneRow: false, wrap: true)
        var session = session(layout, relative: true)
        let start = ContinuousClock.Instant.now
        depart(&session, now: start)
        let local = session.options.local.id
        let back = MouseData(x: 65466, y: 31000, wheelDelta: Int32(bitPattern: local.rawValue))
        for step in 1...3 {
            let time = start + .milliseconds(125 * step)
            XCTAssertEqual(session.physical(pointer(.mouseMoved, at: edge, dy: 5), now: time), .consume)
            session.nextMachine(back, from: windows, flags: [], now: time + .milliseconds(1))
        }
        XCTAssertEqual(
            session.physical(pointer(.mouseMoved, at: edge, dx: -2), now: start + .milliseconds(500)), .consume)
        session.nextMachine(back, from: windows, flags: [], now: start + .milliseconds(510))
        XCTAssertEqual(session.physical(pointer(.mouseMoved, at: edge), now: start + .milliseconds(511)), .pass)
        XCTAssertEqual(forwarded.compactMap(\.relativeDelta).map(\.y), [5, 5, 5, 0])
    }

    func testNextMachineUsesTheRequestedSideOfAWrappedDesktopWithGaps() throws {
        for (x, y, screen) in [(65412, 61000, desktop.displays[0]), (71, 300, desktop.displays[2])] {
            var session = session(Layout(["Mac", "PC"], wrap: true), relative: true)
            let start = ContinuousClock.Instant.now
            session.switchTo(windows.id, now: start)
            let direction: Int64 = x > 32767 ? -4 : 4
            _ = session.physical(pointer(.mouseMoved, at: edge, dx: direction), now: start + .milliseconds(130))
            let local = session.options.local.id
            let request = MouseData(x: Int32(x), y: Int32(y), wheelDelta: Int32(bitPattern: local.rawValue))
            session.nextMachine(request, from: windows, flags: [], now: start + .milliseconds(150))
            let point = try XCTUnwrap(
                session.takeActions().compactMap { action -> CGPoint? in
                    if case .land(let point) = action { return point }
                    return nil
                }.first)
            XCTAssertTrue(screen.contains(point))
        }
    }

    func testWindowsDragIsRequestedBeforeLeavingWindowsAndNeverClicksTheMac() throws {
        var session = session()
        let start = ContinuousClock.Instant.now
        session.switchTo(windows.id, now: start)
        XCTAssertEqual(session.physical(pointer(.leftMouseDown, at: edge)), .consume)
        let crossing = pointer(.leftMouseDragged, at: edge, dx: -3000)
        XCTAssertEqual(session.physical(crossing, now: start + .milliseconds(150)), .consume)
        let packets = commands.withLock { items in
            items.compactMap { item -> MWBPacket? in
                if case .send(let packet) = item { return packet }
                return nil
            }
        }
        XCTAssertEqual(packets.compactMap(\.packageType), [.mouse, .explorerDragDrop, .hideMouse])
        let request = try XCTUnwrap(packets.first { $0.packageType == .explorerDragDrop })
        XCTAssertEqual(request.src, session.options.local.id)
        XCTAssertEqual(request.des, windows.id)
        let local = CGPoint(x: 120, y: 400)
        XCTAssertEqual(session.physical(pointer(.leftMouseDragged, at: local)), .moveLocally)
        XCTAssertEqual(session.physical(pointer(.leftMouseUp, at: local)), .consume)
    }
}
