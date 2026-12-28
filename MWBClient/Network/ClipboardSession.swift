import Foundation
import Network

struct DirectedOffer {
    let payload: ClipboardOffer
    let recipient: MachineID
    var expires: ContinuousClock.Instant?

    var expired: Bool { expires.map { $0 <= .now } ?? false }

    func content(for peer: MachineID) -> ClipboardOffer? {
        peer == recipient && !expired ? payload : nil
    }
}

struct ClipboardSession {
    struct Connection {
        let socket: NWConnection
        let worker: Task<Void, Never>
        var peer: MachineID

        func cancel() {
            worker.cancel()
            socket.cancel()
        }
    }

    var policy = ClipboardPolicy()
    var pending: (id: MachineID, expires: ContinuousClock.Instant)?
    var waiting: [MachineID: (ClipboardAction, ContinuousClock.Instant)] = [:]
    var copy: ClipboardOffer?
    var drag: DirectedOffer?
    var capture: DirectedOffer?
    var connections: [UUID: Connection] = [:]

    mutating func expire() {
        if let drag, drag.expired { self.drag = nil }
        if let capture, capture.expired { self.capture = nil }
        waiting = waiting.filter { $0.value.1 > .now }
    }

    mutating func reset() {
        for connection in connections.values { connection.cancel() }
        self = ClipboardSession(policy: policy)
    }

    mutating func disconnected(_ id: MachineID) {
        for connection in connections.values where connection.peer == id { connection.cancel() }
        if pending?.id == id { pending = nil }
        if drag?.recipient == id { drag = nil }
        if capture?.recipient == id { capture = nil }
        waiting[id] = nil
    }

    func offer(to peer: MachineID, action: ClipboardAction) -> ClipboardOffer? {
        switch action {
        case .paste: copy
        case .desktop: drag?.content(for: peer)
        case .capture: capture?.content(for: peer)
        }
    }
}

extension NetworkManager {
    func handleClipboard(_ command: ClipboardCommand) {
        switch command {
        case .cancelTransfer(let id):
            transfers.connections[id]?.cancel()
        case .policy(let policy):
            transfers.reset()
            transfers.policy = policy
        case .share(let content):
            transfers.copy = nil
            transfers.pending = nil
            guard let content, transfers.policy.permits(content.kind) else { return }
            if let (type, bytes) = content.inline {
                inline(type, bytes: bytes)
            } else {
                if case .file(let file) = content, file.length > ClipboardCodec.fileLimit {
                    emit(.clipboardFailure(WireError.oversized.localizedDescription))
                    return
                }
                transfers.copy = ClipboardOffer(content)
                send(local.announce(.clipboard))
            }
        case .switched(let target):
            if target == local.id {
                requestPendingCopy()
            } else {
                send(MWBPacket(.machineSwitched, to: target))
            }
        case .drag(let file, let target):
            guard transfers.policy.permits(.file), link(to: target) != nil else { return }
            transfers.drag = DirectedOffer(payload: .file(file), recipient: target)
            send(MWBPacket(.clipboardDragDrop))
            send(MWBPacket(.clipboardDragDropOperation, to: target))
        case .released:
            transfers.drag?.expires = .now + .seconds(30)
        case .cancelDrag:
            if let target = transfers.drag?.recipient { send(MWBPacket(.clipboardDragDropEnd, to: target)) }
            transfers.drag = nil
        case .drop(let source):
            if transfers.policy.permits(.file) { request(from: source, action: .desktop) }
        case .capture(let png, let target):
            guard transfers.policy.screenshots && transfers.policy.permits(.image) else { return }
            guard png.count <= ClipboardCodec.imageLimit else {
                emit(.clipboardFailure(WireError.oversized.localizedDescription))
                return
            }
            // PowerToys opens a received capture as a file in Paint.
            transfers.capture = DirectedOffer(
                payload: .memory(png, name: "C:\\MWB\\Screenshot.png"), recipient: target,
                expires: .now + .seconds(30))
            send(MWBPacket(.clipboardCapture, to: target))
        }
    }

    func clipboardSignal(_ packet: MWBPacket, peer: Machine) {
        guard transfers.policy.enabled else { return }
        switch packet.packageType {
        case .clipboard:
            transfers.copy = nil
            transfers.pending = (peer.id, .now + .seconds(30))
        case .machineSwitched where packet.des == local.id: requestPendingCopy()
        case .clipboardCapture where transfers.policy.images: request(from: peer.id, action: .capture)
        case .clipboardAsk where packet.des == local.id:
            guard let action = ClipboardAction(rawValue: packet.dataUInt32(at: 0)),
                let route = link(to: peer.id), transfers.offer(to: peer.id, action: action) != nil
            else { return }
            startTransfer(
                .dial(route.address, port: config.remotePort, channel: .clipboard),
                request: ClipboardRequest(peer: peer, push: true, action: action))
        default: break
        }
    }

    private func requestPendingCopy() {
        defer { transfers.pending = nil }
        if let pending = transfers.pending, pending.expires > .now {
            request(from: pending.id, action: .paste)
        }
    }

    private func request(from source: MachineID, action: ClipboardAction) {
        guard let route = link(to: source) else { return }
        if route.role == .client {
            startTransfer(
                .dial(route.address, port: config.remotePort, channel: .clipboard),
                request: ClipboardRequest(peer: route.peer, push: false, action: action))
        } else {
            transfers.waiting[source] = (action, .now + .seconds(30))
            var ask = local.announce(.clipboardAsk, to: source)
            ask.setDataUInt32(action.rawValue, at: 0)
            send(ask)
        }
    }

    func startTransfer(_ socket: NWConnection, request: ClipboardRequest?) {
        guard transfers.policy.enabled else {
            socket.cancel()
            return
        }
        let id = UUID()
        let worker = Task {
            defer {
                socket.cancel()
                transfers.connections[id] = nil
            }
            do {
                try await transfer(socket, request, id: id)
            } catch {
                emit(.transfer(Task.isCancelled ? .cancelled(id) : .failed(id, error.localizedDescription)))
            }
        }
        transfers.connections[id] = .init(socket: socket, worker: worker, peer: request?.peer.id ?? .none)
    }

    private func transfer(_ socket: NWConnection, _ request: ClipboardRequest?, id: UUID) async throws {
        try Task.checkCancellation()
        let role: Role = request == nil ? .server : .client
        let stream = try await AuthenticatedStream.open(socket, role: role, channel: .clipboard, key: config.key)
        let deadline = socket.deadline(30)
        defer { deadline.cancel() }
        let info = try await ClipboardRequest.exchange(
            stream, local: local, role: role,
            push: request?.push ?? false, action: request?.action ?? .paste)
        let peer = info.peer
        _ = try await config.policy.validate(socket, name: peer.name)
        try Task.checkCancellation()
        guard let route = link(to: peer.id), route.peer == peer, request == nil || request?.peer == peer
        else { throw WireError.identity }
        transfers.connections[id]?.peer = peer.id
        if role == .server && info.push {
            guard let (action, expires) = transfers.waiting.removeValue(forKey: peer.id),
                action == info.action, expires > .now
            else { throw WireError.invalidTransfer }
        }
        let reporter = TransferReporter(id: id, peer: peer.name) { [self] in emit(.transfer($0)) }
        let sending = role == .client ? info.push : !info.push
        if sending {
            guard let offer = transfers.offer(to: peer.id, action: info.action) else {
                throw WireError.invalidTransfer
            }
            deadline.cancel()
            try await offer.send(to: stream, reporter: reporter)
            if info.action == .desktop { transfers.drag = nil }
            if info.action == .capture { transfers.capture = nil }
            if case .file = offer { emit(.transfer(.sent(id))) }
        } else {
            let receiver = ClipboardReceiver(policy: transfers.policy, inbox: config.inbox)
            deadline.cancel()
            let content = try await receiver.receive(stream, action: info.action, reporter: reporter)
            if case .file(let url) = content { emit(.transfer(.received(id, url))) }
            if !Task.isCancelled && link(to: peer.id) != nil {
                emit(.clipboard(content, info.action))
            }
        }
    }
}
