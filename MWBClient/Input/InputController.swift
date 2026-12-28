import AppKit
import os

@MainActor
final class InputController {
    private let settings: SettingsStore
    private let submit: @Sendable (NodeCommand) -> Void
    private let switched: (MachineID) -> Void
    private let router: OSAllocatedUnfairLock<InputRouter>
    private let injection = InputInjection()
    private let cursor = CursorCapture()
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
    private var desktop = Desktop.current()
    private var options: Preferences { settings.options }
    private var controller: MachineID?
    private var lastReport = ContinuousClock.Instant.now - .seconds(1)
    private var fullscreenCheck: Task<Void, Never>?

    init(
        settings: SettingsStore, submit: @escaping @Sendable (NodeCommand) -> Void,
        switched: @escaping (MachineID) -> Void
    ) {
        self.settings = settings
        self.submit = submit
        self.switched = switched
        router = OSAllocatedUnfairLock(
            initialState: InputRouter(options: settings.options, desktop: desktop, submit: submit))
        drag = DragDropManager(submit: submit, onNativeDrop: cursor.enterPanel)
        drag.onDropVisibilityChanged = { [router] visible in router.withLock { $0.showingDrop = visible } }
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshKeyboard),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
    }

    @objc private func refreshKeyboard() {
        let mapping = KeyCodeMapper(layout: options.keyboardLayout, source: .current())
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
        if old.keyboardLayout != new.keyboardLayout { refreshKeyboard() }
        flush()
        if old.blockFullscreen != new.blockFullscreen || old.fullscreenExceptions != new.fullscreenExceptions {
            refreshFullscreen()
        }
    }

    func start() -> Bool {
        refreshKeyboard()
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

    func displaysChanged() {
        desktop = .current()
        let current = desktop
        router.withLock { $0.displaysChanged(current) }
        flush()
        refreshFullscreen()
    }

    private func releaseIncoming() {
        controller = nil
        injection.reset()
        drag.reset()
    }

    func switchTo(_ target: MachineID, at point: CGPoint = .center) {
        let departure = CGPoint.pointer
        router.withLock { $0.switchTo(target, at: point, departure: departure) }
        flush()
    }

    private func flush() {
        let actions = router.withLock { $0.takeActions() }
        for action in actions {
            switch action {
            case .releaseInjectedInput:
                injection.reset()
                controller = nil
            case .capture(let point):
                let nativeDrag = drag.park(at: point, hide: options.hideCursor)
                cursor.capture(at: point, hide: options.hideCursor, nativeDrag: nativeDrag)
            case .land(let point): cursor.release(at: point)
            case .recenter(let point): CGWarpMouseCursorPosition(point)
            case .switched(let target): switched(target)
            case .press: drag.press()
            case .inspect(let target):
                drag.inspect(for: target) { [weak self] file in
                    guard let self else { return false }
                    let accepted = router.withLock { $0.inspected(file, for: target) }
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
        let app = NSWorkspace.shared.frontmostApplication
        let exceptions = options.fullscreenExceptions.lowercased().split(whereSeparator: \.isWhitespace)
        guard options.blockFullscreen, let app,
            !exceptions.contains(Substring(app.bundleIdentifier?.lowercased() ?? ""))
        else {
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

    func receive(_ packet: MWBPacket, from peer: Machine) {
        switch packet.packageType {
        case .keyboard:
            let key = KeyboardData(from: packet)
            controller = peer.id
            if !key.isKeyUp, let scalar = UnicodeScalar(key.vkCode), String(scalar) == options.shortcuts.lock,
                injection.lockModifiersHeld
            {
                injection.reset()
                lockScreen()
            } else {
                injection.key(key)
                if key.vkCode == 0x14 && !key.isKeyUp {
                    let enabled = injection.capsLock
                    router.withLock { $0.capsLock = enabled }
                }
            }
        case .mouse:
            let pending = router.withLock { state in
                if state.route.remote { state.restore() }
                return !state.actions.isEmpty
            }
            if pending { flush() }
            controller = peer.id
            let data = MouseData(from: packet)
            guard let action = PointerAction(data, at: injection.position, desktop: desktop) else { return }
            injection.perform(action, draw: options.drawCursor)
            switch action {
            case .button(0, true): drag.press(incoming: true)
            case .button(0, false): drag.release()
            case .button(1, false): drag.cancel()
            case .move(let point):
                drag.moveIndicator(to: point)
                if data.relativeDelta != nil, lastReport.duration(to: .now) >= .milliseconds(100),
                    let next = router.withLock({
                        $0.route.crossing(
                            at: point, blockCorners: $0.options.blockCorners,
                            controlled: true)
                    })
                {
                    lastReport = .now
                    let move = MouseData(
                        x: Int32(next.point.x), y: Int32(next.point.y),
                        wheelDelta: Int32(bitPattern: next.id.rawValue))
                    submit(.send(move.packet(to: peer.id, type: .nextMachine)))
                }
            default: break
            }
        case .nextMachine:
            let data = MouseData(from: packet)
            let flags = CGEventSource.flagsState(.combinedSessionState)
            router.withLock { $0.nextMachine(data, from: peer, flags: flags) }
            flush()
        case .hideMouse:
            drag.leaveScreen { [weak self] in self?.hideMouse() }
        case .explorerDragDrop where options.clipboard.permits(.file): drag.inspect(for: packet.src)
        case .clipboardDragDrop where options.clipboard.permits(.file):
            router.withLock { $0.offered(from: peer.id) }
            drag.offer(from: peer.id)
        case .clipboardDragDropOperation where options.clipboard.permits(.file): drag.beginDrop(from: peer.id)
        case .clipboardDragDropEnd: drag.hideDrop()
        default: break
        }
    }

    private func hideMouse() {
        injection.reset()
        drag.release()
        if options.hideCursor && !router.withLock({ $0.route.remote }) {
            let screen = desktop.screen(at: .pointer)
            CGWarpMouseCursorPosition(CGPoint(x: screen.midX, y: screen.minY + 4))
        }
    }
}
