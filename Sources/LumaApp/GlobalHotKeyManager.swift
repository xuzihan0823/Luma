import Carbon.HIToolbox
import Foundation

enum GlobalHotKeyCommand: UInt32, CaseIterable {
    case region = 1
    case display = 2
    case window = 3
    case longCapture = 4
    case screenRecording = 5
    case clipboard = 6
}

struct HotKeyPreferences: Codable, Equatable, Sendable {
    var region: HotKeyOption = .commandControl2
    var display: HotKeyOption = .commandControl3
    var window: HotKeyOption = .commandControl4
    var longCapture: HotKeyOption = .commandControl5
    var clipboard: HotKeyOption = .commandShiftV
    var screenRecording: HotKeyOption = .commandControl6

    static let defaults = HotKeyPreferences()
    private static let userDefaultsKey = "ClipForge.hotKeyPreferences"

    static func load(from defaults: UserDefaults = .standard) -> HotKeyPreferences {
        guard let data = defaults.data(forKey: userDefaultsKey),
              let preferences = try? JSONDecoder().decode(HotKeyPreferences.self, from: data) else {
            return .defaults
        }
        return preferences
    }

    @discardableResult
    func save(to defaults: UserDefaults = .standard) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: Self.userDefaultsKey)
        return true
    }

    func option(for command: GlobalHotKeyCommand) -> HotKeyOption {
        switch command {
        case .region: return region
        case .display: return display
        case .window: return window
        case .longCapture: return longCapture
        case .clipboard: return clipboard
        case .screenRecording: return screenRecording
        }
    }

    mutating func set(_ option: HotKeyOption, for command: GlobalHotKeyCommand) {
        switch command {
        case .region: region = option
        case .display: display = option
        case .window: window = option
        case .longCapture: longCapture = option
        case .clipboard: clipboard = option
        case .screenRecording: screenRecording = option
        }
    }

    var hasDuplicates: Bool {
        Set([region, display, window, longCapture, screenRecording]).count != 5
    }
}

extension HotKeyPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        clipboard = try values.decodeIfPresent(HotKeyOption.self, forKey: .clipboard) ?? .commandShiftV
        region = try values.decode(HotKeyOption.self, forKey: .region)
        display = try values.decode(HotKeyOption.self, forKey: .display)
        window = try values.decode(HotKeyOption.self, forKey: .window)
        longCapture = try values.decode(HotKeyOption.self, forKey: .longCapture)
        // Only migrate missing keys. Ongoing edits must still detect collisions.
        let taken = [region, display, window, longCapture]
        screenRecording = try values.decodeIfPresent(HotKeyOption.self, forKey: .screenRecording)
            ?? [.commandControl6, .commandControl5, .commandControl4, .commandControl3, .commandControl2]
                .first { !taken.contains($0) } ?? .commandControl6
    }
}

@MainActor
final class GlobalHotKeyManager {
    var onCommand: ((GlobalHotKeyCommand) -> Void)?
    var onRecordedHotKey: ((HotKeyOption) -> Void)?
    private var recordedKeyDown: UInt32?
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
        recordedKeyDown = nil
        onRecordedHotKey = nil
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private(set) var clipboardEnabled = false
    private var activeCommands: [GlobalHotKeyCommand] {
        GlobalHotKeyCommand.allCases.filter { $0 != .clipboard || clipboardEnabled }
    }

    func setClipboardEnabled(_ value: Bool) {
        guard value != clipboardEnabled else { return }
        clipboardEnabled = value
        _ = install(preferences, allowPartial: true)
    }

    func conflicts(_ preferences: HotKeyPreferences) -> Bool {
        Set(activeCommands.map { preferences.option(for: $0) }).count != activeCommands.count
    }

    func registerDefaults(_ saved: HotKeyPreferences = .load()) {
        _ = install(saved.hasDuplicates ? .defaults : saved, allowPartial: true)
    }

    @discardableResult
    func apply(_ preferences: HotKeyPreferences) -> Bool {
        guard !conflicts(preferences) else {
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
                unavailable = activeCommands
                onAvailabilityChanged?()
                return false
            }
        }
        var pending: [HotKeyOption: () -> Void] = [:]
        var bindings: [UInt32: GlobalHotKeyCommand] = [:]
        var failed: [GlobalHotKeyCommand] = []
        for command in activeCommands {
            let option = preferences.option(for: command)
            let id = EventHotKeyID(signature: signature, id: option.keyCode | (option.modifiers << 8))
            if pending[option] == nil, let release = unregister[option] ?? register(option, id) {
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
        if let recordedKeyDown, bindings[recordedKeyDown] == nil { self.recordedKeyDown = nil }
        self.preferences = preferences
        unavailable = failed
        onAvailabilityChanged?()
        return failed.isEmpty
    }

    // Registered shortcuts arrive through Carbon instead of the settings window.
    func handleHotKey(id: UInt32, pressed: Bool) {
        guard pressed else {
            if recordedKeyDown == id { recordedKeyDown = nil }
            return
        }
        guard recordedKeyDown != id, let command = commands[id] else { return }
        if let onRecordedHotKey {
            recordedKeyDown = id
            onRecordedHotKey(preferences.option(for: command))
        } else {
            onCommand?(command)
        }
    }

    private func installEventHandler() {
        var eventTypes = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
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
                let pressed = GetEventKind(event) == kEventHotKeyPressed
                MainActor.assumeIsolated { manager.handleHotKey(id: id, pressed: pressed) }
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            userData,
            &eventHandler
        )
        if status != noErr {
            NSLog("Luma 全局热键事件处理器安装失败：\(status)")
            eventHandler = nil
        }
    }
}
