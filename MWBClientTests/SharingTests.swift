import Darwin
import Foundation
import XCTest

@testable import MWBClient

// Tests use real listeners, paired machines and public session events. No system input or general pasteboard.
final class SharingTests: XCTestCase {
    @MainActor
    func testSwitchingBetweenJoiningAndHostingKeepsTheTwoKeysIndependent() async throws {
        let mac = SettingsStore(testing: true)
        mac.rename("Mac")
        let localKey = mac.hostKey
        let windowsKey = MWBCrypto.generateKey()
        mac.options.mappings = "OFFICE 127.0.0.1"
        mac.editTargetAddress(" OFFICE ")
        mac.target.securityKey = windowsKey

        func share(
            _ mode: PairingMode, with peerKey: String, using wireProtocol: WireProtocol = .authenticated,
            expectedLayout: Layout? = nil
        ) async throws {
            let port = try loopbackPort()
            var config = mac.prepare(mode)
            config.loopbackOnly = true
            config.port = port
            config.remotePort = port + 2
            let node = NetworkManager(config, layout: mac.options.layout)
            let other = NodeConfiguration(
                local: Machine(id: .random(), name: "OFFICE"), key: peerKey,
                seed: mode == .host ? "127.0.0.1" : "", wireProtocol: wireProtocol,
                port: port + 2, remotePort: port, loopbackOnly: true)
            let pc = NetworkManager(other, layout: Layout(["OFFICE"]))
            addTeardownBlock {
                await node.stop()
                await pc.stop()
            }
            let (listener, initiator) = mode == .host ? (node, pc) : (pc, node)
            try await listener.start()
            try await listener.waitForListener()
            try await initiator.start()
            try await node.waitForPeers(1)
            try await pc.waitForPeers(1, layout: expectedLayout)
            node.submit(.send(KeyboardData(vkCode: 0x41).packet(to: other.local.id)))
            let input = try await pc.input(.keyboard)
            XCTAssertEqual(KeyboardData(from: input).vkCode, 0x41)
            await initiator.stop()
            await listener.stop()
        }

        try await share(.join, with: windowsKey)
        mac.editTargetAddress("127.0.0.1")
        try await share(.host, with: localKey)
        let coordinator = AppCoordinator(settings: mac)
        coordinator.changeLayout(Layout(["Studio", "", "Mac", "Lab"], oneRow: false, wrap: true))
        mac.newHostKey()
        mac.editTargetAddress("office")
        try await share(.join, with: windowsKey)
        try await share(
            .host, with: mac.hostKey,
            expectedLayout: Layout(["Studio", "OFFICE", "Mac", "Lab"], oneRow: false, wrap: true))
        mac.editTargetAddress("127.0.0.1")
        mac.target.securityKey = windowsKey
        mac.options.useLegacyProtocol = true
        try await share(.join, with: windowsKey, using: .legacy)
        try await share(.host, with: mac.hostKey, using: .legacy)
        mac.options.useLegacyProtocol = false
        try await share(.join, with: windowsKey)
    }

    func testBothPeersCanControlEachOtherAndAdoptTheHostsLayout() async throws {
        try await withPair { host, guest in
            let layout = Layout(["Guest", "", "Host", ""], oneRow: false, wrap: true)
            guest.submit(.layout(layout))
            let learned = try await host.next { event -> Layout? in
                if case .peers(_, let received) = event, received == layout { return received }
                return nil
            }
            XCTAssertEqual(learned, layout)

            host.submit(.send(KeyboardData(vkCode: 0x41).packet(to: guestID)))
            let key = try await guest.input(.keyboard)
            XCTAssertEqual(KeyboardData(from: key).vkCode, 0x41)
            guest.submit(.send(MouseData(x: 42000, y: 100, dwFlags: 0x200).packet(to: hostID)))
            let mouse = try await host.input(.mouse)
            XCTAssertEqual(MouseData(from: mouse).location, CGPoint(x: 42000, y: 100))
        }
    }

    func testShutdownDrainsButtonReleasesBeforeHidingAndDisconnecting() async throws {
        try await withPair { host, guest in
            // Stop immediately without yielding to the command consumer.
            let messages: [UInt32] = [0x201, 0x204, 0x207, 0x202, 0x205, 0x208]
            for message in messages {
                host.submit(.send(MouseData(x: 32000, y: 12000, dwFlags: message).packet(to: guestID)))
            }
            host.submit(.send(MWBPacket(.hideMouse, to: guestID)))
            await host.stop()
            for expected in messages {
                let packet = try await guest.input(.mouse)
                XCTAssertEqual(MouseData(from: packet).dwFlags, expected)
            }
            let hide = try await guest.input(.hideMouse)
            XCTAssertEqual(hide.des, guestID)
            try await guest.waitForPeers(0)
            let once = MouseButtonDiagnostics.Counts(submitted: 1, written: 1)
            XCTAssertEqual(
                host.mouseButtons.snapshot, .init(leftDown: once, leftUp: once, rightDown: once, rightUp: once))
            XCTAssertEqual(guest.mouseButtons.snapshot, .init())
        }
    }

    func testButtonCountsDistinguishMissingRouteAndIgnoreOtherInput() async throws {
        let (sender, other) = try nodes()
        let ignored: [WMMouseMessage] = [
            .mouseMove, .mButtonDown, .mButtonUp, .mouseWheel, .mouseHWheel, .xButtonDown, .xButtonUp,
        ]
        for message in ignored {
            await sender.send(MouseData(dwFlags: message.rawValue).packet(to: guestID))
        }
        let down = MouseData(dwFlags: WMMouseMessage.rButtonDown.rawValue)
        await sender.send(down.packet(to: guestID, type: .nextMachine))
        await sender.send(KeyboardData(vkCode: 0x41).packet(to: guestID))
        XCTAssertEqual(sender.mouseButtons.snapshot, .init())

        // With no route the sender can submit a button, but cannot write it.
        await sender.send(down.packet(to: guestID))
        XCTAssertEqual(sender.mouseButtons.snapshot, .init(rightDown: .init(submitted: 1, written: 0)))
        XCTAssertEqual(other.mouseButtons.snapshot, .init())
    }

    func testInlineTextAndBitmapFollowEachOtherWithoutMixing() async throws {
        try await withPair { host, guest in
            let original = ClipboardText(
                plain: String(repeating: "你好🌏", count: 25000), rtf: "{\\rtf1 Hello}", html: "<p>一</p>")
            host.submit(.clipboard(.share(.text(try original.encoded()))))
            let image = Data((0..<10007).map { UInt8(truncatingIfNeeded: $0) })
            host.submit(.clipboard(.share(.image(image))))
            let first = try await guest.clipboard(.paste)
            let second = try await guest.clipboard(.paste)
            guard case .text(let bytes) = first, case .image(let png) = second else {
                return XCTFail("Wrong clipboard types")
            }
            XCTAssertEqual(try ClipboardText(compressed: bytes), original)
            XCTAssertEqual(png.prefix(image.count), image)
        }
    }

    func testPointerBurstsPreserveClickPositionsRelativeDistanceAndKeyOrderDuringCopy() async throws {
        try await pointerBurstsDuringCopy(using: .authenticated)
    }

    func testLegacyPointerBurstsPreserveInputOrderDuringCopy() async throws {
        try await pointerBurstsDuringCopy(using: .legacy)
    }

    private func pointerBurstsDuringCopy(using wireProtocol: WireProtocol) async throws {
        try await withPair(using: wireProtocol) { host, guest in
            let image = Data(repeating: 0x37, count: 1_048_576)
            host.submit(.clipboard(.share(.image(image))))
            func send(_ data: MouseData) { host.submit(.send(data.packet(to: guestID))) }
            for x in 1...1200 { send(MouseData(x: Int32(x), y: 42, dwFlags: 0x200)) }
            send(MouseData(x: 1200, y: 42, dwFlags: 0x201))
            for x in 1201...2400 { send(MouseData(x: Int32(x), y: 42, dwFlags: 0x200)) }
            send(MouseData(x: 2400, y: 42, dwFlags: 0x202))
            host.submit(.send(KeyboardData(vkCode: 0x41).packet(to: guestID)))
            for _ in 0..<900 { send(.relative(CGPoint(x: 1, y: -2), message: .mouseMove, wheel: 0)) }
            send(.relative(.zero, message: .mouseWheel, wheel: -120))
            for _ in 0..<500 { send(.relative(CGPoint(x: -3, y: 1), message: .mouseMove, wheel: 0)) }
            host.submit(.send(KeyboardData(vkCode: 0x41, flags: 128).packet(to: guestID)))

            var copyReceived = false
            var position = CGPoint.zero
            var checkpoints: [CGPoint] = []
            var events: [String] = []
            while !copyReceived || events.last != "key up" {
                let event = try await guest.next { event -> NodeEvent? in
                    switch event {
                    case .packet, .clipboard: return event
                    default: return nil
                    }
                }
                switch event {
                case .clipboard(.image(let data), .paste):
                    XCTAssertEqual(data.prefix(image.count), image)
                    copyReceived = true
                case .packet(_, let packet, _) where packet.packageType == .keyboard:
                    let key = KeyboardData(from: packet)
                    XCTAssertEqual(key.vkCode, 0x41)
                    events.append(key.isKeyUp ? "key up" : "key down")
                    checkpoints.append(position)
                case .packet(_, let packet, _) where packet.packageType == .mouse:
                    let data = MouseData(from: packet)
                    switch data.wmMessage {
                    case .mouseMove:
                        if let delta = data.relativeDelta {
                            position.x += delta.x
                            position.y += delta.y
                        } else {
                            position = data.location
                        }
                        continue
                    case .lButtonDown: events.append("down")
                    case .lButtonUp: events.append("up")
                    case .mouseWheel:
                        XCTAssertEqual(data.wheelDelta, -120)
                        events.append("scroll")
                    default: XCTFail("Unexpected pointer event")
                    }
                    checkpoints.append(position)
                default: break
                }
            }
            XCTAssertEqual(events, ["down", "up", "key down", "scroll", "key up"])
            let once = MouseButtonDiagnostics.Counts(submitted: 1, written: 1)
            XCTAssertEqual(host.mouseButtons.snapshot, .init(leftDown: once, leftUp: once))
            XCTAssertEqual(
                checkpoints,
                [
                    CGPoint(x: 1200, y: 42), CGPoint(x: 2400, y: 42), CGPoint(x: 2400, y: 42),
                    CGPoint(x: 3300, y: -1758), CGPoint(x: 1800, y: -1258),
                ])
        }
    }

    func testLargeImageOverClipboardSocket() async throws {
        try await copyLargeImage(using: .authenticated)
    }

    func testLegacyLargeImageOverClipboardSocket() async throws {
        try await copyLargeImage(using: .legacy)
    }

    private func copyLargeImage(using wireProtocol: WireProtocol) async throws {
        try await withPair(using: wireProtocol) { host, guest in
            let bytes = Data(repeating: 0x5a, count: 1024 * 1024 + 1)
            host.submit(.clipboard(.share(.image(bytes))))
            host.submit(.clipboard(.switched(guestID)))
            guard case .image(let received) = try await guest.clipboard(.paste) else {
                return XCTFail("Expected image")
            }
            XCTAssertEqual(received, bytes)
        }
    }

    func testSingleFileCopyInBothDirectionsAndEmptyFileDrop() async throws {
        try await copyAndDropFiles(using: .authenticated)
    }

    func testLegacySingleFileCopyInBothDirectionsAndEmptyFileDrop() async throws {
        try await copyAndDropFiles(using: .legacy)
    }

    @MainActor
    func testClearingTransferHistoryKeepsTheRemainingFileAndItsProgress() {
        let shelf = TransferShelf()
        let upload = FileTransfer(id: UUID(), peer: "Office", direction: .outgoing, filename: "a.png", size: 100)
        let download = FileTransfer(id: UUID(), peer: "Study", direction: .incoming, filename: "b.png", size: 300)
        shelf.update(.started(upload))
        shelf.update(.started(download))
        shelf.update(.advanced(upload.id, bytes: 50, bytesPerSecond: 25))
        shelf.update(.advanced(download.id, bytes: 30, bytesPerSecond: 15))
        XCTAssertEqual(shelf.fraction, 0.2)
        shelf.update(.sent(upload.id))
        XCTAssertEqual(shelf.fraction, 0.1)
        shelf.clearFinished()
        XCTAssertEqual(shelf.items.map(\.name), ["b.png"])
        shelf.interrupt()
        XCTAssertNil(shelf.fraction)
        XCTAssertEqual(shelf.items.map(\.state), [.cancelled])
    }

    private func copyAndDropFiles(using wireProtocol: WireProtocol) async throws {
        try await withPair(using: wireProtocol) { host, guest in
            for (sender, receiver, target) in [(host, guest, guestID), (guest, host, hostID)] {
                let source = folder.appendingPathComponent("image 文档.txt")
                let bytes = Data(repeating: 83, count: 65539)
                try bytes.write(to: source)
                sender.submit(.clipboard(.share(.file(try FileOffer(source)))))
                sender.submit(.clipboard(.switched(target)))
                guard case .file(let file) = try await receiver.clipboard(.paste) else {
                    return XCTFail("Expected a file URL")
                }
                XCTAssertEqual(file.lastPathComponent, source.lastPathComponent)
                XCTAssertEqual(try Data(contentsOf: file), bytes)
                let inbox = target == guestID ? guestInbox : hostInbox
                XCTAssertEqual(
                    file.standardizedFileURL,
                    inbox.appendingPathComponent(source.lastPathComponent).standardizedFileURL)
            }

            let empty = folder.appendingPathComponent("empty.txt")
            try Data().write(to: empty)
            host.submit(.clipboard(.drag(try FileOffer(empty), guestID)))
            _ = try await guest.input(.clipboardDragDropOperation)
            guest.submit(.clipboard(.drop(hostID)))
            guard case .file(let drop) = try await guest.clipboard(.desktop) else {
                return XCTFail("Expected a drop")
            }
            XCTAssertEqual(
                drop.standardizedFileURL, guestInbox.appendingPathComponent("empty.txt").standardizedFileURL)
            XCTAssertEqual(try Data(contentsOf: drop).count, 0)
        }
    }

    func testFileCopyAcceptsExactly100MiBAndRejectsLargerFiles() async throws {
        try await withPair { host, guest in
            let file = folder.appendingPathComponent("limit.bin")
            let limit: UInt64 = 100 * 1024 * 1024
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: limit + 1)
            host.submit(.clipboard(.share(.file(try FileOffer(file)))))
            _ = try await host.next { event in
                if case .clipboardFailure = event { return true }
                return nil
            }
            try handle.truncate(atOffset: limit - 1)
            try handle.seek(toOffset: limit - 1)
            try handle.write(contentsOf: Data([42]))
            try handle.close()

            host.submit(.clipboard(.share(.file(try FileOffer(file)))))
            host.submit(.clipboard(.switched(guestID)))
            guard case .file(let copy) = try await guest.clipboard(.paste) else {
                return XCTFail("Missing 100 MiB copy")
            }
            let received = try FileHandle(forReadingFrom: copy)
            XCTAssertEqual(try received.seekToEnd(), limit)
            try received.seek(toOffset: limit - 1)
            XCTAssertEqual(try received.readToEnd(), Data([42]))
            try received.close()
        }
    }

    func testRemoteScreenshotRespectsOptInAndDoesNotRequireFileSharing() async throws {
        try await withPair { host, guest in
            guest.submit(.clipboard(.policy(ClipboardPolicy(files: false))))
            host.submit(.clipboard(.capture(Data("private".utf8), guestID)))
            host.submit(.send(KeyboardData(vkCode: 0x41).packet(to: guestID)))
            _ = try await guest.input(.keyboard)
            host.submit(.clipboard(.policy(ClipboardPolicy(files: false, screenshots: true))))
            let image = Data("shared".utf8)
            host.submit(.clipboard(.capture(image, guestID)))
            guard case .image(let received) = try await guest.clipboard(.capture) else {
                return XCTFail("A screenshot must arrive as an image")
            }
            XCTAssertEqual(received, image)
            XCTAssertFalse(FileManager.default.fileExists(atPath: guestInbox.path))
        }
    }

    func testDisablingSharingStopsNewCopiesAndDoesNotReplayThem() async throws {
        try await withPair { host, guest in
            host.submit(.clipboard(.policy(ClipboardPolicy(enabled: false))))
            host.submit(.clipboard(.share(.text(try ClipboardText(plain: "private").encoded()))))
            host.submit(.clipboard(.policy(ClipboardPolicy())))
            host.submit(.clipboard(.share(.text(try ClipboardText(plain: "public").encoded()))))
            guard case .text(let bytes) = try await guest.clipboard(.paste) else {
                return XCTFail("Expected text")
            }
            XCTAssertEqual(try ClipboardText(compressed: bytes).plain, "public")
        }
    }

    func testRefreshRestoresControlWithoutRestartingTheHost() async throws {
        try await verifyReleaseOrder(using: .authenticated, closingWith: .refresh)
    }

    func testLegacyReconnectRestoresControlWithoutRestartingTheHost() async throws {
        try await verifyReleaseOrder(using: .legacy, closingWith: .refresh)
    }

    func testRemovingPeerDrainsBothButtonsBeforeDisconnect() async throws {
        try await verifyReleaseOrder(using: .authenticated, closingWith: .layout(Layout(["Guest"])))
    }

    func testRemovingLegacyPeerDrainsBothButtonsBeforeDisconnect() async throws {
        try await verifyReleaseOrder(using: .legacy, closingWith: .layout(Layout(["Guest"])))
    }

    func testStopWhileRefreshIsQueuedStillFinishesThePress() async throws {
        try await withPair { host, guest in
            guest.submit(.send(MouseData(dwFlags: WMMouseMessage.lButtonDown.rawValue).packet(to: hostID)))
            let down = try await host.input(.mouse)
            XCTAssertEqual(MouseData(from: down).wmMessage, .lButtonDown)
            guest.submit(.send(MouseData(dwFlags: WMMouseMessage.lButtonUp.rawValue).packet(to: hostID)))
            guest.submit(.send(MWBPacket(.hideMouse, to: hostID)))
            guest.submit(.refresh)
            await guest.stop()
            let up = try await host.input(.mouse)
            XCTAssertEqual(MouseData(from: up).wmMessage, .lButtonUp)
            _ = try await host.input(.hideMouse)
            try await host.waitForPeers(0)
        }
    }

    private func verifyReleaseOrder(using wireProtocol: WireProtocol, closingWith command: NodeCommand) async throws {
        try await withPair(using: wireProtocol) { host, guest in
            // Make sure the remote system has already seen both presses.
            func send(_ message: WMMouseMessage) {
                guest.submit(.send(MouseData(x: 24000, y: 16000, dwFlags: message.rawValue).packet(to: hostID)))
            }
            for button in [WMMouseMessage.lButtonDown, .rButtonDown] {
                send(button)
                let down = try await host.input(.mouse)
                XCTAssertEqual(MouseData(from: down).wmMessage, button)
            }
            // Submit the releases and connection change without yielding.
            send(.lButtonUp)
            send(.rButtonUp)
            guest.submit(.send(MWBPacket(.hideMouse, to: hostID)))
            guest.submit(command)
            enum Delivery: Equatable, Sendable { case mouse(WMMouseMessage?), hide, disconnected }
            var beforeDisconnect: [Delivery] = []
            while true {
                let next = try await host.next { event -> Delivery? in
                    switch event {
                    case .packet(_, let packet, _) where packet.packageType == .mouse:
                        return .mouse(MouseData(from: packet).wmMessage)
                    case .packet(_, let packet, _) where packet.packageType == .hideMouse: return .hide
                    case .peers(let peers, _) where peers.isEmpty: return .disconnected
                    default: return nil
                    }
                }
                if next == .disconnected { break }
                beforeDisconnect.append(next)
            }
            XCTAssertEqual(beforeDisconnect, [.mouse(.lButtonUp), .mouse(.rButtonUp), .hide])
            try await guest.waitForPeers(0)
            let once = MouseButtonDiagnostics.Counts(submitted: 1, written: 1)
            XCTAssertEqual(
                guest.mouseButtons.snapshot, .init(leftDown: once, leftUp: once, rightDown: once, rightUp: once))
            guard case .refresh = command else { return }
            try await host.waitForPeers(1)
            try await guest.waitForPeers(1)
            guest.submit(.send(KeyboardData(vkCode: 0x42).packet(to: hostID)))
            let key = try await host.input(.keyboard)
            XCTAssertEqual(KeyboardData(from: key).vkCode, 0x42)
        }
    }

    func testWrongKeyNeverBecomesAConnectedMachine() async throws {
        for mode in [WireProtocol.authenticated, .legacy] {
            try await verifyRefused(host: mode, guest: mode, guestKey: "Wrong-key-123456")
        }
    }

    func testMismatchedProtocolsAreRefusedEvenWithTheSameKey() async throws {
        try await verifyRefused(host: .authenticated, guest: .legacy)
        try await verifyRefused(host: .legacy, guest: .authenticated)
    }

    private func verifyRefused(
        host hostProtocol: WireProtocol, guest guestProtocol: WireProtocol, guestKey: String? = nil
    )
        async throws
    {
        let (host, guest) = try nodes(hostProtocol: hostProtocol, guestProtocol: guestProtocol, guestKey: guestKey)
        addTeardownBlock {
            await guest.stop()
            await host.stop()
        }
        try await host.start()
        try await host.waitForListener()
        try await guest.start()
        let accepted = try await guest.next { event -> Bool? in
            switch event {
            case .peers: true
            case .status(_, let status) where status != "Connecting": false
            default: nil
            }
        }
        XCTAssertFalse(accepted, "Host \(hostProtocol), guest \(guestProtocol)")
    }

    func testRepeatedTypingDeliversEachPressAndReleaseInOrder() async throws {
        try await withPair { host, guest in
            for round in 0..<4 {
                let keys = (0..<192).map { KeyboardData(vkCode: UInt16(0x41 + (round + $0) % 26)) }
                for key in keys {
                    host.submit(.send(key.packet(to: guestID)))
                    host.submit(.send(key.release.packet(to: guestID)))
                }
                for key in keys {
                    let press = try await guest.input(.keyboard)
                    let release = try await guest.input(.keyboard)
                    XCTAssertEqual(KeyboardData(from: press).vkCode, key.vkCode)
                    XCTAssertFalse(KeyboardData(from: press).isKeyUp)
                    XCTAssertEqual(KeyboardData(from: release).vkCode, key.vkCode)
                    XCTAssertTrue(KeyboardData(from: release).isKeyUp)
                }
            }
        }
    }

    func testSingleTargetThenBroadcastKeyboardAndClipboardToAllFourMachines() async throws {
        let key = MWBCrypto.generateKey()
        let machines = ["Mac", "Office", "Study", "Laptop"].map { Machine(id: .random(), name: $0) }
        let port = try loopbackPort(computers: machines.count)
        let nodes = machines.enumerated().map { index, machine in
            let config = NodeConfiguration(
                local: machine, key: key, seed: index == 0 ? "" : "127.0.0.1",
                port: port + UInt16(index * 2), remotePort: port, loopbackOnly: true)
            return NetworkManager(config, layout: Layout([machine.name]))
        }
        addTeardownBlock { for node in nodes { await node.stop() } }
        let host = nodes[0]
        try await host.start()
        try await host.waitForListener()
        for i in 1...3 {
            try await nodes[i].start()
            try await host.waitForPeers(i)
        }
        host.submit(.send(KeyboardData(vkCode: 0x41).packet(to: machines[2].id)))
        host.submit(.send(KeyboardData(vkCode: 0x42).packet(to: .all)))
        for message in [WMMouseMessage.rButtonDown, .rButtonUp] {
            host.submit(.send(MouseData.relative(.zero, message: message, wheel: 0).packet(to: .all)))
        }
        let image = Data((0..<65_541).map { UInt8(truncatingIfNeeded: $0) }).dropFirst(4)
        host.submit(.clipboard(.share(.image(image))))
        for i in 1...3 {
            if i == 2 {
                let targeted = try await nodes[i].input(.keyboard)
                XCTAssertEqual(KeyboardData(from: targeted).vkCode, 0x41)
            }
            let broadcast = try await nodes[i].input(.keyboard)
            XCTAssertEqual(KeyboardData(from: broadcast).vkCode, 0x42)
            for expected in [WMMouseMessage.rButtonDown, .rButtonUp] {
                let mouse = try await nodes[i].input(.mouse)
                XCTAssertEqual(MouseData(from: mouse).wmMessage, expected)
            }
            guard case .image(let copy) = try await nodes[i].clipboard(.paste) else {
                return XCTFail("Expected an image on \(machines[i].name)")
            }
            XCTAssertEqual(copy.prefix(image.count), image)
        }
        let copies = MouseButtonDiagnostics.Counts(submitted: 3, written: 3)
        XCTAssertEqual(host.mouseButtons.snapshot, .init(rightDown: copies, rightUp: copies))

        // Removing one route leaves the other writers live.
        host.submit(.layout(Layout(machines.dropLast().map(\.name))))
        host.submit(.send(KeyboardData(vkCode: 0x43).packet(to: .all)))
        for i in 1...2 {
            let key = try await nodes[i].input(.keyboard)
            XCTAssertEqual(KeyboardData(from: key).vkCode, 0x43)
        }
        try await nodes[3].waitForPeers(0)
    }

    func testCancelledDragAndARepeatDropDoNotReplaceExistingFiles() async throws {
        try await withPair { host, guest in
            let source = folder.appendingPathComponent("report.txt")
            try Data("new".utf8).write(to: source)
            host.submit(.clipboard(.drag(try FileOffer(source), guestID)))
            _ = try await guest.input(.clipboardDragDropOperation)
            host.submit(.clipboard(.cancelDrag))
            _ = try await guest.input(.clipboardDragDropEnd)
            XCTAssertFalse(FileManager.default.fileExists(atPath: guestInbox.path))

            try FileManager.default.createDirectory(at: guestInbox, withIntermediateDirectories: true)
            let original = guestInbox.appendingPathComponent("report.txt")
            try Data("existing".utf8).write(to: original)
            host.submit(.clipboard(.drag(try FileOffer(source), guestID)))
            _ = try await guest.input(.clipboardDragDropOperation)
            guest.submit(.clipboard(.drop(hostID)))
            guard case .file(let drop) = try await guest.clipboard(.desktop) else {
                return XCTFail("Missing drop")
            }
            XCTAssertEqual(try Data(contentsOf: original), Data("existing".utf8))
            XCTAssertEqual(try Data(contentsOf: drop), Data("new".utf8))
            XCTAssertEqual(drop.lastPathComponent, "report (2).txt")
        }
    }

    func testCancellingAnIncomingFileLeavesNoPartialFileAndSharingContinues() async throws {
        try await withPair { host, guest in
            let file = folder.appendingPathComponent("cancel-me.bin")
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 256 * 1024 * 1024)
            try handle.close()
            host.submit(.clipboard(.drag(try FileOffer(file), guestID)))
            _ = try await guest.input(.clipboardDragDropOperation)
            guest.submit(.clipboard(.drop(hostID)))
            let transfer = try await guest.next { event -> FileTransfer? in
                if case .transfer(.started(let file)) = event { return file }
                return nil
            }
            XCTAssertEqual(transfer.filename, file.lastPathComponent)
            XCTAssertEqual(transfer.peer, "Host")
            XCTAssertEqual(transfer.direction, .incoming)
            let progress = try await guest.next { event -> Int? in
                if case .transfer(.advanced(transfer.id, let bytes, _)) = event { return bytes }
                return nil
            }
            XCTAssertGreaterThan(progress, 0)
            XCTAssertLessThan(progress, transfer.size)
            guest.submit(.clipboard(.cancelTransfer(transfer.id)))
            _ = try await guest.next { event in
                if case .transfer(.cancelled(transfer.id)) = event { return true }
                return nil
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: guestInbox.path).isEmpty)
            let text = ClipboardText(plain: "still connected")
            host.submit(.clipboard(.share(.text(try text.encoded()))))
            guard case .text(let data) = try await guest.clipboard(.paste) else {
                return XCTFail("Missing next copy")
            }
            XCTAssertEqual(try ClipboardText(compressed: data), text)
        }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var guestInbox: URL { folder.appendingPathComponent("Guest/Desktop/MWB") }
    private var hostInbox: URL { folder.appendingPathComponent("Host/Desktop/MWB") }
    private let hostID = MachineID(rawValue: 30567)
    private let guestID = MachineID(rawValue: 84401)

    private func nodes(
        hostProtocol: WireProtocol = .authenticated, guestProtocol: WireProtocol? = nil, guestKey: String? = nil
    ) throws -> (NetworkManager, NetworkManager) {
        let base = try loopbackPort()
        let key = MWBCrypto.generateKey()
        func node(_ machine: Machine, host: Bool) -> NetworkManager {
            let config = NodeConfiguration(
                local: machine, key: host ? key : guestKey ?? key,
                generated: host, seed: host ? "" : "127.0.0.1",
                wireProtocol: host ? hostProtocol : guestProtocol ?? hostProtocol,
                port: host ? base : base + 2, remotePort: host ? base + 2 : base,
                loopbackOnly: true, inbox: host ? hostInbox : guestInbox)
            return NetworkManager(config, layout: Layout([machine.name]))
        }
        return (
            node(Machine(id: hostID, name: "Host"), host: true),
            node(Machine(id: guestID, name: "Guest"), host: false)
        )
    }

    private func withPair(
        using wireProtocol: WireProtocol = .authenticated,
        _ run: (NetworkManager, NetworkManager) async throws -> Void
    ) async throws {
        let (host, guest) = try nodes(hostProtocol: wireProtocol)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { [folder] in
            await guest.stop()
            await host.stop()
            try FileManager.default.removeItem(at: folder)
        }
        try await host.start()
        try await host.waitForListener()
        try await guest.start()
        try await host.waitForPeers(1)
        try await guest.waitForPeers(1)
        try await run(host, guest)
    }
}

// Each test computer needs adjacent clipboard and message ports on loopback.
private func loopbackPort(computers: Int = 2) throws -> UInt16 {
    let width = 2 * computers
    let candidates = stride(from: 30000, to: 48000, by: width)
    var local = sockaddr_in()
    local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    local.sin_family = sa_family_t(AF_INET)
    local.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    blocks: for base in candidates.shuffled() {
        var sockets: [Int32] = []
        defer { for fd in sockets { close(fd) } }
        for port in base..<(base + width) {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
            sockets.append(fd)
            local.sin_port = UInt16(port).bigEndian
            let result = withUnsafePointer(to: &local) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 { continue }
            if errno == EADDRINUSE { continue blocks }
            throw POSIXError(POSIXErrorCode(rawValue: errno)!)
        }
        return UInt16(base)
    }
    throw POSIXError(.EADDRINUSE)
}

private enum SessionFailure: Error {
    case timeout, stopped
    case failed(String)
}

extension NetworkManager {
    fileprivate nonisolated func next<T: Sendable>(_ match: @escaping @Sendable (NodeEvent) -> T?) async throws
        -> T
    {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                for await event in self.events {
                    if let value = match(event) { return value }
                    if case .failure(let error) = event { throw SessionFailure.failed(error) }
                    if case .clipboardFailure(let error) = event { throw SessionFailure.failed(error) }
                    if case .transfer(.failed(_, let error)) = event { throw SessionFailure.failed(error) }
                }
                throw SessionFailure.stopped
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw SessionFailure.timeout
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    fileprivate nonisolated func waitForListener() async throws {
        _ = try await next { event in
            if case .listening = event { return true }
            return nil
        }
    }
    fileprivate nonisolated func waitForPeers(_ count: Int, layout expected: Layout? = nil) async throws {
        _ = try await next { event -> Bool? in
            guard case .peers(let machines, let layout) = event, machines.count == count,
                expected == nil || expected == layout
            else { return nil }
            return true
        }
    }
    fileprivate nonisolated func input(_ type: PackageType) async throws -> MWBPacket {
        try await next { event in
            if case .packet(_, let input, _) = event, input.packageType == type { return input }
            return nil
        }
    }
    fileprivate nonisolated func clipboard(_ action: ClipboardAction) async throws -> ClipboardContent {
        try await next { event in
            if case .clipboard(let data, let mode) = event, mode == action { return data }
            return nil
        }
    }
}
