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

@MainActor
final class InputInjection {
    private let post: (CGEvent) -> Void
    private var downKeys: [WindowsKey: CGKeyCode] = [:]
    private var modifiers = CGEventFlags()
    var mapping = KeyCodeMapper()
    var capsLock = false
    private var buttons = Set<Int>()
    private var lastClick: (Int, CGPoint, Date, Int)?
    private var cursor: NSPanel?
    private var lastPosition: CGPoint?
    var position: CGPoint { lastPosition ?? .pointer }

    init(post: @escaping (CGEvent) -> Void = { $0.postRemote() }) {
        self.post = post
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
            keyboard(code, down: true, repeated: true)
        } else if let code = mapping.macKey(key) {
            downKeys[key] = code
            keyboard(code, down: true)
        }
    }

    private func release(_ key: WindowsKey) {
        guard let code = downKeys.removeValue(forKey: key) else { return }
        keyboard(code, down: false)
    }

    private func keyboard(_ code: CGKeyCode, down: Bool, repeated: Bool = false) {
        let modifier = ModifierKey(code)
        let changesFlags = modifier != nil || code == 0x39
        if changesFlags && repeated { return }
        if code == 0x39 && down { capsLock.toggle() }
        if modifier != nil {
            modifiers = downKeys.values.reduce(into: CGEventFlags()) { result, key in
                if let held = ModifierKey(key) { result.formUnion(held.flag.union(held.side)) }
            }
        }
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        if changesFlags { event.type = .flagsChanged }
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
        post(event)
    }

    func perform(_ action: PointerAction, draw: Bool) {
        switch action {
        case .move(let point):
            let button = buttons.min()
            let type: CGEventType =
                switch button {
                case 0: .leftMouseDragged
                case 1: .rightMouseDragged
                case nil: .mouseMoved
                default: .otherMouseDragged
                }
            let current = position
            lastPosition = point
            let event = mouse(type, button ?? 0, point)
            event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x - current.x))
            event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y - current.y))
            if let event { post(event) }
            if draw { drawCursor(at: point) } else { cursor?.orderOut(nil) }
        case .button(let number, let down):
            if down { buttons.insert(number) } else { buttons.remove(number) }
            let type: CGEventType =
                switch number {
                case 0: down ? .leftMouseDown : .leftMouseUp
                case 1: down ? .rightMouseDown : .rightMouseUp
                default: down ? .otherMouseDown : .otherMouseUp
                }
            let point = position
            if down {
                let now = Date()
                let count =
                    lastClick.map { previous in
                        previous.0 == number && now.timeIntervalSince(previous.2) < NSEvent.doubleClickInterval
                            && hypot(previous.1.x - point.x, previous.1.y - point.y) < 5 ? previous.3 + 1 : 1
                    } ?? 1
                lastClick = (number, point, now, count)
            }
            let event = mouse(type, number, point)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick?.3 ?? 1))
            if let event { post(event) }
        case .scroll(let delta, let horizontal):
            let value = delta / 3
            let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: horizontal ? 2 : 1,
                wheel1: horizontal ? 0 : value, wheel2: horizontal ? -value : 0, wheel3: 0)
            event?.flags = flags
            if let event { post(event) }
        }
    }

    private func mouse(_ type: CGEventType, _ button: Int, _ point: CGPoint) -> CGEvent? {
        let event = CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
            mouseButton: CGMouseButton(rawValue: UInt32(button)) ?? .center)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        return event
    }

    func reset() {
        for key in downKeys.keys { release(key) }
        for button in buttons { perform(.button(button, false), draw: false) }
        lastClick = nil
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
        cursor?.setFrameTopLeftPoint(CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y))
        cursor?.orderFrontRegardless()
    }
}
