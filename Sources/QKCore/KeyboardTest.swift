import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

enum MacKeyCode {
    // macOS virtual key constants to QK's keyboard and modifier action codes.
    static let byVirtualKey: [Int: UInt8] = {
        var codes: [Int: UInt8] = [
            kVK_Return: 0x28, kVK_Escape: 0x29, kVK_Delete: 0x2a, kVK_Tab: 0x2b, kVK_Space: 0x2c,
            kVK_ANSI_Minus: 0x2d, kVK_ANSI_Equal: 0x2e, kVK_ANSI_LeftBracket: 0x2f,
            kVK_ANSI_RightBracket: 0x30, kVK_ANSI_Backslash: 0x31, kVK_ANSI_Semicolon: 0x33,
            kVK_ANSI_Quote: 0x34, kVK_ANSI_Grave: 0x35, kVK_ANSI_Comma: 0x36, kVK_ANSI_Period: 0x37,
            kVK_ANSI_Slash: 0x38, kVK_CapsLock: 0x39, kVK_F13: 0x46,
            kVK_Help: 0x49, kVK_Home: 0x4a, kVK_PageUp: 0x4b, kVK_ForwardDelete: 0x4c,
            kVK_End: 0x4d, kVK_PageDown: 0x4e, kVK_RightArrow: 0x4f, kVK_LeftArrow: 0x50,
            kVK_DownArrow: 0x51, kVK_UpArrow: 0x52, kVK_ANSI_KeypadClear: 0x53, kVK_ANSI_KeypadDivide: 0x54,
            kVK_ANSI_KeypadMultiply: 0x55, kVK_ANSI_KeypadMinus: 0x56, kVK_ANSI_KeypadPlus: 0x57,
            kVK_ANSI_KeypadEnter: 0x58, kVK_ANSI_Keypad0: 0x62, kVK_ANSI_KeypadDecimal: 0x63,
            kVK_ISO_Section: 0x64, kVK_ContextualMenu: 0x65, kVK_JIS_Yen: 0x89,
            kVK_Control: 0xa0, kVK_Shift: 0xa1, kVK_Option: 0xa2, kVK_Command: 0xa3,
            kVK_RightControl: 0xa4, kVK_RightShift: 0xa5, kVK_RightOption: 0xa6, kVK_RightCommand: 0xa7
        ]
        let ranges: [(first: UInt8, keys: [Int])] = [
            (0x04, [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                    kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                    kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                    kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                    kVK_ANSI_Y, kVK_ANSI_Z]),
            (0x1e, [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6,
                    kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0]),
            (0x3a, [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
                    kVK_F9, kVK_F10, kVK_F11, kVK_F12]),
            (0x59, [kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
                    kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9])
        ]
        for (first, keys) in ranges {
            for (offset, key) in keys.enumerated() {
                codes[key] = first + UInt8(offset)
            }
        }
        return codes
    }()
    @MainActor
    static func action(for event: NSEvent, held: Set<UInt8>, unmappedCode: UInt8? = nil) -> (code: UInt8, pressed: Bool)? {
        guard [.keyDown, .keyUp, .flagsChanged].contains(event.type) else { return nil }
        let virtualKey = Int(event.keyCode)
        let mappedCode = byVirtualKey[virtualKey]
        if event.type == .flagsChanged {
            guard let code = mappedCode,
                  let down = modifierIsDown(virtualKey, flags: event.modifierFlags, wasDown: held.contains(code)) else {
                return nil
            }
            return (code, down)
        }
        guard let code = mappedCode ?? unmappedCode else { return nil }
        return (code, event.type == .keyDown)
    }

    private static func modifierIsDown(_ key: Int, flags: NSEvent.ModifierFlags, wasDown: Bool) -> Bool? {
        if key == kVK_CapsLock { return flags.contains(.capsLock) }
        guard let (group, side, other) = modifiers[key] else { return nil }
        guard flags.contains(group) else { return false }
        let raw = flags.rawValue
        if raw & (side | other) != 0 { return raw & side != 0 }
        // A flagsChanged event without side bits still identifies which key changed.
        return !wasDown
    }

    private static let modifiers: [Int: (group: NSEvent.ModifierFlags, side: UInt, other: UInt)] = [
        kVK_Control: (.control, UInt(NX_DEVICELCTLKEYMASK), UInt(NX_DEVICERCTLKEYMASK)),
        kVK_RightControl: (.control, UInt(NX_DEVICERCTLKEYMASK), UInt(NX_DEVICELCTLKEYMASK)),
        kVK_Shift: (.shift, UInt(NX_DEVICELSHIFTKEYMASK), UInt(NX_DEVICERSHIFTKEYMASK)),
        kVK_RightShift: (.shift, UInt(NX_DEVICERSHIFTKEYMASK), UInt(NX_DEVICELSHIFTKEYMASK)),
        kVK_Option: (.option, UInt(NX_DEVICELALTKEYMASK), UInt(NX_DEVICERALTKEYMASK)),
        kVK_RightOption: (.option, UInt(NX_DEVICERALTKEYMASK), UInt(NX_DEVICELALTKEYMASK)),
        kVK_Command: (.command, UInt(NX_DEVICELCMDKEYMASK), UInt(NX_DEVICERCMDKEYMASK)),
        kVK_RightCommand: (.command, UInt(NX_DEVICERCMDKEYMASK), UInt(NX_DEVICELCMDKEYMASK))
    ]
}

/// In-memory state for a focused test view. Its caller forwards individual AppKit events.
package struct KeyboardTestSession: Sendable {
    package static let eventCodes = Set(MacKeyCode.byVirtualKey.values)
    // The original test layout includes these indicators even though its virtual-key
    // translation has no entries for them. This includes the board-handled Fn.
    package static let keyCodes = eventCodes
        .union([0x47, 0x48, 0xb5, 0xb9, 0xba, 0xc7, 0xe6]).sorted()

    package private(set) var isActive = false
    package private(set) var pressed = Set<UInt8>()
    package private(set) var checked = Set<UInt8>()

    package init() {}

    package mutating func setActive(_ active: Bool) {
        isActive = active
        if !active { pressed.removeAll() }
    }

    package mutating func clearChecks() {
        checked.removeAll()
    }

    @MainActor
    @discardableResult
    package mutating func handle(_ event: NSEvent, trackedReleaseOnly: Bool = false) -> Bool {
        guard isActive, let key = MacKeyCode.action(for: event, held: pressed) else { return false }
        if trackedReleaseOnly, key.pressed || !pressed.contains(key.code) { return false }
        if key.pressed {
            checked.remove(key.code)
            pressed.insert(key.code)
        } else {
            pressed.remove(key.code)
            checked.insert(key.code)
        }
        return true
    }
}
