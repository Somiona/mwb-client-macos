import Foundation
import Network

// The connection owns serialization. A large inline copy queues once and never
// blocks the network manager from handling other peers or receiving input.
enum MessageWrite: Sendable {
    case message(Data)
    case clipboard(PackageType, Data, sender: MachineID, firstID: UInt32, magic: UInt32)

    func write(to stream: AuthenticatedStream) async throws {
        switch self {
        case .message(let bytes):
            try await stream.write(bytes)
        case .clipboard(let type, let bytes, let sender, let firstID, let magic):
            var id = firstID
            var batch = Data(capacity: AuthenticatedStream.maxPayload)
            for start in stride(from: 0, to: bytes.count, by: 48) {
                var packet = MWBPacket(type, from: sender)
                packet.id = id
                id &+= 1
                packet.data = bytes[start..<min(bytes.count, start + 48)]
                batch.append(packet.framed(magic: magic))
                if batch.count == AuthenticatedStream.maxPayload {
                    try await stream.write(batch)
                    batch.removeAll(keepingCapacity: true)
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
    private let output: AsyncStream<MessageWrite>.Continuation
    let writer: Task<Void, Never>

    init(_ stream: AuthenticatedStream, _ machine: Machine, _ address: String, _ role: Role) {
        peer = machine
        self.address = address
        self.role = role
        socket = stream.socket
        let queue = AsyncStream<MessageWrite>.makeStream(bufferingPolicy: .bufferingOldest(2048))
        output = queue.continuation
        writer = Task {
            do {
                for await message in queue.stream { try await message.write(to: stream) }
            } catch { stream.socket.cancel() }
        }
    }

    func finish() { output.finish() }

    func enqueue(_ message: MessageWrite) {
        // Never drop a key-up or a clipboard fragment on a stalled connection.
        if case .dropped = output.yield(message) { socket.cancel() }
    }
}
