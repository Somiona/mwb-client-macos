import Foundation

enum PackageType: UInt8, CaseIterable, Sendable {
    case hi = 2
    case hello = 3
    case byeBye = 4
    case heartbeat = 20
    case awake = 21
    case hideMouse = 50
    case heartbeatEx = 51
    case heartbeatExL2 = 52
    case heartbeatExL3 = 53
    case clipboard = 69
    case clipboardDragDrop = 70
    case clipboardDragDropEnd = 71
    case explorerDragDrop = 72
    case clipboardCapture = 73
    case captureScreenCommand = 74
    case clipboardDragDropOperation = 75
    case clipboardDataEnd = 76
    case machineSwitched = 77
    case clipboardAsk = 78
    case clipboardPush = 79
    case nextMachine = 121
    case keyboard = 122
    case mouse = 123
    case clipboardText = 124
    case clipboardImage = 125
    case handshake = 126
    case handshakeAck = 127
    case matrix = 128

    var size: Int {
        switch self {
        case .hello, .awake, .heartbeat, .heartbeatEx, .handshake, .handshakeAck,
            .clipboardPush, .clipboard, .clipboardAsk, .clipboardImage, .clipboardText, .clipboardDataEnd, .matrix:
            MWBConstants.bigPacketSize
        default: MWBConstants.smallPacketSize
        }
    }
}

struct MatrixFlags: OptionSet, Sendable {
    let rawValue: UInt8
    static let wrap = Self(rawValue: 2)
    static let twoRows = Self(rawValue: 4)
}

/// Decode the first wire byte once. Only matrix messages have flag variants.
private struct FrameFormat: Sendable {
    let kind: PackageType
    let flags: MatrixFlags
    let size: UInt8
    var tag: UInt8 { kind.rawValue | flags.rawValue }

    init(_ kind: PackageType, flags: MatrixFlags = []) {
        self.kind = kind
        self.flags = flags
        size = UInt8(kind.size)
    }

    static let byTag: [Self?] = {
        var table = [Self?](repeating: nil, count: 256)
        for kind in PackageType.allCases {
            table[Int(kind.rawValue)] = Self(kind)
        }
        for flags: MatrixFlags in [.wrap, .twoRows, [.wrap, .twoRows]] {
            let format = Self(.matrix, flags: flags)
            table[Int(format.tag)] = format
        }
        return table
    }()
}

/// The four payload words overlap mouse, keyboard, handshake and clipboard
/// fields in Microsoft's DATA. Keep them inline until the socket needs bytes.
struct MWBPacket: Sendable {
    private let format: FrameFormat
    var id: UInt32 = 0
    var src: MachineID
    var des: MachineID
    var fields = SIMD4<UInt32>.zero
    private var tail = SIMD8<UInt32>.zero

    var packageType: PackageType { format.kind }
    var matrixFlags: MatrixFlags { format.flags }
    var transmittedSize: Int { Int(format.size) }

    init(_ kind: PackageType, from sender: MachineID = .none, to destination: MachineID = .all) {
        format = FrameFormat(kind)
        src = sender
        des = destination
    }

    init(matrixSlot: Int, name: String, flags: MatrixFlags) {
        format = FrameFormat(.matrix, flags: flags)
        src = MachineID(rawValue: UInt32(matrixSlot + 1))
        des = .all
        machineName = name
    }

    init(clipboard kind: PackageType, from machine: Machine, to peer: MachineID, action: ClipboardAction) {
        self = machine.announce(kind, to: peer)
        fields.x = action.rawValue
    }

    var postAction: ClipboardAction? { ClipboardAction(rawValue: fields.x) }

    // The deployed macOS architectures and PowerToys both use little-endian words.
    // Serialize explicit vectors, never the Swift struct's in-memory layout.
    private typealias Header = SIMD8<UInt32>
    private typealias Frame = SIMD16<UInt32>
    private static let namePadding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))

    private init(_ format: FrameFormat, bytes: UnsafeRawBufferPointer, magic: UInt32?) throws {
        let header = bytes.loadUnaligned(as: Header.self)
        let expected = magic.map { Self.stamp(header, tag: format.tag, magic: $0) } ?? UInt32(format.tag)
        guard header[0] == expected else { throw WireError.invalidMessage }
        self.format = format
        id = header[1]
        src = MachineID(rawValue: header[2])
        des = MachineID(rawValue: header[3])
        fields = header.highHalf
        if format.size == MWBConstants.bigPacketSize {
            tail = bytes.loadUnaligned(fromByteOffset: MWBConstants.smallPacketSize, as: Header.self)
        }
    }

    init(clipboardHeader bytes: Data) throws {
        guard bytes.count == MWBConstants.bigPacketSize,
            let format = FrameFormat.byTag[Int(bytes[bytes.startIndex])],
            format.kind == .clipboard || format.kind == .clipboardPush
        else { throw WireError.invalidTransfer }
        self = try bytes.withUnsafeBytes { try Self(format, bytes: $0, magic: nil) }
    }

    /// Leave an incomplete frame untouched so the next read can complete it.
    init?(reading input: inout ByteCursor, magic: UInt32) throws {
        guard let tag = input.first else { return nil }
        guard let format = FrameFormat.byTag[Int(tag)] else { throw WireError.invalidMessage }
        guard input.count >= format.size else { return nil }
        self = try input.consume(Int(format.size)) { try Self(format, bytes: $0, magic: magic) }
    }

    @inline(__always)
    private static func stamp(_ header: Header, tag: UInt8, magic: UInt32) -> UInt32 {
        // Bytes 2...31 contribute to the wrapping sum. Zero the two excluded bytes.
        var words = header
        words[0] = magic & 0xffff_0000
        let sum = withUnsafeBytes(of: words) { $0.loadUnaligned(as: SIMD32<UInt8>.self).wrappedSum() }
        return words[0] | UInt32(sum) << 8 | UInt32(tag)
    }

    private func header(magic: UInt32?) -> Header {
        let prefix = SIMD4(UInt32(format.tag), id, src.rawValue, des.rawValue)
        var header = Header(lowHalf: prefix, highHalf: fields)
        if let magic { header[0] = Self.stamp(header, tag: format.tag, magic: magic) }
        return header
    }

    // The clipboard identification on the bulk socket omits the DATA stamp.
    func withFrame<T>(magic: UInt32?, _ use: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        let first = header(magic: magic)
        if transmittedSize == MWBConstants.smallPacketSize {
            return try withUnsafeBytes(of: first, use)
        }
        return try withUnsafeBytes(of: Frame(lowHalf: first, highHalf: tail), use)
    }

    var machineName: String {
        get {
            withUnsafeBytes(of: tail) { bytes in
                String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: Self.namePadding)
            }
        }
        set {
            tail = .init(repeating: 0x2020_2020)
            withUnsafeMutableBytes(of: &tail) { bytes in
                for (index, byte) in newValue.utf8.prefix(bytes.count).enumerated() { bytes[index] = byte }
            }
        }
    }

    func appendPayload(to data: inout Data) {
        withUnsafeBytes(of: fields) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: tail) { data.append(contentsOf: $0) }
    }

    /// Write a whole batch of 64-byte clipboard frames directly into the output buffer.
    static func clipboardBatch(
        _ type: PackageType, payload: Data, from sender: MachineID, firstID: UInt32, magic: UInt32
    ) -> Data {
        let payloadSize = MWBConstants.dataFieldSize
        let count = MWBConstants.clipboardFrameCount(payload.count)
        var result = Data(count: count * MWBConstants.bigPacketSize)
        payload.withUnsafeBytes { source in
            result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                var frame = MWBPacket(type, from: sender)
                frame.id = firstID
                for i in 0..<count {
                    let start = i * payloadSize
                    let position = i * MWBConstants.bigPacketSize
                    let offset = position + MWBConstants.dataFieldOffset
                    let slice = source[start..<min(start + payloadSize, source.count)]
                    destination[offset..<(offset + slice.count)].copyBytes(from: slice)
                    frame.fields = destination.loadUnaligned(fromByteOffset: offset, as: SIMD4<UInt32>.self)
                    destination.storeBytes(of: frame.header(magic: magic), toByteOffset: position, as: Header.self)
                    frame.id &+= 1
                }
            }
        }
        return result
    }
}
