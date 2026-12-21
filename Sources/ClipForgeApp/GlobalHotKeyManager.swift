import Carbon.HIToolbox
import Foundation

enum GlobalHotKeyCommand: UInt32 {
    case region = 1
    case display = 2
    case window = 3
    case longCapture = 4
}

enum HotKeyOption: String, CaseIterable, Codable {
    case commandShift2
    case commandShift3
    case commandShift4
    case commandShift5
    case commandOption2
    case commandOption3
    case commandOption4
    case commandOption5
    case commandControl2
    case commandControl3
    case commandControl4
    case commandControl5

    var keyCode: UInt32 {
        switch self {
        case .commandShift2, .commandOption2, .commandControl2: return 19
        case .commandShift3, .commandOption3, .commandControl3: return 20
        case .commandShift4, .commandOption4, .commandControl4: return 21
        case .commandShift5, .commandOption5, .commandControl5: return 23
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .commandShift2, .commandShift3, .commandShift4, .commandShift5:
            return UInt32(cmdKey | shiftKey)
        case .commandOption2, .commandOption3, .commandOption4, .commandOption5:
            return UInt32(cmdKey | optionKey)
        case .commandControl2, .commandControl3, .commandControl4, .commandControl5:
            return UInt32(cmdKey | controlKey)
        }
    }

    var displayName: String {
        switch self {
        case .commandShift2: return "⌘ ⇧ 2"
        case .commandShift3: return "⌘ ⇧ 3"
        case .commandShift4: return "⌘ ⇧ 4"
        case .commandShift5: return "⌘ ⇧ 5"
        case .commandOption2: return "⌘ ⌥ 2"
        case .commandOption3: return "⌘ ⌥ 3"
        case .commandOption4: return "⌘ ⌥ 4"
        case .commandOption5: return "⌘ ⌥ 5"
        case .commandControl2: return "⌘ ⌃ 2"
        case .commandControl3: return "⌘ ⌃ 3"
        case .commandControl4: return "⌘ ⌃ 4"
        case .commandControl5: return "⌘ ⌃ 5"
        }
    }
}

struct HotKeyPreferences: Codable, Equatable, Sendable {
    var region: HotKeyOption = .commandShift2
    var display: HotKeyOption = .commandShift3
    var window: HotKeyOption = .commandShift4
    var longCapture: HotKeyOption = .commandShift5

    static let defaults = HotKeyPreferences()
    private static let userDefaultsKey = "ClipForge.hotKeyPreferences"

    static func load() -> HotKeyPreferences {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey),
              let preferences = try? JSONDecoder().decode(HotKeyPreferences.self, from: data) else {
            return .defaults
        }
        return preferences
    }

    @discardableResult
    func save() -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        UserDefaults.standard.set(data, forKey: Self.userDefaultsKey)
        return true
    }

    func option(for command: GlobalHotKeyCommand) -> HotKeyOption {
        switch command {
        case .region: return region
        case .display: return display
        case .window: return window
        case .longCapture: return longCapture
        }
    }

    mutating func set(_ option: HotKeyOption, for command: GlobalHotKeyCommand) {
        switch command {
        case .region: region = option
        case .display: display = option
        case .window: window = option
        case .longCapture: longCapture = option
        }
    }

    var hasDuplicates: Bool {
        Set([region, display, window, longCapture]).count != 4
    }
}

@MainActor
final class GlobalHotKeyManager {
    var onCommand: ((GlobalHotKeyCommand) -> Void)?
    var onRegistrationFailure: ((GlobalHotKeyCommand) -> Void)?

    private var hotKeys: [UInt32: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private let signature: OSType = 0x43464748
    private(set) var preferences = HotKeyPreferences.defaults

    init() {
        installEventHandler()
    }

    func stop() {
        stopHotKeys()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    func registerDefaults() {
        _ = apply(HotKeyPreferences.load())
    }

    @discardableResult
    func apply(_ preferences: HotKeyPreferences) -> Bool {
        guard !preferences.hasDuplicates else {
            onRegistrationFailure?(.region)
            return false
        }
        let previousPreferences = self.preferences
        stopHotKeys()
        let registration = registerAll(preferences)
        if registration.failedCommand == nil {
            hotKeys = registration.refs
            self.preferences = preferences
            return true
        }

        let failedCommand = registration.failedCommand!
        let restoration = registerAll(previousPreferences)
        hotKeys = restoration.refs
        if restoration.failedCommand == nil {
            self.preferences = previousPreferences
        }
        onRegistrationFailure?(failedCommand)
        return false
    }

    private func stopHotKeys() {
        hotKeys.values.forEach { UnregisterEventHotKey($0) }
        hotKeys.removeAll()
    }

    private func registerAll(_ preferences: HotKeyPreferences) -> (refs: [UInt32: EventHotKeyRef], failedCommand: GlobalHotKeyCommand?) {
        var refs: [UInt32: EventHotKeyRef] = [:]
        for command in [GlobalHotKeyCommand.region, .display, .window, .longCapture] {
            let option = preferences.option(for: command)
            let hotKeyID = EventHotKeyID(signature: signature, id: command.rawValue)
            var hotKeyRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                option.keyCode,
                option.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if status == noErr, let hotKeyRef {
                refs[command.rawValue] = hotKeyRef
            } else {
                refs.values.forEach { UnregisterEventHotKey($0) }
                return ([:], command)
            }
        }
        return (refs, nil)
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return noErr }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr,
                      hotKeyID.signature == manager.signature,
                      let command = GlobalHotKeyCommand(rawValue: hotKeyID.id) else { return noErr }
                Task { @MainActor in
                    manager.onCommand?(command)
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandler
        )
        if status != noErr {
            NSLog("ClipForge 全局热键事件处理器安装失败：\(status)")
            eventHandler = nil
        }
    }
}
