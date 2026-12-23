import Carbon.HIToolbox
import Foundation

enum GlobalHotKeyCommand: UInt32, CaseIterable {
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
    var region: HotKeyOption = .commandControl2
    var display: HotKeyOption = .commandControl3
    var window: HotKeyOption = .commandControl4
    var longCapture: HotKeyOption = .commandControl5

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

    typealias Register = (HotKeyOption, EventHotKeyID) -> (() -> Void)?
    private let register: Register
    private let usesCarbon: Bool
    private var unregister: [HotKeyOption: () -> Void] = [:]
    private var commands: [UInt32: GlobalHotKeyCommand] = [:]
    private var eventHandler: EventHandlerRef?
    private let signature: OSType = 0x43464748
    private(set) var preferences = HotKeyPreferences.defaults
    private(set) var unavailable: [GlobalHotKeyCommand] = []
    var onAvailabilityChanged: (() -> Void)?

    init(register: Register? = nil) {
        usesCarbon = register == nil
        self.register = register ?? { option, id in
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(option.keyCode, option.modifiers, id, GetApplicationEventTarget(), 0, &ref)
            guard status == noErr, let ref else { return nil }
            return { UnregisterEventHotKey(ref) }
        }
    }

    func stop() {
        unregister.values.forEach { $0() }
        unregister.removeAll()
        commands.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    func registerDefaults(_ saved: HotKeyPreferences = .load()) {
        _ = install(saved.hasDuplicates ? .defaults : saved, allowPartial: true)
    }

    @discardableResult
    func apply(_ preferences: HotKeyPreferences) -> Bool {
        guard !preferences.hasDuplicates else {
            onRegistrationFailure?(.region)
            return false
        }
        return install(preferences, allowPartial: false)
    }

    // Carbon IDs identify physical combinations so swaps can reuse live registrations.
    private func install(_ preferences: HotKeyPreferences, allowPartial: Bool) -> Bool {
        if usesCarbon && eventHandler == nil {
            installEventHandler()
            guard eventHandler != nil else {
                if allowPartial { self.preferences = preferences }
                unavailable = GlobalHotKeyCommand.allCases
                onAvailabilityChanged?()
                return false
            }
        }
        var pending: [HotKeyOption: () -> Void] = [:]
        var bindings: [UInt32: GlobalHotKeyCommand] = [:]
        var failed: [GlobalHotKeyCommand] = []
        for command in GlobalHotKeyCommand.allCases {
            let option = preferences.option(for: command)
            let id = EventHotKeyID(signature: signature, id: option.keyCode | (option.modifiers << 8))
            if let release = unregister[option] ?? register(option, id) {
                pending[option] = release
                bindings[id.id] = command
            } else {
                failed.append(command)
                onRegistrationFailure?(command)
            }
        }
        if !failed.isEmpty && !allowPartial {
            for (option, release) in pending where unregister[option] == nil { release() }
            return false
        }
        for (option, release) in unregister where pending[option] == nil { release() }
        unregister = pending
        commands = bindings
        self.preferences = preferences
        unavailable = failed
        onAvailabilityChanged?()
        return failed.isEmpty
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
                guard status == noErr, hotKeyID.signature == manager.signature else { return noErr }
                let id = hotKeyID.id
                Task { @MainActor in
                    guard let command = manager.commands[id] else { return }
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
