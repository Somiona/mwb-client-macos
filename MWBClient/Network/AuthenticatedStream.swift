import CryptoKit
import Foundation
import Network

// One reader and one ordered writer per TCP socket. Record boundaries are independent of DATA.
actor AuthenticatedStream: MWBStream {
    static let maxPayload = MWBConstants.batchSize
    nonisolated let socket: NWConnection
    let channel: Channel
    private var writer: RecordCipher
    private var reader: RecordCipher
    private var incoming = ByteCursor()
    var input = StreamInput()
    private var finishedWriting = false

    private init(socket: NWConnection, channel: Channel, writer: RecordCipher, reader: RecordCipher) {
        self.socket = socket
        self.channel = channel
        self.writer = writer
        self.reader = reader
    }

    static func negotiate(_ socket: NWConnection, role: Role, channel: Channel, key: String) async throws
        -> AuthenticatedStream
    {
        var hello = Data(WireProtocol.authenticatedPrefix + [channel.rawValue, role.rawValue])
        SymmetricKey(size: .bits256).withUnsafeBytes { hello.append(contentsOf: $0) }
        try await socket.writeBytes(hello)
        let peer = try await socket.readBytes(38)
        guard peer.starts(with: WireProtocol.authenticatedPrefix) else { throw WireError.version }
        guard peer[4] == channel.rawValue, peer[5] == 1 - role.rawValue else { throw WireError.channel }
        let client = role == .client
        let keys = try MWBCrypto.keys(key, transcript: client ? hello + peer : peer + hello)
        let stream = AuthenticatedStream(
            socket: socket, channel: channel, writer: RecordCipher(client ? keys.client : keys.server),
            reader: RecordCipher(client ? keys.server : keys.client))
        try await stream.confirm()
        return stream
    }

    private func confirm() async throws {
        try await socket.writeBytes(writer.seal(Data()))
        do {
            guard try await nextRecord().isEmpty else { throw WireError.channel }
        } catch CryptoKitError.authenticationFailure {
            throw WireError.key
        }
    }

    // Take everything already available with the header. A complete mouse
    // record normally needs one receive, with no wait for a second record.
    private func receive(_ count: Int) async throws {
        let bytes = try await socket.readBytes(
            count - incoming.count, upTo: Self.maxPayload + RecordCipher.overhead)
        incoming.append(bytes)
    }

    private func nextRecord() async throws -> Data {
        let timeout = channel == .clipboard ? socket.deadline(30) : nil
        defer { timeout?.cancel() }
        if incoming.count < RecordCipher.headerSize { try await receive(RecordCipher.headerSize) }
        let header = incoming.take(RecordCipher.headerSize)
        let count = header.withUnsafeBytes { Int($0.loadUnaligned(as: UInt16.self).bigEndian) }
        guard count <= Self.maxPayload else { throw WireError.oversized }
        let total = count + RecordCipher.tagSize
        if incoming.count < total { try await receive(total) }
        return try reader.open(incoming.take(total), header: header)
    }

    func readChunk(minimum: Int) async throws -> Data {
        let record = try await nextRecord()
        guard !record.isEmpty else { throw WireError.closed }
        return record
    }

    func expectEnd() async throws {
        guard input.bytes.count == 0, try await nextRecord().isEmpty else { throw WireError.invalidTransfer }
    }

    func finish(_ end: ClipboardEnd) async throws {
        guard !finishedWriting else { throw WireError.closed }
        finishedWriting = true
        try await socket.writeBytes(writer.seal(Data()))
    }

    func encrypt(_ bytes: UnsafeRawBufferPointer) throws -> Data {
        guard !finishedWriting else { throw WireError.closed }
        return try writer.seal(bytes)
    }

    func acceptHandshakeAck(_ packet: MWBPacket) throws { throw WireError.invalidMessage }

    func identify(_ local: Machine, magic: UInt32) async throws -> Machine {
        let deadline = socket.deadline(60)
        defer { deadline.cancel() }
        try await write(local.announce(.handshake, to: .none), magic: magic)
        let hello = try await readMessage(magic: magic)
        guard hello.packageType == .handshake else { throw WireError.identity }
        return try Machine(identification: hello)
    }
}
