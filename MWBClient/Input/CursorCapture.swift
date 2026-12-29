import AppKit

@MainActor
protocol CursorControl: AnyObject {
    var position: CGPoint { get }
    func capture(at point: CGPoint, hide: Bool, nativeDrag: Bool)
    func maintain(at point: CGPoint)
    func enterPanel()
    func release(at point: CGPoint)
    func park(at point: CGPoint)
}

@MainActor
final class CursorCapture: CursorControl {
    var position: CGPoint { .pointer }
    private let panel = CursorPanel(view: CursorView())
    private var hiddenAt: CGPoint?
    private var detached = false
    private var systemHidden = false

    func capture(at point: CGPoint, hide: Bool, nativeDrag: Bool) {
        if hide {
            hiddenAt = point
            panel.park(at: point, hide: true)
        } else {
            showCursor()
        }

        park(at: point)
        if NSApp.isActive && !detached {
            detached = CGAssociateMouseAndMouseCursorPosition(0) == .success
        }
        if hide {
            CursorView.invisible.set()
            if !systemHidden { systemHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success }
            if !nativeDrag { enterPanel() }
        }
    }

    // A warp alone never sends mouseEntered. Hand hover to our panel once,
    // below the HID tap, after any native drag has given up the cursor.
    func enterPanel() {
        if let hiddenAt { hover(at: hiddenAt) }
    }

    private func hover(at point: CGPoint) {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        source.localEventsSuppressionInterval = 0
        let hover = CGEvent(
            mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        hover?.setIntegerValueField(.eventSourceUserData, value: InputCapture.injectionTag)
        hover?.post(tap: .cgSessionEventTap)
    }

    func maintain(at point: CGPoint) {
        // Tap events describe proposed cursor locations, even when consumed.
        // Only correct actual drift instead of warping on every input report.
        guard !detached, position.distance(to: point) > 2 else { return }
        park(at: point)
        if hiddenAt != nil { CursorView.invisible.set() }
    }

    func park(at point: CGPoint) {
        CGWarpMouseCursorPosition(point)
    }

    func release(at point: CGPoint) {
        park(at: point)
        if detached {
            CGAssociateMouseAndMouseCursorPosition(1)
            detached = false
        }
        showCursor()
        hover(at: point)
    }

    private func showCursor() {
        if hiddenAt != nil {
            hiddenAt = nil
            panel.view.hidesPointer = false
            panel.orderOut(nil)
            NSCursor.arrow.set()
        }
        if systemHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            systemHidden = false
        }
    }
}

// Both the parking surface and the native drop destination must own the
// cursor without activating the app or taking keyboard focus.
@MainActor
final class CursorPanel: NSPanel {
    let view: CursorView

    init(view: CursorView, side: CGFloat = 96, level: NSWindow.Level = .popUpMenu) {
        self.view = view
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: side, height: side),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hasShadow = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .black.withAlphaComponent(0.01)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        self.level = level
        contentView = view
    }

    func park(at point: CGPoint, hide: Bool) {
        view.hidesPointer = hide
        setFrameOrigin(
            CGPoint(
                x: point.x - frame.width / 2,
                y: CGDisplayBounds(CGMainDisplayID()).height - point.y - frame.height / 2))
        orderFrontRegardless()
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
