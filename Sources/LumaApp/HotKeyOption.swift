import LumaCore
import AppKit
import Carbon.HIToolbox

struct HotKeyOption: Hashable, Codable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32

    private init(_ keyCode: UInt32, _ modifiers: Int) {
        self.keyCode = keyCode
        self.modifiers = UInt32(modifiers)
    }

    static let commandShiftV = Self(9, cmdKey | shiftKey)
    static let commandShift2 = Self(19, cmdKey | shiftKey)
    static let commandShift3 = Self(20, cmdKey | shiftKey)
    static let commandShift4 = Self(21, cmdKey | shiftKey)
    static let commandShift5 = Self(23, cmdKey | shiftKey)
    static let commandOption2 = Self(19, cmdKey | optionKey)
    static let commandOption3 = Self(20, cmdKey | optionKey)
    static let commandOption4 = Self(21, cmdKey | optionKey)
    static let commandOption5 = Self(23, cmdKey | optionKey)
    static let commandControl2 = Self(19, cmdKey | controlKey)
    static let commandControl3 = Self(20, cmdKey | controlKey)
    static let commandControl4 = Self(21, cmdKey | controlKey)
    static let commandControl5 = Self(23, cmdKey | controlKey)
    static let commandControl6 = Self(22, cmdKey | controlKey)

    // Preserve the original string values for existing installations.
    private static let legacy: [(name: String, option: Self)] = [
        ("commandShift2", .commandShift2), ("commandShift3", .commandShift3),
        ("commandShift4", .commandShift4), ("commandShift5", .commandShift5),
        ("commandOption2", .commandOption2), ("commandOption3", .commandOption3),
        ("commandOption4", .commandOption4), ("commandOption5", .commandOption5),
        ("commandControl2", .commandControl2), ("commandControl3", .commandControl3),
        ("commandControl4", .commandControl4), ("commandControl5", .commandControl5)
    ]
    static let presets = legacy.map(\.option) + [.commandControl6]

    private static let modifierKeys: [(NSEvent.ModifierFlags, Int, String)] = [
        (.command, cmdKey, "⌘"), (.control, controlKey, "⌃"),
        (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧")
    ]

    static func modifierPreview(_ flags: NSEvent.ModifierFlags) -> String {
        modifierKeys.compactMap { flags.contains($0.0) ? $0.2 : nil }.joined(separator: " ")
    }

    init?(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        let mask = Self.modifierKeys.reduce(0) { flags.contains($1.0) ? $0 | $1.1 : $0 }
        guard Self.isValid(UInt32(keyCode), mask) else { return nil }
        self.init(UInt32(keyCode), mask)
    }

    private static func isValid(_ code: UInt32, _ mask: Int) -> Bool {
        keyNames[code] != nil && mask & (cmdKey | controlKey | optionKey) != 0
            && mask & ~(cmdKey | controlKey | optionKey | shiftKey) == 0
    }

    @MainActor var displayName: String {
        let symbols = Self.modifierKeys.compactMap { Int(modifiers) & $0.1 != 0 ? $0.2 : nil }
        let name = layoutName ?? Self.keyNames[keyCode].map { L10n.text($0) } ?? "?"
        return (symbols + [name]).joined(separator: " ")
    }

    // Use the active Latin layout for printable keys, even with an input method enabled.
    @MainActor private var layoutName: String? {
        guard keyCode < 48 && keyCode != 36 || keyCode == 50,
              let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        return withExtendedLifetime(source) {
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var state: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &state,
                characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return String(decoding: characters.prefix(length), as: UTF16.self).uppercased()
        }
    }

    // Carbon registers physical key positions. Keep names independent of Shift/Option output.
    private static let keyNames: [UInt32: String.LocalizationValue] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        10: "§", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
        45: "N", 46: "M", 47: ".", 48: "⇥", 49: "空格", 50: "`", 51: "⌫",
        65: "数字键盘 .", 67: "数字键盘 *", 69: "数字键盘 +", 71: "Clear", 75: "数字键盘 /",
        76: "⌤", 78: "数字键盘 -", 81: "数字键盘 =", 82: "数字键盘 0", 83: "数字键盘 1",
        84: "数字键盘 2", 85: "数字键盘 3", 86: "数字键盘 4", 87: "数字键盘 5", 88: "数字键盘 6",
        89: "数字键盘 7", 91: "数字键盘 8", 92: "数字键盘 9",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
        100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14",
        113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        115: "Home", 116: "Page Up", 117: "⌦", 119: "End", 121: "Page Down",
        123: "←", 124: "→", 125: "↓", 126: "↑"
    ]

    private enum CodingKeys: CodingKey { case keyCode, modifiers }

    init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self),
           let preset = Self.legacy.first(where: { $0.name == name }) {
            self = preset.option
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let code = try values.decode(UInt32.self, forKey: .keyCode)
        let mask = try values.decode(Int.self, forKey: .modifiers)
        guard Self.isValid(code, mask) else {
            throw DecodingError.dataCorruptedError(forKey: .keyCode, in: values, debugDescription: "无效的快捷键")
        }
        self.init(code, mask)
    }

    func encode(to encoder: Encoder) throws {
        if let preset = Self.legacy.first(where: { $0.option == self }) {
            var value = encoder.singleValueContainer()
            try value.encode(preset.name)
        } else {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(keyCode, forKey: .keyCode)
            try values.encode(modifiers, forKey: .modifiers)
        }
    }
}
