import Foundation

struct KeyAction: Encodable, Equatable, Sendable {
    enum Kind: String, Encodable, Sendable {
        case disabled, transparent, keyboard, modifier, chord, system, consumer, macro, layer, board, unknown
    }

    let kind: Kind
    let name: String
    let hidUsage: UInt16?
    let number: Int?
    let modifierMask: UInt8?

    init(_ code: UInt8) {
        switch code {
        case 0x00: self.init(.disabled, "Disabled")
        case 0x03: self.init(.transparent, "Transparent")
        case 0x04...0x73, 0x87...0x8b, 0x90...0x92, 0x9f:
            self.init(.keyboard, Self.keyboardName(code), hidUsage: UInt16(code))
        case 0x74...0x83:
            let slot = Int(code - 0x74) + 1
            self.init(.macro, "Macro \(slot)", number: slot)
        case 0xa0...0xa7:
            self.init(.modifier, Self.modifiers[Int(code - 0xa0)], hidUsage: UInt16(code) + 0x40)
        case 0xa8...0xaa:
            self.init(.system, Self.systemNames[Int(code - 0xa8)], hidUsage: UInt16(code - 0xa8) + 0x81)
        case 0xb0...0xcf:
            let usage = Self.consumerUsages[Int(code - 0xb0)]
            self.init(.consumer, Self.consumerNames[usage] ?? String(format: "Consumer 0x%04X", usage), hidUsage: usage)
        case 0xd0...0xe4:
            let base = Self.shiftedKeys[Int(code - 0xd0)]
            self.init(.chord, "Shift + \(Self.keyboardName(base))", hidUsage: UInt16(base), modifierMask: 0x02)
        case 0xe5...0xe8:
            let layer = Int(code - 0xe5)
            self.init(.layer, "Hold Layer \(layer)", number: layer)
        case 0xea...0xed:
            let layer = Int(code - 0xea)
            self.init(.layer, "Toggle Layer \(layer)", number: layer)
        default:
            if let action = Self.boardActions[code] { self.init(.board, action) }
            else { self.init(.unknown, String(format: "0x%02X", code)) }
        }
    }

    private init(_ kind: Kind, _ name: String, hidUsage: UInt16? = nil, number: Int? = nil, modifierMask: UInt8? = nil) {
        self.kind = kind
        self.name = name
        self.hidUsage = hidUsage
        self.number = number
        self.modifierMask = modifierMask
    }

    private static func keyboardName(_ code: UInt8) -> String {
        switch code {
        case 0x04...0x1d: return String(UnicodeScalar(code - 0x04 + 65))
        case 0x1e...0x26: return String(code - 0x1e + 1)
        case 0x27: return "0"
        case 0x3a...0x45: return "F\(code - 0x3a + 1)"
        case 0x59...0x61: return "Keypad \(code - 0x59 + 1)"
        case 0x68...0x73: return "F\(code - 0x68 + 13)"
        case 0x87...0x8b: return "International \(code - 0x87 + 1)"
        case 0x90...0x92: return "Language \(code - 0x90 + 1)"
        default: return keyboardNames[code] ?? String(format: "Keyboard 0x%02X", code)
        }
    }

    private static let keyboardNames: [UInt8: String] = [
        0x28: "Enter", 0x29: "Esc", 0x2a: "Backspace", 0x2b: "Tab", 0x2c: "Space",
        0x2d: "-", 0x2e: "=", 0x2f: "[", 0x30: "]", 0x31: "\\", 0x32: "Non-US #/~",
        0x33: ";", 0x34: "'", 0x35: "Grave", 0x36: ",", 0x37: ".", 0x38: "/",
        0x39: "Caps Lock", 0x46: "Print Screen", 0x47: "Scroll Lock", 0x48: "Pause", 0x49: "Insert",
        0x4a: "Home", 0x4b: "Page Up", 0x4c: "Delete Forward", 0x4d: "End", 0x4e: "Page Down", 0x4f: "Right Arrow",
        0x50: "Left Arrow", 0x51: "Down Arrow", 0x52: "Up Arrow", 0x64: "Non-US Backslash", 0x65: "Application",
        0x53: "Num Lock", 0x54: "Keypad /", 0x55: "Keypad *", 0x56: "Keypad -", 0x57: "Keypad +", 0x58: "Keypad Enter",
        0x62: "Keypad 0", 0x63: "Keypad .", 0x9f: "Separator"
    ]

    private static let modifiers = [
        "Left Control", "Left Shift", "Left Alt", "Left GUI", "Right Control", "Right Shift", "Right Alt", "Right GUI"
    ]
    private static let systemNames = ["System Power Down", "System Sleep", "System Wake Up"]

    // The keymap dispatcher pairs this ANSI 1.16 table at 0x117C4 with Left Shift.
    private static let shiftedKeys: [UInt8] = [
        0x35, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
        0x2d, 0x2e, 0x2f, 0x30, 0x31, 0x33, 0x34, 0x36, 0x37, 0x38
    ]

    // The consumer report handler indexes the 16-bit usage table at 0x117DA.
    private static let consumerUsages: [UInt16] = [
        0x00b5, 0x00b6, 0x00b7, 0x00cd, 0x00e0, 0x00e2, 0x00b3, 0x00b4,
        0x00e5, 0x00e9, 0x00ea, 0x0152, 0x0153, 0x0154, 0x0155, 0x018a,
        0x0221, 0x0223, 0x0224, 0x0225, 0x0226, 0x0227, 0x022a, 0x0192,
        0x0194, 0x0183, 0x0202, 0x0203, 0x0207, 0x0030, 0x006f, 0x0070
    ]
    private static let consumerNames: [UInt16: String] = [
        0x006f: "Increase Display Brightness", 0x0070: "Decrease Display Brightness",
        0x00b3: "Fast Forward", 0x00b4: "Rewind", 0x00b5: "Next Track", 0x00b6: "Previous Track",
        0x00b7: "Stop", 0x00cd: "Play/Pause", 0x00e2: "Mute", 0x00e9: "Volume Increment",
        0x00ea: "Volume Decrement", 0x0192: "Calculator"
    ]

    private static let boardActions: [UInt8: String] = [
        0x02: "Esc / Grave", 0x93: "Next LED Effect", 0x94: "Previous LED Effect", 0x95: "Increase LED Brightness",
        0x96: "Decrease LED Brightness", 0x97: "Increase LED Effect Speed", 0x98: "Decrease LED Effect Speed",
        0x99: "Next LED Color", 0x9a: "Previous LED Color", 0x9d: "Toggle LED Strip",
        0xab: "Previous Screen Page", 0xac: "Next Screen Page", 0xae: "Toggle Screen", 0xaf: "Hold Timer Only",
        0xf0: "Cycle Connection Mode", 0xf4: "Bluetooth Slot 1", 0xf5: "Bluetooth Slot 2",
        0xf6: "Bluetooth Slot 3", 0xf7: "2.4 GHz Pairing", 0xf8: "Factory Reset (hold)",
        0xfa: "Toggle Win Key Lock", 0xfb: "Toggle Win/Mac Layout", 0xfd: "Next Screen Mode", 0xfe: "Previous Screen Mode"
    ]
}
