import UIKit

/// X11 keysyms (RFB KeyEvent). On the Mac: Super = ⌘, Alt = ⌥.
enum Keysym {
    static let space: UInt32 = 0x0020
    static let backspace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let returnKey: UInt32 = 0xFF0D
    static let escape: UInt32 = 0xFF1B
    static let delete: UInt32 = 0xFFFF
    static let home: UInt32 = 0xFF50
    static let left: UInt32 = 0xFF51
    static let up: UInt32 = 0xFF52
    static let right: UInt32 = 0xFF53
    static let down: UInt32 = 0xFF54
    static let pageUp: UInt32 = 0xFF55
    static let pageDown: UInt32 = 0xFF56
    static let end: UInt32 = 0xFF57
    static let f1: UInt32 = 0xFFBE
    static let shiftL: UInt32 = 0xFFE1, shiftR: UInt32 = 0xFFE2
    static let ctrlL: UInt32 = 0xFFE3, ctrlR: UInt32 = 0xFFE4
    static let capsLock: UInt32 = 0xFFE5
    static let altL: UInt32 = 0xFFE9, altR: UInt32 = 0xFFEA
    static let superL: UInt32 = 0xFFEB, superR: UInt32 = 0xFFEC

    static func forScalar(_ s: Unicode.Scalar) -> UInt32 {
        switch s.value {
        case 0x0A, 0x0D: return returnKey
        case 0x09: return tab
        case 0x08, 0x7F: return backspace
        case 0x1B: return escape
        case 0x20 ... 0x7E, 0xA0 ... 0xFF: return s.value
        default: return 0x0100_0000 | s.value
        }
    }

    /// US-layout characters that are typed with Shift.
    static func needsShift(_ s: Unicode.Scalar) -> Bool {
        if (0x41 ... 0x5A).contains(s.value) { return true }
        return "~!@#$%^&*()_+{}|:\"<>?".unicodeScalars.contains(s)
    }

    /// Hardware keyboard: HID usage → keysym (US layout, unshifted; the Mac applies modifiers).
    static func forHID(_ usage: UIKeyboardHIDUsage) -> UInt32? {
        let u = usage.rawValue
        switch u {
        case 0x04 ... 0x1D: return 0x61 + UInt32(u - 0x04)            // a–z
        case 0x1E ... 0x26: return 0x31 + UInt32(u - 0x1E)            // 1–9
        case 0x27: return 0x30                                        // 0
        case 0x3A ... 0x45: return f1 + UInt32(u - 0x3A)              // F1–F12
        default: break
        }
        let table: [Int: UInt32] = [
            0x28: returnKey, 0x29: escape, 0x2A: backspace, 0x2B: tab, 0x2C: 0x20,
            0x2D: 0x2D, 0x2E: 0x3D, 0x2F: 0x5B, 0x30: 0x5D, 0x31: 0x5C, 0x33: 0x3B, 0x34: 0x27,
            0x35: 0x60, 0x36: 0x2C, 0x37: 0x2E, 0x38: 0x2F, 0x39: capsLock,
            0x4A: home, 0x4B: pageUp, 0x4C: delete, 0x4D: end, 0x4E: pageDown,
            0x4F: right, 0x50: left, 0x51: down, 0x52: up,
            0x58: returnKey,                                           // keypad enter
            0xE0: ctrlL, 0xE1: shiftL, 0xE2: altL, 0xE3: superL,
            0xE4: ctrlR, 0xE5: shiftR, 0xE6: altR, 0xE7: superR,
        ]
        return table[u]
    }
}
