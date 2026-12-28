import AppKit
import SwiftUI

struct DraggableFile: NSViewRepresentable {
    let url: URL
    let remove: () -> Void
    let dragging: (Bool) -> Void

    func makeNSView(context: Context) -> FileView { FileView(self) }
    func updateNSView(_ view: FileView, context: Context) { view.row = self }

    final class FileView: NSView, NSDraggingSource {
        var row: DraggableFile
        private var down: NSEvent?

        init(_ row: DraggableFile) {
            self.row = row
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                openFile()
            } else {
                down = event
            }
        }

        override func mouseUp(with event: NSEvent) { down = nil }

        override func mouseDragged(with event: NSEvent) {
            guard let down else { return }
            let start = down.locationInWindow
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
            self.down = nil
            guard fileExists() else { return }
            let item = NSDraggingItem(pasteboardWriter: row.url as NSURL)
            let location = convert(start, from: nil)
            let frame = NSRect(x: location.x - 18, y: location.y - 18, width: 36, height: 36)
            item.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(forFile: row.url.path))
            row.dragging(true)
            beginDraggingSession(with: [item], event: down, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
            -> NSDragOperation
        {
            .copy
        }

        func draggingSession(
            _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
        ) {
            row.dragging(false)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard fileExists() else { return nil }
            let menu = NSMenu()
            func add(_ title: String, _ action: Selector) {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            add("Open", #selector(openFile))
            add("Show in Finder", #selector(reveal))
            add("Copy", #selector(copyFile))
            menu.addItem(.separator())
            add("Remove from Tray", #selector(remove))
            return menu
        }

        private func fileExists() -> Bool {
            if FileManager.default.fileExists(atPath: row.url.path) { return true }
            row.remove()
            NSSound.beep()
            return false
        }

        @objc private func openFile() {
            if fileExists() { NSWorkspace.shared.open(row.url) }
        }

        @objc private func reveal() {
            if fileExists() { NSWorkspace.shared.activateFileViewerSelecting([row.url]) }
        }

        @objc private func copyFile() {
            guard fileExists() else { return }
            let board = NSPasteboard.general
            board.clearContents()
            board.writeObjects([row.url as NSURL])
        }

        @objc private func remove() { row.remove() }
    }
}
