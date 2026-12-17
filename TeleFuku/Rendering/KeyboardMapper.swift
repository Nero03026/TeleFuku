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

    public var menuTitle: String {
        switch self {
        case .ctrlAltDel: return "傳送 Ctrl + Alt + Del"
        case .winKey: return "傳送 Win 開始鍵"
        case .altF4: return "傳送 Alt + F4"
        case .printScreen: return "傳送 PrtScn 螢幕擷取鍵"
        }
    }
}

/// Maps macOS virtual key codes (`NSEvent.keyCode`) to Windows RDP XT Scancodes via an O(1) flat 128-entry LUT.
public final class KeyboardMapper {
    public struct ScancodeSpec: Equatable, Hashable, Sendable {
        public let code: UInt16
        public let extended: Bool
        public init(_ code: UInt16, extended: Bool = false) {
            self.code = code
            self.extended = extended
        }
    }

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

    public static let smartMappedMacKeyCodes: Set<UInt16> = [
        UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_V), UInt16(kVK_ANSI_X),
        UInt16(kVK_ANSI_Z), UInt16(kVK_ANSI_A), UInt16(kVK_ANSI_F), UInt16(kVK_ANSI_S)
    ]

    /// Bitmask for O(1) smart-mapped key checks (all ANSI key codes < 64).
    private static let smartMappedBitmask: UInt64 = smartMappedMacKeyCodes.reduce(0) { $0 | (1 << UInt64($1)) }

    @inline(__always)
    public static func isSmartMappedKey(_ macKeyCode: UInt16) -> Bool {
        macKeyCode < 64 && (smartMappedBitmask & (1 << UInt64(macKeyCode))) != 0
    }

    /// O(1) flat 128-entry lookup table (zero Dictionary hashing on keystroke hot path).
    private static let fastLUT: ContiguousArray<ScancodeSpec?> = {
        var lut = ContiguousArray<ScancodeSpec?>(repeating: nil, count: 128)
        for (k, v) in macToRDPScancode where k < 128 { lut[Int(k)] = v }
        return lut
    }()

    @inline(__always)
    public static func lookupScancode(_ macKeyCode: UInt16) -> ScancodeSpec? {
        macKeyCode < 128 ? fastLUT[Int(macKeyCode)] : macToRDPScancode[macKeyCode]
    }

    @inline(__always)
    private static func ev(_ spec: ScancodeSpec, down: Bool) -> RDPKeyEvent {
        RDPKeyEvent(scancode: spec.code, isExtended: spec.extended, isKeyDown: down)
    }

    public static func mapKeyEvent(
        macKeyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isKeyDown: Bool,
        smartMapping: Bool
    ) -> [RDPKeyEvent] {
        guard let target = lookupScancode(macKeyCode) else { return [] }

        if smartMapping && modifiers.contains(.command) && !modifiers.contains(.control) && isSmartMappedKey(macKeyCode) {
            return isKeyDown
                ? [ev(leftWin, down: false), ev(leftCtrl, down: true), ev(target, down: true)]
                : [ev(target, down: false), ev(leftCtrl, down: false)]
        }
        return [ev(target, down: isKeyDown)]
    }

    public static func mapModifierEvent(
        macKeyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        smartMapping: Bool
    ) -> [RDPKeyEvent] {
        switch Int(macKeyCode) {
        case kVK_Shift:        return [ev(leftShift, down: modifiers.contains(.shift))]
        case kVK_RightShift:   return [ev(rightShift, down: modifiers.contains(.shift))]
        case kVK_Control:      return [ev(leftCtrl, down: modifiers.contains(.control))]
        case kVK_RightControl: return [ev(rightCtrl, down: modifiers.contains(.control))]
        case kVK_Option:       return [ev(leftAlt, down: modifiers.contains(.option))]
        case kVK_RightOption:  return [ev(rightAlt, down: modifiers.contains(.option))]
        case kVK_Command:      return smartMapping ? [] : [ev(leftWin, down: modifiers.contains(.command))]
        case kVK_RightCommand: return smartMapping ? [] : [ev(rightWin, down: modifiers.contains(.command))]
        case kVK_CapsLock:     return [RDPKeyEvent(scancode: 0x3A, isKeyDown: true), RDPKeyEvent(scancode: 0x3A, isKeyDown: false)]
        default:               return []
        }
    }

    public static let allModifierScancodes: [ScancodeSpec] = [
        leftCtrl, rightCtrl, leftAlt, rightAlt, leftShift, rightShift, leftWin, rightWin
    ]

    private static let cachedReleaseAllModifiers: [RDPKeyEvent] =
        allModifierScancodes.map { ev($0, down: false) }

    public static func releaseAllModifiersEvents() -> [RDPKeyEvent] {
        cachedReleaseAllModifiers
    }

    public static func scancodes(for action: SpecialShortcutAction) -> [RDPKeyEvent] {
        let chord: [ScancodeSpec] = switch action {
        case .ctrlAltDel:  [leftCtrl, leftAlt, deleteKey]
        case .winKey:      [leftWin]
        case .altF4:       [leftAlt, f4Key]
        case .printScreen: [printScreenKey]
        }
        // Guarantees LIFO press/release balance by construction: press 0..<n, release (n-1)...0
        return chord.map { ev($0, down: true) } + chord.reversed().map { ev($0, down: false) }
    }

    public static func isSystemShortcut(macKeyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let key = Int(macKeyCode)
        if modifiers.contains(.option) && key == kVK_Tab { return true }
        if modifiers.contains(.command) && (key == kVK_ANSI_D || key == kVK_ANSI_E || key == kVK_ANSI_L || key == kVK_ANSI_R) {
            return true
        }
        return false
    }

    /// Complete macOS ANSI/ISO Virtual KeyCode -> Windows RDP XT Scancode lookup table.
    public static let macToRDPScancode: [UInt16: ScancodeSpec] = [
        UInt16(kVK_Escape): .init(0x01), UInt16(kVK_F1): .init(0x3B), UInt16(kVK_F2): .init(0x3C),
        UInt16(kVK_F3): .init(0x3D), UInt16(kVK_F4): .init(0x3E), UInt16(kVK_F5): .init(0x3F),
        UInt16(kVK_F6): .init(0x40), UInt16(kVK_F7): .init(0x41), UInt16(kVK_F8): .init(0x42),
        UInt16(kVK_F9): .init(0x43), UInt16(kVK_F10): .init(0x44), UInt16(kVK_F11): .init(0x57),
        UInt16(kVK_F12): .init(0x58), UInt16(kVK_F13): .init(0x37, extended: true),
        UInt16(kVK_ANSI_Grave): .init(0x29), UInt16(kVK_ANSI_1): .init(0x02), UInt16(kVK_ANSI_2): .init(0x03),
        UInt16(kVK_ANSI_3): .init(0x04), UInt16(kVK_ANSI_4): .init(0x05), UInt16(kVK_ANSI_5): .init(0x06),
        UInt16(kVK_ANSI_6): .init(0x07), UInt16(kVK_ANSI_7): .init(0x08), UInt16(kVK_ANSI_8): .init(0x09),
        UInt16(kVK_ANSI_9): .init(0x0A), UInt16(kVK_ANSI_0): .init(0x0B), UInt16(kVK_ANSI_Minus): .init(0x0C),
        UInt16(kVK_ANSI_Equal): .init(0x0D), UInt16(kVK_Delete): .init(0x0E),
        UInt16(kVK_Tab): .init(0x0F), UInt16(kVK_ANSI_Q): .init(0x10), UInt16(kVK_ANSI_W): .init(0x11),
        UInt16(kVK_ANSI_E): .init(0x12), UInt16(kVK_ANSI_R): .init(0x13), UInt16(kVK_ANSI_T): .init(0x14),
        UInt16(kVK_ANSI_Y): .init(0x15), UInt16(kVK_ANSI_U): .init(0x16), UInt16(kVK_ANSI_I): .init(0x17),
        UInt16(kVK_ANSI_O): .init(0x18), UInt16(kVK_ANSI_P): .init(0x19), UInt16(kVK_ANSI_LeftBracket): .init(0x1A),
        UInt16(kVK_ANSI_RightBracket): .init(0x1B), UInt16(kVK_ANSI_Backslash): .init(0x2B),
        UInt16(kVK_CapsLock): .init(0x3A), UInt16(kVK_ANSI_A): .init(0x1E), UInt16(kVK_ANSI_S): .init(0x1F),
        UInt16(kVK_ANSI_D): .init(0x20), UInt16(kVK_ANSI_F): .init(0x21), UInt16(kVK_ANSI_G): .init(0x22),
        UInt16(kVK_ANSI_H): .init(0x23), UInt16(kVK_ANSI_J): .init(0x24), UInt16(kVK_ANSI_K): .init(0x25),
        UInt16(kVK_ANSI_L): .init(0x26), UInt16(kVK_ANSI_Semicolon): .init(0x27), UInt16(kVK_ANSI_Quote): .init(0x28),
        UInt16(kVK_Return): .init(0x1C),
        UInt16(kVK_ANSI_Z): .init(0x2C), UInt16(kVK_ANSI_X): .init(0x2D), UInt16(kVK_ANSI_C): .init(0x2E),
        UInt16(kVK_ANSI_V): .init(0x2F), UInt16(kVK_ANSI_B): .init(0x30), UInt16(kVK_ANSI_N): .init(0x31),
        UInt16(kVK_ANSI_M): .init(0x32), UInt16(kVK_ANSI_Comma): .init(0x33), UInt16(kVK_ANSI_Period): .init(0x34),
        UInt16(kVK_ANSI_Slash): .init(0x35), UInt16(kVK_Space): .init(0x39),
        UInt16(kVK_Help): .init(0x52, extended: true), UInt16(kVK_ForwardDelete): .init(0x53, extended: true),
        UInt16(kVK_Home): .init(0x47, extended: true), UInt16(kVK_End): .init(0x4F, extended: true),
        UInt16(kVK_PageUp): .init(0x49, extended: true), UInt16(kVK_PageDown): .init(0x51, extended: true),
        UInt16(kVK_UpArrow): .init(0x48, extended: true), UInt16(kVK_DownArrow): .init(0x50, extended: true),
        UInt16(kVK_LeftArrow): .init(0x4B, extended: true), UInt16(kVK_RightArrow): .init(0x4D, extended: true),
        UInt16(kVK_ANSI_KeypadClear): .init(0x45), UInt16(kVK_ANSI_KeypadDivide): .init(0x35, extended: true),
        UInt16(kVK_ANSI_KeypadMultiply): .init(0x37), UInt16(kVK_ANSI_KeypadMinus): .init(0x4A),
        UInt16(kVK_ANSI_KeypadPlus): .init(0x4E), UInt16(kVK_ANSI_KeypadEnter): .init(0x1C, extended: true),
        UInt16(kVK_ANSI_KeypadDecimal): .init(0x53), UInt16(kVK_ANSI_Keypad0): .init(0x52),
        UInt16(kVK_ANSI_Keypad1): .init(0x4F), UInt16(kVK_ANSI_Keypad2): .init(0x50),
        UInt16(kVK_ANSI_Keypad3): .init(0x51), UInt16(kVK_ANSI_Keypad4): .init(0x4B),
        UInt16(kVK_ANSI_Keypad5): .init(0x4C), UInt16(kVK_ANSI_Keypad6): .init(0x4D),
        UInt16(kVK_ANSI_Keypad7): .init(0x47), UInt16(kVK_ANSI_Keypad8): .init(0x48),
        UInt16(kVK_ANSI_Keypad9): .init(0x49)
    ]
}
