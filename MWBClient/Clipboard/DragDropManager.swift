import AppKit

@MainActor
final class DragDropManager {
    private let submit: (NodeCommand) -> Void
    private var captureTarget: MachineID?
    private var source: MachineID?
    private var destination: MachineID?
    private var file: URL?
    private var provider: MachineID?
    private var dropping: MachineID?
    private var afterInspection: (() -> Void)?
    private var cleanup: Task<Void, Never>?

    init(submit: @escaping (NodeCommand) -> Void) {
        self.submit = submit
    }

    private lazy var panel: NSPanel = {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .black.withAlphaComponent(0.01)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let dropView = FileDropView()
        dropView.registerForDraggedTypes([.fileURL])
        dropView.accept = { [weak self] url in self?.capture(url) ?? false }
        panel.contentView = dropView
        return panel
    }()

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

    func press(on machine: MachineID) {
        cancel()
        source = machine
    }

    func crossing(to target: MachineID, local: MachineID) {
        guard let source else { return }
        if target == source {
            stopCapture()
            if file != nil { panel.orderOut(nil) }
            submit(.clipboard(.cancelDrag))
            hideDrop()
            destination = nil
        } else if source == local {
            inspect(for: target)
        } else if let provider {
            if let destination, destination != local {
                submit(.send(MWBPacket(.clipboardDragDropEnd, to: destination)))
            }
            hideDrop()
            if target == local {
                beginDrop(from: provider)
            } else {
                submit(.send(MWBPacket(.clipboardDragDropOperation, to: target)))
            }
            destination = target
        } else {
            submit(.send(MWBPacket(.explorerDragDrop, from: target, to: source)))
            destination = target
        }
    }

    func inspect(for target: MachineID) {
        if dropping != nil {
            hideDrop()
            submit(.send(MWBPacket(.clipboardDragDropOperation, to: target)))
            return
        }
        guard source != nil else { return }
        if destination != nil { submit(.clipboard(.cancelDrag)) }
        destination = target
        if let file {
            placePanel()
            submit(.clipboard(.drag(file, target)))
            return
        }
        captureTarget = target
        placePanel()
        cleanup?.cancel()
        cleanup = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { stopCapture() }
        }
    }

    private func placePanel() {
        let p = NSEvent.mouseLocation
        panel.setFrame(NSRect(x: p.x - 32, y: p.y - 32, width: 64, height: 64), display: true)
        panel.orderFrontRegardless()
    }

    private func capture(_ url: URL) -> Bool {
        if file == url { return true }
        guard let target = captureTarget else { return false }
        file = url
        submit(.clipboard(.drag(url, target)))
        // Keep the panel under the pointer until Finder has finished the drag.
        endInspection()
        return true
    }

    // A third machine can redirect a drop. The original broadcast identifies
    // the file owner, while the directed operation identifies the destination.
    func offer(from id: MachineID) { provider = id }

    func beginDrop(from id: MachineID) {
        dropping = provider ?? id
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
        indicator.orderFrontRegardless()
    }

    func hideDrop() {
        if dropping != nil { indicator.orderOut(nil) }
        dropping = nil
    }

    func release() {
        if let dropping { submit(.clipboard(.drop(dropping))) }
        if destination != nil { submit(.clipboard(.released)) }
        clearDrag()
    }

    func cancel() {
        if destination != nil { submit(.clipboard(.cancelDrag)) }
        reset()
    }

    private func stopCapture() {
        if captureTarget != nil { panel.orderOut(nil) }
        endInspection()
    }

    private func endInspection() {
        cleanup?.cancel()
        cleanup = nil
        captureTarget = nil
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
        source = nil
        file = nil
        provider = nil
        destination = nil
    }
}

@MainActor
private final class FileDropView: NSView {
    var accept: ((URL) -> Bool)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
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
        return true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) { window?.orderOut(nil) }
}
