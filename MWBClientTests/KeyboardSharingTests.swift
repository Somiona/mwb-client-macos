import AppKit
import XCTest
import os

@testable import MWBClient

// Verify the wire packets and the events an app would receive. Never post to the user's session.
@MainActor
final class KeyboardSharingTests: XCTestCase {
    private let pc = Machine(id: .random(), name: "PC")
    private let sent = OSAllocatedUnfairLock(initialState: [KeyboardData]())

    private func session() -> InputRouter {
        var options = Preferences()
        options.name = "Mac"
        options.layout = Layout(["Mac", pc.name])
        let desktop = Desktop(displays: [CGRect(x: 0, y: 0, width: 1280, height: 720)])
        var router = InputRouter(options: options, desktop: desktop) { [sent] command in
            if case .send(let packet) = command, packet.packageType == .keyboard {
                sent.withLock { $0.append(KeyboardData(from: packet)) }
            }
        }
        router.update([pc], layout: options.layout)
        return router
    }

    func testBrazilianPunctuationInBothDirectionsAndUSOverride() async {
        let abnt = KeyboardSource(
            layout: .abnt2, punctuation: ["/": 0x5E, "\\": 0x0A, ";": 0x2C, "[": 0x1E, "]": 0x2A])
        let mappings: [(KeyCodeMapper, [UInt16], [UInt16])] = [
            (
                KeyCodeMapper(source: abnt), [0x5E, 0x0A, 0x2C, 0x1E, 0x2A, 0x41],
                [0xC1, 0xE2, 0xBF, 0xDD, 0xDC, 0xC2]
            ),
            (
                KeyCodeMapper(layout: .abnt2), [0x2C, 0x2A, 0x29, 0x21, 0x1E, 0x41],
                [0xC1, 0xE2, 0xBF, 0xDD, 0xDC, 0xC2]
            ),
            (
                KeyCodeMapper(layout: .us, source: abnt), [0x5E, 0x0A, 0x2C, 0x1E, 0x2A, 0x41],
                [0xBF, 0xDC, 0xBA, 0xDB, 0xDD, 0x6E]
            ),
            (
                KeyCodeMapper(layout: .us, source: KeyboardSource(layout: .abnt2)), [0x2C, 0x2A, 0x41],
                [0xBF, 0xDC, 0x6E]
            ),
        ]
        var router = session()
        router.switchTo(pc.id)
        for (mapping, codes, expected) in mappings {
            router.mapping = mapping
            var keys: [UInt16] = []
            let receiver = InputInjection { event in
                if event.type == .keyDown {
                    keys.append(UInt16(event.getIntegerValueField(.keyboardEventKeycode)))
                }
            }
            receiver.mapping = mapping
            for code in codes {
                _ = router.physical(.key(.keyDown, code, []))
                _ = router.physical(.key(.keyUp, code, []))
            }
            let packets = sent.withLock { buffer in
                defer { buffer.removeAll() }
                return buffer
            }
            XCTAssertEqual(packets.filter { !$0.isKeyUp }.map(\.vkCode), expected)
            XCTAssertEqual(packets.filter(\.isKeyUp).map(\.vkCode), expected)
            for packet in packets { receiver.key(packet) }
            XCTAssertEqual(keys, codes)
        }
    }

    func testChangingLayoutWhileTypingReleasesTheOriginalKeyAtBothEnds() async {
        var router = session()
        router.switchTo(pc.id)
        router.mapping = KeyCodeMapper(layout: .abnt2)
        _ = router.physical(.key(.keyDown, 0x2C, []))
        router.mapping = KeyCodeMapper(layout: .us)
        _ = router.physical(.key(.keyUp, 0x2C, []))
        let keys = sent.withLock { $0 }
        XCTAssertEqual(keys.map(\.vkCode), [0xC1, 0xC1])
        XCTAssertEqual(keys.map(\.isKeyUp), [false, true])

        var events: [CGEvent] = []
        let receiver = InputInjection { events.append($0) }
        receiver.mapping = KeyCodeMapper(source: KeyboardSource(layout: .abnt2, punctuation: ["/": 0x5E]))
        receiver.key(KeyboardData(vkCode: 0xC1))
        receiver.mapping = KeyCodeMapper()
        receiver.key(KeyboardData(vkCode: 0xC1, flags: 0x80))
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [0x5E, 0x5E])
    }

    func testHeldKeysKeepTheirOwnerWhenSwitchingComputers() async {
        var router = session()
        XCTAssertEqual(router.physical(.key(.flagsChanged, 0x37, .maskCommand)), .pass)
        XCTAssertEqual(router.physical(.key(.keyDown, 0x00, [])), .pass)
        router.switchTo(pc.id)
        XCTAssertEqual(router.physical(.key(.keyDown, 0x00, [], repeatKey: true)), .pass)
        XCTAssertEqual(router.physical(.key(.keyUp, 0x00, [])), .pass)
        XCTAssertEqual(router.physical(.key(.flagsChanged, 0x37, [])), .pass)
        XCTAssertEqual(router.physical(.key(.flagsChanged, 0x3E, .maskControl)), .consume)
        router.restore()
        XCTAssertEqual(router.physical(.key(.flagsChanged, 0x3E, [])), .consume)
        let keys = sent.withLock { $0 }
        XCTAssertEqual(keys.map(\.vkCode), [0xA3, 0xA3])
        XCTAssertEqual(keys.map(\.flags), [0x01, 0x81])
    }

    func testReleasingOneShiftKeepsTheOtherHeldAndNeverAddsFn() async {
        var router = session()
        router.switchTo(pc.id)
        let left = CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))
        let right = CGEventFlags(rawValue: UInt64(NX_DEVICERSHIFTKEYMASK))
        _ = router.physical(.key(.flagsChanged, 0x38, [.maskShift, left]))
        _ = router.physical(.key(.flagsChanged, 0x3C, [.maskShift, left, right]))
        _ = router.physical(.key(.flagsChanged, 0x38, [.maskShift, right]))
        _ = router.physical(.key(.keyDown, 0x02, [.maskShift, right]))
        _ = router.physical(.key(.keyUp, 0x02, [.maskShift, right]))
        _ = router.physical(.key(.flagsChanged, 0x3C, []))
        let keys = sent.withLock { $0 }
        XCTAssertEqual(keys.map(\.vkCode), [0xA0, 0xA1, 0xA0, 0x44, 0x44, 0xA1])
        XCTAssertEqual(keys.map(\.isKeyUp), [false, false, true, false, true, true])
        var events: [CGEvent] = []
        let receiver = InputInjection { events.append($0) }
        for key in keys { receiver.key(key) }
        XCTAssertEqual(
            events.map(\.type), [.flagsChanged, .flagsChanged, .flagsChanged, .keyDown, .keyUp, .flagsChanged])
        XCTAssertEqual(events.first(where: { $0.type == .keyDown })?.flags, [.maskShift, right])
        XCTAssertEqual(events.last?.flags, [])
    }

    func testCapsLockTogglesOncePerPressInBothDirections() async {
        var router = session()
        router.switchTo(pc.id)
        for flags: CGEventFlags in [.maskAlphaShift, .maskAlphaShift, [], []] {
            _ = router.physical(.key(.flagsChanged, 0x39, flags))
        }
        let keys = sent.withLock { $0 }
        XCTAssertEqual(keys.map(\.vkCode), [0x14, 0x14, 0x14, 0x14])
        XCTAssertEqual(keys.map(\.isKeyUp), [false, true, false, true])
        var events: [CGEvent] = []
        let receiver = InputInjection { events.append($0) }
        for key in keys {
            receiver.key(key)
            if !key.isKeyUp { receiver.key(key) }
        }
        XCTAssertEqual(events.map(\.type), Array(repeating: .flagsChanged, count: 4))
        XCTAssertEqual(events.map { $0.flags.contains(.maskAlphaShift) }, [true, true, false, false])
    }

    func testSwapUsesTheWindowsSideAndExtendedBitWithoutChangingLocalShortcuts() async {
        let swap = KeyCodeMapper(swapOptionCommand: true)
        var router = session()
        router.mapping = swap
        router.switchTo(pc.id)
        for (code, flag): (UInt16, CGEventFlags) in [
            (0x3A, .maskAlternate), (0x3D, .maskAlternate), (0x37, .maskCommand), (0x36, .maskCommand),
        ] {
            _ = router.physical(.key(.flagsChanged, code, flag))
            _ = router.physical(.key(.flagsChanged, code, []))
        }
        XCTAssertEqual(router.physical(.key(.keyDown, 0x35, [.maskControl, .maskAlternate])), .consume)
        XCTAssertEqual(router.physical(.key(.keyDown, 0x00, [])), .pass)
        let keys = sent.withLock { $0 }
        XCTAssertEqual(keys.map(\.vkCode), [0x5B, 0x5B, 0x5C, 0x5C, 0xA4, 0xA4, 0xA5, 0xA5])
        XCTAssertEqual(keys.map(\.flags), [1, 129, 1, 129, 0, 128, 1, 129])

        var events: [CGEvent] = []
        let receiver = InputInjection { events.append($0) }
        receiver.mapping = swap
        receiver.key(KeyboardData(vkCode: 0x12, flags: 1))
        receiver.mapping = KeyCodeMapper()
        receiver.key(KeyboardData(vkCode: 0xA5, flags: 0x81))
        receiver.key(KeyboardData(vkCode: 0x44))
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [0x36, 0x36, 0x02])
        XCTAssertTrue(events.first?.flags.contains(.maskCommand) == true)
        XCTAssertEqual(events.last?.flags, [])
    }

    func testKeypadAndMainKeysRemainDistinctEvenWhenHeldTogether() async {
        var events: [CGEvent] = []
        let receiver = InputInjection { events.append($0) }
        var router = session()
        router.switchTo(pc.id)
        let codes: [UInt16] = [0x24, 0x4C, 0x47, 0x52, 0x45, 0x4E, 0x43, 0x4B, 0x41, 0x1B]
        for code in codes { _ = router.physical(.key(.keyDown, code, [])) }
        let keys = sent.withLock { $0 }
        XCTAssertEqual(keys.map(\.vkCode), [0x0D, 0x0D, 0x90, 0x60, 0x6B, 0x6D, 0x6A, 0x6F, 0x6E, 0xBD])
        XCTAssertEqual(keys.map(\.flags), [0, 1, 1, 0, 0, 0, 0, 1, 0, 0])
        for key in keys { receiver.key(key) }
        receiver.reset()
        let presses = events.filter { $0.type == .keyDown }
        let releases = events.filter { $0.type == .keyUp }
        XCTAssertEqual(presses.map { $0.getIntegerValueField(.keyboardEventKeycode) }, codes.map(Int64.init))
        XCTAssertEqual(
            releases.map { $0.getIntegerValueField(.keyboardEventKeycode) }.sorted(),
            codes.sorted().map(Int64.init))
        for event in events {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            XCTAssertEqual(event.flags.contains(.maskNumericPad), code != 0x24 && code != 0x1B)
        }
    }
}
