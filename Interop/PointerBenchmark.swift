import CoreGraphics
import Foundation
import os

// Loopback from a synthetic tap event through the real router and both network
// directions. No event tap, pasteboard access or system input injection.
@main
enum PointerBenchmark {
    // One device count advances one pixel on this virtual desktop. The echo
    // can then be matched to the latest sample even when moves coalesce.
    static let width = 8192
    static let clickPeriod = 10

    enum Gesture: Sendable {
        case clicks, pointer, file, backgroundFile

        var dragging: Bool { self == .file || self == .backgroundFile }
    }

    @MainActor
    static func main() async throws {
        guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[1]),
            let mode = WireProtocol(rawValue: CommandLine.arguments[2]), let key = readLine()
        else { throw WireError.invalidMessage }
        let config = NodeConfiguration(
            local: Machine(id: .random(), name: "MAC"), key: key, seed: "127.0.0.1", wireProtocol: mode,
            port: port + 2, remotePort: port, loopbackOnly: true)
        let node = NetworkManager(config, layout: Layout(["MAC"]))
        try await node.start()
        print("Round trip in microseconds. Counts show echoed / generated events.")
        for await event in node.events {
            if case .failure(let error) = event { fatalError(error) }
            guard case .peers(let peers, _) = event, let peer = peers.first else { continue }
            try await run(node, peer, "warmup", hz: 1000, count: 500)
            for gesture in [Gesture.pointer, .file, .backgroundFile] {
                try await run(node, peer, "\(gesture)-1000Hz", hz: 1000, count: 1500, relative: false, gesture: gesture)
            }
            try await run(node, peer, "absolute-1000Hz", hz: 1000, count: 2000, relative: false)
            try await run(node, peer, "relative-1000Hz", hz: 1000, count: 2000)
            try await run(node, peer, "relative-4000Hz", hz: 4000, count: 5000)
            try await run(node, peer, "copy-1000Hz", hz: 1000, count: 2000, copying: true)
            await node.stop()
            return
        }
        throw WireError.closed
    }

    private static func crossEdge(_ gesture: Gesture, input: inout InputRouter, to peer: MachineID) throws {
        func send(_ type: CGEventType, x: Int, dx: Int64 = 0, expecting expected: InputDisposition = .pass) {
            let event = CGEvent(
                mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: x, y: 540), mouseButton: .left)!
            event.setIntegerValueField(.mouseEventDeltaX, value: dx)
            event.setIntegerValueField(.eventUnacceleratedPointerMovementX, value: dx)
            let result = input.physical(CapturedInput(type, event))
            precondition(result == expected)
        }
        let type: CGEventType = gesture.dragging ? .leftMouseDragged : .mouseMoved
        if gesture.dragging { send(.leftMouseDown, x: width - 5) }
        send(type, x: width - 5, dx: 2)
        send(type, x: width - 1, dx: 8, expecting: gesture.dragging ? .pass : .consume)
        guard gesture.dragging else { return }
        // Confirm a real file offer without touching Finder or the system pasteboard.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let offer = try FileOffer(url)
        let accepted = input.inspected(offer, for: peer, request: input.inspectionID)
        precondition(accepted)
    }

    @MainActor
    static func run(
        _ node: NetworkManager, _ peer: Machine, _ name: String, hz: Int, count: Int,
        relative: Bool = true, copying: Bool = false, gesture: Gesture = .clicks
    ) async throws {
        var options = Preferences()
        options.name = node.config.local.name
        options.id = node.config.local.id.rawValue
        options.layout = Layout([options.name, peer.name])
        options.relative = relative
        let desktop = Desktop(displays: [CGRect(x: 0, y: 0, width: width, height: 1080)])
        let parking = CursorLock(position: { nil }, warp: { _ in })
        var input = InputRouter(options: options, desktop: desktop, cursorLock: parking, submit: { node.submit($0) })
        input.update([peer], layout: options.layout)
        if gesture == .clicks {
            input.switchTo(peer.id, at: CGPoint(x: 8192, y: 32768))
        } else {
            try crossEdge(gesture, input: &input, to: peer.id)
        }
        let origin = CGPoint(x: Int(input.route.location.x), y: Int(input.route.location.y))
        for case .capture(let point) in input.takeActions() {
            parking.setDetached(gesture != .backgroundFile, at: point)
        }
        defer { parking.cancel() }
        let router = OSAllocatedUnfairLock(initialState: input)
        let image = copying ? Data(repeating: 0x41, count: ClipboardCodec.inlineLimit) : nil
        async let samples = replay(router, node: node, count: count, hz: hz, image: image, gesture: gesture)

        var index = 0
        var received = [(Int, UInt64)](), clicks = [UInt64]()
        let expected: [WMMouseMessage] = [.rButtonDown, .rButtonUp, .lButtonDown, .lButtonUp]
        for await event in node.events {
            if case .failure(let message) = event { fatalError(message) }
            if case .peers(let peers, _) = event, peers.isEmpty { throw WireError.closed }
            guard case .packet(_, let packet, _) = event, packet.packageType == .mouse else { continue }
            let stamp = now()
            let data = MouseData(from: packet)
            if data.wmMessage == .mouseMove {
                if data.location == origin { continue }
                let previous = index
                if let delta = data.relativeDelta {
                    precondition(relative && delta.y == 0)
                    index += Int(delta.x)
                } else {
                    precondition(!relative && data.location.y == origin.y)
                    index = Int(((data.location.x - origin.x) * CGFloat(width) / 65535).rounded())
                }
                precondition(index > previous && index <= count)
                received.append((index, stamp))
                if gesture == .pointer && index == count { break }
            } else if gesture.dragging {
                precondition(data.wmMessage == .lButtonUp && index == count)
                break
            } else {
                precondition(data.wmMessage == expected[clicks.count % expected.count])
                precondition(index == (clicks.count / 2 + 1) * clickPeriod)
                clicks.append(stamp)
                if clicks.count == count / clickPeriod * 2 { break }
            }
        }
        let (moves, buttons) = await samples
        precondition(index == count && clicks.count == buttons.count)
        // A coalesced move supersedes every sample since the previous echo.
        // Include their waits so a backed-up queue cannot hide slow samples.
        var waits = [UInt64]()
        waits.reserveCapacity(moves.count)
        for (last, stamp) in received {
            for index in waits.count..<last { waits.append(stamp - moves[index]) }
        }
        report(name, "move", waits, echoed: received.count)
        if gesture == .clicks {
            report(name, "button", zip(clicks, buttons).map { $0 - $1 }, echoed: clicks.count)
        } else if received.count > 1 {
            let gaps = zip(received, received.dropFirst()).map { $1.1 - $0.1 }
            report(name, "echo-gap", gaps, echoed: gaps.count)
        }
    }

    // Match TapWorker's thread priority. Blocking for the next synthetic event
    // must not occupy an executor thread needed by the sender or receiver.
    private static func replay(
        _ router: OSAllocatedUnfairLock<InputRouter>, node: NetworkManager, count: Int, hz: Int, image: Data?,
        gesture: Gesture
    ) async -> ([UInt64], [UInt64]) {
        await withCheckedContinuation { result in
            let thread = Thread {
                result.resume(returning: generate(router, node: node, count: count, hz: hz, image: image, gesture: gesture))
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    private static func generate(
        _ router: OSAllocatedUnfairLock<InputRouter>, node: NetworkManager, count: Int, hz: Int, image: Data?,
        gesture: Gesture
    ) -> ([UInt64], [UInt64]) {
        func event(_ type: CGEventType, _ button: CGMouseButton) -> CGEvent {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button)!
        }
        let move = event(gesture.dragging ? .leftMouseDragged : .mouseMoved, .left)
        let left = (event(.leftMouseDown, .left), event(.leftMouseUp, .left))
        let right = (event(.rightMouseDown, .right), event(.rightMouseUp, .right))
        move.setIntegerValueField(.eventUnacceleratedPointerMovementX, value: 1)
        move.setIntegerValueField(.eventUnacceleratedPointerMovementY, value: 0)
        move.setIntegerValueField(.mouseEventDeltaX, value: 1)
        var moves = [UInt64](), buttons = [UInt64]()
        moves.reserveCapacity(count)
        buttons.reserveCapacity(count / clickPeriod * 2)
        func send(_ event: CGEvent) {
            let sample = CapturedInput(event.type, event)
            let result = router.withLock { state in
                let decision = state.physical(sample)
                if !state.actions.isEmpty { _ = state.takeActions() }
                return decision
            }
            if gesture.dragging && event.type == .leftMouseUp {
                guard case .finishDrag = result else { preconditionFailure("Missing native release") }
            } else {
                precondition(result == .consume)
            }
        }
        let start = now()
        for index in 1...count {
            let deadline = start + UInt64(index) * 1_000_000_000 / UInt64(hz)
            let current = now()
            if deadline > current { usleep(UInt32((deadline - current) / 1000)) }
            if let image, index % 400 == 100 { node.submit(.clipboard(.share(.image(image)))) }
            moves.append(now())
            send(move)
            if gesture == .clicks && index.isMultiple(of: clickPeriod) {
                let (down, up) = (index / clickPeriod).isMultiple(of: 2) ? left : right
                buttons.append(now())
                send(down)
                buttons.append(now())
                send(up)
            }
        }
        if gesture.dragging { send(left.1) }
        return (moves, buttons)
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    static func report(_ name: String, _ type: String, _ values: [UInt64], echoed: Int) {
        let sorted = values.sorted()
        func percentile(_ p: Int) -> String {
            let sample = sorted[(sorted.count * p + 99) / 100 - 1]
            return String(format: "%.1f", Double(sample) / 1000)
        }
        print(
            name, type, "\(echoed)/\(sorted.count)", "p50", percentile(50), "p95", percentile(95),
            "p99", percentile(99), "max", percentile(100), "us")
    }
}
