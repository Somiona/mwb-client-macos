import Foundation
import Network

enum MessageWrite: PendingMessage {
    case message(MWBPacket, entering: Bool = false)
    case clipboard(PackageType, Data, sender: MachineID, firstID: UInt32)

    func coalesced(with newer: MessageWrite) -> MessageWrite? {
        guard case .message(let first, false) = self, case .message(let second, false) = newer,
            let motion = first.coalescedMotion(with: second)
        else { return nil }
        return .message(motion)
    }

    private var isInput: Bool {
        guard case .message(let packet, _) = self else { return false }
        switch packet.packageType {
        case .mouse, .keyboard, .hideMouse, .nextMachine, .machineSwitched, .explorerDragDrop,
            .clipboardDragDrop, .clipboardDragDropEnd, .clipboardDragDropOperation:
            return true
        default: return false
        }
    }

    func write(to stream: AuthenticatedStream, magic: UInt32, pending: MessageQueue<MessageWrite>) async throws {
        switch self {
        case .message(let packet, _):
            try await stream.write(packet.framed(magic: magic))
        case .clipboard(let type, let bytes, let sender, let firstID):
            var id = firstID
            var batch = Data(capacity: AuthenticatedStream.maxPayload)
            // PowerToys ReceiveClipboardDataUsingTCP processes up to 100 other
            // messages before ClipboardDataEnd. Never interleave a second copy.
            var remaining = 100
            for start in stride(from: 0, to: bytes.count, by: 48) {
                var packet = MWBPacket(type, from: sender)
                packet.id = id
                id &+= 1
                packet.data = bytes[start..<min(bytes.count, start + 48)]
                batch.append(packet.framed(magic: magic))
                if batch.count == AuthenticatedStream.maxPayload {
                    try await stream.write(batch)
                    batch.removeAll(keepingCapacity: true)
                    if remaining > 0, case .message(let input, _) = pending.pop(when: { $0.isInput }) {
                        try await stream.write(input.framed(magic: magic))
                        remaining -= 1
                    }
                }
            }
            var end = MWBPacket(.clipboardDataEnd, from: sender)
            end.id = id
            batch.append(end.framed(magic: magic))
            try await stream.write(batch)
        }
    }
}

struct MessageLink {
    let peer: Machine
    let address: String
    let role: Role
    let socket: NWConnection
    private let output = MessageQueue<MessageWrite>()
    let writer: Task<Void, Never>

    init(_ stream: AuthenticatedStream, _ machine: Machine, _ address: String, _ role: Role, magic: UInt32) {
        peer = machine
        self.address = address
        self.role = role
        socket = stream.socket
        writer = Task(priority: .high) { [output] in
            do {
                for await message in output { try await message.write(to: stream, magic: magic, pending: output) }
            } catch { stream.socket.cancel() }
        }
    }

    func finish() { output.finish() }

    func enqueue(_ message: MessageWrite) {
        if !output.enqueue(message) { socket.cancel() }
    }
}
