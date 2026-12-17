import AppKit
import Carbon.HIToolbox
import Foundation

/// Represents a single Windows RDP keyboard scancode event.
public struct RDPKeyEvent: Equatable, Sendable {
    public let scancode: UInt16
    public let isExtended: Bool
    public let isKeyDown: Bool

    public init(scancode: UInt16, isExtended: Bool = false, isKeyDown: Bool) {
        self.scancode = scancode
        self.isExtended = isExtended
        self.isKeyDown = isKeyDown
    }
}

public enum SpecialShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case ctrlAltDel = "Ctrl+Alt+Del"
    case winKey = "Win"
    case altF4 = "Alt+F4"
    case printScreen = "PrtScn"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .ctrlAltDel: return "lock.shield"
        case .winKey: return "square.grid.2x2"
        case .altF4: return "xmark.rectangle"
        case .printScreen: return "camera.viewfinder"
        }
    }
}

/// Maps macOS virtual key codes (`NSEvent.keyCode`) to Windows RDP XT Scancodes,
/// supporting both "Mac Smart Mapping" (⌘+C/V/X/Z/A/F/S -> Ctrl+...) and "Raw Scancode Passthrough".
public final class KeyboardMapper {
    public struct ScancodeSpec: Equatable, Hashable, Sendable {
        public let code: UInt16
        public let extended: Bool
        public init(_ code: UInt16, extended: Bool = false) {
            self.code = code
            self.extended = extended
        }
    }

    // Commonly used Windows XT Scancodes
    public static let leftCtrl = ScancodeSpec(0x1D)
    public static let rightCtrl = ScancodeSpec(0x1D, extended: true)
    public static let leftShift = ScancodeSpec(0x2A)
    public static let rightShift = ScancodeSpec(0x36)
    public static let leftAlt = ScancodeSpec(0x38)
    public static let rightAlt = ScancodeSpec(0x38, extended: true)
    public static let leftWin = ScancodeSpec(0x5B, extended: true)
    public static let rightWin = ScancodeSpec(0x5C, extended: true)
    public static let deleteKey = ScancodeSpec(0x53, extended: true)
    public static let f4Key = ScancodeSpec(0x3E)
    public static let printScreenKey = ScancodeSpec(0x37, extended: true)

    /// Keys remapped from Command (⌘) to Ctrl in Mac Smart Mapping mode (SPEC Section 3.6)
    public static let smartMappedMacKeyCodes: Set<UInt16> = [
        UInt16(kVK_ANSI_C),
        UInt16(kVK_ANSI_V),
        UInt16(kVK_ANSI_X),
        UInt16(kVK_ANSI_Z),
        UInt16(kVK_ANSI_A),
        UInt16(kVK_ANSI_F),
        UInt16(kVK_ANSI_S)
    ]

    /// Translates a macOS keyDown/keyUp event into one or more RDP scancode events.
    public static func mapKeyEvent(
        macKeyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isKeyDown: Bool,
        smartMapping: Bool
    ) -> [RDPKeyEvent] {
        guard let target = macToRDPScancode[macKeyCode] else {
            return []
        }

        let hasCommand = modifiers.contains(.command)
        let hasCtrl = modifiers.contains(.control)

        // Mac Smart Mapping: ⌘ + C/V/X/Z/A/F/S -> Ctrl + C/V/X/Z/A/F/S
        if smartMapping && hasCommand && !hasCtrl && smartMappedMacKeyCodes.contains(macKeyCode) {
            if isKeyDown {
                return [
                    RDPKeyEvent(scancode: leftWin.code, isExtended: leftWin.extended, isKeyDown: false),
                    RDPKeyEvent(scancode: leftCtrl.code, isExtended: leftCtrl.extended, isKeyDown: true),
                    RDPKeyEvent(scancode: target.code, isExtended: target.extended, isKeyDown: true)
                ]
            } else {
                return [
                    RDPKeyEvent(scancode: target.code, isExtended: target.extended, isKeyDown: false),
                    RDPKeyEvent(scancode: leftCtrl.code, isExtended: leftCtrl.extended, isKeyDown: false)
                ]
            }
        }

        return [RDPKeyEvent(scancode: target.code, isExtended: target.extended, isKeyDown: isKeyDown)]
    }

    /// Translates modifier flag changes (`flagsChanged`).
    /// In Smart Mapping mode, Command is held locally unless paired with non-smart keys (or can be sent as Win on raw mode).
    public static func mapModifierEvent(
        macKeyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        smartMapping: Bool
    ) -> [RDPKeyEvent] {
        switch Int(macKeyCode) {
        case kVK_Shift:
            return [RDPKeyEvent(scancode: leftShift.code, isExtended: false, isKeyDown: modifiers.contains(.shift))]
        case kVK_RightShift:
            return [RDPKeyEvent(scancode: rightShift.code, isExtended: false, isKeyDown: modifiers.contains(.shift))]
        case kVK_Control:
            return [RDPKeyEvent(scancode: leftCtrl.code, isExtended: false, isKeyDown: modifiers.contains(.control))]
        case kVK_RightControl:
            return [RDPKeyEvent(scancode: rightCtrl.code, isExtended: true, isKeyDown: modifiers.contains(.control))]
        case kVK_Option:
            return [RDPKeyEvent(scancode: leftAlt.code, isExtended: false, isKeyDown: modifiers.contains(.option))]
        case kVK_RightOption:
            return [RDPKeyEvent(scancode: rightAlt.code, isExtended: true, isKeyDown: modifiers.contains(.option))]
        case kVK_Command:
            if smartMapping {
                // Suppress raw Win key down in Smart Mapping so ⌘+C doesn't pop Start Menu
                return []
            }
            return [RDPKeyEvent(scancode: leftWin.code, isExtended: true, isKeyDown: modifiers.contains(.command))]
        case kVK_RightCommand:
            if smartMapping {
                return []
            }
            return [RDPKeyEvent(scancode: rightWin.code, isExtended: true, isKeyDown: modifiers.contains(.command))]
        case kVK_CapsLock:
            return [
                RDPKeyEvent(scancode: 0x3A, isExtended: false, isKeyDown: true),
                RDPKeyEvent(scancode: 0x3A, isExtended: false, isKeyDown: false)
            ]
        default:
            return []
        }
    }

    /// All 8 Windows modifier scancodes used to cleanly release stuck modifiers on focus loss or reset.
    public static let allModifierScancodes: [ScancodeSpec] = [
        leftCtrl, rightCtrl,
        leftAlt, rightAlt,
        leftShift, rightShift,
        leftWin, rightWin
    ]

    public static func releaseAllModifiersEvents() -> [RDPKeyEvent] {
        allModifierScancodes.map { RDPKeyEvent(scancode: $0.code, isExtended: $0.extended, isKeyDown: false) }
    }

    /// Generates exact scancode press/release sequences for the Floating Action Toolbar buttons.
    public static func scancodes(for action: SpecialShortcutAction) -> [RDPKeyEvent] {
        switch action {
        case .ctrlAltDel:
            return [
                RDPKeyEvent(scancode: leftCtrl.code, isExtended: false, isKeyDown: true),
                RDPKeyEvent(scancode: leftAlt.code, isExtended: false, isKeyDown: true),
                RDPKeyEvent(scancode: deleteKey.code, isExtended: true, isKeyDown: true),
                RDPKeyEvent(scancode: deleteKey.code, isExtended: true, isKeyDown: false),
                RDPKeyEvent(scancode: leftAlt.code, isExtended: false, isKeyDown: false),
                RDPKeyEvent(scancode: leftCtrl.code, isExtended: false, isKeyDown: false)
            ]
        case .winKey:
            return [
                RDPKeyEvent(scancode: leftWin.code, isExtended: true, isKeyDown: true),
                RDPKeyEvent(scancode: leftWin.code, isExtended: true, isKeyDown: false)
            ]
        case .altF4:
            return [
                RDPKeyEvent(scancode: leftAlt.code, isExtended: false, isKeyDown: true),
                RDPKeyEvent(scancode: f4Key.code, isExtended: false, isKeyDown: true),
                RDPKeyEvent(scancode: f4Key.code, isExtended: false, isKeyDown: false),
                RDPKeyEvent(scancode: leftAlt.code, isExtended: false, isKeyDown: false)
            ]
        case .printScreen:
            return [
                RDPKeyEvent(scancode: printScreenKey.code, isExtended: true, isKeyDown: true),
                RDPKeyEvent(scancode: printScreenKey.code, isExtended: true, isKeyDown: false)
            ]
        }
    }

    /// Checks whether a key combination represents a Windows system shortcut that should be intercepted
    /// when `captureSystemShortcuts` is enabled (Alt+Tab, Win+D, Win+E, etc.).
    public static func isSystemShortcut(macKeyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let altPressed = modifiers.contains(.option)
        let cmdPressed = modifiers.contains(.command)
        let key = Int(macKeyCode)

        if altPressed && key == kVK_Tab { return true }
        if cmdPressed && (key == kVK_ANSI_D || key == kVK_ANSI_E || key == kVK_ANSI_L || key == kVK_ANSI_R) {
            return true
        }
        return false
    }

    /// Complete macOS ANSI/ISO Virtual KeyCode -> Windows RDP XT Scancode lookup table.
    public static let macToRDPScancode: [UInt16: ScancodeSpec] = [
        // Row 1: Escape & Function keys
        UInt16(kVK_Escape): ScancodeSpec(0x01),
        UInt16(kVK_F1): ScancodeSpec(0x3B),
        UInt16(kVK_F2): ScancodeSpec(0x3C),
        UInt16(kVK_F3): ScancodeSpec(0x3D),
        UInt16(kVK_F4): ScancodeSpec(0x3E),
        UInt16(kVK_F5): ScancodeSpec(0x3F),
        UInt16(kVK_F6): ScancodeSpec(0x40),
        UInt16(kVK_F7): ScancodeSpec(0x41),
        UInt16(kVK_F8): ScancodeSpec(0x42),
        UInt16(kVK_F9): ScancodeSpec(0x43),
        UInt16(kVK_F10): ScancodeSpec(0x44),
        UInt16(kVK_F11): ScancodeSpec(0x57),
        UInt16(kVK_F12): ScancodeSpec(0x58),
        UInt16(kVK_F13): ScancodeSpec(0x37, extended: true), // PrtScn on Mac keyboards

        // Number row
        UInt16(kVK_ANSI_Grave): ScancodeSpec(0x29),
        UInt16(kVK_ANSI_1): ScancodeSpec(0x02),
        UInt16(kVK_ANSI_2): ScancodeSpec(0x03),
        UInt16(kVK_ANSI_3): ScancodeSpec(0x04),
        UInt16(kVK_ANSI_4): ScancodeSpec(0x05),
        UInt16(kVK_ANSI_5): ScancodeSpec(0x06),
        UInt16(kVK_ANSI_6): ScancodeSpec(0x07),
        UInt16(kVK_ANSI_7): ScancodeSpec(0x08),
        UInt16(kVK_ANSI_8): ScancodeSpec(0x09),
        UInt16(kVK_ANSI_9): ScancodeSpec(0x0A),
        UInt16(kVK_ANSI_0): ScancodeSpec(0x0B),
        UInt16(kVK_ANSI_Minus): ScancodeSpec(0x0C),
        UInt16(kVK_ANSI_Equal): ScancodeSpec(0x0D),
        UInt16(kVK_Delete): ScancodeSpec(0x0E), // Backspace

        // QWERTY row
        UInt16(kVK_Tab): ScancodeSpec(0x0F),
        UInt16(kVK_ANSI_Q): ScancodeSpec(0x10),
        UInt16(kVK_ANSI_W): ScancodeSpec(0x11),
        UInt16(kVK_ANSI_E): ScancodeSpec(0x12),
        UInt16(kVK_ANSI_R): ScancodeSpec(0x13),
        UInt16(kVK_ANSI_T): ScancodeSpec(0x14),
        UInt16(kVK_ANSI_Y): ScancodeSpec(0x15),
        UInt16(kVK_ANSI_U): ScancodeSpec(0x16),
        UInt16(kVK_ANSI_I): ScancodeSpec(0x17),
        UInt16(kVK_ANSI_O): ScancodeSpec(0x18),
        UInt16(kVK_ANSI_P): ScancodeSpec(0x19),
        UInt16(kVK_ANSI_LeftBracket): ScancodeSpec(0x1A),
        UInt16(kVK_ANSI_RightBracket): ScancodeSpec(0x1B),
        UInt16(kVK_ANSI_Backslash): ScancodeSpec(0x2B),

        // ASDF row
        UInt16(kVK_CapsLock): ScancodeSpec(0x3A),
        UInt16(kVK_ANSI_A): ScancodeSpec(0x1E),
        UInt16(kVK_ANSI_S): ScancodeSpec(0x1F),
        UInt16(kVK_ANSI_D): ScancodeSpec(0x20),
        UInt16(kVK_ANSI_F): ScancodeSpec(0x21),
        UInt16(kVK_ANSI_G): ScancodeSpec(0x22),
        UInt16(kVK_ANSI_H): ScancodeSpec(0x23),
        UInt16(kVK_ANSI_J): ScancodeSpec(0x24),
        UInt16(kVK_ANSI_K): ScancodeSpec(0x25),
        UInt16(kVK_ANSI_L): ScancodeSpec(0x26),
        UInt16(kVK_ANSI_Semicolon): ScancodeSpec(0x27),
        UInt16(kVK_ANSI_Quote): ScancodeSpec(0x28),
        UInt16(kVK_Return): ScancodeSpec(0x1C),

        // ZXCV row
        UInt16(kVK_ANSI_Z): ScancodeSpec(0x2C),
        UInt16(kVK_ANSI_X): ScancodeSpec(0x2D),
        UInt16(kVK_ANSI_C): ScancodeSpec(0x2E),
        UInt16(kVK_ANSI_V): ScancodeSpec(0x2F),
        UInt16(kVK_ANSI_B): ScancodeSpec(0x30),
        UInt16(kVK_ANSI_N): ScancodeSpec(0x31),
        UInt16(kVK_ANSI_M): ScancodeSpec(0x32),
        UInt16(kVK_ANSI_Comma): ScancodeSpec(0x33),
        UInt16(kVK_ANSI_Period): ScancodeSpec(0x34),
        UInt16(kVK_ANSI_Slash): ScancodeSpec(0x35),
        UInt16(kVK_Space): ScancodeSpec(0x39),

        // Navigation cluster
        UInt16(kVK_Help): ScancodeSpec(0x52, extended: true), // Insert
        UInt16(kVK_ForwardDelete): ScancodeSpec(0x53, extended: true),
        UInt16(kVK_Home): ScancodeSpec(0x47, extended: true),
        UInt16(kVK_End): ScancodeSpec(0x4F, extended: true),
        UInt16(kVK_PageUp): ScancodeSpec(0x49, extended: true),
        UInt16(kVK_PageDown): ScancodeSpec(0x51, extended: true),

        // Arrow keys
        UInt16(kVK_UpArrow): ScancodeSpec(0x48, extended: true),
        UInt16(kVK_DownArrow): ScancodeSpec(0x50, extended: true),
        UInt16(kVK_LeftArrow): ScancodeSpec(0x4B, extended: true),
        UInt16(kVK_RightArrow): ScancodeSpec(0x4D, extended: true),

        // Numpad
        UInt16(kVK_ANSI_KeypadClear): ScancodeSpec(0x45),
        UInt16(kVK_ANSI_KeypadDivide): ScancodeSpec(0x35, extended: true),
        UInt16(kVK_ANSI_KeypadMultiply): ScancodeSpec(0x37),
        UInt16(kVK_ANSI_KeypadMinus): ScancodeSpec(0x4A),
        UInt16(kVK_ANSI_KeypadPlus): ScancodeSpec(0x4E),
        UInt16(kVK_ANSI_KeypadEnter): ScancodeSpec(0x1C, extended: true),
        UInt16(kVK_ANSI_KeypadDecimal): ScancodeSpec(0x53),
        UInt16(kVK_ANSI_Keypad0): ScancodeSpec(0x52),
        UInt16(kVK_ANSI_Keypad1): ScancodeSpec(0x4F),
        UInt16(kVK_ANSI_Keypad2): ScancodeSpec(0x50),
        UInt16(kVK_ANSI_Keypad3): ScancodeSpec(0x51),
        UInt16(kVK_ANSI_Keypad4): ScancodeSpec(0x4B),
        UInt16(kVK_ANSI_Keypad5): ScancodeSpec(0x4C),
        UInt16(kVK_ANSI_Keypad6): ScancodeSpec(0x4D),
        UInt16(kVK_ANSI_Keypad7): ScancodeSpec(0x47),
        UInt16(kVK_ANSI_Keypad8): ScancodeSpec(0x48),
        UInt16(kVK_ANSI_Keypad9): ScancodeSpec(0x49)
    ]
}
