import Foundation
import XCTest

@testable import MWBClient

final class MessageQueueTests: XCTestCase {
    func testMovesCoalesceOnlyBetweenOrderedInputEvents() async {
        let queue = MessageQueue<MessageWrite>()
        let peer = MachineID.random()
        func move(_ x: Int32) -> MWBPacket {
            MouseData(x: x, y: 72, dwFlags: WMMouseMessage.mouseMove.rawValue).packet(to: peer)
        }
        func relative(_ x: Int) -> MWBPacket {
            MouseData.relative(CGPoint(x: x, y: 0), message: .mouseMove, wheel: 0).packet(to: peer)
        }
        let down = MouseData(dwFlags: WMMouseMessage.lButtonDown.rawValue).packet(to: peer)
        let up = MouseData(dwFlags: WMMouseMessage.lButtonUp.rawValue).packet(to: peer)
        queue.enqueue(.message(move(1), entering: true))
        for x in 2...100 { queue.enqueue(.message(move(Int32(x)))) }
        queue.enqueue(.message(down))
        queue.enqueue(.message(relative(8)))
        queue.enqueue(.message(relative(-3)))
        queue.enqueue(.message(up))
        queue.enqueue(.message(move(101)))
        queue.finish(with: .message(MWBPacket(.hideMouse, to: peer)))
        queue.finish(with: .message(up))
        XCTAssertFalse(queue.enqueue(.message(down)))

        var packets = [MWBPacket]()
        for await item in queue {
            guard case .message(let packet, _) = item else { return XCTFail("Unexpected copy") }
            packets.append(packet)
        }
        XCTAssertEqual(packets.last?.packageType, .hideMouse)
        let mouse = packets.dropLast().map(MouseData.init(from:))
        XCTAssertEqual(
            mouse.map(\.wmMessage), [.mouseMove, .mouseMove, .lButtonDown, .mouseMove, .lButtonUp, .mouseMove])
        let absolute = mouse.filter { $0.wmMessage == .mouseMove && $0.relativeDelta == nil }
        XCTAssertEqual(absolute.map(\.x), [1, 100, 101])
        XCTAssertEqual(mouse.compactMap(\.relativeDelta), [CGPoint(x: 5, y: 0)])
    }

    func testProducerBurstsWakeOneReaderAndDrainBeforeFinish() async {
        let queue = MessageQueue<NodeCommand>()
        let reader = Task {
            var received = [UInt32]()
            for await command in queue {
                if case .send(let packet) = command { received.append(packet.id) }
            }
            return received
        }
        let sequence = Array(UInt32(1)...1024)
        for id in sequence {
            var packet = MWBPacket(.keyboard)
            packet.id = id
            XCTAssertTrue(queue.enqueue(.send(packet)))
            if id.isMultiple(of: 8) { await Task.yield() }
        }
        queue.finish()
        let received = await reader.value
        XCTAssertEqual(received, sequence)
    }
}
