import AppKit
import Carbon.HIToolbox

extension KeyboardSource {
    /// Resolve the active Mac layout on the main thread, before the HID tap uses it.
    @MainActor static func current() -> Self {
        let source = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
        let identifier = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)!
        let name = (Unmanaged<CFString>.fromOpaque(identifier).takeUnretainedValue() as String).lowercased()
        let brazilian = name.contains("brazilian") || name.contains("abnt2")
        var result = Self(layout: brazilian ? .abnt2 : .us)
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return result }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        data.withUnsafeBytes { bytes in
            result.punctuation = punctuationKeys(
                in: bytes.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self))
        }
        return result
    }

    @MainActor private static func punctuationKeys(
        in layout: UnsafePointer<UCKeyboardLayout>
    ) -> [Character: UInt16] {
        let keyboard = UInt32(LMGetKbdType())
        var result: [Character: UInt16] = [:]
        // Exclude the numeric keypad, which also has a slash.
        for code in Array(UInt16(0)..<0x40) + [0x5E] {
            var state: UInt32 = 0
            var count = 0
            var character: UniChar = 0
            let status = UCKeyTranslate(
                layout, code, UInt16(kUCKeyActionDisplay), 0, keyboard, UInt32(kUCKeyTranslateNoDeadKeysMask),
                &state, 1, &count, &character)
            if status == noErr, count == 1, let symbol = UnicodeScalar(character),
                "/\\;[]".unicodeScalars.contains(symbol)
            {
                result[Character(symbol)] = code
            }
        }
        return result
    }
}

struct ModifierKey {
    let flag: CGEventFlags
    let side: CGEventFlags
    private let pair: CGEventFlags

    init?(_ code: CGKeyCode) {
        let left: Bool
        let bits: (Int32, Int32)
        switch code {
        case 0x38, 0x3C:
            (flag, left, bits) = (.maskShift, code == 0x38, (NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK))
        case 0x3B, 0x3E:
            (flag, left, bits) = (.maskControl, code == 0x3B, (NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK))
        case 0x3A, 0x3D:
            (flag, left, bits) = (.maskAlternate, code == 0x3A, (NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK))
        case 0x37, 0x36:
            (flag, left, bits) = (.maskCommand, code == 0x37, (NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK))
        default: return nil
        }
        side = CGEventFlags(rawValue: UInt64(left ? bits.0 : bits.1))
        pair = CGEventFlags(rawValue: UInt64(bits.0 | bits.1))
    }

    func isDown(in flags: CGEventFlags) -> Bool {
        flags.intersection(pair).isEmpty ? flags.contains(flag) : flags.contains(side)
    }
}
