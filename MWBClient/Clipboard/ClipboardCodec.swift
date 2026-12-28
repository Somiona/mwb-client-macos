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
        try transform(data, operation: COMPRESSION_STREAM_ENCODE)
    }

    static func inflate(_ data: Data) throws -> Data {
        try transform(data, operation: COMPRESSION_STREAM_DECODE)
    }

    private static func transform(_ input: Data, operation: compression_stream_operation) throws -> Data {
        guard !input.isEmpty else { throw WireError.invalidTransfer }
        let size = 65536
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        return try input.withUnsafeBytes { bytes in
            var stream = compression_stream(
                dst_ptr: buffer, dst_size: size,
                src_ptr: bytes.bindMemory(to: UInt8.self).baseAddress!, src_size: input.count, state: nil)
            guard compression_stream_init(&stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw WireError.invalidTransfer
            }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = bytes.bindMemory(to: UInt8.self).baseAddress!
            stream.src_size = input.count
            var output = Data()
            repeat {
                stream.dst_ptr = buffer
                stream.dst_size = size
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                guard status != COMPRESSION_STATUS_ERROR else { throw WireError.invalidTransfer }
                let count = size - stream.dst_size
                guard output.count + count <= imageLimit else { throw WireError.oversized }
                output.append(buffer, count: count)
                if status == COMPRESSION_STATUS_END { return output }
                guard count > 0 else { throw WireError.invalidTransfer }
            } while true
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
        bytes.append(packet.data)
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
