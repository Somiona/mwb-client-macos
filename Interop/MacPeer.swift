import Foundation

@main struct Interop {
    static func main() async throws {
        let port = UInt16(CommandLine.arguments[1])!
        let version = WireProtocol(rawValue: CommandLine.arguments[2])!
        let config = NodeConfiguration(
            local: Machine(id: .random(), name: "MAC"), key: readLine()!,
            seed: "127.0.0.1", wireProtocol: version, port: port + 2, remotePort: port, loopbackOnly: true,
            inbox: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
                "receive"))
        let node = NetworkManager(config, layout: Layout(["MAC"]))
        let keyboard = KeyCodeMapper()
        try await node.start()
        var peer: Machine?
        var receivedB = false
        var rejectedPartial = false
        var transferred = false
        for await event in node.events {
            switch event {
            case .peers(let peers, _):
                if peers.isEmpty {
                    guard transferred else { throw WireError.closed }
                    await node.stop()
                    return
                }
                peer = peers.first
            case .packet(let sender, let packet, _) where transferred && packet.packageType == .keyboard:
                node.submit(.send(KeyboardData(from: packet).packet(to: sender.id)))
            case .packet(_, let packet, _) where packet.packageType == .keyboard:
                guard KeyboardData(from: packet).vkCode == 0x42 else { throw WireError.invalidMessage }
                receivedB = true
            case .clipboard(.image(let bytes), .paste):
                let length = 1024 * 1024
                guard bytes.count >= length, bytes.dropFirst(length).allSatisfy({ $0 == 0 }) else {
                    throw WireError.invalidTransfer
                }
                node.submit(.clipboard(.share(.image(bytes.prefix(length)))))
            case .clipboard(.text(let payload), _):
                let text = try ClipboardText(compressed: payload)
                guard receivedB, let peer, text.plain == String(repeating: "你好🌏", count: 25000) else {
                    throw WireError.invalidTransfer
                }
                let control = keyboard.key(0x3B)!
                node.submit(.send(control.packet(to: peer.id)))
                node.submit(.clipboard(.switched(peer.id)))
            case .transfer(.failed):
                let saved = FileManager.default.enumerator(at: config.inbox, includingPropertiesForKeys: nil)
                let files = (saved?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
                guard !rejectedPartial, let peer, files.isEmpty else { throw WireError.invalidTransfer }
                rejectedPartial = true
                node.submit(.send(KeyboardData(vkCode: 0x43).packet(to: peer.id)))
            case .clipboard(.file(let url), .paste):
                guard rejectedPartial, let peer else { throw WireError.invalidTransfer }
                let data = try Data(contentsOf: url)
                guard url.lastPathComponent == "image-中文.bin", data.count == 1_048_577,
                    data.enumerated().allSatisfy({ UInt8(truncatingIfNeeded: $0.offset) == $0.element })
                else {
                    throw WireError.invalidTransfer
                }
                let file = try FileOffer(url)
                node.submit(.clipboard(.drag(file, peer.id)))
                node.submit(.clipboard(.released))
                node.submit(.clipboard(.share(.file(file))))
            case .transfer(.sent) where !transferred:
                guard let peer else { throw WireError.closed }
                transferred = true
                // The drop finished while Windows is still opening the separate clipboard connection.
                let next = config.inbox.appendingPathComponent("next.txt")
                try Data("A later copy".utf8).write(to: next)
                node.submit(.clipboard(.share(.file(try FileOffer(next)))))
                node.submit(.send(keyboard.key(0x3B)!.release.packet(to: peer.id)))
            case .failure(let message):
                print(message)
                throw WireError.closed
            default: break
            }
        }
        throw WireError.closed
    }
}
