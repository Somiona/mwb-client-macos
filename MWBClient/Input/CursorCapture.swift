import AppKit

@MainActor
protocol CursorControl: AnyObject {
    var position: CGPoint { get }
    var positionLock: CursorLock { get }
    func capture(at point: CGPoint, hide: Bool, nativeDrag: Bool)
    func enterPanel()
    func release(at point: CGPoint)
    func park(at point: CGPoint)
}

@MainActor
final class CursorCapture: CursorControl {
    var position: CGPoint { .pointer }
    let positionLock = CursorLock()
    private let panel = CursorPanel(view: CursorView(), acceptsFocus: true)
    private lazy var focus = CursorFocus(panel: panel)
    private var parkedAt: CGPoint?
    private var detached = false
    private var systemHidden = false

    init() {
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(becameActive), name: NSApplication.didBecomeActiveNotification, object: NSApp)
        center.addObserver(
            self, selector: #selector(resigning), name: NSApplication.willResignActiveNotification, object: NSApp)
    }

    func capture(at point: CGPoint, hide: Bool, nativeDrag: Bool) {
        parkedAt = point
        if hide {
            panel.park(at: point, hide: true)
            CursorView.invisible.set()
        } else {
            releaseSystemCursor()
            focus.end()
            showCursor()
        }
        // Finder owns the native drag until mouse-up. Defer only hover and
        // focus changes. If we're already active, use the usual Quartz lock.
        if hide && !nativeDrag { enterPanel() } else { acquireSystemCursor() }
    }

    @objc private func becameActive() {
        focus.becameActive()
        acquireSystemCursor()
    }

    @objc private func resigning() {
        focus.resigned()
        releaseSystemCursor()
        if let point = parkedAt { positionLock.setDetached(false, at: point) }
    }

    private func acquireSystemCursor() {
        guard let point = parkedAt, NSApp.isActive else { return }
        if !detached { detached = CGAssociateMouseAndMouseCursorPosition(0) == .success }
        positionLock.setDetached(detached, at: point)
        guard panel.view.hidesPointer else { return }
        CursorView.invisible.set()
        if !systemHidden { systemHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success }
    }

    private func releaseSystemCursor() {
        if detached {
            CGAssociateMouseAndMouseCursorPosition(1)
            detached = false
        }
        if systemHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            systemHidden = false
        }
    }

    // A warp alone never sends mouseEntered. Hand hover to our panel once,
    // below the HID tap, after any native drag has given up the cursor.
    func enterPanel() {
        guard let point = parkedAt, panel.view.hidesPointer else { return }
        acquireSystemCursor()
        hover(at: point)
        focus.begin()
    }

    private func hover(at point: CGPoint) {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        source.localEventsSuppressionInterval = 0
        let hover = CGEvent(
            mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        hover?.setIntegerValueField(.eventSourceUserData, value: InputCapture.injectionTag)
        hover?.post(tap: .cgSessionEventTap)
    }

    func park(at point: CGPoint) {
        positionLock.place(at: point)
    }

    func release(at point: CGPoint) {
        guard positionLock.place(at: point) else { return }
        parkedAt = nil
        releaseSystemCursor()
        focus.end()
        showCursor()
        hover(at: point)
    }

    private func showCursor() {
        if panel.view.hidesPointer {
            panel.dismiss()
            NSCursor.arrow.set()
        }
    }
}

// Only the parking surface may accept focus. The drop destination must leave
// the native drag session with Finder until it has received the mouse-up.
@MainActor
final class CursorPanel: NSPanel {
    let view: CursorView
    private let side: CGFloat
    private let acceptsFocus: Bool
    private var dismissal: Task<Void, Never>?
    override var canBecomeKey: Bool { acceptsFocus }
    override var canBecomeMain: Bool { acceptsFocus }

    init(
        view: CursorView, side: CGFloat = 96, level: NSWindow.Level = .popUpMenu,
        acceptsFocus: Bool = false
    ) {
        self.view = view
        self.side = side
        self.acceptsFocus = acceptsFocus
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: side, height: side),
            styleMask: acceptsFocus ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        hasShadow = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .black.withAlphaComponent(0.01)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        self.level = level
        contentView = view
        if acceptsFocus {
            NotificationCenter.default.addObserver(
                self, selector: #selector(didResign), name: NSApplication.didResignActiveNotification, object: NSApp)
        }
    }

    func park(at point: CGPoint, hide: Bool) {
        // After inspection the same destination must accept Finder's up,
        // but only the small square around the parked pointer should remain.
        park(in: CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side), hide: hide)
    }

    func park(in rect: CGRect, hide: Bool) {
        dismissal?.cancel()
        dismissal = nil
        ignoresMouseEvents = false
        view.hidesPointer = hide
        let origin = CGPoint(x: rect.minX, y: CGDisplayBounds(CGMainDisplayID()).height - rect.maxY)
        if frame.size == rect.size {
            setFrameOrigin(origin)
        } else {
            setFrame(CGRect(origin: origin, size: rect.size), display: true, animate: false)
        }
        orderFrontRegardless()
    }

    func dismiss() {
        view.hidesPointer = false
        ignoresMouseEvents = true
        guard NSApp.isActive, isKeyWindow else { return orderOut(nil) }
        // Ordering out the key panel while we still own foreground can bring
        // Settings forward. Wait for deactivation, bounded if the owner quit.
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { self?.orderOut(nil) }
        }
    }

    @objc private func didResign() {
        guard dismissal != nil else { return }
        dismissal?.cancel()
        dismissal = nil
        orderOut(nil)
    }
}

class CursorView: NSView {
    fileprivate static let invisible = NSCursor(
        image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill(using: .copy)
            return true
        }, hotSpot: .zero)

    var hidesPointer = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    override func resetCursorRects() {
        if hidesPointer { addCursorRect(bounds, cursor: Self.invisible) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .cursorUpdate, .enabledDuringMouseDrag],
                owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        if hidesPointer && window?.isVisible == true { Self.invisible.set() }
    }

    override func cursorUpdate(with event: NSEvent) {
        if hidesPointer && window?.isVisible == true { Self.invisible.set() }
        else { super.cursorUpdate(with: event) }
    }
}
