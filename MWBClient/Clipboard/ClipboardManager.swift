import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
final class ClipboardManager {
    private let board: NSPasteboard
    private var observed: Int
    private var polling: Task<Void, Never>?
    private var publication: Task<Void, Never>?
    private var pendingSwitch: MachineID?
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
                let count = board.changeCount
                if count != observed { publishChanges(count) }
            }
        }
    }

    func stop() {
        polling?.cancel()
        publication?.cancel()
        delivery?.cancel()
        polling = nil
        publication = nil
        pendingSwitch = nil
        delivery = nil
    }

    // The user can cross an edge before the next pasteboard poll. Keep that switch
    // behind the corresponding copy announcement without blocking the input tap.
    func switched(to target: MachineID) {
        pendingSwitch = target
        let count = policy.enabled ? board.changeCount : observed
        if count != observed {
            publishChanges(count)
        } else if publication == nil {
            finishSwitch()
        }
    }

    private func finishSwitch() {
        guard let target = pendingSwitch else { return }
        pendingSwitch = nil
        submit(.clipboard(.switched(target)))
    }

    private func publishChanges(_ count: Int) {
        observed = count
        publication?.cancel()
        publication = nil
        defer { if publication == nil { finishSwitch() } }
        submit(.clipboard(.share(nil)))
        if board.availableType(from: [.fileURL]) != nil {
            // A filename or icon can accompany the URL even outside Finder.
            guard policy.files,
                let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                    as? [URL],
                files.count == 1
            else { return }
            publish(count) { .file(try FileOffer(files[0])) }
            return
        }
        if board.availableType(from: [.string, .rtf, .html]) != nil {
            let plain = board.string(forType: .string)
            let rtf = board.data(forType: .rtf)
            let html = board.string(forType: .html)
            publish(count) {
                let text = ClipboardText(
                    plain: plain, rtf: rtf.flatMap { String(data: $0, encoding: .utf8) },
                    html: html)
                return .text(try text.encoded())
            }
        } else if policy.images, let type = board.availableType(from: [.png, .tiff]),
            let data = board.data(forType: type)
        {
            let tiff = type == .tiff
            publish(count) {
                let png = tiff ? try Self.pngRepresentation(data) : data
                guard png.count <= ClipboardCodec.imageLimit else { throw WireError.oversized }
                return .image(png)
            }
        }
    }

    private func publish(_ count: Int, encode: @escaping @Sendable () throws -> ClipboardCopy) {
        publication = Task {
            let result = await Task.detached(priority: .utility, operation: encode).result
            guard !Task.isCancelled else { return }
            publication = nil
            let latest = board.changeCount
            guard count == latest else {
                publishChanges(latest)
                return
            }
            switch result {
            case .success(let content): submit(.clipboard(.share(content)))
            case .failure(let error): report(error.localizedDescription)
            }
            finishSwitch()
        }
    }

    private nonisolated static func pngRepresentation(_ data: Data) throws -> Data {
        let bytes = NSMutableData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
        else { throw WireError.invalidTransfer }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        guard CGImageDestinationFinalize(destination) else { throw WireError.invalidTransfer }
        return bytes as Data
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
        publication?.cancel()
        publication = nil
        board.clearContents()
        if !board.writeObjects([item]) {
            report("Unable to write the clipboard")
        } else if announce {
            report("Clipboard received")
        }
        observed = board.changeCount
        finishSwitch()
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
            let data = await Task.detached(priority: .utility) {
                NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            }.value
            if let data {
                submit(.clipboard(.capture(data, id)))
            }
        } catch { report(error.localizedDescription) }
    }
}
