import AppKit
import XCTest
import os

@testable import MWBClient

@MainActor
final class MouseSharingTests: XCTestCase {
    @MainActor
    private final class TestCursor: CursorControl {
        var position = CGPoint(x: 1919, y: 340)
        let positionLock = CursorLock(position: { nil }, warp: { _ in })
        var parks: [CGPoint] = []
        var landings: [CGPoint] = []

        func capture(at point: CGPoint, hide: Bool, nativeDrag: Bool) { park(at: point) }
        func enterPanel() {}
        func park(at point: CGPoint) {
            parks.append(point)
            position = point
        }
        func release(at point: CGPoint) {
            landings.append(point)
            position = point
        }
    }

    private var events: [CGEvent] = []
    private lazy var remote = InputInjection { [unowned self] in events.append($0) }

    private func move(_ x: CGFloat = 100, _ y: CGFloat = 100) {
        remote.perform(.move(CGPoint(x: x, y: y)), draw: false)
    }

    private func button(_ number: Int, down: Bool) {
        remote.perform(.button(number, down), draw: false)
    }

    func testLateInputCannotUnparkTheMacButAnAnnouncedReturnLandsOnce() async throws {
        let settings = SettingsStore(testing: true)
        let mac = settings.options.local
        let win = Machine(id: .random(), name: "PC")
        let desktop = Desktop(displays: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        let cursor = TestCursor()
        var destinations: [MachineID] = []
        let packets = OSAllocatedUnfairLock(initialState: [PackageType]())
        let controller = InputController(
            settings: settings,
            submit: { command in
                if case .send(let packet) = command { packets.withLock { $0.append(packet.packageType) } }
            },
            switched: { destinations.append($0) }, injection: remote, desktop: desktop, cursor: cursor)
        controller.update([win], layout: Layout([mac.name, win.name], wrap: true))
        controller.switchTo(win.id)
        let t = ContinuousClock.Instant.now
        let entry = MouseData(x: 65464, y: 49000, dwFlags: 0x200)
        let notice = MWBPacket(.machineSwitched, from: win.id, to: mac.id)
        controller.receive(notice, from: win, receivedAt: t - .seconds(1))
        for message in [0x202, 0x205, 0x208, 0x20A, 0x20C, 0xFFFF, 0x200] {
            let stale = MouseData(x: 500, y: 700, dwFlags: UInt32(message)).packet(to: mac.id)
            controller.receive(stale, from: win, receivedAt: t + .milliseconds(25))
        }
        XCTAssertEqual(destinations, [win.id])
        XCTAssertTrue(cursor.landings.isEmpty)
        XCTAssertEqual(cursor.parks.count, 1)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(packets.withLock { $0.isEmpty })

        controller.receive(notice, from: win, receivedAt: t + .milliseconds(40))
        XCTAssertTrue(cursor.landings.isEmpty)
        controller.receive(entry.packet(to: mac.id), from: win, receivedAt: t + .milliseconds(42))
        XCTAssertEqual(destinations, [win.id, mac.id])
        XCTAssertEqual(cursor.landings, [desktop.quartz(entry.location)])
        XCTAssertEqual(events.map(\.type), [.mouseMoved])
        XCTAssertEqual(packets.withLock { $0 }, [.hideMouse])
    }

    func testRelativePeerCanClickLastPixelBeforeRequestingAnotherMachine() async throws {
        let settings = SettingsStore(testing: true)
        settings.options.hideCursor = false
        let mac = settings.options.local
        let win = Machine(id: .random(), name: "PC")
        let output = OSAllocatedUnfairLock(initialState: [MWBPacket]())
        let desktop = Desktop(displays: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        let controller = InputController(
            settings: settings,
            submit: { command in
                if case .send(let packet) = command { output.withLock { $0.append(packet) } }
            },
            switched: { _ in }, injection: remote, desktop: desktop)
        controller.update([win], layout: Layout([mac.name, win.name]))
        move(1916, 540)
        let t = ContinuousClock.Instant.now
        func receive(_ message: WMMouseMessage, _ dx: Int = 0, _ dy: Int = 0, at ms: Int) {
            let data = MouseData.relative(CGPoint(x: dx, y: dy), message: message, wheel: 0)
            controller.receive(data.packet(to: mac.id), from: win, receivedAt: t + .milliseconds(ms))
        }
        receive(.mouseMove, 3, at: 1)
        receive(.lButtonDown, at: 2)
        receive(.lButtonUp, at: 5)
        receive(.mouseMove, 0, 4, at: 20)
        XCTAssertTrue(output.withLock { $0.isEmpty })
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .mouseMoved, .leftMouseDown, .leftMouseUp, .mouseMoved])
        receive(.mouseMove, 6, at: 25)
        receive(.mouseMove, 6, at: 30)
        let requests = output.withLock { $0 }
        XCTAssertEqual(requests.map(\.packageType), [.nextMachine])
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.des, win.id)
        XCTAssertEqual(MouseData(from: request).wheelDelta, Int32(bitPattern: win.id.rawValue))
        XCTAssertLessThan(MouseData(from: request).x, 100)
    }

    func testNewPressFinishesALostReleaseWithoutEndingTheOtherButton() async throws {
        move()
        button(0, down: true)
        move(125)
        button(1, down: true)
        button(0, down: true)
        button(0, down: false)
        move(140)
        button(1, down: false)
        move(150)
        XCTAssertEqual(
            events.map(\.type),
            [
                .mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .leftMouseUp,
                .leftMouseDown, .leftMouseUp, .rightMouseDragged, .rightMouseUp, .mouseMoved,
            ])
        let left = events.filter { [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains($0.type) }
        let right = events.filter { [.rightMouseDown, .rightMouseDragged, .rightMouseUp].contains($0.type) }
        let first = try XCTUnwrap(left.first).getIntegerValueField(.mouseEventNumber)
        let second = try XCTUnwrap(left.last).getIntegerValueField(.mouseEventNumber)
        let other = try XCTUnwrap(right.first).getIntegerValueField(.mouseEventNumber)
        XCTAssertFalse([first, second, other].contains(0))
        XCTAssertEqual(Set([first, second, other]).count, 3)
        XCTAssertEqual(
            left.map { $0.getIntegerValueField(.mouseEventNumber) }, [first, first, first, second, second])
        XCTAssertEqual(right.map { $0.getIntegerValueField(.mouseEventNumber) }, [other, other, other])
        XCTAssertTrue(left.allSatisfy { $0.getIntegerValueField(.mouseEventClickState) == 1 })
    }

    func testClickCountsAreIndependentPerButtonAndEndAtADifferentPosition() async {
        move()
        for number in [0, 1, 0, 1] {
            button(number, down: true)
            button(number, down: false)
        }
        move(350)
        button(0, down: true)
        button(0, down: false)
        let clicks = events.filter { $0.type != .mouseMoved }
        XCTAssertEqual(
            clicks.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 1, 1, 2, 2, 2, 2, 1, 1])
    }

    func testEndOfControlReleasesEveryButtonAndModifierOnce() async {
        move()
        remote.key(KeyboardData(vkCode: 0x11))
        for number in 0...4 { button(number, down: true) }
        remote.reset()
        remote.reset()
        move()
        let released = events.filter { [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains($0.type) }
        XCTAssertEqual(
            released.map { $0.getIntegerValueField(.mouseEventButtonNumber) }.sorted(), [0, 1, 2, 3, 4])
        XCTAssertTrue(released.allSatisfy { $0.flags.contains(.maskControl) })
        XCTAssertEqual(events.last?.type, .mouseMoved)
        XCTAssertEqual(events.last?.flags, [])
        button(0, down: true)
        XCTAssertEqual(events.last?.getIntegerValueField(.mouseEventClickState), 1)
    }

    func testDelayedReleasesAndHideFromThePreviousComputerCannotEndANewDrag() async {
        let settings = SettingsStore(testing: true)
        settings.options.hideCursor = false
        let mac = settings.options.local
        let a = Machine(id: .random(), name: "One")
        let b = Machine(id: .random(), name: "Two")
        let controller = InputController(
            settings: settings, submit: { _ in }, switched: { _ in }, injection: remote)
        func send(_ message: WMMouseMessage, from peer: Machine) {
            let mouse = MouseData.relative(CGPoint(x: 4, y: 0), message: message, wheel: 0)
            controller.receive(mouse.packet(to: mac.id), from: peer)
        }
        controller.receive(KeyboardData(vkCode: 0xA2).packet(to: mac.id), from: a)
        send(.lButtonDown, from: a)
        send(.rButtonDown, from: b)
        send(.lButtonUp, from: a)
        controller.receive(KeyboardData(vkCode: 0xA2, flags: 0x80).packet(to: mac.id), from: a)
        controller.receive(MWBPacket(.hideMouse, to: mac.id), from: a)
        send(.mouseMove, from: b)
        controller.receive(MWBPacket(.hideMouse, to: mac.id), from: b)
        send(.mouseMove, from: b)
        XCTAssertEqual(
            events.map(\.type),
            [
                .flagsChanged, .leftMouseDown, .leftMouseUp, .flagsChanged, .rightMouseDown,
                .rightMouseDragged, .rightMouseUp, .mouseMoved,
            ])
        XCTAssertFalse(events.contains { $0.type == .rightMouseDragged && $0.flags.contains(.maskControl) })
    }

    func testScrollInversionReversesBothAxesAndKeepsTheOrthogonalAxisStill() async {
        for inverted in [false, true] {
            remote.invertScroll = inverted
            remote.perform(.scroll(120, false), draw: false)
            remote.perform(.scroll(120, true), draw: false)
        }
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, [40, 0, -40, 0])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) }, [0, -40, 0, 40])
    }
}
