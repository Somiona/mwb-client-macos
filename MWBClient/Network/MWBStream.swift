import Foundation
import Network

enum WireProtocol: String, Codable, Sendable {
    case authenticated, legacy

    static let authenticatedPrefix: [UInt8] = [0x4D, 0x57, 0x42, 1]  // MWB v1

    var adapter: any MWBStream.Type {
        switch self {
        case .authenticated: AuthenticatedStream.self
        case .legacy: LegacyStream.self
        }
    }
}

/// The clipboard requester finishes after identification. The sender finishes
/// after the declared payload. Only the legacy format needs its exact size.
enum ClipboardEnd: Sendable {
    case request
    case payload(Int)
}

/// An adapter owns one socket and its two independent cipher directions.
/// The session selects the adapter once, for both listeners and outbound connections.
protocol MWBStream: Actor {
    static var maxPayload: Int { get }
    static var inlineBatchIntervalDuringInput: Duration? { get }
    nonisolated var socket: NWConnection { get }
    var channel: Channel { get }
    var input: StreamInput { get set }

    static func negotiate(_ socket: NWConnection, role: Role, channel: Channel, key: String) async throws -> Self
    func identify(_ local: Machine, magic: UInt32) async throws -> Machine
    func acceptHandshakeAck(_ packet: MWBPacket) throws
    func readChunk(minimum: Int) async throws -> Data
    func encrypt(_ bytes: UnsafeRawBufferPointer) throws -> Data
    func finish(_ end: ClipboardEnd) async throws
    func expectEnd() async throws
}

extension MWBStream {
    static var inlineBatchIntervalDuringInput: Duration? { nil }

    static func open(_ socket: NWConnection, role: Role, channel: Channel, key: String) async throws -> Self {
        let deadline = socket.deadline(10)
        defer { deadline.cancel() }
        socket.start(queue: .global(qos: .userInitiated))
        return try await negotiate(socket, role: role, channel: channel, key: key)
    }

    func write(_ packet: MWBPacket, magic: UInt32?) async throws {
        let bytes = try packet.withFrame(magic: magic) { try encrypt($0) }
        try await socket.writeBytes(bytes)
    }

    func write(_ data: Data) async throws {
        let timeout = channel == .clipboard ? socket.deadline(30) : nil
        defer { timeout?.cancel() }
        for chunk in data.chunks(ofSize: Self.maxPayload) {
            let bytes = try chunk.withUnsafeBytes { try encrypt($0) }
            if !bytes.isEmpty { try await socket.writeBytes(bytes) }
        }
    }

    /// Headers must be complete. A file or image can consume each decrypted
    /// chunk immediately, even when Windows writes shorter records.
    func read(_ count: Int) async throws -> Data {
        while input.bytes.count < count {
            let chunk = try await readChunk(minimum: count - input.bytes.count)
            input.bytes.append(chunk)
        }
        return input.bytes.take(count)
    }

    func read(upTo limit: Int) async throws -> Data {
        if input.bytes.count == 0 {
            let bytes = try await readChunk(minimum: limit)
            if bytes.count <= limit { return bytes }
            input.bytes.append(bytes)
        }
        return input.bytes.take(min(input.bytes.count, limit))
    }

    func readMessage(magic: UInt32) async throws -> MWBPacket {
        while true {
            if let packet = try input.nextPacket(magic: magic) { return packet }
            try await refill()
        }
    }

    // Assemble inline copies here so a 1 MiB transfer doesn't require over
    // 21,000 hops between the socket actor and the session actor.
    func readEvent(for local: MachineID, magic: UInt32) async throws -> (MWBPacket, ClipboardContent?) {
        while true {
            while let packet = try input.nextPacket(magic: magic) {
                switch packet.packageType {
                case .handshake: throw WireError.invalidMessage
                case .handshakeAck:
                    try acceptHandshakeAck(packet)
                    continue
                default: break
                }
                guard packet.des == local || packet.des == .all else { continue }
                if let event = try input.consume(packet) { return event }
            }
            try await refill()
        }
    }

    private func refill() async throws {
        let chunk = try await readChunk(minimum: input.missingPacketBytes)
        input.bytes.append(chunk)
    }
}

struct StreamInput: Sendable {
    var bytes = ByteCursor()
    private var clipboard = InlineClipboard()

    var missingPacketBytes: Int {
        let count = bytes.count
        let size = count < MWBConstants.smallPacketSize ? MWBConstants.smallPacketSize : MWBConstants.bigPacketSize
        return size - count
    }

    mutating func nextPacket(magic: UInt32) throws -> MWBPacket? {
        try MWBPacket(reading: &bytes, magic: magic)
    }

    mutating func consume(_ packet: MWBPacket) throws -> (MWBPacket, ClipboardContent?)? {
        switch packet.packageType {
        case .clipboardText, .clipboardImage:
            let first = clipboard.isEmpty
            try clipboard.append(packet)
            return first ? (packet, nil) : nil
        case .clipboardDataEnd: return (packet, clipboard.finish())
        default: return (packet, nil)
        }
    }
}
