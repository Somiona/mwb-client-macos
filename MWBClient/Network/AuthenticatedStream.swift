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
    static func mwbParameters(for channel: Channel) -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.keepaliveIdle = 15
        options.keepaliveInterval = 5
        options.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: options)
        if channel == .messages { parameters.serviceClass = .responsiveData }
        return parameters
    }

    static func dial(_ host: String, port: UInt16, channel: Channel) -> NWConnection {
        return NWConnection(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
            using: mwbParameters(for: channel))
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

    fileprivate func readBytes(_ count: Int, upTo limit: Int? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: limit ?? count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count >= count {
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
    private var incoming = Data()
    private var plaintext = Data()
    private var inline = InlineClipboard()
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

    // Take everything already available with the header. A complete mouse
    // record normally needs one receive, with no wait for a second record.
    private func readThrough(_ count: Int) async throws {
        let bytes = try await socket.readBytes(count - incoming.count, upTo: Self.maxPayload + 18)
        if incoming.isEmpty { incoming = bytes } else { incoming.append(bytes) }
    }

    private func nextRecord() async throws -> Data {
        let timeout = channel == .clipboard ? socket.deadline(30) : nil
        defer { timeout?.cancel() }
        if incoming.count < 2 { try await readThrough(2) }
        let index = incoming.startIndex
        let count = Int(incoming[index]) * 256 + Int(incoming[index + 1])
        guard count <= Self.maxPayload else { throw WireError.oversized }
        let total = 2 + count + 16
        if incoming.count < total { try await readThrough(total) }
        let record = incoming.prefix(total)
        incoming = incoming.count == total ? Data() : incoming.dropFirst(total)
        return try reader.open(record.dropFirst(2), header: record.prefix(2))
    }

    private func refill() async throws {
        let record = try await nextRecord()
        guard !record.isEmpty else { throw WireError.closed }
        if plaintext.isEmpty { plaintext = record } else { plaintext.append(record) }
    }

    func read(_ count: Int) async throws -> Data {
        while plaintext.count < count { try await refill() }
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

    private func readMessage(magic: UInt32) async throws -> MWBPacket {
        while true {
            if let packet = try MWBPacket(reading: &plaintext, magic: magic) { return packet }
            try await refill()
        }
    }

    // Assemble clipboard fragments on the connection. A 1 MiB copy otherwise
    // needs over 21,000 round trips between the stream and the session actor.
    func readEvent(for local: MachineID, magic: UInt32) async throws -> (MWBPacket, ClipboardContent?) {
        while true {
            let packet = try await readMessage(magic: magic)
            guard packet.des == local || packet.des == .all else { continue }
            switch packet.packageType {
            case .clipboardText, .clipboardImage:
                let first = inline.isEmpty
                try inline.append(packet)
                if first { return (packet, nil) }
            case .clipboardDataEnd: return (packet, inline.finish())
            default: return (packet, nil)
            }
        }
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
