import CoreGraphics
import Foundation

// The HID thread owns the synchronous decision to pass or consume an event.
// Window operations, system cursor changes and settings writes are queued for AppKit.
enum InputAction: Sendable {
    case releaseInjectedInput
    case capture(CGPoint)
    case land(CGPoint)
    case recenter(CGPoint)
    case switched(MachineID)
    case press
    case inspect(MachineID)
    case beginDrop(MachineID)
    case hideDrop
    case release
    case cancel
    case indicator(CGPoint)
    case capsLock(Bool)
    case easy(EasyMouse)
    case lock

    var controlsCursor: Bool {
        switch self {
        case .capture, .land, .recenter: true
        default: false
        }
    }
}

struct InputRouter: Sendable {
    private enum Press {
        case idle
        case local
        case inspecting(MachineID, CGPoint, CGPoint, Edge)
        case localOnly
        case file(FileOffer)
        case remote(MachineID, offered: Bool)
        case remoteOnly(MachineID)
        case releasedOnPeer

        var beganRemotely: Bool {
            switch self {
            case .remote, .remoteOnly, .releasedOnPeer: true
            default: false
            }
        }

        func isNativeDrag(_ type: CGEventType) -> Bool {
            switch self {
            case .idle: type == .leftMouseDragged
            case .local, .inspecting, .localOnly: true
            case .file, .remote, .remoteOnly, .releasedOnPeer: false
            }
        }
    }

    private let submit: @Sendable (NodeCommand) -> Void
    private(set) var route: EdgeDetector
    private var local: MachineID { route.local.id }
    private(set) var options: Preferences
    var fullscreenBlocked = false
    var showingDrop = false
    private var press = Press.idle
    private var anchor: CGPoint?
    private enum HeldKey {
        case consumed
        case forwarded(KeyboardData)
    }
    var mapping = KeyCodeMapper()
    var capsLock = false
    private var heldKeys: [UInt16: HeldKey] = [:]
    private var lastLock: ContinuousClock.Instant?
    private var nextActivity = ContinuousClock.Instant.now
    private(set) var actions: [InputAction] = []

    init(options: Preferences, desktop: Desktop, submit: @escaping @Sendable (NodeCommand) -> Void) {
        self.options = options
        self.submit = submit
        route = EdgeDetector(local: options.local, layout: options.layout, desktop: desktop)
    }

    mutating func takeActions() -> [InputAction] {
        defer { actions = [] }
        return actions
    }

    mutating func update(_ peers: [Machine], layout: Layout) {
        route.peers = peers
        route.layout = layout
        if route.remote && !peers.contains(where: { $0.id == route.destination }) { restore() }
        if case .inspecting(let target, _, _, _) = press, !peers.contains(where: { $0.id == target }) {
            cancelDrag()
        }
        if case .remote(let source, _) = press, !peers.contains(where: { $0.id == source }) { cancelDrag() }
    }

    mutating func configure(_ new: Preferences) {
        if options.clipboard.permits(.file) && !new.clipboard.permits(.file) {
            if case .file = press { restore() } else { cancelDrag() }
        }
        options = new
    }

    mutating func displaysChanged(_ desktop: Desktop) {
        route.desktop = desktop
        restore()
    }

    mutating func reset() {
        restore()
        heldKeys.removeAll()
        press = .idle
    }

    mutating func restore() {
        cancelDrag()
        switchTo(local, at: route.location)
    }

    private mutating func cancelDrag() {
        actions.append(.cancel)
        switch press {
        case .file:
            submit(.clipboard(.cancelDrag))
            press = .localOnly
        case .remote(let source, let offered):
            if offered && route.remote && route.destination != source {
                submit(.send(MWBPacket(.clipboardDragDropEnd, to: route.destination)))
            }
            press = .remoteOnly(source)
        case .local, .inspecting: press = .localOnly
        case .idle, .localOnly, .remoteOnly, .releasedOnPeer: break
        }
    }

    mutating func inspected(_ file: FileOffer?, for target: MachineID, now: ContinuousClock.Instant = .now) -> Bool
    {
        guard case .inspecting(target, let point, let departure, let edge) = press else { return false }
        guard let file, options.clipboard.permits(.file) else {
            press = .localOnly
            return false
        }
        press = .file(file)
        switchTo(target, at: point, departure: departure, edge: edge, now: now)
        return true
    }

    mutating func offered(from source: MachineID) {
        if case .remote(source, _) = press { press = .remote(source, offered: true) }
    }

    mutating func nextMachine(
        _ data: MouseData, from peer: Machine, flags: CGEventFlags, now: ContinuousClock.Instant = .now
    ) {
        guard options.relative, allowsSwitch(flags),
            let next = route.crossing(requestedBy: peer, data: data, now: now)
        else { return }
        switchTo(next.id, at: next.point, edge: next.edge, now: now)
    }

    // Order the drag notification before HideMouse, the first move and any
    // following release, even if the AppKit thread has not run yet.
    private mutating func redirectDrag(to target: MachineID) {
        switch press {
        case .file(let file):
            if route.remote { submit(.clipboard(.cancelDrag)) }
            if target == local || target == .all {
                press = .local
                actions.append(.cancel)
            } else {
                submit(.clipboard(.drag(file, target)))
            }
        case .remote(let source, let offered):
            if route.destination == local {
                actions.append(.hideDrop)
            } else if offered && route.destination != source {
                submit(.send(MWBPacket(.clipboardDragDropEnd, to: route.destination)))
            }
            guard target != source && target != .all else { return }
            if !offered {
                submit(.send(MWBPacket(.explorerDragDrop, from: target, to: source)))
            } else if target == local {
                actions.append(.beginDrop(source))
            } else {
                submit(.send(MWBPacket(.clipboardDragDropOperation, to: target)))
            }
        default: break
        }
    }

    mutating func switchTo(
        _ target: MachineID, at point: CGPoint = .center, departure: CGPoint? = nil,
        edge: Edge? = nil, now: ContinuousClock.Instant = .now
    ) {
        let previous = route.destination
        guard previous != target,
            target == local || target == .all || route.peers.contains(where: { $0.id == target })
        else { return }
        for (code, held) in heldKeys {
            guard case .forwarded(let key) = held else { continue }
            submit(.send(key.release.packet(to: previous)))
            heldKeys[code] = previous == .all ? nil : .consumed
        }
        // HideMouse releases keyboard modifiers on Windows. A cancelled
        // button gesture still needs its own release on the original peer.
        if case .remoteOnly(previous) = press {
            forward(.lButtonUp)
            press = .releasedOnPeer
        }
        if options.clipboard.permits(.file) { redirectDrag(to: target) }
        let wasRemote = route.remote
        if wasRemote { submit(.send(MWBPacket(.hideMouse, to: previous))) }
        // Committing the destination also transfers input ownership. Cursor
        // placement is a one-way notification to AppKit, never a gate on input.
        route.select(target, at: point, crossing: edge, now: now)
        if wasRemote != route.remote {
            // If AppKit fell behind, apply only the final cursor placement.
            // Drag, key and clipboard operations keep their original order.
            actions.removeAll(where: \.controlsCursor)
        }
        if route.remote && !wasRemote {
            let center = route.desktop.parkingPoint(near: departure ?? route.desktop.quartz(route.location))
            anchor = center
            actions.append(.releaseInjectedInput)
            actions.append(.capture(center))
        } else if wasRemote && !route.remote {
            anchor = nil
            let proposed = route.desktop.quartz(route.location)
            actions.append(.land(route.desktop.visiblePoint(proposed, crossing: edge)))
        }
        if target == .all { return }
        actions.append(.switched(target))
        if route.remote {
            let move = MouseData(
                x: Int32(route.location.x), y: Int32(route.location.y),
                dwFlags: WMMouseMessage.mouseMove.rawValue)
            submit(.enter(move.packet(to: target)))
        }
    }

    func allowsSwitch(_ flags: CGEventFlags) -> Bool {
        switch options.easyMouse {
        case .enabled: true
        case .control: flags.contains(.maskControl)
        case .shift: flags.contains(.maskShift)
        case .disabled: false
        }
    }

    mutating func physical(_ input: CapturedInput, now: ContinuousClock.Instant = .now) -> InputDisposition {
        if now >= nextActivity {
            nextActivity = now + .seconds(1)
            submit(.activity(options.blockScreenSaver))
        }
        switch input {
        case .interrupted:
            reset()
            return .pass
        case .key(let type, let code, let flags, let repeatKey):
            return keyboard(type, code, flags, repeatKey: repeatKey, now: now) ? .consume : .pass
        case .mouse(let sample): return mouse(sample, now: now)
        }
    }

    private mutating func keyboard(
        _ type: CGEventType, _ code: UInt16, _ flags: CGEventFlags, repeatKey: Bool,
        now: ContinuousClock.Instant
    ) -> Bool {
        if type == .flagsChanged && code == 0x39 {
            // The physical release can report the same latched state as the press.
            let enabled = flags.contains(.maskAlphaShift)
            guard enabled != capsLock else { return route.remote }
            capsLock = enabled
            if !route.remote { actions.append(.capsLock(enabled)) }
            if route.destination != local {
                let toggle = KeyboardData(vkCode: 0x14)
                submit(.send(toggle.packet(to: route.destination)))
                submit(.send(toggle.release.packet(to: route.destination)))
            }
            return route.remote
        }
        let up = type == .keyUp || (type == .flagsChanged && ModifierKey(code)?.isDown(in: flags) == false)
        if up {
            // A press delivered locally before the handoff keeps its local release.
            guard let held = heldKeys.removeValue(forKey: code) else { return false }
            guard case .forwarded(let key) = held else { return true }
            submit(.send(key.release.packet(to: route.destination)))
            return route.remote
        }
        if let held = heldKeys[code] {
            guard case .forwarded(let key) = held else { return true }
            if type == .keyDown { submit(.send(key.packet(to: route.destination))) }
            return route.remote
        }
        if repeatKey { return false }
        guard let key = mapping.key(code) else { return route.remote }
        if key.vkCode == 0x1B {
            if case .file = press {
                restore()
                return false
            }
            cancelDrag()
        }
        if type == .keyDown && flags.contains([.maskControl, .maskAlternate]) {
            if shortcut(key, flags: flags, now: now) {
                heldKeys[code] = .consumed
                return true
            }
        }
        guard route.destination != local else { return false }
        heldKeys[code] = .forwarded(key)
        submit(.send(key.packet(to: route.destination)))
        return route.remote
    }

    private mutating func shortcut(_ key: KeyboardData, flags: CGEventFlags, now: ContinuousClock.Instant) -> Bool
    {
        let keys = options.shortcuts
        let index = Int(key.vkCode) - (keys.functionKeys ? 0x70 : 0x31)
        if (0..<4).contains(index) {
            let name = route.layout.slots[index]
            if let target = (route.peers + [route.local]).first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
                switchTo(target.id, now: now)
            }
            return true
        }
        if key.vkCode == 0x1B {
            restore()
            return true
        }
        guard flags.contains(.maskCommand), let scalar = UnicodeScalar(key.vkCode) else { return false }
        switch String(scalar) {
        case keys.all: switchTo(route.destination == .all ? local : .all, now: now)
        case keys.refresh:
            restore()
            submit(.refresh)
        case keys.easy:
            options.easyMouse = options.easyMouse == .disabled ? .enabled : .disabled
            actions.append(.easy(options.easyMouse))
        case keys.lock:
            if let lastLock, lastLock.duration(to: now) < .milliseconds(500) {
                restore()
                let codes: [UInt16] = [0x5B, 0xA2, 0xA4, key.vkCode]
                for code in codes { submit(.send(KeyboardData(vkCode: code).packet(to: .all))) }
                for code in codes.reversed() {
                    submit(.send(KeyboardData(vkCode: code, flags: 128).packet(to: .all)))
                }
                actions.append(.lock)
            }
            lastLock = now
        default: return false
        }
        return true
    }

    private mutating func mouse(_ sample: PointerSample, now: ContinuousClock.Instant) -> InputDisposition {
        if sample.message == .mouseMove {
            if route.destination == local { return localMotion(sample, now: now) }
            if route.remote { return remoteMotion(sample, now: now) }

            route.track(sample.position, delta: sample.delta)
            forward(sample.message)
            return .pass
        }

        if sample.type == .leftMouseDown {
            if route.remote {
                press =
                    options.clipboard.permits(.file)
                    ? .remote(route.destination, offered: false) : .remoteOnly(route.destination)
            } else {
                press = .local
            }
            actions.append(.press)
        }
        if sample.type == .leftMouseUp {
            defer { press = .idle }
            actions.append(.release)
            if case .releasedOnPeer = press { return .consume }
            if route.destination != local { forward(.lButtonUp) }
            if press.beganRemotely { return .consume }
            if case .file = press, let anchor {
                submit(.clipboard(.released))
                return .finishDrag(at: anchor)
            }
        } else {
            if route.destination != local { forward(sample.message, wheel: sample.wheel) }
            if sample.type == .rightMouseUp { cancelDrag() }
        }
        return route.remote ? .consume : .pass
    }

    private mutating func localMotion(_ sample: PointerSample, now: ContinuousClock.Instant) -> InputDisposition {
        if case .inspecting(_, _, _, let edge) = press,
            route.desktop.edge(at: sample.position, blockCorners: false) != edge
        {
            actions.append(.cancel)
            press = .local
        }

        if !fullscreenBlocked, allowsSwitch(sample.flags),
            let next = route.crossing(at: sample.position, blockCorners: options.blockCorners, now: now)
        {
            // A native drag stays local until AppKit confirms a file.
            if press.isNativeDrag(sample.type) {
                if case .local = press, sample.type == .leftMouseDragged, options.clipboard.permits(.file) {
                    press = .inspecting(next.id, next.point, sample.position, next.edge)
                    actions.append(.inspect(next.id))
                }
                return .pass
            }
            switchTo(next.id, at: next.point, departure: sample.position, edge: next.edge, now: now)
            return .consume
        }

        if showingDrop {
            if case .indicator = actions.last { actions.removeLast() }
            actions.append(.indicator(sample.position))
        }
        // No local button-down was delivered for a drag that originated on a peer.
        return press.beganRemotely && sample.type == .leftMouseDragged ? .moveLocally : .pass
    }

    private mutating func remoteMotion(_ sample: PointerSample, now: ContinuousClock.Instant) -> InputDisposition {
        // Pin the Mac even on a move between two remote computers. Switching
        // back to the Mac replaces this placement with the landing point.
        if let anchor, sample.position != anchor, !actions.contains(where: \.controlsCursor) {
            actions.append(.recenter(anchor))
        }
        if options.relative {
            if sample.deviceDelta != .zero {
                route.trackRelative(sample.deviceDelta)
                forward(.mouseMove, delta: sample.deviceDelta)
            }
            return .consume
        }
        route.track(sample.position, delta: sample.delta)
        if allowsSwitch(sample.flags),
            let next = route.crossing(at: sample.position, blockCorners: options.blockCorners, now: now)
        {
            switchTo(next.id, at: next.point, edge: next.edge, now: now)
        } else {
            forward(.mouseMove)
        }
        return .consume
    }

    private func forward(_ message: WMMouseMessage, delta: CGPoint = .zero, wheel: Int32 = 0) {
        let data =
            route.remote && options.relative
            ? MouseData.relative(delta, message: message, wheel: wheel)
            : MouseData(
                x: Int32(route.location.x), y: Int32(route.location.y), wheelDelta: wheel,
                dwFlags: message.rawValue)
        submit(.send(data.packet(to: route.destination)))
    }
}
