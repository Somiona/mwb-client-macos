import Foundation

enum PackageType: UInt8 {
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

    var isBig: Bool {
        switch self {
        case .hello, .awake, .heartbeat, .heartbeatEx,
            .handshake, .handshakeAck,
            .clipboardPush, .clipboard, .clipboardAsk,
            .clipboardImage, .clipboardText, .clipboardDataEnd:
            return true
        default:
            return (rawValue & 0x80) != 0
        }
    }
}

struct MWBPacket {
    private var bytes: Data
    private(set) var packageType: PackageType?

    init(_ kind: PackageType, from sender: MachineID = .none, to destination: MachineID = .all) {
        bytes = Data(count: MWBConstants.bigPacketSize)
        type = kind.rawValue
        src = sender
        des = destination
    }

    init(rawData: Data) {
        bytes = Data(count: MWBConstants.bigPacketSize)
        bytes.replaceSubrange(0..<rawData.count, with: rawData)
        packageType = Self.kind(bytes[0])
    }

    // An authenticated record can hold many frames or just a fragment of one.
    init?(reading input: inout Data, magic: UInt32) throws {
        guard input.count >= MWBConstants.smallPacketSize else { return nil }
        guard let kind = Self.kind(input[input.startIndex]) else { throw WireError.invalidMessage }
        let size = kind.isBig ? MWBConstants.bigPacketSize : MWBConstants.smallPacketSize
        guard input.count >= size else { return nil }
        packageType = kind
        bytes = Data(input.prefix(size))
        guard validHeader(magic: magic) else { throw WireError.invalidMessage }
        input = input.count == size ? Data() : input.dropFirst(size)
    }

    // MARK: - Header fields

    var type: UInt8 {
        get { bytes[0] }
        set {
            bytes[0] = newValue
            packageType = Self.kind(newValue)
        }
    }

    private static func kind(_ type: UInt8) -> PackageType? {
        // Matrix packets use bitwise flags (Swap=2, TwoRow=4), so type can be 128, 130, 132, 134
        if type >= 128 && type <= 134 && (type & ~UInt8(6)) == 128 {
            return .matrix
        }
        return PackageType(rawValue: type)
    }

    private var checksum: UInt8 {
        get { bytes[1] }
        set { bytes[1] = newValue }
    }

    private var magic0: UInt8 {
        get { bytes[2] }
        set { bytes[2] = newValue }
    }

    private var magic1: UInt8 {
        get { bytes[3] }
        set { bytes[3] = newValue }
    }

    var id: UInt32 {
        get { bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian } }
        set {
            withUnsafeMutableBytes { $0.storeBytes(of: newValue.littleEndian, toByteOffset: 4, as: UInt32.self) }
        }
    }

    var src: MachineID {
        get {
            MachineID(
                rawValue: bytes.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
                })
        }
        set {
            withUnsafeMutableBytes {
                $0.storeBytes(of: newValue.rawValue.littleEndian, toByteOffset: 8, as: UInt32.self)
            }
        }
    }

    var des: MachineID {
        get {
            MachineID(
                rawValue: bytes.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
                })
        }
        set {
            withUnsafeMutableBytes {
                $0.storeBytes(of: newValue.rawValue.littleEndian, toByteOffset: 12, as: UInt32.self)
            }
        }
    }

    // MARK: - Data field (offset 16, 48 bytes)

    var data: Data {
        get { Data(bytes[16..<(16 + MWBConstants.dataFieldSize)]) }
        set {
            bytes.replaceSubrange(16..<(16 + newValue.count), with: newValue)
        }
    }

    var machineName: String {
        get {
            let nameData = bytes[32..<64]
            return String(data: nameData, encoding: .ascii)?
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\0"))) ?? ""
        }
        set {
            let name = newValue.utf16.prefix(32).map { $0 < 128 ? UInt8($0) : 0x3F }
            bytes.replaceSubrange(32..<64, with: name + Array(repeating: 32, count: 32 - name.count))
        }
    }

    func dataUInt32(at offset: Int) -> UInt32 {
        return bytes.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 16 + offset, as: UInt32.self).littleEndian
        }
    }

    mutating func setDataUInt32(_ value: UInt32, at offset: Int) {
        withUnsafeMutableBytes {
            $0.storeBytes(of: value.littleEndian, toByteOffset: 16 + offset, as: UInt32.self)
        }
    }

    // MARK: - Packet size

    var isBig: Bool {
        if let pt = packageType { return pt.isBig }
        return (type & 0x80) != 0
    }

    var transmittedSize: Int {
        isBig ? MWBConstants.bigPacketSize : MWBConstants.smallPacketSize
    }

    var transmittedData: Data {
        bytes.prefix(transmittedSize)
    }

    func framed(magic: UInt32) -> Data {
        var frame = self
        frame.magic0 = UInt8(truncatingIfNeeded: magic >> 16)
        frame.magic1 = UInt8(truncatingIfNeeded: magic >> 24)
        frame.checksum = frame.headerSum
        return frame.transmittedData
    }

    private var headerSum: UInt8 { bytes.withUnsafeBytes { $0[2..<32].reduce(0, &+) } }

    func validHeader(magic: UInt32) -> Bool {
        checksum == headerSum && magic0 == UInt8(truncatingIfNeeded: magic >> 16)
            && magic1 == UInt8(truncatingIfNeeded: magic >> 24)
    }

    private mutating func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows
        -> R
    {
        try bytes.withUnsafeMutableBytes(body)
    }
}
