import Compression
import Foundation

struct ClipboardPolicy: Sendable, Equatable, Codable {
    var enabled = true
    var images = true
    var files = true
    var screenshots = false

    func permits(_ kind: ContentKind) -> Bool {
        enabled && (kind == .text || (kind == .image && images) || (kind == .file && files))
    }
}

enum ContentKind: Sendable { case text, image, file }
enum ClipboardAction: UInt32, Sendable { case paste, desktop, capture }

struct ClipboardText: Equatable, Sendable {
    var plain: String?
    var rtf: String?
    var html: String?

    init(plain: String? = nil, rtf: String? = nil, html: String? = nil) {
        self.plain = plain
        self.rtf = rtf
        self.html = html
    }

    private static let separator = "{4CFF57F7-BEDD-43d5-AE8F-27A61E886F2F}"

    func encoded() throws -> Data {
        let parts = [("TXT", plain), ("RTF", rtf), ("HTM", html.map(Self.windowsHTML))]
        let text = parts.compactMap { tag, value in
            value.map { tag + $0 + Self.separator }
        }.joined()
        guard !text.isEmpty, text.utf16.count <= 20 * 1024 * 1024 else { throw WireError.oversized }
        return try ClipboardCodec.deflate(text.data(using: .utf16LittleEndian)!)
    }

    init(compressed: Data) throws {
        let data = try ClipboardCodec.inflate(compressed)
        guard let text = String(data: data, encoding: .utf16LittleEndian), !text.isEmpty else {
            throw WireError.invalidTransfer
        }
        let sections = text.components(separatedBy: Self.separator)
        if sections.count == 1 {
            plain = text
            return
        }
        for section in sections.dropLast() {
            let value = String(section.dropFirst(3))
            switch section.prefix(3) {
            case "TXT": plain = value
            case "RTF": rtf = value
            case "HTM":
                if let marker = value.range(of: "<!--StartFragment-->"),
                    let end = value.range(of: "<!--EndFragment-->", range: marker.upperBound..<value.endIndex)
                {
                    html = String(value[marker.upperBound..<end.lowerBound])
                } else {
                    html = value
                }
            default: break
            }
        }
        guard plain != nil || rtf != nil || html != nil else { throw WireError.invalidTransfer }
    }

    private static func windowsHTML(_ html: String) -> String {
        let prefix = "<html><body><!--StartFragment-->"
        let suffix = "<!--EndFragment--></body></html>"
        let format =
            "Version:1.0\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:%010d\r\nEndFragment:%010d\r\n"
        let start = String(format: format, 0, 0, 0, 0).utf8.count
        let from = start + prefix.utf8.count
        let to = from + html.utf8.count
        return String(format: format, start, to + suffix.utf8.count, from, to) + prefix + html + suffix
    }
}

enum ClipboardCodec {
    static let inlineLimit = 1024 * 1024
    static let imageLimit = 50 * 1024 * 1024
    static let fileLimit = 100 * 1024 * 1024

    static func deflate(_ data: Data) throws -> Data {
        try transform(data, operation: .compress)
    }

    static func inflate(_ data: Data) throws -> Data {
        try transform(data, operation: .decompress)
    }

    private static func transform(_ input: Data, operation: FilterOperation) throws -> Data {
        guard !input.isEmpty else { throw WireError.invalidTransfer }
        var output = Data()
        let filter = try OutputFilter(operation, using: .zlib) { chunk in
            guard let chunk else { return }
            guard output.count + chunk.count <= imageLimit else { throw WireError.oversized }
            output.append(chunk)
        }
        try filter.write(input)
        try filter.finalize()
        return output
    }
}

/// Reserve the same range of message IDs for every recipient. Each writer
/// builds its next batch on demand, independently of slower peers.
struct InlineCopy: Sendable {
    let type: PackageType
    let bytes: Data
    let sender: MachineID
    let firstID: UInt32

    var end: MWBPacket {
        var packet = MWBPacket(.clipboardDataEnd, from: sender)
        packet.id = firstID &+ UInt32(MWBConstants.clipboardFrameCount(bytes.count))
        return packet
    }

    func batches(magic: UInt32) -> some Sequence<Data> {
        bytes.chunks(ofSize: MWBConstants.clipboardBatchSize).lazy.map { payload in
            let offset = (payload.startIndex - bytes.startIndex) / MWBConstants.dataFieldSize
            return MWBPacket.clipboardBatch(
                type, payload: payload, from: sender, firstID: firstID &+ UInt32(offset), magic: magic)
        }
    }
}

struct InlineClipboard {
    private var bytes = Data()
    private var type: PackageType?
    var isEmpty: Bool { type == nil }

    mutating func append(_ packet: MWBPacket) throws {
        guard type == nil || type == packet.packageType,
            bytes.count < ClipboardCodec.inlineLimit
        else { throw WireError.invalidTransfer }
        type = packet.packageType
        packet.appendPayload(to: &bytes)
    }

    mutating func finish() -> ClipboardContent? {
        defer { self = InlineClipboard() }
        guard let type else { return nil }
        return type == .clipboardText ? .text(bytes) : .image(bytes)
    }
}

typealias ClipboardContent = ClipboardPayload<URL>
typealias ClipboardCopy = ClipboardPayload<FileOffer>

enum ClipboardPayload<File: Sendable>: Sendable {
    case text(Data)
    case image(Data)
    case file(File)

    var kind: ContentKind {
        switch self {
        case .text: .text
        case .image: .image
        case .file: .file
        }
    }
    var inline: (PackageType, Data)? {
        switch self {
        case .text(let bytes) where bytes.count <= ClipboardCodec.inlineLimit: (.clipboardText, bytes)
        case .image(let bytes) where bytes.count <= ClipboardCodec.inlineLimit: (.clipboardImage, bytes)
        default: nil
        }
    }
}
