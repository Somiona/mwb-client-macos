import CryptoKit
import Foundation
import Network

enum Channel: UInt8, CaseIterable, Sendable {
    case messages, clipboard
}

enum Role: UInt8, Sendable {
    case server, client
}

extension NWConnection {
    static func mwbParameters() -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.keepaliveIdle = 15
        options.keepaliveInterval = 5
        options.keepaliveCount = 3
        return NWParameters(tls: nil, tcp: options)
    }

    static func dial(_ host: String, port: UInt16) -> NWConnection {
        return NWConnection(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
            using: mwbParameters())
    }

    func deadline(_ seconds: Int) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { cancel() }
        }
    }

    fileprivate func writeBytes(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    fileprivate func readBytes(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: WireError.closed)
                }
            }
        }
    }
}

// One reader and one ordered writer per TCP socket. Record boundaries are independent of DATA.
actor AuthenticatedStream {
    static let maxPayload = 16 * 1024
    nonisolated let socket: NWConnection
    private let channel: Channel
    private var writer: RecordCipher
    private var reader: RecordCipher
    private var plaintext = Data()
    private var finishedWriting = false

    private init(socket: NWConnection, channel: Channel, writer: RecordCipher, reader: RecordCipher) {
        self.socket = socket
        self.channel = channel
        self.writer = writer
        self.reader = reader
    }

    static func open(_ socket: NWConnection, role: Role, channel: Channel, key: String) async throws
        -> AuthenticatedStream
    {
        let deadline = socket.deadline(10)
        defer { deadline.cancel() }
        socket.start(queue: .global(qos: .userInitiated))
        let version: [UInt8] = [77, 87, 66, 1]
        var hello = Data(version + [channel.rawValue, role.rawValue])
        SymmetricKey(size: .bits256).withUnsafeBytes { hello.append(contentsOf: $0) }
        try await socket.writeBytes(hello)
        let peer = try await socket.readBytes(38)
        guard peer.starts(with: version) else { throw WireError.version }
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

    private func nextRecord() async throws -> Data {
        let timeout = channel == .clipboard ? socket.deadline(30) : nil
        defer { timeout?.cancel() }
        let header = try await socket.readBytes(2)
        let count = Int(header[0]) * 256 + Int(header[1])
        guard count <= Self.maxPayload else { throw WireError.oversized }
        let encrypted = try await socket.readBytes(count + 16)
        return try reader.open(encrypted, header: header)
    }

    func read(_ count: Int) async throws -> Data {
        while plaintext.count < count {
            let record = try await nextRecord()
            guard !record.isEmpty else { throw WireError.closed }
            if plaintext.isEmpty { plaintext = record } else { plaintext.append(record) }
        }
        let value = Data(plaintext.prefix(count))
        plaintext = plaintext.count == count ? Data() : plaintext.dropFirst(count)
        return value
    }

    func expectEnd() async throws {
        guard plaintext.isEmpty, try await nextRecord().isEmpty else { throw WireError.invalidTransfer }
    }

    func finish() async throws {
        guard !finishedWriting else { throw WireError.closed }
        finishedWriting = true
        try await socket.writeBytes(writer.seal(Data()))
    }

    func write(_ data: Data) async throws {
        guard !finishedWriting else { throw WireError.closed }
        let timeout = channel == .clipboard ? socket.deadline(30) : nil
        defer { timeout?.cancel() }
        var remaining = data
        while !remaining.isEmpty {
            let chunk = remaining.prefix(Self.maxPayload)
            try await socket.writeBytes(writer.seal(chunk))
            remaining = remaining.dropFirst(chunk.count)
        }
    }

    func readMessage(magic: UInt32) async throws -> MWBPacket {
        let head = try await read(32)
        let packet = MWBPacket(rawData: head)
        guard packet.validHeader(magic: magic), packet.packageType != nil else { throw WireError.invalidMessage }
        guard packet.isBig else { return packet }
        let tail = try await read(32)
        return MWBPacket(rawData: head + tail)
    }

    func identify(_ local: Machine, magic: UInt32) async throws -> Machine {
        let deadline = socket.deadline(60)
        defer { deadline.cancel() }
        try await write(local.announce(.handshake, to: .none).framed(magic: magic))
        let hello = try await readMessage(magic: magic)
        guard hello.packageType == .handshake else { throw WireError.identity }
        return try Machine(identification: hello)
    }
}
