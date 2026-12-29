import Foundation
import Network

struct NodeConfiguration: Sendable {
    let local: Machine
    let key: String
    var generated = false
    var seed = ""
    var policy = NetworkPolicy()
    var clipboard = ClipboardPolicy()
    var wireProtocol = WireProtocol.authenticated
    var port = MWBConstants.clipboardPort
    var remotePort = MWBConstants.clipboardPort
    var loopbackOnly = false
    var inbox = FileInbox.directory
}

enum NodeEvent: Sendable {
    case listening
    case peers([Machine], Layout)
    case status(String, String)
    case failure(String)
    // Local monotonic time, never serialized or compared with a peer clock.
    case packet(Machine, MWBPacket, receivedAt: ContinuousClock.Instant)
    case clipboard(ClipboardContent, ClipboardAction)
    case clipboardFailure(String)
    case transfer(TransferEvent)
}

enum NodeCommand: Sendable {
    case send(MWBPacket)
    case enter(MWBPacket)
    case layout(Layout)
    case activity(Bool)
    case refresh
    case clipboard(ClipboardCommand)
}

enum ClipboardCommand: Sendable {
    case cancelTransfer(UUID)
    case share(ClipboardCopy?)
    case policy(ClipboardPolicy)
    case switched(MachineID)
    case drag(FileOffer, MachineID)
    case released
    case cancelDrag
    case drop(MachineID)
    case capture(Data, MachineID)
}

actor NetworkManager {
    nonisolated let events = MessageQueue<NodeEvent>()
    nonisolated let mouseButtons = MouseButtonDiagnostics()
    private nonisolated let commands = MessageQueue<NodeCommand>()
    let config: NodeConfiguration
    let adapter: any MWBStream.Type
    var local: Machine { config.local }
    private var layout: Layout
    private var magic: UInt32 = 0
    private var generated: Bool
    private enum State { case idle, running, refreshing, stopped }
    private var state = State.idle
    private var running: Bool { state == .running }
    private var listeners: [Channel: NWListener] = [:]
    private var ready = Set<Channel>()
    private var sender: Task<Void, Never>?
    private var maintenance: Task<Void, Never>?
    private var attempts = Set<String>()
    private var addresses: [String: String] = [:]
    private var seedPeer: String?
    private var removed = Set<String>()
    private var sockets: [ObjectIdentifier: NWConnection] = [:]
    private var readers: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var links: [ObjectIdentifier: MessageLink] = [:]
    private var routes: [MachineID: MessageLink] = [:]
    private var dedup: [MachineID: PackageDeduplicator] = [:]
    private var serial = UInt32.random(in: 1..<0x7fff_ffff)
    private var active = false
    var transfers = ClipboardSession()

    init(_ config: NodeConfiguration, layout: Layout) {
        self.config = config
        adapter = config.wireProtocol.adapter
        self.layout = layout
        generated = config.generated
        transfers.policy = config.clipboard
    }

    nonisolated func submit(_ command: NodeCommand) {
        if !commands.enqueue(command) { events.finish(with: .failure("Input sender stalled")) }
    }

    nonisolated func emit(_ event: NodeEvent) {
        if !events.enqueue(event) { events.finish(with: .failure("Input receiver stalled")) }
    }

    func start() throws {
        guard state == .idle else { return }
        guard Machine.validName(local.name), local.id != .none, local.id != .all else { throw WireError.identity }
        guard MWBCrypto.validKey(config.key) else { throw WireError.key }
        magic = MWBCrypto.magic(config.key)
        layout.include(local.name)
        for channel in Channel.allCases {
            let parameters = NWConnection.mwbParameters(for: channel)
            if config.loopbackOnly { parameters.requiredInterfaceType = .loopback }
            parameters.allowLocalEndpointReuse = true
            let port = config.port + (channel == .messages ? 1 : 0)
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = { [weak self] socket in
                Task { await self?.accept(socket, channel: channel) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { await self?.listenerChanged(channel, state) }
            }
            listeners[channel] = listener
        }
        state = .running
        for listener in listeners.values { listener.start(queue: .global(qos: .userInitiated)) }
        sender = Task(priority: .high) {
            for await command in commands { await handle(command) }
        }
        maintenance = Task {
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                guard running else { continue }
                transfers.expire()
                maintainConnections()
                ticks += 1
                if ticks % 12 == 0 {
                    send(local.announce(active ? .awake : .heartbeat))
                    active = false
                }
            }
        }
    }

    func stop() async {
        guard state != .stopped else { return }
        state = .stopped
        maintenance?.cancel()
        for listener in listeners.values { listener.cancel() }
        // InputController.stop enqueues releases and HideMouse synchronously.
        // Drain them into the ordered links before ByeBye closes those links.
        commands.finish()
        await sender?.value
        let pendingTransfers = transfers.connections.values.map(\.worker)
        transfers.reset()
        send(MWBPacket(.byeBye))
        await drainMessageLinks()
        for transfer in pendingTransfers { await transfer.value }
        events.finish()
    }

    // The writer owns a second queue after the command queue. A direct socket
    // cancellation here can discard button-up even after button-down arrived.
    private func drainMessageLinks() async {
        // A pending handshake may still be waiting on DNS when a replacement
        // connection starts. It must never register or retire that new attempt.
        for (id, socket) in sockets where links[id] == nil {
            readers[id]?.cancel()
            socket.cancel()
        }
        for link in links.values { link.drain() }
        for (id, link) in links {
            await link.writer.value
            await readers[id]?.value
        }
        attempts.removeAll()
    }

    private func listenerChanged(_ channel: Channel, _ state: NWListener.State) {
        guard self.state != .stopped else { return }
        switch state {
        case .ready:
            ready.insert(channel)
            if ready.count == 2 {
                emit(.listening)
                maintainConnections()
            }
        case .failed(let error): emit(.failure("Unable to listen on \(channel): \(error.localizedDescription)"))
        default: break
        }
    }

    private var peers: [Machine] {
        layout.slots.compactMap { name in
            routes.values.first { $0.peer.name.caseInsensitiveCompare(name) == .orderedSame }?.peer
        }
    }

    func link(to id: MachineID) -> MessageLink? {
        routes[id]
    }

    private func maintainConnections() {
        guard running, ready.count == 2 else { return }
        let targets = layout.slots.filter { !$0.isEmpty && $0.caseInsensitiveCompare(local.name) != .orderedSame }
        for name in targets {
            let key = name.lowercased()
            let seed = seedPeer?.lowercased() == key ? config.seed : nil
            let host = config.policy.mappings[key] ?? addresses[key] ?? seed ?? name
            if linkForName(name, role: .client) == nil { dial(host, name: name) }
        }
        if !config.seed.isEmpty && seedPeer == nil { dial(config.seed, name: nil) }
    }

    private func linkForName(_ name: String, role: Role) -> MessageLink? {
        links.values.first {
            !$0.isClosing && $0.role == role && $0.peer.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    private func dial(_ host: String, name: String?) {
        let address = config.policy.mappings[host.lowercased()] ?? host
        if config.loopbackOnly && address != "127.0.0.1" { return }
        guard attempts.insert(address.lowercased()).inserted else { return }
        emit(.status(name ?? host, "Connecting"))
        let socket = NWConnection.dial(address, port: config.remotePort + 1, channel: .messages)
        openMessage(socket, role: .client, host: address, expected: name)
    }

    private func accept(_ socket: NWConnection, channel: Channel) {
        guard running else {
            socket.cancel()
            return
        }
        switch channel {
        case .messages: openMessage(socket, role: .server)
        case .clipboard: startTransfer(socket, request: nil)
        }
    }

    private func openMessage(_ socket: NWConnection, role: Role, host: String = "", expected: String? = nil) {
        let id = ObjectIdentifier(socket)
        sockets[id] = socket
        readers[id] = Task {
            defer {
                readers[id] = nil
                socket.cancel()
                sockets[id] = nil
                if !Task.isCancelled { attempts.remove(host.lowercased()) }
                retire(id)
            }
            do {
                let stream = try await adapter.open(
                    socket, role: role, channel: .messages, key: config.key)
                let peer = try await stream.identify(local, magic: magic)
                let address = try await config.policy.validate(socket, name: peer.name)
                guard running, !Task.isCancelled else { return }
                if let expected, expected.caseInsensitiveCompare(peer.name) != .orderedSame {
                    throw WireError.identity
                }
                if role == .client && (expected == nil || host.caseInsensitiveCompare(config.seed) == .orderedSame)
                {
                    seedPeer = peer.name
                }
                if linkForName(peer.name, role: role) != nil { return }
                let link = try register(stream, peer: peer, address: address, role: role)
                try await receive(stream, on: link)
            } catch {
                if running && !Task.isCancelled && links[id] == nil {
                    if let expected { addresses[expected.lowercased()] = nil }
                    emit(.status(expected ?? (host.isEmpty ? "Incoming" : host), error.localizedDescription))
                }
            }
        }
    }

    private func register(_ stream: some MWBStream, peer: Machine, address: String, role: Role) throws -> MessageLink {
        guard peer.id != local.id, peer.name.caseInsensitiveCompare(local.name) != .orderedSame,
            !removed.contains(peer.name.lowercased())
        else { throw WireError.identity }
        for known in peers {
            let sameName = known.name.caseInsensitiveCompare(peer.name) == .orderedSame
            if sameName != (known.id == peer.id) { throw WireError.identity }
        }
        let new = layout.index(peer.name) == nil
        layout.include(peer.name)
        guard layout.index(peer.name) != nil else { throw WireError.busy }
        let link = MessageLink(stream, peer, address, role, magic: magic, mouseButtons: mouseButtons)
        addresses[peer.name.lowercased()] = link.address
        links[ObjectIdentifier(link.socket)] = link
        // Changing to a new socket can let button-up overtake button-down.
        if routes[peer.id] == nil { routes[peer.id] = link }
        emit(.peers(peers, layout))
        send(local.announce(generated ? .heartbeatEx : .heartbeat, to: peer.id))
        if new && link.role == .server { layout.messages.forEach(send) }
        return link
    }

    private func retire(_ id: ObjectIdentifier) {
        guard let link = links.removeValue(forKey: id) else { return }
        link.retire()
        let peer = link.peer
        guard routes[peer.id] === link else { return }
        if let other = links.values.first(where: { $0.peer.id == peer.id && !$0.isClosing }) {
            routes[peer.id] = other
            return
        }
        removeRoute(for: peer)
        if running { emit(.peers(peers, layout)) }
    }

    // Retire shared state once per peer, even if both socket directions are
    // draining. A late EOF from either must leave a new connection alone.
    private func removeRoute(for peer: Machine) {
        guard routes.removeValue(forKey: peer.id) != nil else { return }
        dedup[peer.id] = nil
        transfers.disconnected(peer.id)
        if routes.isEmpty { transfers.reset() }
        if seedPeer == peer.name { addresses[peer.name.lowercased()] = nil }
        if state != .stopped { emit(.status(peer.name, "Disconnected")) }
    }

    func send(_ packet: MWBPacket) { send(packet, entering: false) }

    private func send(_ packet: MWBPacket, entering: Bool) {
        var result = packet
        if result.src == .none { result.src = local.id }
        serial &+= 1
        result.id = serial
        let message = MessageWrite.message(result, entering: entering)
        if packet.des == .all {
            mouseButtons.record(packet, .submitted, copies: routes.count)
            for link in routes.values { link.enqueue(message) }
        } else {
            // A missing route should also be visible as an unwritten press or release.
            mouseButtons.record(packet, .submitted)
            routes[packet.des]?.enqueue(message)
        }
    }

    private func handle(_ command: NodeCommand) async {
        switch command {
        case .send(let packet): send(packet)
        case .enter(let packet): send(packet, entering: true)
        case .activity(let enabled): active = enabled
        case .layout(let updated):
            updated.messages.forEach(send)
            apply(updated)
        case .refresh: await refresh()
        case .clipboard(let action): handleClipboard(action)
        }
    }

    private func refresh() async {
        guard running else { return }
        state = .refreshing
        if !routes.isEmpty { emit(.peers([], layout)) }
        transfers.reset()
        await drainMessageLinks()
        // A stop during the drain owns the rest of shutdown.
        guard state == .refreshing else { return }
        addresses.removeAll()
        if let seedPeer, !removed.contains(seedPeer.lowercased()) { self.seedPeer = nil }
        state = .running
        maintainConnections()
    }

    private func apply(_ updated: Layout) {
        guard updated != layout, updated.index(local.name) != nil else { return }
        for name in layout.slots where !name.isEmpty && updated.index(name) == nil {
            removed.insert(name.lowercased())
        }
        removed.subtract(updated.slots.map { $0.lowercased() })
        layout = updated
        for link in links.values where layout.index(link.peer.name) == nil {
            removeRoute(for: link.peer)
            // Removing one peer must not block the sender for all others.
            link.drain()
        }
        emit(.peers(peers, layout))
        maintainConnections()
    }

    private func receive(_ stream: some MWBStream, on link: MessageLink) async throws {
        let peer = link.peer
        var matrix = MatrixReceiver()
        while true {
            let (packet, content) = try await stream.readEvent(for: local.id, magic: magic)
            // Keep reading through the peer's EOF (bounded by the link deadline).
            // A heartbeat racing shutdown must not close a still-writing socket.
            guard running, !link.isClosing else { continue }
            let type = packet.packageType
            // A switch may arrive before ClipboardDataEnd. Retire the prior
            // offer as soon as the first fragment arrives, as PowerToys does.
            if type == .clipboardText || type == .clipboardImage {
                transfers.pending = nil
                transfers.copy = nil
                continue
            }
            let completeLayout = type == .matrix ? matrix.accept(packet) : nil
            guard dedup[peer.id, default: PackageDeduplicator()].accept(packet.id, type: type) else { continue }
            switch type {
            case .byeBye:
                // A peer can have an incoming and an outgoing socket. ByeBye retires both.
                for (id, link) in links where link.peer.id == peer.id {
                    link.socket.cancel()
                    retire(id)
                }
                return
            case .hello: send(local.announce(.heartbeat, to: peer.id))
            case .heartbeatEx, .heartbeat:
                generated = generated || type == .heartbeatEx
                if generated { send(local.announce(.heartbeatExL2)) }
            case .heartbeatExL2:
                generated = true
                send(local.announce(.heartbeatExL3))
            case .heartbeatExL3: generated = true
            case .matrix:
                if let completeLayout { apply(completeLayout) }
            case .clipboardDataEnd:
                if let content, transfers.policy.permits(content.kind) { emit(.clipboard(content, .paste)) }
            case .clipboard, .machineSwitched, .clipboardAsk, .clipboardCapture:
                if type == .machineSwitched { emit(.packet(peer, packet, receivedAt: .now)) }
                clipboardSignal(packet, peer: peer)
            case .clipboardDragDropOperation where packet.des != local.id: break
            default: emit(.packet(peer, packet, receivedAt: .now))
            }
        }
    }

    func inline(_ type: PackageType, bytes: Data) {
        let copy = InlineCopy(type: type, bytes: bytes, sender: local.id, firstID: serial &+ 1)
        serial = copy.end.id
        for link in routes.values { link.enqueue(.clipboard(copy)) }
    }
}
