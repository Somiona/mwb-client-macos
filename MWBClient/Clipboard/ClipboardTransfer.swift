import Foundation

struct TransferHeader {
    let count: Int
    let name: String

    var kind: ContentKind {
        switch name.lowercased() {
        case "image": .image
        case "text": .text
        default: .file
        }
    }

    var filename: String {
        name.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
    }

    init(count: Int, name: String) {
        self.count = count
        self.name = name
    }

    init(bytes: Data) throws {
        guard let text = String(data: bytes, encoding: .utf16LittleEndian),
            let separator = text.firstIndex(of: "*"),
            let count = Int(text[..<separator]), count >= 0
        else { throw WireError.invalidTransfer }
        self.count = count
        name = String(text[text.index(after: separator)...].prefix { $0 != "\0" })
        guard !filename.isEmpty, filename != ".", filename != ".." else { throw WireError.invalidTransfer }
    }

    func encoded() throws -> Data {
        let value = "\(count)*\(name)".data(using: .utf16LittleEndian)!
        guard value.count <= 1024 else { throw WireError.invalidTransfer }
        return value + Data(count: 1024 - value.count)
    }
}

// Hold the selected file open for the offer's lifetime. Parallel pulls use independent offsets.
struct FileOffer: Sendable {
    let file: FileHandle
    let name: String
    let length: Int

    init(_ url: URL, action: ClipboardAction) throws {
        let attrs = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.volumeIsLocal == true, attrs.isRegularFile == true, attrs.isSymbolicLink != true else {
            throw WireError.invalidTransfer
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        length = Int(try file.seekToEnd())
        guard action != .paste || length <= ClipboardCodec.fileLimit else { throw WireError.oversized }
        // A path prefix keeps Windows from interpreting names like image.jpg as a clipboard bitmap.
        name = "C:\\MWB\\" + String(url.lastPathComponent.map { "\\/:*?\"<>|".contains($0) ? "_" : $0 })
    }

    func send(to stream: AuthenticatedStream) async throws {
        var offset = 0
        while offset < length {
            try Task.checkCancellation()
            var block = Data(count: min(256 * 1024, length - offset))
            let n = block.withUnsafeMutableBytes {
                pread(file.fileDescriptor, $0.baseAddress!, $0.count, off_t(offset))
            }
            guard n > 0 else { throw CocoaError(.fileReadCorruptFile) }
            try await stream.write(block.prefix(n))
            offset += n
        }
    }
}

enum ClipboardOffer: Sendable {
    case file(FileOffer)
    case memory(Data, name: String)

    init(_ content: ClipboardContent, action: ClipboardAction) throws {
        switch content {
        case .file(let url): self = .file(try FileOffer(url, action: action))
        case .text(let data): self = .memory(data, name: "text")
        case .image(let data):
            // PowerToys opens a received capture as a file in Paint.
            self = .memory(data, name: action == .capture ? "C:\\MWB\\Screenshot.png" : "image")
        }
    }

    func send(to stream: AuthenticatedStream) async throws {
        try await stream.expectEnd()
        switch self {
        case .file(let offer):
            try await stream.write(TransferHeader(count: offer.length, name: offer.name).encoded())
            try await offer.send(to: stream)
        case .memory(let data, let name):
            try await stream.write(TransferHeader(count: data.count, name: name).encoded())
            try await stream.write(data)
        }
        try await stream.finish()
    }
}

struct ClipboardRequest {
    let peer: Machine
    let push: Bool
    let action: ClipboardAction

    static func exchange(
        _ stream: AuthenticatedStream, local: Machine, role: Role,
        push: Bool = false, action: ClipboardAction = .paste
    ) async throws -> Self {
        var header = local.announce(push ? .clipboardPush : .clipboard, to: .none)
        header.setDataUInt32(action.rawValue, at: 0)
        try await stream.write(header.transmittedData)
        let remote = MWBPacket(rawData: try await stream.read(64))
        guard remote.packageType == .clipboard || (role == .server && remote.packageType == .clipboardPush),
            let requested = ClipboardAction(rawValue: remote.dataUInt32(at: 0))
        else { throw WireError.invalidTransfer }
        return try Self(
            peer: Machine(identification: remote),
            push: role == .client ? push : remote.packageType == .clipboardPush,
            action: role == .client ? action : requested)
    }
}

struct ClipboardReceiver: Sendable {
    let policy: ClipboardPolicy
    let desktop: URL
    let staging: URL

    func receive(_ stream: AuthenticatedStream, action: ClipboardAction) async throws -> ClipboardContent {
        try await stream.finish()
        let header = try TransferHeader(bytes: await stream.read(1024))
        let kind: ContentKind = action == .capture ? .image : header.kind
        guard policy.permits(kind), action != .desktop || kind == .file else { throw WireError.invalidTransfer }
        if kind == .file {
            guard action != .paste || header.count <= ClipboardCodec.fileLimit else { throw WireError.oversized }
            return try await receiveFile(stream, header, action)
        }
        guard header.count <= ClipboardCodec.imageLimit else { throw WireError.oversized }
        var data = Data()
        data.reserveCapacity(header.count)
        try await receiveBytes(stream, length: header.count) { data.append($0) }
        return kind == .image ? .image(data) : .text(data)
    }

    private func receiveBytes(
        _ stream: AuthenticatedStream, length: Int,
        consume: (Data) throws -> Void
    ) async throws {
        var left = length
        while left > 0 {
            try Task.checkCancellation()
            let slice = try await stream.read(min(left, AuthenticatedStream.maxPayload))
            try consume(slice)
            left -= slice.count
        }
        try await stream.expectEnd()
        try Task.checkCancellation()
    }

    private func receiveFile(
        _ stream: AuthenticatedStream, _ header: TransferHeader,
        _ action: ClipboardAction
    ) async throws -> ClipboardContent {
        let fs = FileManager.default
        let directory = action == .desktop ? desktop : staging.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = directory.appendingPathComponent(".\(UUID().uuidString).partial")
        try Data().write(to: partial, options: .withoutOverwriting)
        var committed = false
        defer { if !committed { try? fs.removeItem(at: partial) } }
        let handle = try FileHandle(forWritingTo: partial)
        try await receiveBytes(stream, length: header.count) { try handle.write(contentsOf: $0) }
        try handle.close()
        let original = directory.appendingPathComponent(header.filename)
        let target =
            fs.fileExists(atPath: original.path)
            ? directory.appendingPathComponent("\(UUID().uuidString)-\(header.filename)") : original
        try fs.moveItem(at: partial, to: target)
        committed = true
        return .file(target)
    }
}
