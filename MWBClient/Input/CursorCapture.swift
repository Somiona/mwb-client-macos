import AppKit

@MainActor
final class CursorCapture {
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

        CGWarpMouseCursorPosition(point)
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
        guard let hiddenAt, let source = CGEventSource(stateID: .privateState) else { return }
        source.localEventsSuppressionInterval = 0
        let hover = CGEvent(
            mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: hiddenAt, mouseButton: .left)
        hover?.setIntegerValueField(.eventSourceUserData, value: InputCapture.injectionTag)
        hover?.post(tap: .cgSessionEventTap)
    }

    func release(at point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        if detached {
            CGAssociateMouseAndMouseCursorPosition(1)
            detached = false
        }
        showCursor()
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
                options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .enabledDuringMouseDrag],
                owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        if hidesPointer && window?.isVisible == true { Self.invisible.set() }
    }
}
