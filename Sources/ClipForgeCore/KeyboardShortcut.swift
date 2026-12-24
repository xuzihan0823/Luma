import Foundation

public enum ClipForgeShortcut: Equatable, Sendable {
    case copy
    case pin
    case save
    case ocr
    case translate
    case blur
    case close
}

public enum ClipForgeShortcutMatcher {
    public static func match(
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        command: Bool,
        option: Bool,
        control: Bool,
        shift: Bool
    ) -> ClipForgeShortcut? {
        if keyCode == 53 { return .close }
        guard command, !option, !control, !shift else { return nil }

        switch charactersIgnoringModifiers?.lowercased() {
        case "c": return .copy
        case "p": return .pin
        case "s": return .save
        case "o": return .ocr
        case "t": return .translate
        case "b": return .blur
        case "w": return .close
        default: break
        }

        switch keyCode {
        case 8: return .copy
        case 35: return .pin
        case 1: return .save
        case 31: return .ocr
        case 17: return .translate
        case 11: return .blur
        case 13: return .close
        default: return nil
        }
    }
}
