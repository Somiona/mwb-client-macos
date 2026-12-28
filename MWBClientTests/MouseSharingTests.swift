import AppKit
import XCTest

@testable import MWBClient

@MainActor
final class MouseSharingTests: XCTestCase {
    private var events: [CGEvent] = []
    private lazy var remote = InputInjection { [unowned self] in events.append($0) }

    private func move(_ x: CGFloat = 100, _ y: CGFloat = 100) {
        remote.perform(.move(CGPoint(x: x, y: y)), draw: false)
    }

    private func button(_ number: Int, down: Bool) {
        remote.perform(.button(number, down), draw: false)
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
