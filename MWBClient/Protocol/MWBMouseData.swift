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

extension MWBPacket {
    func coalescedMotion(with next: MWBPacket) -> MWBPacket? {
        guard packageType == .mouse, next.packageType == .mouse, src == next.src, des == next.des,
            fields.w == WMMouseMessage.mouseMove.rawValue, next.fields.w == WMMouseMessage.mouseMove.rawValue
        else { return nil }
        switch (MouseData(from: self).relativeDelta, MouseData(from: next).relativeDelta) {
        case (nil, nil): return next
        case (let first?, let second?):
            let total = CGPoint(x: first.x + second.x, y: first.y + second.y)
            guard max(abs(total.x), abs(total.y)) <= CGFloat(Int32.max - 100_000) else { return nil }
            var result = next
            MouseData.relative(total, message: .mouseMove, wheel: 0).write(to: &result)
            return result
        default: return nil
        }
    }
}

struct MouseData: Sendable {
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
        x = Int32(bitPattern: packet.fields.x)
        y = Int32(bitPattern: packet.fields.y)
        wheelDelta = Int32(bitPattern: packet.fields.z)
        dwFlags = packet.fields.w
    }

    func write(to packet: inout MWBPacket) {
        packet.fields = SIMD4(
            UInt32(bitPattern: x), UInt32(bitPattern: y), UInt32(bitPattern: wheelDelta), dwFlags)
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
