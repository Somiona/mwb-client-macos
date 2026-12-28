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

extension MWBStream {
    // Dequeue, frame and encrypt on the socket actor, in wire order.
    fileprivate func writeMessages(_ pending: MessageQueue<MessageWrite>, magic: UInt32) async throws {
        for await message in pending {
            switch message {
            case .message(let packet, _):
                try await write(packet, magic: magic)
            case .clipboard(let copy):
                try await writeClipboard(copy, magic: magic, pending: pending)
            }
        }
    }

    fileprivate func writeClipboard(_ copy: InlineCopy, magic: UInt32, pending: MessageQueue<MessageWrite>)
        async throws
    {
        // PowerToys ReceiveClipboardDataUsingTCP processes up to 100 other
        // messages before ClipboardDataEnd. Never interleave a second copy.
        var remaining = 100
        for batch in copy.batches(magic: magic) {
            try await write(batch)
            if remaining > 0, case .message(let input, _) = pending.pop(when: { $0.isInput }) {
                try await write(input, magic: magic)
                remaining -= 1
            }
        }
        try await write(copy.end, magic: magic)
    }
}

struct MessageLink {
    let peer: Machine
    let address: String
    let role: Role
    let socket: NWConnection
    private let output = MessageQueue<MessageWrite>()
    let writer: Task<Void, Never>

    init(_ stream: some MWBStream, _ machine: Machine, _ address: String, _ role: Role, magic: UInt32) {
        peer = machine
        self.address = address
        self.role = role
        socket = stream.socket
        writer = Task(priority: .high) { [output] in
            do { try await stream.writeMessages(output, magic: magic) } catch { stream.socket.cancel() }
        }
    }

    func finish() { output.finish() }

    func enqueue(_ message: MessageWrite) {
        if !output.enqueue(message) { socket.cancel() }
    }
}
