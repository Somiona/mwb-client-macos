import AppKit

enum PointerAction: Equatable {
    case move(CGPoint)
    case button(Int, Bool)
    case scroll(Int32, Bool)

    init?(_ data: MouseData, at position: CGPoint, desktop: Desktop) {
        guard let message = data.wmMessage else { return nil }
        switch message {
        case .mouseMove:
            if let delta = data.relativeDelta {
                self = .move(desktop.visiblePoint(CGPoint(x: position.x + delta.x, y: position.y + delta.y)))
            } else {
                self = .move(desktop.visiblePoint(desktop.quartz(data.location.clamped)))
            }
        case .mouseWheel, .mouseHWheel: self = .scroll(data.wheelDelta, message == .mouseHWheel)
        case .lButtonDown, .lButtonUp: self = .button(0, message == .lButtonDown)
        case .rButtonDown, .rButtonUp: self = .button(1, message == .rButtonDown)
        case .mButtonDown, .mButtonUp: self = .button(2, message == .mButtonDown)
        case .xButtonDown, .xButtonUp: self = .button(data.wheelDelta == 1 ? 3 : 4, message == .xButtonDown)
        }
    }
}

private struct MousePress {
    let button: Int
    let number: Int64
    let point: CGPoint
    let time: ContinuousClock.Instant
    let count: Int64

    func continues(at position: CGPoint, time now: ContinuousClock.Instant, interval: Duration) -> Bool {
        time.duration(to: now) < interval && hypot(point.x - position.x, point.y - position.y) < 5
    }

    var drag: CGEventType {
        switch button {
        case 0: .leftMouseDragged
        case 1: .rightMouseDragged
        default: .otherMouseDragged
        }
    }

    func event(down: Bool) -> CGEventType {
        switch button {
        case 0: down ? .leftMouseDown : .leftMouseUp
        case 1: down ? .rightMouseDown : .rightMouseUp
        default: down ? .otherMouseDown : .otherMouseUp
        }
    }
}

@MainActor
final class InputInjection {
    private let source = CGEventSource(stateID: .combinedSessionState)
    private let post: (CGEvent) -> Void
    private var downKeys: [WindowsKey: CGKeyCode] = [:]
    private var modifiers = CGEventFlags()
    var mapping = KeyCodeMapper()
    var capsLock = false
    var invertScroll = false
    private var heldButtons: [MousePress] = []
    private var previousClicks: [Int: MousePress] = [:]
    private var eventNumber: Int64 = 0
    private var cursor: NSPanel?
    private var lastPosition: CGPoint?
    var position: CGPoint { lastPosition ?? .pointer }

    func holds(_ button: Int) -> Bool { heldButtons.contains { $0.button == button } }

    init(post: @escaping (CGEvent) -> Void = { $0.postRemote() }) {
        self.post = post
        source?.localEventsSuppressionInterval = 0
    }

    private var flags: CGEventFlags {
        capsLock ? modifiers.union(.maskAlphaShift) : modifiers
    }

    var lockModifiersHeld: Bool {
        [0x5B, 0xA2, 0xA4].allSatisfy { downKeys[WindowsKey(KeyboardData(vkCode: $0))] != nil }
    }

    func key(_ data: KeyboardData) {
        let key = WindowsKey(data)
        if data.isKeyUp {
            release(key)
        } else if let code = downKeys[key] {
            keyboard(key, code, down: true, repeated: true)
        } else if let code = mapping.macKey(key) {
            downKeys[key] = code
            keyboard(key, code, down: true)
        }
    }

    private func release(_ key: WindowsKey) {
        guard let code = downKeys.removeValue(forKey: key) else { return }
        keyboard(key, code, down: false)
    }

    private func keyboard(_ key: WindowsKey, _ code: CGKeyCode, down: Bool, repeated: Bool = false) {
        let modifier = ModifierKey(code)
        let changesFlags = modifier != nil || code == 0x39
        if changesFlags && repeated { return }
        if code == 0x39 && down { capsLock.toggle() }
        if modifier != nil {
            modifiers = downKeys.values.reduce(into: CGEventFlags()) { result, key in
                if let held = ModifierKey(key) { result.formUnion(held.flag.union(held.side)) }
            }
        }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        if changesFlags { event.type = .flagsChanged }
        event.flags = key.isKeypad ? flags.union(.maskNumericPad) : flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
        post(event)
    }

    func perform(_ action: PointerAction, draw: Bool) {
        switch action {
        case .move(let point):
            let press = heldButtons.first
            let current = position
            lastPosition = point
            if let event = mouse(press?.drag ?? .mouseMoved, at: point, press: press) {
                event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x - current.x))
                event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y - current.y))
                post(event)
            }
            if draw {
                drawCursor(at: point)
            } else if let cursor, cursor.isVisible {
                cursor.orderOut(nil)
            }
        case .button(let button, let down):
            if down { beginPress(button) } else { endPress(button) }
        case .scroll(let delta, let horizontal):
            let value = delta / (invertScroll ? -3 : 3)
            guard
                let event = CGEvent(
                    scrollWheelEvent2Source: source, units: .pixel, wheelCount: horizontal ? 2 : 1,
                    wheel1: horizontal ? 0 : value, wheel2: horizontal ? -value : 0, wheel3: 0)
            else { return }
            event.flags = flags
            post(event)
        }
    }

    private func beginPress(_ button: Int) {
        // A second down ends a gesture whose up never arrived. It starts a new click chain.
        if let index = heldButtons.firstIndex(where: { $0.button == button }) {
            send(heldButtons.remove(at: index), down: false)
        }
        let point = position
        let now = ContinuousClock.Instant.now
        let previous = previousClicks.removeValue(forKey: button)
        let count: Int64
        if let previous, previous.continues(at: point, time: now, interval: .seconds(NSEvent.doubleClickInterval))
        {
            count = previous.count + 1
        } else {
            count = 1
        }
        eventNumber += 1
        let press = MousePress(button: button, number: eventNumber, point: point, time: now, count: count)
        heldButtons.append(press)
        send(press, down: true)
    }

    private func endPress(_ button: Int) {
        guard let index = heldButtons.firstIndex(where: { $0.button == button }) else { return }
        let press = heldButtons.remove(at: index)
        previousClicks[button] = press
        send(press, down: false)
    }

    private func send(_ press: MousePress, down: Bool) {
        if let event = mouse(press.event(down: down), at: down ? press.point : position, press: press) {
            post(event)
        }
    }

    private func mouse(_ type: CGEventType, at point: CGPoint, press: MousePress?) -> CGEvent? {
        let button = press?.button ?? 0
        let event = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
            mouseButton: CGMouseButton(rawValue: UInt32(button)) ?? .center)
        event?.flags = flags
        if let press {
            event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            event?.setIntegerValueField(.mouseEventNumber, value: press.number)
            event?.setIntegerValueField(.mouseEventClickState, value: press.count)
        }
        return event
    }

    func reset() {
        for press in heldButtons { send(press, down: false) }
        heldButtons.removeAll()
        previousClicks.removeAll()
        for key in downKeys.keys { release(key) }
        lastPosition = nil
        cursor?.orderOut(nil)
    }

    private func drawCursor(at point: CGPoint) {
        if cursor == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 24, height: 24),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.ignoresMouseEvents = true
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSImageView(image: NSCursor.arrow.image)
            cursor = panel
        }
        guard let cursor else { return }
        cursor.setFrameTopLeftPoint(CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y))
        if !cursor.isVisible { cursor.orderFrontRegardless() }
    }
}
