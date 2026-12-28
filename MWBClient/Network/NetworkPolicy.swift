import Foundation
import Network

struct NetworkPolicy: Equatable, Sendable {
    var sameSubnet = false
    var reverseDNS = false
    var mappings: [String: String] = [:]

    init(sameSubnet: Bool = false, reverseDNS: Bool = false, mappings: String = "") {
        self.sameSubnet = sameSubnet
        self.reverseDNS = reverseDNS
        self.mappings = mappings.split(whereSeparator: \.isNewline).reduce(into: [:]) { table, line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count == 2 { table[parts[0].lowercased()] = String(parts[1]) }
        }
    }

    // Use the address actually selected for this connection, including DNS and IPv6 resolution.
    func validate(_ socket: NWConnection, name: String) async throws -> String {
        guard case .hostPort(let host, _) = socket.currentPath?.remoteEndpoint ?? socket.endpoint else {
            throw WireError.address
        }
        if sameSubnet, case .ipv4(let remote) = host,
            case .hostPort(.ipv4(let local), _) = socket.currentPath?.localEndpoint,
            !remote.rawValue.prefix(2).elementsEqual(local.rawValue.prefix(2))
        {
            throw WireError.address
        }
        let address = String(describing: host)
        if reverseDNS, mappings[name.lowercased()] != address {
            let valid = await Task.detached { Self.matches(address, name: name) }.value
            guard valid else { throw WireError.address }
        }
        return address
    }

    private static func matches(_ ip: String, name: String) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, nil, &hints, &info) == 0, let info else { return false }
        defer { freeaddrinfo(info) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard
            getnameinfo(
                info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer,
                socklen_t(buffer.count), nil, 0, NI_NAMEREQD) == 0
        else { return false }
        let hostname = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return hostname.split(separator: ".").first?.lowercased() == name.lowercased()
    }
}
