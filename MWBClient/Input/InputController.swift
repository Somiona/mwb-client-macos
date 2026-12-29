import AppKit
import os

@MainActor
final class InputController {
    private let settings: SettingsStore
    private let submit: @Sendable (NodeCommand) -> Void
    private let switched: (MachineID) -> Void
    private let router: OSAllocatedUnfairLock<InputRouter>
    private let injection: InputInjection
    private let cursor: any CursorControl
    private let drag: DragDropManager
    private lazy var capture = InputCapture { [weak self, router] sample in
        let (decision, notify) = router.withLock { state in
            let empty = state.actions.isEmpty
            let decision = state.physical(sample)
            return (decision, empty && !state.actions.isEmpty)
        }
        if notify { DispatchQueue.main.async { self?.flush() } }
        return decision
    }
    private var desktop: Desktop
    private var incomingContact = EdgeContact()
    private var options: Preferences { settings.options }
    private var controller: MachineID?
    private var incomingRevision: UInt64 = 0
    private var lastReport = ContinuousClock.Instant.now - .seconds(1)
    private var fullscreenCheck: Task<Void, Never>?

    init(
        settings: SettingsStore, submit: @escaping @Sendable (NodeCommand) -> Void,
        switched: @escaping (MachineID) -> Void, injection: InputInjection = InputInjection(),
        desktop: Desktop = .current(), cursor: any CursorControl = CursorCapture()
    ) {
        self.desktop = desktop
        self.cursor = cursor
        self.settings = settings
        self.submit = submit
        self.switched = switched
        self.injection = injection
        router = OSAllocatedUnfairLock(
            initialState: InputRouter(
                options: settings.options, desktop: desktop, cursorLock: cursor.positionLock, submit: submit))
        drag = DragDropManager(submit: submit, onNativeDrop: cursor.enterPanel)
        drag.onDropVisibilityChanged = { [router] visible in router.withLock { $0.showingDrop = visible } }
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshKeyboard),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
    }

    @objc private func refreshKeyboard() {
        let input = options.input
        let mapping = KeyCodeMapper(
            layout: input.keyboardLayout, source: .current(), swapOptionCommand: input.swapOptionCommand)
        injection.mapping = mapping
        router.withLock { $0.mapping = mapping }
    }

    func update(_ peers: [Machine], layout: Layout) {
        router.withLock { $0.update(peers, layout: layout) }
        flush()
        if let controller, !peers.contains(where: { $0.id == controller }) { releaseIncoming() }
    }

    func preferencesChanged(from old: Preferences, to new: Preferences) {
        router.withLock { $0.configure(new) }
        if old.input.keyboardLayout != new.input.keyboardLayout
            || old.input.swapOptionCommand != new.input.swapOptionCommand
        {
            refreshKeyboard()
        }
        injection.invertScroll = new.input.invertRemoteScroll
        flush()
        if old.blockFullscreen != new.blockFullscreen || old.fullscreenExceptions != new.fullscreenExceptions {
            refreshFullscreen()
        }
    }

    func start() -> Bool {
        refreshKeyboard()
        injection.invertScroll = options.input.invertRemoteScroll
        let capsLock = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        router.withLock { $0.capsLock = capsLock }
        injection.capsLock = capsLock
        refreshFullscreen()
        return capture.start()
    }

    func stop() {
        capture.stop()
        fullscreenCheck?.cancel()
        router.withLock { $0.reset() }
        flush()
        releaseIncoming()
    }

    func refreshConnections() {
        router.withLock { $0.refreshConnections() }
        flush()
        releaseIncoming()
    }

    func displaysChanged() {
        desktop = .current()
        let current = desktop
        router.withLock { $0.displaysChanged(current) }
        flush()
        if controller != nil { releaseIncoming() }
        refreshFullscreen()
    }

    private func releaseIncoming() {
        incomingRevision &+= 1
        controller = nil
        injection.reset()
        drag.reset()
    }

    private func takeControl(from id: MachineID) {
        incomingRevision &+= 1
        guard controller != id else { return }
        if controller != nil { releaseIncoming() }
        incomingContact.cancel()
        lastReport = .now - .seconds(1)
        controller = id
    }

    func switchTo(_ target: MachineID, at point: CGPoint = .center) {
        let departure = cursor.position
        router.withLock { $0.switchTo(target, at: point, departure: departure) }
        flush()
    }

    private func flush() {
        let (visit, actions) = router.withLock { ($0.route.generation, $0.takeActions()) }
        for action in actions {
            if action.controlsCursor && !router.withLock({ $0.isCurrent(action, visit: visit) }) { continue }
            switch action {
            case .releaseInjectedInput:
                injection.reset()
                controller = nil
            case .capture(let point):
                let nativeDrag = drag.park(at: point, hide: options.hideCursor)
                cursor.capture(at: point, hide: options.hideCursor, nativeDrag: nativeDrag)
            case .land(let point): cursor.release(at: point)
            case .switched(let target):
                if router.withLock({ $0.route.generation == visit }) { switched(target) }
            case .press: drag.press()
            case .inspect(let target, let request):
                guard let frame = router.withLock({ $0.inspectionFrame(for: request) }) else { continue }
                drag.inspect(for: target, in: frame) { [weak self] file in
                    guard let self else { return false }
                    let accepted = router.withLock { $0.inspected(file, for: target, request: request) }
                    // Let draggingEntered finish before moving its destination panel.
                    if accepted { DispatchQueue.main.async { self.flush() } }
                    return accepted
                }
            case .beginDrop(let source): drag.beginDrop(from: source)
            case .hideDrop: drag.hideDrop()
            case .release: drag.release()
            case .cancel: drag.cancel()
            case .indicator(let point): drag.moveIndicator(to: point)
            case .capsLock(let enabled): injection.capsLock = enabled
            case .easy(let value): settings.options.easyMouse = value
            case .lock: lockScreen()
            }
        }
    }

    func refreshFullscreen() {
        fullscreenCheck?.cancel()
        guard options.blockFullscreen, let app = NSWorkspace.shared.frontmostApplication else {
            router.withLock { $0.fullscreenBlocked = false }
            return
        }
        let exceptions = options.fullscreenExceptions
        if !exceptions.isEmpty, let bundle = app.bundleIdentifier,
            exceptions.split(whereSeparator: \.isWhitespace).contains(where: {
                $0.caseInsensitiveCompare(bundle) == .orderedSame
            })
        {
            router.withLock { $0.fullscreenBlocked = false }
            return
        }
        let pid = app.processIdentifier
        let displays = desktop.displays
        fullscreenCheck = Task { [router] in
            let blocked = await Task.detached(priority: .userInitiated) {
                Self.coversDisplay(pid: pid, displays: displays)
            }.value
            if !Task.isCancelled { router.withLock { $0.fullscreenBlocked = blocked } }
        }
    }

    private nonisolated static func coversDisplay(pid: pid_t, displays: [CGRect]) -> Bool {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        guard
            let window = windows?.first(where: {
                $0[kCGWindowOwnerPID as String] as? Int32 == pid && $0[kCGWindowLayer as String] as? Int == 0
            }), let frame = window[kCGWindowBounds as String] as? [String: Any],
            let rect = CGRect(dictionaryRepresentation: frame as CFDictionary)
        else { return false }
        return displays.contains(where: rect.contains)
    }

    private func lockScreen() {
        for down in [true, false] {
            let q = CGEvent(keyboardEventSource: nil, virtualKey: 0x0C, keyDown: down)
            q?.flags = [.maskCommand, .maskControl]
            q?.postRemote()
        }
    }

    private func accept(
        _ input: InputRouter.IncomingInput, from peer: MachineID, at time: ContinuousClock.Instant,
        landing: CGPoint? = nil
    ) -> Bool {
        let (accepted, pending, visit) = router.withLock { state in
            let allowed = state.accept(input, from: peer, at: time, landing: landing)
            return (allowed, !state.actions.isEmpty, state.route.generation)
        }
        guard accepted else { return false }
        if pending {
            flush()
            guard router.withLock({ $0.route.generation == visit }) else { return false }
        }
        return true
    }

    func receive(_ packet: MWBPacket, from peer: Machine, receivedAt: ContinuousClock.Instant = .now) {
        switch packet.packageType {
        case .machineSwitched:
            router.withLock { $0.announce(peer.id, at: receivedAt) }
        case .keyboard:
            let key = KeyboardData(from: packet)
            if key.isKeyUp {
                if peer.id == controller { injection.key(key) }
                return
            }
            guard accept(.press, from: peer.id, at: receivedAt) else { return }
            takeControl(from: peer.id)
            if key.vkCode == options.shortcuts.lock.utf16.first, injection.lockModifiersHeld {
                injection.reset()
                lockScreen()
            } else {
                injection.key(key)
                if key.vkCode == 0x14 {
                    let enabled = injection.capsLock
                    router.withLock { $0.capsLock = enabled }
                }
            }
        case .mouse:
            receiveMouse(MouseData(from: packet), from: peer.id, at: receivedAt)
        case .nextMachine:
            let data = MouseData(from: packet)
            let flags = CGEventSource.flagsState(.combinedSessionState)
            router.withLock { state in
                if receivedAt >= state.route.entered {
                    state.nextMachine(data, from: peer, flags: flags, now: receivedAt)
                }
            }
            flush()
        case .hideMouse:
            router.withLock { $0.endIncoming(peer.id) }
            guard peer.id == controller else { return }
            let revision = incomingRevision
            drag.leaveScreen { [weak self] in
                guard let self, revision == self.incomingRevision else { return }
                self.hideMouse(from: peer.id)
            }
        case .explorerDragDrop where options.clipboard.permits(.file): drag.inspect(for: packet.src)
        case .clipboardDragDrop where options.clipboard.permits(.file):
            router.withLock { $0.offered(from: peer.id) }
            drag.offer(from: peer.id)
        case .clipboardDragDropOperation where options.clipboard.permits(.file): drag.beginDrop(from: peer.id)
        case .clipboardDragDropEnd: drag.hideDrop()
        default: break
        }
    }

    private func receiveMouse(_ data: MouseData, from peer: MachineID, at time: ContinuousClock.Instant) {
        let previous = injection.position
        guard let action = PointerAction(data, at: previous, desktop: desktop) else { return }
        let input: InputRouter.IncomingInput
        switch action {
        case .button(let button, false):
            guard controller == nil || controller == peer else { return }
            guard (controller == peer && injection.holds(button)) || (button == 0 && drag.acceptingDrop)
            else { return }
            input = .release
        case .button(_, true): input = .press
        case .scroll:
            guard controller == nil || controller == peer else { return }
            input = .scroll
        case .move: input = .move
        }

        let landing = input == .move && data.relativeDelta == nil ? data.location : nil
        guard accept(input, from: peer, at: time, landing: landing) else { return }
        takeControl(from: peer)
        injection.perform(action, draw: options.drawCursor)
        if input != .move { incomingContact.cancel() }
        switch action {
        case .button(0, true): drag.press(incoming: true)
        case .button(0, false): drag.release()
        case .button(1, false): drag.cancel()
        case .move(let point):
            drag.moveIndicator(to: point)
            guard let delta = data.relativeDelta,
                let next = router.withLock({ state in
                    state.route.remote ? nil : state.route.crossing(at: point, blockCorners: state.options.blockCorners)
                })
            else {
                incomingContact.cancel()
                return
            }
            // Relative input delegates desktop geometry to this receiver.
            // Match the NextMachine rate limit in PowerToys Common.SendNextMachine.
            guard incomingContact.confirms(
                next.edge, from: previous, in: desktop.bounds, direction: delta, travel: delta, now: time),
                time - lastReport >= .milliseconds(100)
            else { return }
            lastReport = time
            let move = MouseData(
                x: Int32(next.point.x), y: Int32(next.point.y),
                wheelDelta: Int32(bitPattern: next.id.rawValue))
            submit(.send(move.packet(to: peer, type: .nextMachine)))
        default: break
        }
    }

    private func hideMouse(from peer: MachineID) {
        // File inspection may have deferred this release past a change of controller.
        guard peer == controller else { return }
        controller = nil
        injection.reset()
        drag.release()
        if options.hideCursor && !router.withLock({ $0.route.remote }) {
            cursor.park(at: desktop.parkingPoint(near: cursor.position))
        }
    }
}
