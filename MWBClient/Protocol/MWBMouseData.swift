import CoreGraphics
import Foundation

enum WMMouseMessage: UInt32 {
    case mouseMove = 0x0200
    case lButtonDown = 0x0201
    case lButtonUp = 0x0202
    case rButtonDown = 0x0204
    case rButtonUp = 0x0205
    case mButtonDown = 0x0207
    case mButtonUp = 0x0208
    case mouseWheel = 0x020A
    case xButtonDown = 0x020B
    case xButtonUp = 0x020C
    case mouseHWheel = 0x020E
}

struct MouseData {
    var x: Int32
    var y: Int32
    var wheelDelta: Int32
    var dwFlags: UInt32

    var wmMessage: WMMouseMessage? {
        WMMouseMessage(rawValue: dwFlags)
    }

    init(x: Int32 = 0, y: Int32 = 0, wheelDelta: Int32 = 0, dwFlags: UInt32 = 0) {
        self.x = x
        self.y = y
        self.wheelDelta = wheelDelta
        self.dwFlags = dwFlags
    }

    init(from packet: MWBPacket) {
        self.x = Int32(bitPattern: packet.dataUInt32(at: 0))
        self.y = Int32(bitPattern: packet.dataUInt32(at: 4))
        self.wheelDelta = Int32(bitPattern: packet.dataUInt32(at: 8))
        self.dwFlags = packet.dataUInt32(at: 12)
    }

    func write(to packet: inout MWBPacket) {
        packet.setDataUInt32(UInt32(bitPattern: x), at: 0)
        packet.setDataUInt32(UInt32(bitPattern: y), at: 4)
        packet.setDataUInt32(UInt32(bitPattern: wheelDelta), at: 8)
        packet.setDataUInt32(dwFlags, at: 12)
    }
}

extension MouseData {
    var location: CGPoint { CGPoint(x: Int(x), y: Int(y)) }

    var relativeDelta: CGPoint? {
        guard x.magnitude >= 100_000, y.magnitude >= 100_000 else { return nil }
        return CGPoint(x: Int(x) - (x < 0 ? -100_000 : 100_000), y: Int(y) - (y < 0 ? -100_000 : 100_000))
    }

    static func relative(_ delta: CGPoint, message: WMMouseMessage, wheel: Int32) -> Self {
        let x = Int32(delta.x)
        let y = Int32(delta.y)
        return Self(
            x: x + (x < 0 ? -100000 : 100000), y: y + (y < 0 ? -100000 : 100000),
            wheelDelta: wheel, dwFlags: message.rawValue)
    }

    func packet(to destination: MachineID, type: PackageType = .mouse) -> MWBPacket {
        var packet = MWBPacket(type, to: destination)
        write(to: &packet)
        return packet
    }
}
