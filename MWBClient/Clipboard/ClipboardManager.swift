import AppKit
import ScreenCaptureKit

@MainActor
final class ClipboardManager {
    private let board: NSPasteboard
    private var observed: Int
    private var polling: Task<Void, Never>?
    private var publication: Task<Void, Never>?
    private var handoff: Task<Void, Never>?
    private var delivery: Task<Void, Never>?
    private var policy = ClipboardPolicy()
    private let submit: (NodeCommand) -> Void
    private let report: (String) -> Void

    init(
        board: NSPasteboard = .general, submit: @escaping (NodeCommand) -> Void, report: @escaping (String) -> Void
    ) {
        self.board = board
        observed = board.changeCount
        self.submit = submit
        self.report = report
    }

    func start(_ policy: ClipboardPolicy) {
        stop()
        self.policy = policy
        guard policy.enabled else { return }
        observed = board.changeCount
        polling = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                if Task.isCancelled { break }
                publishChanges()
            }
        }
    }

    func stop() {
        polling?.cancel()
        publication?.cancel()
        handoff?.cancel()
        delivery?.cancel()
        polling = nil
        publication = nil
        handoff = nil
        delivery = nil
    }

    // The user can cross an edge before the next pasteboard poll. Keep that switch
    // behind the corresponding copy announcement without blocking the input tap.
    func switched(to target: MachineID) {
        handoff?.cancel()
        handoff = Task {
            if policy.enabled {
                publishChanges()
                await publication?.value
            }
            if !Task.isCancelled { submit(.clipboard(.switched(target))) }
        }
    }

    private func publishChanges() {
        let count = board.changeCount
        guard count != observed else { return }
        observed = count
        publication?.cancel()
        submit(.clipboard(.share(nil)))
        if board.availableType(from: [.fileURL]) != nil {
            let files =
                board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            if policy.files, let files, files.count == 1 { submit(.clipboard(.share(.file(files[0])))) }
            return
        }
        let text = ClipboardText(
            plain: board.string(forType: .string),
            rtf: board.data(forType: .rtf).flatMap { String(data: $0, encoding: .utf8) },
            html: board.string(forType: .html))
        if text.plain != nil || text.rtf != nil || text.html != nil {
            publication = Task {
                do {
                    let data = try await Task.detached { try text.encoded() }.value
                    if !Task.isCancelled && count == board.changeCount { submit(.clipboard(.share(.text(data)))) }
                } catch { report(error.localizedDescription) }
            }
        } else if policy.images, let png = board.data(forType: .png) ?? pngRepresentation() {
            if png.count <= ClipboardCodec.imageLimit {
                submit(.clipboard(.share(.image(png))))
            } else {
                report(WireError.oversized.localizedDescription)
            }
        }
    }

    private func pngRepresentation() -> Data? {
        guard let data = board.data(forType: .tiff) else { return nil }
        return NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }

    func receive(_ content: ClipboardContent, action: ClipboardAction) {
        guard action != .desktop, policy.permits(content.kind) else { return }
        delivery?.cancel()
        switch content {
        case .file(let url):
            write(url as NSURL, announce: false)
        case .image(let data):
            guard NSImage(data: data) != nil else { return }
            let item = NSPasteboardItem()
            item.setData(data, forType: .png)
            write(item)
        case .text(let bytes):
            let before = board.changeCount
            delivery = Task {
                let decoded = await Task.detached { try ClipboardText(compressed: bytes) }.result
                guard !Task.isCancelled, before == board.changeCount else { return }
                switch decoded {
                case .failure(let error): report(error.localizedDescription)
                case .success(let text):
                    let item = NSPasteboardItem()
                    if let plain = text.plain { item.setString(plain, forType: .string) }
                    if let rtf = text.rtf { item.setData(Data(rtf.utf8), forType: .rtf) }
                    if let html = text.html { item.setString(html, forType: .html) }
                    write(item)
                }
            }
        }
    }

    private func write(_ item: NSPasteboardWriting, announce: Bool = true) {
        board.clearContents()
        if !board.writeObjects([item]) {
            report("Unable to write the clipboard")
        } else if announce {
            report("Clipboard received")
        }
        observed = board.changeCount
    }

    func sendScreenshot(to id: MachineID) async {
        guard policy.screenshots && policy.permits(.image) else { return }
        do {
            let sources = try await SCShareableContent.current
            guard let display = sources.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                return
            }
            let config = SCStreamConfiguration()
            config.width = display.width
            config.height = display.height
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
            if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                submit(.clipboard(.capture(data, id)))
            }
        } catch { report(error.localizedDescription) }
    }
}
