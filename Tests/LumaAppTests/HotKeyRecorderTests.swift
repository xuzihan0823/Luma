import AppKit
import Testing
@testable import LumaApp

@MainActor
struct HotKeyRecorderTests {
    @Test func oldPresetsAndNewCombinationsRoundTrip() throws {
        let suite = "Luma.HotKeys.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let json = #"{"region":"commandShift4","display":"commandOption3","window":"commandControl4","longCapture":"commandShift5"}"#
        defaults.set(Data(json.utf8), forKey: "ClipForge.hotKeyPreferences")
        var prefs = HotKeyPreferences.load(from: defaults)
        #expect(prefs == HotKeyPreferences(region: .commandShift4, display: .commandOption3,
                                           window: .commandControl4, longCapture: .commandShift5))
        #expect(HotKeyOption(keyCode: 21, flags: [.command, .shift, .capsLock]) == prefs.region)
        prefs.region = try #require(HotKeyOption(keyCode: 1, flags: [.option, .shift]))
        prefs.display = try #require(HotKeyOption(keyCode: 123, flags: [.command, .numericPad, .function]))
        #expect(prefs.region.displayName.hasPrefix("⌥ ⇧ "))
        #expect(prefs.display.displayName == "⌘ ←")
        #expect(prefs.save(to: defaults))
        #expect(HotKeyPreferences.load(from: defaults) == prefs)
        #expect(HotKeyOption(keyCode: 1, flags: []) == nil)
        #expect(HotKeyOption(keyCode: 1, flags: .shift) == nil)
        #expect(HotKeyOption(keyCode: 53, flags: .command) == nil)
        #expect(HotKeyOption(keyCode: 55, flags: .command) == nil)
        for invalid in [#"{"keyCode":1,"modifiers":0}"#, #"{"keyCode":257,"modifiers":256}"#] {
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(HotKeyOption.self, from: Data(invalid.utf8))
            }
        }
    }

    @Test func windowRecordsOnlyDuringSession() throws {
        _ = NSApplication.shared
        let suite = "Luma.Recording.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let busy = try #require(HotKeyOption(keyCode: 1, flags: [.control, .shift]))
        let manager = GlobalHotKeyManager { option, _ in
            guard option != busy else { return nil }
            return {}
        }
        manager.registerDefaults(.defaults)
        defer { manager.stop() }
        let model = SettingsViewModel(hotKeyManager: manager, translationDefaults: defaults)
        let controller = SettingsWindowController(viewModel: model)
        let window = controller.prepareWindow(tab: .hotKeys, above: nil)
        window.alphaValue = 0
        window.orderFrontRegardless()

        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown, repeating: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: code))
        }
        model.beginHotKeyRecording(.longCapture)
        window.sendEvent(try key(58, .option, type: .flagsChanged))
        #expect(model.recordingHint.contains("⌥"))
        window.sendEvent(try key(1))
        #expect(model.recordingCommand == .longCapture)
        window.sendEvent(try key(53))
        #expect(model.recordingCommand == nil)
        #expect(model.currentHotKeys == .defaults)
        #expect(manager.onRecordedHotKey == nil)

        model.beginHotKeyRecording(.window)
        let commandW = try key(13, .command)
        #expect(window.performKeyEquivalent(with: commandW))
        #expect(window.isVisible)
        #expect(model.currentHotKeys.window == HotKeyOption(keyCode: 13, flags: .command))
        #expect(model.recordingCommand == nil)
        let repeated = try key(13, .command, repeating: true)
        #expect(window.performKeyEquivalent(with: repeated))
        #expect(window.isVisible)
        #expect(!model.handleRecordingEvent(commandW))
        #expect(!model.handleRecordingEvent(repeated))
        #expect(manager.preferences == .defaults)

        model.saveHotKeys(to: defaults)
        let saved = model.currentHotKeys
        #expect(HotKeyPreferences.load(from: defaults) == saved)
        model.beginHotKeyRecording(.region)
        window.sendEvent(try key(1, [.control, .shift]))
        #expect(model.currentHotKeys.region == busy)
        model.saveHotKeys(to: defaults)
        #expect(model.hotKeyStatus?.isError == true)
        #expect(manager.preferences == saved)
        #expect(HotKeyPreferences.load(from: defaults) == saved)

        model.beginHotKeyRecording(.display)
        model.selectedTab = .general
        #expect(model.recordingCommand == nil)
        model.selectedTab = .hotKeys
        model.beginHotKeyRecording(.region)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        #expect(model.recordingCommand == nil)
        model.beginHotKeyRecording(.region)
        window.close()
        #expect(manager.onRecordedHotKey == nil)
    }

    @Test func liveShortcutCanBeRecordedAndSwappedWithoutCapturing() throws {
        let suite = "Luma.LiveRecording.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var ids = [HotKeyOption: UInt32]()
        let manager = GlobalHotKeyManager { option, id in
            ids[option] = id.id
            return {}
        }
        defer { manager.stop() }
        manager.registerDefaults(.defaults)
        let model = SettingsViewModel(hotKeyManager: manager, translationDefaults: defaults)
        model.selectedTab = .hotKeys
        var fired = [GlobalHotKeyCommand]()
        manager.onCommand = { fired.append($0) }
        let region = try #require(ids[.commandControl2])
        let display = try #require(ids[.commandControl3])
        model.beginHotKeyRecording(.display)
        manager.handleHotKey(id: region, pressed: true)
        manager.handleHotKey(id: region, pressed: true)
        manager.handleHotKey(id: region, pressed: false)
        #expect(fired.isEmpty)
        #expect(model.recordingCommand == nil)
        #expect(model.currentHotKeys.hasDuplicates)
        #expect(model.hotKeyStatus?.isError == true)
        model.saveHotKeys(to: defaults)
        #expect(manager.preferences == .defaults)
        model.beginHotKeyRecording(.region)
        manager.handleHotKey(id: display, pressed: true)
        manager.handleHotKey(id: display, pressed: false)
        #expect(fired.isEmpty)
        model.saveHotKeys(to: defaults)
        #expect(model.hotKeyStatus?.isError == false)
        #expect(HotKeyPreferences.load(from: defaults) == model.currentHotKeys)
        manager.handleHotKey(id: region, pressed: true)
        #expect(fired == [.display])
    }
}

extension HotKeyRecorderTests {
    @Test func disabledShortcutsReleaseKeysAndSurviveRestart() throws {
        let suite = "Luma.ShortcutSwitch.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var active = [HotKeyOption: UInt32]()
        let manager = GlobalHotKeyManager { option, id in
            active[option] = id.id
            return { active.removeValue(forKey: option) }
        }
        defer { manager.stop() }
        manager.registerDefaults(.defaults)
        manager.setClipboardEnabled(true)
        let model = SettingsViewModel(hotKeyManager: manager, translationDefaults: defaults)
        model.selectedTab = .hotKeys
        var fired = [GlobalHotKeyCommand]()
        manager.onCommand = { fired.append($0) }
        let oldID = try #require(active[.commandControl2])
        model.beginHotKeyRecording(.region)
        model.setHotKeyEnabled(false, for: .region)
        #expect(manager.onRecordedHotKey == nil)
        model.beginHotKeyRecording(.region)
        #expect(model.recordingCommand == nil)
        model.setHotKeyEnabled(false, for: .clipboard)
        #expect(active.count == 6)
        model.saveHotKeys(to: defaults)
        #expect(active.count == 4)
        #expect(active[.commandControl2] == nil && active[.commandShiftV] == nil)
        manager.handleHotKey(id: oldID, pressed: true)
        #expect(fired.isEmpty)
        manager.setClipboardEnabled(false)
        manager.setClipboardEnabled(true)
        #expect(active[.commandShiftV] == nil)

        model.setHotKey(.commandControl2, for: .display)
        model.saveHotKeys(to: defaults)
        manager.registerDefaults(.load(from: defaults))
        #expect(manager.preferences.region == .commandControl2)
        #expect(manager.preferences.disabled == [.region, .clipboard])
        manager.handleHotKey(id: oldID, pressed: true)
        #expect(fired == [.display])
        model.setHotKeyEnabled(true, for: .region)
        #expect(model.hotKeyStatus?.isError == true)
        model.saveHotKeys(to: defaults)
        #expect(manager.preferences.disabled.contains(.region))
        model.setHotKey(.commandControl3, for: .display)
        model.setHotKeysEnabled(false)
        model.saveHotKeys(to: defaults)
        manager.registerDefaults(.load(from: defaults))
        #expect(active.isEmpty && manager.unavailable.isEmpty)
        #expect(!manager.preferences.enabled && manager.preferences.disabled == [.clipboard])
        model.setHotKeysEnabled(true)
        model.saveHotKeys(to: defaults)
        #expect(active.count == 5 && active[.commandShiftV] == nil)
        manager.handleHotKey(id: oldID, pressed: true)
        #expect(fired == [.display, .region])
    }
}
