import AppKit

@MainActor
final class InputController {
    private let settings: SettingsStore
    private let submit: (NodeCommand) -> Void
    private let switched: (MachineID) -> Void
    private let injection = InputInjection()
    private lazy var drag = DragDropManager(submit: submit)
    private lazy var capture = InputCapture { [weak self] in self?.physical($0, $1) ?? false }
    private var route: EdgeDetector
    private var local: MachineID { route.local.id }
    private var options: Preferences { settings.options }
    private var hidden = false
    private var pressed = Set<UInt16>()
    private var forwarded = Set<UInt16>()
    private var shortcuts = Set<UInt16>()
    private var receivedKeys = Set<UInt16>()
    private var lastLock = Date.distantPast
    private var lastReport = Date.distantPast
    private var lastActivity = Date.distantPast
    private var controller: MachineID?
    private var nativePress = false
    private var fullscreenCheck: (pid: pid_t, time: ContinuousClock.Instant, blocked: Bool)?

    init(settings: SettingsStore, submit: @escaping (NodeCommand) -> Void, switched: @escaping (MachineID) -> Void)
    {
        self.settings = settings
        self.submit = submit
        self.switched = switched
        route = EdgeDetector(local: settings.options.local, layout: settings.options.layout, desktop: .current())
    }

    func update(_ peers: [Machine], layout: Layout) {
        route.peers = peers
        route.layout = layout
        if route.remote && !peers.contains(where: { $0.id == route.destination }) { restore() }
        if let controller, !peers.contains(where: { $0.id == controller }) { releaseIncoming() }
    }

    func start() -> Bool { capture.start() }

    func stop() {
        restore()
        releaseIncoming()
        capture.stop()
        pressed.removeAll()
        shortcuts.removeAll()
        nativePress = false
    }

    func displaysChanged() {
        restore()
        route.desktop = .current()
    }

    private func releaseIncoming() {
        controller = nil
        injection.reset()
        receivedKeys.removeAll()
        drag.reset()
    }

    private func restore() {
        drag.cancel()
        if route.destination != local { switchTo(local, at: route.location) }
    }

    func switchTo(_ target: MachineID, at point: CGPoint = .center) {
        let previous = route.destination
        guard previous != target,
            target == local || target == .all || route.peers.contains(where: { $0.id == target })
        else { return }
        for code in forwarded {
            if let up = KeyCodeMapper.key(code, released: true) { submit(.send(up.packet(to: previous))) }
        }
        forwarded.removeAll()
        if previous != .all && target != .all && options.clipboard.permits(.file) {
            drag.crossing(to: target, local: local)
        }
        if route.remote { submit(.send(MWBPacket(.hideMouse, to: previous))) }
        let wasRemote = route.remote
        route.select(target, at: point)
        if wasRemote != route.remote {
            CGAssociateMouseAndMouseCursorPosition(route.remote ? 0 : 1)
            if route.remote && options.hideCursor {
                CGDisplayHideCursor(CGMainDisplayID())
                hidden = true
            } else if hidden {
                CGDisplayShowCursor(CGMainDisplayID())
                hidden = false
            }
        }
        if target == .all { return }
        switched(target)
        if target == local {
            CGWarpMouseCursorPosition(route.desktop.quartz(point.clamped))
        } else {
            injection.reset()
            submit(
                .send(
                    MouseData(x: Int32(point.x), y: Int32(point.y), dwFlags: WMMouseMessage.mouseMove.rawValue)
                        .packet(to: target)))
        }
    }

    private func allowsSwitch(_ flags: CGEventFlags) -> Bool {
        switch options.easyMouse {
        case .enabled: true
        case .control: flags.contains(.maskControl)
        case .shift: flags.contains(.maskShift)
        case .disabled: false
        }
    }

    private func fullscreenBlocked() -> Bool {
        guard options.blockFullscreen, let app = NSWorkspace.shared.frontmostApplication else { return false }
        let exceptions = options.fullscreenExceptions.lowercased().split(whereSeparator: \.isWhitespace)
        if let bundle = app.bundleIdentifier, exceptions.contains(Substring(bundle.lowercased())) { return false }
        if let check = fullscreenCheck, check.pid == app.processIdentifier,
            check.time.duration(to: .now) < .milliseconds(300)
        {
            return check.blocked
        }
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        guard
            let window = windows?.first(where: {
                $0[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier
                    && $0[kCGWindowLayer as String] as? Int == 0
            }), let frame = window[kCGWindowBounds as String] as? [String: Any],
            let rect = CGRect(dictionaryRepresentation: frame as CFDictionary)
        else { return false }
        let blocked = route.desktop.displays.contains(where: { rect.contains($0) })
        fullscreenCheck = (app.processIdentifier, .now, blocked)
        return blocked
    }

    private func physical(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if Date().timeIntervalSince(lastActivity) > 1 {
            lastActivity = Date()
            submit(.activity(options.blockScreenSaver))
        }
        switch type {
        case .keyDown, .keyUp, .flagsChanged: return keyboard(type, event)
        default: return mouse(type, event)
        }
    }

    private func keyboard(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let up = type == .keyUp || (type == .flagsChanged && pressed.contains(code))
        if up { pressed.remove(code) } else { pressed.insert(code) }
        if up && shortcuts.remove(code) != nil { return true }
        guard let key = KeyCodeMapper.key(code, released: up) else { return route.remote }
        if !up && key.vkCode == 0x1B { drag.cancel() }
        if !up && type == .keyDown && event.flags.contains([.maskControl, .maskAlternate]) {
            if shortcuts.contains(code) { return true }
            if shortcut(key, flags: event.flags) {
                shortcuts.insert(code)
                return true
            }
        }
        guard route.destination != local else { return false }
        // Let the original Mac app receive key-up for a locally held shortcut.
        if up {
            guard forwarded.remove(code) != nil else { return false }
        } else {
            forwarded.insert(code)
        }
        submit(.send(key.packet(to: route.destination)))
        return route.remote
    }

    private func shortcut(_ key: KeyboardData, flags: CGEventFlags) -> Bool {
        let keys = options.shortcuts
        let index = Int(key.vkCode) - (keys.functionKeys ? 0x70 : 0x31)
        if (0..<4).contains(index) {
            let name = route.layout.slots[index]
            if let target = (route.peers + [route.local]).first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
                switchTo(target.id)
            }
            return true
        }
        if key.vkCode == 0x1B {
            restore()
            return true
        }
        guard flags.contains(.maskCommand), let scalar = UnicodeScalar(key.vkCode) else { return false }
        switch String(scalar) {
        case keys.all: switchTo(route.destination == .all ? local : .all)
        case keys.refresh:
            restore()
            submit(.refresh)
        case keys.easy: settings.options.easyMouse = options.easyMouse == .disabled ? .enabled : .disabled
        case keys.lock:
            if Date().timeIntervalSince(lastLock) < 0.5 {
                restore()
                let codes: [UInt16] = [0x5B, 0xA2, 0xA4, key.vkCode]
                for code in codes { submit(.send(KeyboardData(vkCode: code).packet(to: .all))) }
                for code in codes.reversed() {
                    submit(.send(KeyboardData(vkCode: code, flags: 128).packet(to: .all)))
                }
                lockScreen()
            }
            lastLock = Date()
        default: return false
        }
        return true
    }

    private func lockScreen() {
        for down in [true, false] {
            let q = CGEvent(keyboardEventSource: nil, virtualKey: 0x0C, keyDown: down)
            q?.flags = [.maskCommand, .maskControl]
            q?.postRemote()
        }
    }

    private func mouse(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let message = MouseGesture(type, event)
        let delta = CGPoint(
            x: Int(event.getIntegerValueField(.mouseEventDeltaX)),
            y: Int(event.getIntegerValueField(.mouseEventDeltaY)))
        if type == .leftMouseDown {
            nativePress = !route.remote
            drag.press(on: route.destination)
        }
        if message.type == .mouseMove {
            route.track(event.location, delta: delta)
            let point = route.remote ? route.desktop.quartz(route.location) : event.location
            if (!route.remote || !options.relative) && allowsSwitch(event.flags),
                let crossing = route.crossing(at: point, blockCorners: options.blockCorners),
                route.remote || !fullscreenBlocked()
            {
                switchTo(crossing.id, at: crossing.point)
                return route.remote && !nativePress
            }
            if !route.remote { drag.moveIndicator(to: point) }
        }
        if route.destination != local {
            let data =
                route.remote && options.relative
                ? MouseData.relative(delta, message: message.type, wheel: message.wheel)
                : MouseData(
                    x: Int32(route.location.x), y: Int32(route.location.y), wheelDelta: message.wheel,
                    dwFlags: message.type.rawValue)
            submit(.send(data.packet(to: route.destination)))
        }
        let suppress = route.remote && !(nativePress && (type == .leftMouseUp || type == .leftMouseDragged))
        if type == .leftMouseUp {
            nativePress = false
            drag.release()
        }
        if type == .rightMouseUp { drag.cancel() }
        return suppress
    }

    func receive(_ packet: MWBPacket, from peer: Machine) {
        let data = MouseData(from: packet)
        switch packet.packageType {
        case .keyboard:
            let key = KeyboardData(from: packet)
            controller = peer.id
            if key.isKeyUp { receivedKeys.remove(key.vkCode) } else { receivedKeys.insert(key.vkCode) }
            if !key.isKeyUp, receivedKeys.isSuperset(of: [0x5B, 0xA2, 0xA4]),
                let scalar = UnicodeScalar(key.vkCode), String(scalar) == options.shortcuts.lock
            {
                injection.reset()
                lockScreen()
            } else {
                injection.key(key)
            }
        case .mouse:
            if route.remote { restore() }
            controller = peer.id
            guard let action = PointerAction(data, at: .pointer, desktop: route.desktop) else { return }
            injection.perform(action, draw: options.drawCursor)
            switch action {
            case .button(0, true): drag.press(on: local)
            case .button(0, false): drag.release()
            case .button(1, false): drag.cancel()
            case .move(let point):
                drag.moveIndicator(to: point)
                if data.relativeDelta != nil, Date().timeIntervalSince(lastReport) >= 0.1,
                    let next = route.crossing(at: point, blockCorners: options.blockCorners, controlled: true)
                {
                    lastReport = Date()
                    let move = MouseData(
                        x: Int32(next.point.x), y: Int32(next.point.y),
                        wheelDelta: Int32(bitPattern: next.id.rawValue))
                    submit(.send(move.packet(to: peer.id, type: .nextMachine)))
                }
            default: break
            }
        case .nextMachine where route.destination == peer.id:
            if allowsSwitch(CGEventSource.flagsState(.combinedSessionState)) {
                switchTo(MachineID(rawValue: UInt32(bitPattern: data.wheelDelta)), at: data.location.clamped)
            }
        case .hideMouse:
            // Finder still needs the left button held while it delivers draggingEntered.
            drag.leaveScreen { [weak self] in self?.hideMouse() }
        case .explorerDragDrop where options.clipboard.permits(.file): drag.inspect(for: packet.src)
        case .clipboardDragDrop where options.clipboard.permits(.file): drag.offer(from: peer.id)
        case .clipboardDragDropOperation where options.clipboard.permits(.file): drag.beginDrop(from: peer.id)
        case .clipboardDragDropEnd: drag.hideDrop()
        default: break
        }
    }

    private func hideMouse() {
        injection.reset()
        receivedKeys.removeAll()
        drag.release()
        if options.hideCursor && !route.remote {
            CGWarpMouseCursorPosition(CGPoint(x: route.desktop.bounds.midX, y: route.desktop.bounds.minY + 4))
        }
    }
}

private struct MouseGesture {
    let type: WMMouseMessage
    var wheel: Int32 = 0

    init(_ eventType: CGEventType, _ event: CGEvent) {
        switch eventType {
        case .leftMouseDown: type = .lButtonDown
        case .leftMouseUp: type = .lButtonUp
        case .rightMouseDown: type = .rButtonDown
        case .rightMouseUp: type = .rButtonUp
        case .otherMouseDown, .otherMouseUp:
            let down = eventType == .otherMouseDown
            let number = event.getIntegerValueField(.mouseEventButtonNumber)
            if number == 2 {
                type = down ? .mButtonDown : .mButtonUp
            } else {
                type = down ? .xButtonDown : .xButtonUp
                wheel = number == 3 ? 1 : 2
            }
        case .scrollWheel:
            let vertical = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let horizontal = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
            let sideways = abs(horizontal) > abs(vertical)
            type = sideways ? .mouseHWheel : .mouseWheel
            wheel = Int32(clamping: (sideways ? -horizontal : vertical) * 120)
        default: type = .mouseMove
        }
    }
}
