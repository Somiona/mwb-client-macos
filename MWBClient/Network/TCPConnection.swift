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

    func deadline(_ seconds: Int) -> Task<Void, Never> { deadline(.seconds(seconds)) }

    func deadline(_ duration: Duration) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { cancel() }
        }
    }

    func writeBytes(_ data: Data) async throws {
        try await sendBytes(data, context: .defaultMessage)
    }

    func closeWrite() async throws {
        try await sendBytes(nil, context: .finalMessage)
    }

    private func sendBytes(_ data: Data?, context: NWConnection.ContentContext) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(
                content: data, contentContext: context, isComplete: true,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    func readBytes(_ count: Int, upTo limit: Int? = nil) async throws -> Data {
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
