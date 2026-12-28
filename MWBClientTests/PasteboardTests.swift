import AppKit
import XCTest

@testable import MWBClient

@MainActor
final class PasteboardTests: XCTestCase {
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
