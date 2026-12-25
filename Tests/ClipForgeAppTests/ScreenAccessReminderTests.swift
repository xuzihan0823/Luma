import AppKit
import Testing
@testable import ClipForgeApp

@MainActor
struct ScreenAccessReminderTests {
    @Test func remindOncePerLossAcrossRestarts() throws {
        let suite = "Luma.Reminders.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reminder = ScreenAccessReminder(defaults: defaults)
        #expect(reminder.shouldPresentOnLaunch(authorized: false, progress: nil))
        defaults.set(true, forKey: PermissionGuideController.didShowUserDefaultsKey)
        #expect(!reminder.shouldPresentOnLaunch(authorized: false, progress: nil))
        #expect(!reminder.shouldPresentOnLaunch(authorized: false, progress: .deferred))
        #expect(!reminder.shouldPresentOnLaunch(authorized: false, progress: .waitingForPermission))
        #expect(reminder.shouldPresentOnLaunch(authorized: false, progress: .completed))
        #expect(reminder.shouldPresentOnLaunch(authorized: false, progress: .skipped))

        reminder.record(authorized: false, guideVisible: true)
        #expect(!reminder.shouldPresentOnLaunch(authorized: false, progress: .completed))
        reminder.record(authorized: true)
        #expect(!reminder.shouldPresentOnLaunch(authorized: true, progress: .completed))
        reminder.record(authorized: false) // A passive warning must survive relaunch.
        let restarted = ScreenAccessReminder(defaults: defaults)
        #expect(restarted.shouldPresentOnLaunch(authorized: false, progress: .deferred))
        restarted.record(authorized: false, guideVisible: true)
        #expect(!restarted.shouldPresentOnLaunch(authorized: false, progress: .deferred))
        restarted.record(authorized: true, guideVisible: true)
        #expect(restarted.shouldPresentOnLaunch(authorized: false, progress: .deferred))
    }

    @Test func warningProvidesDirectAccessAndClearsOnGrant() throws {
        _ = NSApplication.shared
        let delegate = ClipForgeAppDelegate()
        let menu = delegate.makeMenu()
        let warning = try #require(menu.items.first)
        #expect(warning.isHidden)
        delegate.updatePermissionIndicator(authorized: false)
        #expect(!warning.isHidden)
        #expect(warning.target === delegate)
        #expect(warning.action == NSSelectorFromString("openPermissionGuide"))
        #expect(warning.title.contains("屏幕录制权限"))
        delegate.updatePermissionIndicator(authorized: true)
        #expect(warning.isHidden)
    }
}
