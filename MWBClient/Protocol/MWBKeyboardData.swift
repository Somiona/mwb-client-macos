import Foundation

enum LLKHFFlag: UInt32 {
    case extended = 0x01
    case injected = 0x10
    case altDown = 0x20
    case up = 0x80
}

struct KeyboardData: Sendable {
    var vkCode: UInt16
    var flags: UInt32

    var isKeyUp: Bool {
        (flags & LLKHFFlag.up.rawValue) != 0
    }

    var isExtended: Bool {
        (flags & LLKHFFlag.extended.rawValue) != 0
    }

    var release: Self {
        Self(vkCode: vkCode, flags: flags | LLKHFFlag.up.rawValue)
    }

    init(vkCode: UInt16 = 0, flags: UInt32 = 0) {
        self.vkCode = vkCode
        self.flags = flags
    }

    init(from packet: MWBPacket) {
        vkCode = UInt16(truncatingIfNeeded: packet.fields.z)
        flags = packet.fields.w
    }
}

extension KeyboardData {
    func packet(to destination: MachineID) -> MWBPacket {
        var packet = MWBPacket(.keyboard, to: destination)
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000) + 62_135_596_800_000
        packet.fields = SIMD4(
            UInt32(truncatingIfNeeded: timestamp), UInt32(timestamp >> 32), UInt32(vkCode), flags)
        return packet
    }
}
