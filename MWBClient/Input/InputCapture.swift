import AppKit

enum InputDisposition: Equatable {
    case pass
    case consume
    case moveLocally
    case finishDrag(at: CGPoint)
}

enum CapturedInput: Sendable {
    case interrupted
    case key(CGEventType, UInt16, CGEventFlags, repeatKey: Bool = false)
    case mouse(PointerSample)

    init(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            self = .key(
                type, UInt16(event.getIntegerValueField(.keyboardEventKeycode)), event.flags,
                repeatKey: type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        default:
            self = .mouse(PointerSample(type, event))
        }
    }
}

struct PointerSample: Sendable {
    let type: CGEventType
    let position: CGPoint
    private(set) var delta = CGPoint.zero
    private(set) var deviceDelta = CGPoint.zero
    let flags: CGEventFlags
    let message: WMMouseMessage
    let wheel: Int32

    var button: (key: PointerButton, down: Bool)? {
        switch message {
        case .lButtonDown, .lButtonUp: (.left, message == .lButtonDown)
        case .rButtonDown, .rButtonUp: (.right, message == .rButtonDown)
        case .mButtonDown, .mButtonUp: (.middle, message == .mButtonDown)
        case .xButtonDown, .xButtonUp: (wheel == 1 ? .back : .forward, message == .xButtonDown)
        default: nil
        }
    }

    var draggedButton: PointerButton? {
        switch type {
        case .leftMouseDragged: .left
        case .rightMouseDragged: .right
        case .otherMouseDragged: otherButton
        default: nil
        }
    }

    private var otherButton: PointerButton = .middle

    init(_ type: CGEventType, _ event: CGEvent) {
        self.type = type
        position = event.location
        flags = event.flags
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if type == .otherMouseDragged {
                let number = event.getIntegerValueField(.mouseEventButtonNumber)
                otherButton = number == 2 ? .middle : (number == 3 ? .back : .forward)
            }
            delta = CGPoint(
                x: Int(event.getIntegerValueField(.mouseEventDeltaX)),
                y: Int(event.getIntegerValueField(.mouseEventDeltaY)))
            // The next cursor delta can include a warp to the parking point.
            // The device fields contain only the movement made by the user.
            deviceDelta = CGPoint(
                x: Int(event.getIntegerValueField(.eventUnacceleratedPointerMovementX)),
                y: Int(event.getIntegerValueField(.eventUnacceleratedPointerMovementY)))
            message = .mouseMove
            wheel = 0
            return
        case .leftMouseDown: message = .lButtonDown
        case .leftMouseUp: message = .lButtonUp
        case .rightMouseDown: message = .rButtonDown
        case .rightMouseUp: message = .rButtonUp
        case .otherMouseDown, .otherMouseUp:
            let down = type == .otherMouseDown
            let number = event.getIntegerValueField(.mouseEventButtonNumber)
            if number == 2 {
                message = down ? .mButtonDown : .mButtonUp
            } else {
                message = down ? .xButtonDown : .xButtonUp
                wheel = number == 3 ? 1 : 2
                return
            }
        case .scrollWheel:
            let vertical = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let horizontal = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
            let sideways = abs(horizontal) > abs(vertical)
            message = sideways ? .mouseHWheel : .mouseWheel
            wheel = Int32(clamping: (sideways ? -horizontal : vertical) * 120)
            return
        default: preconditionFailure("Unsupported pointer event")
        }
        wheel = 0
    }
}

enum PointerButton: CaseIterable, Sendable {
    case left, right, middle, back, forward

    var release: WMMouseMessage {
        switch self {
        case .left: .lButtonUp
        case .right: .rButtonUp
        case .middle: .mButtonUp
        case .back, .forward: .xButtonUp
        }
    }

    var wheel: Int32 { self == .back ? 1 : (self == .forward ? 2 : 0) }
}

@MainActor
final class InputCapture {
    nonisolated static let injectionTag: Int64 = 0x4D57_4201
    typealias Handler = @Sendable (CapturedInput) -> InputDisposition

    private let handler: Handler
    private var worker: TapWorker?

    init(handler: @escaping Handler) { self.handler = handler }

    static func hasAccessibilityPermission() -> Bool { AXIsProcessTrusted() }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func start() -> Bool {
        if worker != nil { return true }
        let worker = TapWorker(handler)
        guard worker.start() else { return false }
        self.worker = worker
        return true
    }

    func stop() {
        worker?.stop()
        worker = nil
    }
}

// The tap and callback are confined to this run loop. Only start and stop
// synchronize with the owner. A callback never waits for the main run loop.
private final class TapWorker: @unchecked Sendable {
    let handler: InputCapture.Handler
    private let ready = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private var loop: CFRunLoop?
    private var tap: CFMachPort?

    init(_ handler: @escaping InputCapture.Handler) { self.handler = handler }

    func start() -> Bool {
        let thread = Thread { self.run() }
        thread.name = "MWB input"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return loop != nil
    }

    func stop() {
        if let loop { CFRunLoopStop(loop) }
        finished.wait()
    }

    private func run() {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        guard
            let tap = CGEvent.tapCreate(
                tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, context in
                    let worker = Unmanaged<TapWorker>.fromOpaque(context!).takeUnretainedValue()
                    return worker.process(type, event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            ready.signal()
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let loop = CFRunLoopGetCurrent()!
        self.loop = loop
        CFRunLoopAddSource(loop, source, .defaultMode)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { self.ready.signal() }
        CFRunLoopRun()
        CFRunLoopRemoveSource(loop, source, .defaultMode)
        CFMachPortInvalidate(tap)
        finished.signal()
    }

    private func process(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            _ = handler(.interrupted)
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return nil
        }
        if event.getIntegerValueField(.eventSourceUserData) == InputCapture.injectionTag {
            return .passUnretained(event)
        }
        switch handler(CapturedInput(type, event)) {
        case .consume: return nil
        case .pass: break
        case .moveLocally: event.type = .mouseMoved
        case .finishDrag(let point): event.location = point
        }
        return .passUnretained(event)
    }
}

extension CGEvent {
    @MainActor func postRemote() {
        setIntegerValueField(.eventSourceUserData, value: InputCapture.injectionTag)
        post(tap: .cghidEventTap)
    }
}
