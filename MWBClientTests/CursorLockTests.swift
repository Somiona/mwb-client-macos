import CoreGraphics
import XCTest
import os

@testable import MWBClient

// Exercise the real worker with an in-memory pointer. No event tap, system
// cursor changes, active application or peer connection are required.
final class CursorLockTests: XCTestCase {
    private final class Pointer: Sendable {
        let position = OSAllocatedUnfairLock(initialState: CGPoint.zero)
        let writes = OSAllocatedUnfairLock(initialState: [CGPoint]())
        let changed = DispatchSemaphore(value: 0)

        func read() -> CGPoint { position.withLock { $0 } }

        func warp(_ point: CGPoint) {
            position.withLock { $0 = point }
            writes.withLock { $0.append(point) }
            changed.signal()
        }

        func waitForWrite(to point: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(changed.wait(timeout: .now() + 2), .success, file: file, line: line)
            XCTAssertEqual(read(), point, file: file, line: line)
        }
    }

    @MainActor
    func testWorkerPinsThroughReversalWhileAppKitIsBusyAndRepairsIdleDrift() async {
        let pointer = Pointer()
        let lock = CursorLock(position: pointer.read, warp: pointer.warp)
        let anchor = CGPoint(x: -8, y: -152)
        lock.acquire(at: anchor)
        defer { lock.cancel() }
        // Intentionally do not service the main run loop between movements.
        pointer.waitForWrite(to: anchor)
        for offset in [0, 1, -1, -7, -55, -400] {
            pointer.position.withLock { $0.x += CGFloat(offset) }
            lock.motion()
            pointer.waitForWrite(to: anchor)
        }
        // A displacement after the last HID report must also be corrected.
        pointer.position.withLock { $0.y -= 1 }
        pointer.waitForWrite(to: anchor)
        XCTAssertFalse(lock.place(at: .zero), "An overdue landing cannot overwrite a new lock")
        // Motion must wake the fast path again even when the pointer is still
        // at the anchor, with no displacement visible to the idle check.
        lock.motion()
        pointer.waitForWrite(to: anchor)
        XCTAssertEqual(pointer.writes.withLock { $0 }, Array(repeating: anchor, count: 9))
    }

    @MainActor
    func testForegroundDisassociationStopsRepeatedWarpsAndLosingFocusRestartsThem() async {
        let pointer = Pointer()
        let lock = CursorLock(position: pointer.read, warp: pointer.warp)
        let point = CGPoint(x: 8, y: 533)
        lock.acquire(at: point)
        defer { lock.cancel() }
        pointer.waitForWrite(to: point)
        lock.setDetached(true, at: point)
        for _ in 0..<8_000 { lock.motion() }
        XCTAssertEqual(pointer.changed.wait(timeout: .now() + .milliseconds(90)), .timedOut)
        pointer.position.withLock { $0.x += 16 }
        pointer.waitForWrite(to: point)
        lock.setDetached(false, at: point)
        pointer.waitForWrite(to: point)
        lock.motion()
        pointer.waitForWrite(to: point)
    }

    @MainActor
    func testSlowWarpCannotBlockInputOrOverwriteTheFinalLanding() async {
        let pointer = Pointer()
        let anchor = CGPoint(x: 1912, y: 270)
        let landing = CGPoint(x: 1918, y: 525)
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let lock = CursorLock(position: pointer.read) { point in
            if point == anchor {
                started.signal()
                XCTAssertEqual(finish.wait(timeout: .now() + 2), .success)
            }
            pointer.warp(point)
        }
        lock.acquire(at: anchor)
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        for _ in 0..<8_000 { lock.motion() }
        lock.cancel()
        finish.signal()
        XCTAssertTrue(lock.place(at: landing))
        lock.motion()
        XCTAssertEqual(pointer.writes.withLock { $0 }, [anchor, landing])
        XCTAssertEqual(pointer.read(), landing)
    }

    func testQueuedMotionCoalescesAndReentryUsesOnlyTheNewestTarget() {
        let pointer = Pointer()
        let old = CGPoint(x: 1912, y: 270)
        let new = CGPoint(x: 8, y: 800)
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let lock = CursorLock(position: pointer.read) { point in
            if point == old {
                started.signal()
                XCTAssertEqual(finish.wait(timeout: .now() + 2), .success)
            }
            pointer.warp(point)
        }
        lock.acquire(at: old)
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        lock.cancel()
        lock.acquire(at: new)
        for _ in 0..<8_000 { lock.motion() }
        finish.signal()
        XCTAssertEqual(pointer.changed.wait(timeout: .now() + 2), .success)
        pointer.waitForWrite(to: new)
        XCTAssertEqual(pointer.changed.wait(timeout: .now() + .milliseconds(90)), .timedOut)
        lock.cancel()
        XCTAssertEqual(pointer.writes.withLock { $0 }, [old, new])
    }

    @MainActor
    func testRouterPinsBeforeAppKitAndCancelsEveryExitWithoutWaitingForIt() async throws {
        enum Exit: CaseIterable { case escape, interruption, disconnect, displays, broadcast, incoming, stop }
        let first = Machine(id: .random(), name: "A")
        let second = Machine(id: .random(), name: "B")
        let desktop = Desktop(displays: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        let edge = CGPoint(x: 1919, y: 270)
        let anchor = desktop.parkingPoint(near: edge, crossing: .right)
        var options = Preferences()
        options.name = "Mac"
        options.layout = Layout([options.name, first.name, second.name])
        let pointer = Pointer()
        let lock = CursorLock(position: pointer.read, warp: pointer.warp)
        for exit in Exit.allCases {
            var state = InputRouter(options: options, desktop: desktop, cursorLock: lock) { _ in }
            state.update([first, second], layout: options.layout)
            state.switchTo(first.id, departure: edge, edge: .right)
            pointer.waitForWrite(to: anchor)
            state.switchTo(second.id, edge: .right)
            let move = try XCTUnwrap(CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: anchor, mouseButton: .left))
            move.setIntegerValueField(.eventUnacceleratedPointerMovementX, value: -1)
            XCTAssertEqual(state.physical(CapturedInput(.mouseMoved, move)), .consume)
            pointer.waitForWrite(to: anchor)
            switch exit {
            case .escape: _ = state.physical(.key(.keyDown, 0x35, [.maskControl, .maskAlternate]))
            case .interruption: _ = state.physical(.interrupted)
            case .disconnect: state.update([], layout: options.layout)
            case .displays: state.displaysChanged(Desktop(displays: [CGRect(x: 0, y: 0, width: 900, height: 800)]))
            case .broadcast: state.switchTo(.all)
            case .incoming:
                state.announce(second.id, at: .now)
                XCTAssertTrue(state.accept(.move, from: second.id, at: .now))
            case .stop: state.reset()
            }
            XCTAssertFalse(state.route.remote, "\(exit)")
            let placements = state.takeActions().filter(\.controlsCursor)
            XCTAssertEqual(placements.count, 1)
            guard case .land(let point) = placements.first else { return XCTFail("Missing landing after \(exit)") }
            lock.place(at: point)
            pointer.waitForWrite(to: point)
            lock.motion()
            XCTAssertEqual(pointer.changed.wait(timeout: .now() + .milliseconds(65)), .timedOut, "\(exit)")
        }
    }
}
