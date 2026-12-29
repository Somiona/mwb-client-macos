import Foundation
import Network

enum MessageWrite: PendingMessage {
    case message(MWBPacket, entering: Bool = false)
    case clipboard(InlineCopy)

    func coalesced(with newer: MessageWrite) -> MessageWrite? {
        guard case .message(let first, false) = self, case .message(let second, false) = newer,
            let motion = first.coalescedMotion(with: second)
        else { return nil }
        return .message(motion)
    }

    fileprivate var isInput: Bool {
        guard case .message(let packet, _) = self else { return false }
        switch packet.packageType {
        case .mouse, .keyboard, .hideMouse, .nextMachine, .machineSwitched, .explorerDragDrop,
            .clipboardDragDrop, .clipboardDragDropEnd, .clipboardDragDropOperation:
            return true
        default: return false
        }
    }
}

// One ordered writer for both normal input and input sent during inline copies.
private struct MessageWriter: Sendable {
    private static let burstLimit = 16
    private static let inlineInputLimit = 100
    let pending: MessageQueue<MessageWrite>
    let magic: UInt32
    let mouseButtons: MouseButtonDiagnostics
    // Reuse storage for bursts. Single packets stay on the stack.
    var packets = [MWBPacket]()
    var frames = Data()

    mutating func run(on stream: isolated some MWBStream) async throws {
        for await message in pending {
            switch message {
            case .message(let packet, _):
                _ = try await write(packet, to: stream)
            case .clipboard(let copy):
                try await writeClipboard(copy, to: stream)
            }
        }
    }

    private func nextInput() -> MWBPacket? {
        guard case .message(let packet, _) = pending.pop(when: { $0.isInput }) else { return nil }
        return packet
    }

    // Drain only packets already waiting. An isolated move goes straight to
    // the socket. A burst keeps every DATA frame, in order, in a single write.
    private mutating func write(
        _ first: MWBPacket, to stream: isolated some MWBStream, limit: Int = Self.burstLimit
    ) async throws -> Int {
        guard limit > 1, let second = nextInput() else {
            try await stream.write(first, magic: magic)
            mouseButtons.record(first, .written)
            return 1
        }
        defer {
            packets.removeAll(keepingCapacity: true)
            frames.removeAll(keepingCapacity: true)
        }
        packets.append(first)
        packets.append(second)
        while packets.count < limit, let packet = nextInput() { packets.append(packet) }
        frames.reserveCapacity(packets.count * MWBConstants.smallPacketSize)
        for packet in packets {
            packet.withFrame(magic: magic) { frames.append(contentsOf: $0) }
        }
        try await stream.write(frames)
        for packet in packets { mouseButtons.record(packet, .written) }
        return packets.count
    }

    private mutating func writeClipboard<Stream: MWBStream>(
        _ copy: InlineCopy, to stream: isolated Stream
    ) async throws {
        // PowerToys ReceiveClipboardDataUsingTCP processes up to 100 other
        // messages before ClipboardDataEnd. Never interleave a second copy.
        let start = ContinuousClock.now
        var remaining = Self.inlineInputLimit
        for (index, batch) in copy.batches(magic: magic).enumerated() {
            // Pace only a contended copy. Use absolute deadlines so slow
            // sockets and late timer wakeups add no cumulative delay.
            if let interval = Stream.inlineBatchIntervalDuringInput, (1..<Self.inlineInputLimit).contains(remaining) {
                let deadline = start + interval * index
                if deadline > .now { try await Task.sleep(until: deadline, clock: .continuous) }
            }
            try await stream.write(batch)
            if remaining > 0, let input = nextInput() {
                remaining -= try await write(input, to: stream, limit: min(remaining, Self.burstLimit))
            }
        }
        try await stream.write(copy.end, magic: magic)
    }
}

// The two routing tables share the same link, including its closing state.
// NetworkManager owns the link. Only the sendable queue crosses to the writer.
final class MessageLink {
    let peer: Machine
    let address: String
    let role: Role
    let socket: NWConnection
    private let output = MessageQueue<MessageWrite>()
    let writer: Task<Void, Never>
    private var closeTimeout: Task<Void, Never>?
    var isClosing: Bool { closeTimeout != nil }

    init(
        _ stream: some MWBStream, _ machine: Machine, _ address: String, _ role: Role,
        magic: UInt32, mouseButtons: MouseButtonDiagnostics
    ) {
        peer = machine
        self.address = address
        self.role = role
        socket = stream.socket
        writer = Task(priority: .high) { [output] in
            var sender = MessageWriter(pending: output, magic: magic, mouseButtons: mouseButtons)
            do {
                try await sender.run(on: stream)
                if !Task.isCancelled { try await stream.socket.closeWrite() }
            } catch { stream.socket.cancel() }
        }
    }

    // Stop accepting messages and let the writer finish all button releases
    // before closing its side of TCP. Keep the reader alive for the peer's EOF.
    func drain() {
        guard !isClosing else { return }
        closeTimeout = socket.deadline(.milliseconds(500))
        output.finish()
    }

    func retire() {
        closeTimeout?.cancel()
        writer.cancel()
        output.finish()
    }

    func enqueue(_ message: MessageWrite) {
        if !output.enqueue(message) { socket.cancel() }
    }
}
