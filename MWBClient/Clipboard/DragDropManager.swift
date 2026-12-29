import AppKit

@MainActor
final class DragDropManager {
    private let submit: (NodeCommand) -> Void
    private var captureTarget: MachineID?
    private var incomingPress = false
    private var offeredFile = false
    private var validation: Task<Void, Never>?
    private var file: URL?
    private var provider: MachineID?
    private var dropping: MachineID?
    var acceptingDrop: Bool { dropping != nil }
    private var afterInspection: (() -> Void)?
    private var decide: ((FileOffer?) -> Bool)?
    private var cleanup: Task<Void, Never>?
    var onDropVisibilityChanged: ((Bool) -> Void)?
    private let panel: CursorPanel

    init(submit: @escaping (NodeCommand) -> Void, onNativeDrop: @escaping () -> Void) {
        self.submit = submit
        let dropView = FileDropView()
        panel = CursorPanel(
            view: dropView, side: Desktop.fileDropSide,
            level: NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1))
        dropView.registerForDraggedTypes([.fileURL])
        dropView.accept = { [weak self] url in self?.capture(url) ?? false }
        dropView.dropped = onNativeDrop
    }

    private lazy var indicator: NSPanel = {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 32, height: 32), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = NSImageView(
            image: NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: "Drop on Desktop")!)
        return panel
    }()

    func press(incoming: Bool = false) {
        cancel()
        incomingPress = incoming
    }

    func inspect(for target: MachineID, in frame: CGRect? = nil, decide: ((FileOffer?) -> Bool)? = nil) {
        if dropping != nil {
            hideDrop()
            submit(.send(MWBPacket(.clipboardDragDropOperation, to: target)))
            return
        }
        guard incomingPress || decide != nil else { return }
        if captureTarget != nil { stopCapture() }
        captureTarget = target
        self.decide = decide
        if let frame {
            panel.park(in: frame, hide: false)
        } else {
            // ExplorerDragDrop can arrive away from a local screen edge.
            panel.park(at: .pointer, hide: false)
        }
        cleanup = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { stopCapture() }
        }
    }

    func park(at point: CGPoint, hide: Bool) -> Bool {
        guard file != nil else { return false }
        panel.park(at: point, hide: hide)
        return true
    }

    private func capture(_ url: URL) -> Bool {
        if let file { return file == url }
        guard let target = captureTarget else { return false }
        file = url
        validation = Task {
            // Validate and open once. Hand off the same file even if it is
            // renamed while the drag is in progress.
            let result = await Task.detached(priority: .userInitiated) {
                try FileOffer(url)
            }.result
            guard !Task.isCancelled else { return }
            guard case .success(let offer) = result else {
                stopCapture()
                return
            }
            if let decide {
                self.decide = nil
                guard decide(offer) else {
                    stopCapture()
                    return
                }
            } else {
                offeredFile = true
                submit(.clipboard(.drag(offer, target)))
            }
            endInspection()
        }
        return true
    }

    // A third machine can redirect a drop. The original broadcast identifies
    // the file owner, while the directed operation identifies the destination.
    func offer(from id: MachineID) { provider = id }

    func beginDrop(from id: MachineID) {
        dropping = provider ?? id
        onDropVisibilityChanged?(true)
        moveIndicator(to: .pointer)
    }

    func leaveScreen(_ release: @escaping () -> Void) {
        hideDrop()
        if captureTarget == nil { release() } else { afterInspection = release }
    }

    func moveIndicator(to point: CGPoint) {
        guard dropping != nil else { return }
        indicator.setFrameTopLeftPoint(
            CGPoint(x: point.x + 12, y: CGDisplayBounds(CGMainDisplayID()).height - point.y))
        if !indicator.isVisible { indicator.orderFrontRegardless() }
    }

    func hideDrop() {
        if dropping != nil {
            indicator.orderOut(nil)
            onDropVisibilityChanged?(false)
        }
        dropping = nil
    }

    func release() {
        if let dropping { submit(.clipboard(.drop(dropping))) }
        if offeredFile { submit(.clipboard(.released)) }
        clearDrag()
    }

    func cancel() {
        if offeredFile { submit(.clipboard(.cancelDrag)) }
        reset()
    }

    private func stopCapture() {
        if captureTarget != nil {
            panel.orderOut(nil)
            file = nil
        }
        endInspection()
    }

    private func endInspection() {
        validation?.cancel()
        validation = nil
        cleanup?.cancel()
        cleanup = nil
        captureTarget = nil
        _ = decide?(nil)
        decide = nil
        let release = afterInspection
        afterInspection = nil
        release?()
    }

    func reset() {
        if file != nil { panel.orderOut(nil) }
        clearDrag()
    }

    private func clearDrag() {
        stopCapture()
        hideDrop()
        incomingPress = false
        file = nil
        provider = nil
        offeredFile = false
    }
}

@MainActor
private final class FileDropView: CursorView {
    var accept: ((URL) -> Bool)?
    var dropped: (() -> Void)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        let files =
            sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let files, files.count == 1, accept?(files[0]) == true else { return [] }
        return .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // The file was already offered on entry. Copy keeps the original in Finder.
        window?.orderOut(nil)
        if hidesPointer { dropped?() }
        return true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) { window?.orderOut(nil) }
}
