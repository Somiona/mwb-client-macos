import CoreGraphics
import Foundation

// The HID thread owns the synchronous decision to pass or consume an event.
// Window operations, cursor appearance and settings writes are queued for AppKit.
enum InputAction: Sendable {
    case releaseInjectedInput
    case capture(CGPoint)
    case land(CGPoint)
    case switched(MachineID)
    case press
    case inspect(MachineID, UInt64)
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
        case .capture, .land: true
        default: false
        }
    }
}

struct InputRouter: Sendable {
    private struct Inspection {
        let target: MachineID
        let edge: Edge
        let frame: CGRect
        let gain: CGFloat
    }

    private enum Drag {
        case idle
        case local
        case inspecting(Inspection)
        case localOnly
        case file(FileOffer)
        case remote(MachineID, offered: Bool)
    }

    private enum ButtonOwner: Equatable {
        case local
        case forwarded(MachineID)
        // The old recipient was released on exit. Swallow the physical up.
        case released

        var remote: Bool {
            switch self {
            case .local: false
            case .forwarded(let peer): peer != .all
            case .released: true
            }
        }
    }

    private enum HeldKey {
        case consumed
        case forwarded(KeyboardData)
    }

    private let submit: @Sendable (NodeCommand) -> Void
    private let cursorLock: CursorLock?
    private(set) var route: EdgeDetector
    private var local: MachineID { route.local.id }
    private(set) var options: Preferences
    var fullscreenBlocked = false
    private var nextActivity = ContinuousClock.Instant.now
    private(set) var actions: [InputAction] = []

    var showingDrop = false
    private var drag = Drag.idle
    private(set) var inspectionID: UInt64 = 0
    private var buttons: [PointerButton: ButtonOwner] = [:]
    private var anchor: CGPoint?
    private var parkedSince: UInt64 = 0
    private var landingEdge: Edge?
    private var incoming: (peer: MachineID, time: ContinuousClock.Instant, announced: Bool)?

    var mapping = KeyCodeMapper()
    var capsLock = false
    private var heldKeys: [UInt16: HeldKey] = [:]
    private var lastLock: ContinuousClock.Instant?

    init(
        options: Preferences, desktop: Desktop, cursorLock: CursorLock? = nil,
        submit: @escaping @Sendable (NodeCommand) -> Void
    ) {
        self.options = options
        self.cursorLock = cursorLock
        self.submit = submit
        let layout = ResolvedLayout(options.layout, online: [options.local])
        route = EdgeDetector(local: options.local, layout: layout, desktop: desktop)
    }

    mutating func takeActions() -> [InputAction] {
        defer { actions = [] }
        return actions
    }

    func isCurrent(_ action: InputAction, visit: UInt64) -> Bool {
        switch action {
        case .capture(let point):
            // A peer-to-peer switch keeps the same Mac parking surface.
            return route.remote && visit >= parkedSince && anchor == point
        default: return visit == route.generation
        }
    }

    mutating func update(_ peers: [Machine], layout: Layout) {
        let resolved = ResolvedLayout(layout, online: peers + [route.local])
        if route.layout != resolved {
            route.invalidateMotion()
            incoming = nil
        }
        route.layout = resolved
        let online = route.layout.slots
        if route.remote && !online.contains(route.destination) { restore() }
        if case .inspecting(let pending) = drag,
            resolved.neighbor(of: local, toward: pending.edge) != pending.target
        {
            cancelDrag()
        }
        if case .remote(let source, _) = drag, !online.contains(source) { cancelDrag() }
    }

    mutating func configure(_ new: Preferences) {
        if options.clipboard.permits(.file) && !new.clipboard.permits(.file) {
            if case .file = drag { restore() } else { cancelDrag() }
        }
        if options.relative != new.relative {
            if route.remote { restore() }
            route.invalidateMotion()
        }
        options = new
    }

    mutating func displaysChanged(_ desktop: Desktop) {
        route.desktop = desktop
        route.invalidateMotion()
        // A return may have committed on the HID thread while its landing
        // was still queued on the main thread for a now-disconnected screen.
        if !route.remote, let index = actions.lastIndex(where: \.controlsCursor) {
            actions[index] = .land(desktop.visiblePoint(desktop.quartz(route.location), crossing: landingEdge))
        }
        restore()
    }

    mutating func reset(interrupted: Bool = false) {
        restore()
        heldKeys.removeAll()
        // The tap is re-enabled in place after an interruption. Do not
        // deliver a trailing up to a Mac that never saw its down.
        if interrupted {
            buttons = buttons.filter { $0.value == .released }
        } else {
            buttons.removeAll()
        }
        drag = .idle
        incoming = nil
        route.invalidateMotion()
    }

    mutating func restore() {
        if route.destination == local { cancelDrag() }
        route.cancelContact()
        switchTo(local, at: route.location)
    }

    mutating func refreshConnections() {
        // Finish only presses that belong to this session. Keep movement
        // local until a fresh peer list arrives from the network.
        restore()
        update([], layout: options.layout)
        submit(.refresh)
    }

    // MARK: - Control requests from a peer

    mutating func nextMachine(
        _ data: MouseData, from peer: Machine, flags: CGEventFlags, now: ContinuousClock.Instant = .now
    ) {
        guard options.relative, allowsSwitch(flags),
            let next = route.crossing(requestedBy: peer, data: data, now: now)
        else { return }
        switchTo(next.id, at: next.point, edge: next.edge, now: now)
    }

    // MachineSwitched is a clipboard notification, not an acknowledgement.
    // It can corroborate a new input stream but never changes ownership alone.
    mutating func announce(_ peer: MachineID, at time: ContinuousClock.Instant) {
        guard route.remote, time >= route.entered, route.layout.slots.contains(peer) else { return }
        incoming = (peer, time, true)
    }

    mutating func endIncoming(_ peer: MachineID) {
        if incoming?.peer == peer { incoming = nil }
    }

    enum IncomingInput { case move, press, release, scroll }

    mutating func accept(
        _ input: IncomingInput, from peer: MachineID, at received: ContinuousClock.Instant, landing: CGPoint? = nil
    ) -> Bool {
        // Only compare local receive times. A UI backlog must not let input
        // queued before a handoff undo the HID thread's newer decision.
        guard route.generation == 0 || received >= route.entered else { return false }
        guard route.remote else { return true }
        guard route.layout.slots.contains(peer), input == .move || input == .press,
            buttons.values.allSatisfy({ $0 == .released })
        else { return false }
        // A single delayed move, stray up or wheel cannot pull control back.
        // Peers without an announcement can still take over by moving.
        guard let evidence = incoming, evidence.peer == peer, received >= evidence.time,
            received - evidence.time <= (evidence.announced ? .milliseconds(250) : .milliseconds(50))
        else {
            if input == .move, received - route.entered >= PointerMotion.confirmation {
                incoming = (peer, received, false)
            }
            return false
        }
        switchTo(local, at: landing ?? route.location, now: received)
        return true
    }

    // MARK: - File drag handoff

    func inspectionFrame(for request: UInt64) -> CGRect? {
        guard request == inspectionID, case .inspecting(let pending) = drag else { return nil }
        return pending.frame
    }

    private mutating func cancelDrag() {
        actions.append(.cancel)
        switch drag {
        case .file:
            submit(.clipboard(.cancelDrag))
            drag = .localOnly
        case .remote(let source, let offered):
            if offered && route.remote && route.destination != source {
                submit(.send(MWBPacket(.clipboardDragDropEnd, to: route.destination)))
            }
            if source != route.destination, buttons[.left] == .forwarded(source) {
                release(.left, on: source)
            }
            drag = .idle
        case .local, .inspecting: drag = .localOnly
        case .idle, .localOnly: break
        }
    }

    mutating func inspected(
        _ file: FileOffer?, for target: MachineID, request: UInt64, now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard request == inspectionID, case .inspecting(let pending) = drag, pending.target == target else {
            return false
        }
        guard let file, options.clipboard.permits(.file) else {
            drag = .localOnly
            return false
        }
        drag = .file(file)
        // trackLocal kept updating the position while Finder validated the
        // file. Both machines should use the latest point along the edge.
        let departure = route.desktop.quartz(route.location)
        let point = route.desktop.landing(from: pending.edge, at: route.location)
        switchTo(target, at: point, departure: departure, edge: pending.edge, gain: pending.gain, now: now)
        return true
    }

    mutating func offered(from source: MachineID) {
        if case .remote(source, _) = drag {
            // PowerToys releases its own native drag in WM_HIDE_DD_HELPER.
            drag = .remote(source, offered: true)
            buttons[.left] = .released
        }
    }

    // Order the drag notification before HideMouse, the first move and any
    // following release, even if the AppKit thread has not run yet.
    private mutating func redirectDrag(to target: MachineID) {
        switch drag {
        case .file(let file):
            if route.remote { submit(.clipboard(.cancelDrag)) }
            if target == local || target == .all {
                drag = .local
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

    // MARK: - Switch ownership

    mutating func switchTo(
        _ target: MachineID, at point: CGPoint = .center, departure: CGPoint? = nil,
        edge: Edge? = nil, gain: CGFloat? = nil, now: ContinuousClock.Instant = .now
    ) {
        guard route.destination != target,
            target == local || target == .all || route.layout.slots.contains(target)
        else { return }
        let wasRemote = route.remote
        leaveCurrentTarget(for: target, crossingEdge: edge != nil)
        route.select(target, at: point, gain: gain, now: now)
        incoming = nil

        // AppKit may still be applying the previous switch. Keep drag and key
        // actions ordered, but discard superseded cursor and clipboard updates.
        let changesParking = wasRemote != route.remote
        actions.removeAll {
            if case .switched = $0 { return true }
            return changesParking && $0.controlsCursor
        }
        if changesParking { updateParking(departure: departure, edge: edge) }
        if target != .all { actions.append(.switched(target)) }
        if route.remote {
            let move = MouseData(
                x: Int32(route.location.x), y: Int32(route.location.y),
                dwFlags: WMMouseMessage.mouseMove.rawValue)
            submit(.enter(move.packet(to: target)))
        }
    }

    private mutating func leaveCurrentTarget(for target: MachineID, crossingEdge: Bool) {
        let previous = route.destination
        for (code, held) in heldKeys {
            guard case .forwarded(let key) = held else { continue }
            submit(.send(key.release.packet(to: previous)))
            heldKeys[code] = previous == .all ? nil : .consumed
        }
        if !crossingEdge { cancelDrag() }
        if options.clipboard.permits(.file) { redirectDrag(to: target) }
        for button in PointerButton.allCases where buttons[button] == .forwarded(previous) {
            // Explorer must still see left-down when it inspects the drag.
            // Its confirmation or the actual mouse-up will finish this one.
            if button == .left, case .remote(previous, false) = drag { continue }
            release(button, on: previous)
        }
        if route.remote { submit(.send(MWBPacket(.hideMouse, to: previous))) }
    }

    // Lock synchronously on the HID thread. Peer-to-peer switches keep the
    // same parking point and never move the Mac cursor.
    private mutating func updateParking(departure: CGPoint?, edge: Edge?) {
        if route.remote {
            let parking = route.desktop.parkingPoint(
                near: departure ?? route.desktop.quartz(route.location), crossing: edge)
            anchor = parking
            parkedSince = route.generation
            cursorLock?.acquire(at: parking)
            actions.append(.releaseInjectedInput)
            actions.append(.capture(parking))
        } else {
            cursorLock?.cancel()
            anchor = nil
            landingEdge = edge
            let proposed = route.desktop.quartz(route.location)
            actions.append(.land(route.desktop.visiblePoint(proposed, crossing: edge)))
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
        if incoming?.announced == false { incoming = nil }
        if now >= nextActivity {
            nextActivity = now + .seconds(1)
            submit(.activity(options.blockScreenSaver))
        }
        switch input {
        case .interrupted:
            reset(interrupted: true)
            return .pass
        case .key(let type, let code, let flags, let repeatKey):
            return keyboard(type, code, flags, repeatKey: repeatKey, now: now) ? .consume : .pass
        case .mouse(let sample): return mouse(sample, now: now)
        }
    }

    // MARK: - Physical keyboard and shortcuts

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
            if case .file = drag {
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
            if let target = route.layout.slots[index] { switchTo(target, now: now) }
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
            refreshConnections()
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

    // MARK: - Physical pointer

    private mutating func mouse(_ sample: PointerSample, now: ContinuousClock.Instant) -> InputDisposition {
        if sample.message == .mouseMove {
            if route.destination == local { return localMotion(sample, now: now) }
            if route.remote { return remoteMotion(sample.deviceDelta, flags: sample.flags, now: now) }
            _ = route.trackLocal(sample, canCross: false, blockCorners: false, learnGain: !options.relative, now: now)
            forward(.mouseMove)
            return .pass
        }

        route.cancelContact()
        guard let (button, down) = sample.button else {
            if route.destination != local { forward(sample.message, wheel: sample.wheel) }
            return route.remote ? .consume : .pass
        }
        if !down { return mouseUp(button) }

        // A missing up must not turn a second click into a stuck drag.
        if case .forwarded(let peer) = buttons[button] { release(button, on: peer) }
        if button == .left {
            actions.append(.press)
            if route.remote {
                drag = options.clipboard.permits(.file) ? .remote(route.destination, offered: false) : .idle
            } else {
                drag = .local
            }
        }
        if route.destination == local {
            buttons[button] = .local
        } else {
            buttons[button] = .forwarded(route.destination)
            forward(sample.message, wheel: sample.wheel)
        }
        return route.remote ? .consume : .pass
    }

    private mutating func release(_ button: PointerButton, on owner: MachineID) {
        forward(button.release, wheel: button.wheel, to: owner)
        buttons[button] = owner == .all ? .local : .released
        // A late up can make the previous Windows pointer visible again.
        if owner != route.destination, owner != .all {
            submit(.send(MWBPacket(.hideMouse, to: owner)))
        }
    }

    private mutating func mouseUp(_ button: PointerButton) -> InputDisposition {
        guard let owner = buttons[button] else { return route.remote ? .consume : .pass }
        defer { buttons[button] = nil }
        if case .forwarded(let peer) = owner { release(button, on: peer) }
        if button == .left {
            defer { drag = .idle }
            actions.append(.release)
            switch drag {
            case .file where route.remote:
                // Finder still owns the native up. The drop recipient needs its
                // own WM_LBUTTONUP even though it never received a down.
                forward(.lButtonUp)
                submit(.clipboard(.released))
                if let anchor { return .finishDrag(at: anchor) }
            case .remote(let source, true) where route.remote && source != route.destination:
                forward(.lButtonUp)
            default: break
            }
        } else if button == .right {
            cancelDrag()
        }
        return owner.remote ? .consume : .pass
    }

    private mutating func localMotion(_ sample: PointerSample, now: ContinuousClock.Instant) -> InputDisposition {
        let allowed = !fullscreenBlocked && allowsSwitch(sample.flags)
        if case .inspecting(let pending) = drag,
            !allowed || !pending.frame.contains(sample.position)
                || route.desktop.edge(at: sample.position, blockCorners: options.blockCorners) != pending.edge
        {
            actions.append(.cancel)
            drag = .local
        }

        let owner = sample.draggedButton.flatMap { buttons[$0] }
        let nativeDrag = (sample.draggedButton != nil && owner?.remote != true)
            || buttons.values.contains { !$0.remote }
        let next = route.trackLocal(
            sample, canCross: allowed && !nativeDrag, blockCorners: options.blockCorners,
            learnGain: !options.relative, now: now)
        if nativeDrag {
            // Finder has to confirm an actual file before we leave the Mac.
            if allowed, case .local = drag, sample.type == .leftMouseDragged, options.clipboard.permits(.file),
                let next = route.crossing(at: sample.position, blockCorners: options.blockCorners),
                let frame = route.desktop.dragInspectionFrame(at: sample.position, crossing: next.edge)
            {
                // Sample the same gain as an immediate crossing. Repeated
                // pushes against the edge can evict all free-motion samples
                // while Finder is deciding whether this is a file.
                drag = .inspecting(Inspection(
                    target: next.id, edge: next.edge, frame: frame, gain: route.departureGain(at: now)))
                inspectionID &+= 1
                actions.append(.inspect(next.id, inspectionID))
            }
            return .pass
        }
        if let next {
            switchTo(next.id, at: next.point, departure: sample.position, edge: next.edge, now: now)
            return .consume
        }

        if showingDrop {
            if case .indicator = actions.last { actions.removeLast() }
            actions.append(.indicator(sample.position))
        }
        return owner?.remote == true ? .moveLocally : .pass
    }

    private mutating func remoteMotion(
        _ counts: CGPoint, flags: CGEventFlags, now: ContinuousClock.Instant
    ) -> InputDisposition {
        cursorLock?.motion()
        guard counts != .zero else { return .consume }
        let previous = route.location
        if options.relative {
            route.trackRelative(counts, now: now)
            forward(.mouseMove, delta: counts)
        } else if let next = route.trackAbsolute(
            counts, canCross: allowsSwitch(flags), blockCorners: options.blockCorners, now: now)
        {
            switchTo(next.id, at: next.point, edge: next.edge, now: now)
        } else if route.location != previous {
            forward(.mouseMove)
        }
        return .consume
    }

    private func forward(
        _ message: WMMouseMessage, delta: CGPoint = .zero, wheel: Int32 = 0, to peer: MachineID? = nil
    ) {
        let destination = peer ?? route.destination
        let data =
            destination != .all && options.relative
            ? MouseData.relative(delta, message: message, wheel: wheel)
            : MouseData(
                x: Int32(route.location.x), y: Int32(route.location.y), wheelDelta: wheel,
                dwFlags: message.rawValue)
        submit(.send(data.packet(to: destination)))
    }
}
