import CommonCrypto
import CryptoKit
import Foundation
import Network

/// PowerToys 0.101 and 0.102. Never selected by probing or retrying a connection.
actor LegacyStream: MWBStream {
    static let maxPayload = MWBConstants.fileBlockSize
    // The legacy receiver reads each 64-byte DATA frame in two CryptoStream
    // reads. During input, limit inline payload to 16 MiB/s to bound the
    // backlog ahead of the next mouse or keyboard event.
    static let inlineBatchIntervalDuringInput: Duration? =
        .seconds(Double(MWBConstants.clipboardBatchSize) / (16 * 1024 * 1024))
    nonisolated let socket: NWConnection
    let channel: Channel
    private let writer: LegacyCipher
    private let reader: LegacyCipher
    private var expectedAck = SIMD4<UInt32>.zero
    var input = StreamInput()

    private init(
        socket: NWConnection, channel: Channel, writer: sending LegacyCipher, reader: sending LegacyCipher
    ) {
        self.socket = socket
        self.channel = channel
        self.writer = writer
        self.reader = reader
    }

    static func negotiate(_ socket: NWConnection, role: Role, channel: Channel, key: String) async throws
        -> LegacyStream
    {
        let header = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let writer = try LegacyCipher(operation: CCOperation(kCCEncrypt), password: key, header: header)
        let noise = try SymmetricKey(size: .bits128).withUnsafeBytes(writer.update)
        try await socket.writeBytes(header + noise)

        let peer = try await socket.readBytes(32)
        guard !peer.starts(with: WireProtocol.authenticatedPrefix) else { throw WireError.version }
        let reader = try LegacyCipher(operation: CCOperation(kCCDecrypt), password: key, header: peer)
        let block = try await socket.readBytes(kCCBlockSizeAES128)
        _ = try block.withUnsafeBytes(reader.update)
        return LegacyStream(socket: socket, channel: channel, writer: writer, reader: reader)
    }

    func identify(_ local: Machine, magic: UInt32) async throws -> Machine {
        let deadline = socket.deadline(60)
        defer { deadline.cancel() }
        // MainTCPRoutine sends ten copies of one challenge before reading.
        let copies = 10
        var hello = local.announce(.handshake, to: .none)
        hello.fields = SymmetricKey(size: .bits128).withUnsafeBytes { $0.loadUnaligned(as: SIMD4<UInt32>.self) }
        expectedAck = ~hello.fields
        var batch = Data(capacity: copies * hello.transmittedSize)
        hello.withFrame(magic: magic) { frame in
            for _ in 0..<copies { batch.append(contentsOf: frame) }
        }
        try await write(batch)

        while true {
            let packet = try await readMessage(magic: magic)
            switch packet.packageType {
            case .handshake:
                var ack = local.announce(.handshakeAck, to: packet.des)
                ack.id = packet.id
                ack.fields = ~packet.fields
                try await write(ack, magic: magic)
            case .handshakeAck:
                try acceptHandshakeAck(packet)
                return try Machine(identification: packet)
            default: throw WireError.identity
            }
        }
    }

    func acceptHandshakeAck(_ packet: MWBPacket) throws {
        // Copies following the first valid reply belong to the same challenge.
        guard packet.fields == expectedAck else { throw WireError.key }
    }

    func readChunk(minimum: Int) async throws -> Data {
        let timeout = channel == .clipboard ? socket.deadline(30) : nil
        defer { timeout?.cancel() }
        let bytes = try await socket.readBytes(reader.needed(for: minimum), upTo: MWBConstants.batchSize)
        return try bytes.withUnsafeBytes(reader.update)
    }

    func encrypt(_ bytes: UnsafeRawBufferPointer) throws -> Data { try writer.update(bytes) }

    func finish(_ end: ClipboardEnd) async throws {
        guard case .payload(let length) = end else { return }
        let size = MWBConstants.smallPacketSize
        try await write(Data(count: size - length % size))
        try await socket.closeWrite()
    }

    // Legacy transfers end at the declared length, without a separate record.
    func expectEnd() {}
}
