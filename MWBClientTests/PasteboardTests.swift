import AppKit
import XCTest

@testable import MWBClient

@MainActor
final class PasteboardTests: XCTestCase {
    func testTiffIsSharedAsPngAndANewerCopyTakesPrecedenceAtHandoff() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 217, pixelsHigh: 143,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        let received = expectation(description: "The destination can use the image")
        let replaced = expectation(description: "Only the most recent copy reaches the other computer")
        var copies: [ClipboardCopy] = []
        let service = ClipboardManager(
            board: board,
            submit: { command in
                switch command {
                case .clipboard(.share(let content?)): copies.append(content)
                case .clipboard(.switched):
                    if copies.count == 1 { received.fulfill() } else { replaced.fulfill() }
                default: break
                }
            }, report: { XCTFail($0) })
        service.start(ClipboardPolicy())
        defer { service.stop() }
        board.clearContents()
        board.setData(tiff, forType: .tiff)
        service.switched(to: .random())
        await fulfillment(of: [received], timeout: 3)
        guard case .image(let bytes) = copies.first else { return XCTFail("Missing image") }
        let png = try XCTUnwrap(NSBitmapImageRep(data: bytes))
        XCTAssertTrue(bytes.starts(with: [137, 80, 78, 71]))
        XCTAssertEqual(png.pixelsWide, bitmap.pixelsWide)
        XCTAssertEqual(png.pixelsHigh, bitmap.pixelsHigh)

        board.clearContents()
        board.setData(tiff, forType: .tiff)
        service.switched(to: .random())
        board.clearContents()
        board.setString("replacement", forType: .string)
        await fulfillment(of: [replaced], timeout: 3)
        XCTAssertEqual(copies.count, 2)
        guard case .text(let data) = copies.last else { return XCTFail("Stale image won the handoff") }
        XCTAssertEqual(try ClipboardText(compressed: data).plain, "replacement")
    }

    func testAFileDropPreservesTheClipboardAndACopyCanBePastedWithoutSendingItBack() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + " 资料.txt")
        try Data("received".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        board.setString("local selection", forType: .string)
        let switched = expectation(description: "Switched after the file arrived")
        let service = ClipboardManager(
            board: board,
            submit: { command in
                if case .clipboard(.share(.file)) = command { XCTFail("Echoed the received file") }
                if case .clipboard(.switched) = command { switched.fulfill() }
            }, report: { _ in })
        service.start(ClipboardPolicy())
        defer { service.stop() }
        service.receive(.file(file), action: .desktop)
        XCTAssertEqual(board.string(forType: .string), "local selection")
        service.receive(.file(file), action: .paste)
        service.switched(to: .random())
        await fulfillment(of: [switched], timeout: 3)
        let pasted =
            board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(pasted, [file])
    }

    func testImmediateSwitchPublishesOnlyTheNewCopyAndDoesNotEchoIt() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("before connection", forType: .string)
        let target = MachineID.random()
        var sent: [Data] = []
        let handoff = expectation(description: "The new text is available at the destination")
        let written = expectation(description: "Remote text was placed on the pasteboard")
        let nextHandoff = expectation(description: "Return without sharing the remote copy again")
        var switches = 0
        let service = ClipboardManager(
            board: board,
            submit: { command in
                switch command {
                case .clipboard(.share(.text(let data))): sent.append(data)
                case .clipboard(.switched):
                    switches += 1
                    if switches == 1 { handoff.fulfill() } else { nextHandoff.fulfill() }
                default: break
                }
            }, report: { _ in written.fulfill() })
        service.start(ClipboardPolicy())
        defer { service.stop() }
        board.clearContents()
        board.setString("新的复制 🌍", forType: .string)
        service.switched(to: target)
        await fulfillment(of: [handoff], timeout: 3)
        XCTAssertEqual(try ClipboardText(compressed: XCTUnwrap(sent.first)).plain, "新的复制 🌍")

        service.receive(
            .text(try ClipboardText(plain: "from PC", html: "<b>from PC</b>").encoded()), action: .paste)
        await fulfillment(of: [written], timeout: 3)
        XCTAssertEqual(board.string(forType: .string), "from PC")
        XCTAssertEqual(board.string(forType: .html), "<b>from PC</b>")
        service.switched(to: target)
        await fulfillment(of: [nextHandoff], timeout: 3)
        XCTAssertEqual(sent.count, 1)
    }
}
