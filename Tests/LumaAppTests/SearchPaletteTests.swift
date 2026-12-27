import AppKit
import CryptoKit
import LumaCore
import SwiftUI
import Testing
@testable import LumaApp

@MainActor
struct SearchPaletteTests {
    @Test func layoutHugsVisibleRowsAndMessage() {
        let empty = SearchPaletteLayout.windowHeight(itemCount: 0, hasMessage: false)
        let one = SearchPaletteLayout.windowHeight(itemCount: 1, hasMessage: false)
        let six = SearchPaletteLayout.windowHeight(itemCount: 6, hasMessage: false)
        let many = SearchPaletteLayout.windowHeight(itemCount: 20, hasMessage: false)
        let message = SearchPaletteLayout.windowHeight(itemCount: 6, hasMessage: true)
        #expect(six > one)
        #expect(many == six)
        #expect(empty > 0 && one > 0)
        #expect(message == six + SearchPaletteLayout.messageHeight)
        #expect(SearchPaletteLayout.listHeight(rows: 0) == 0)
        #expect(SearchPaletteLayout.windowHeight(itemCount: 0, hasMessage: false)
                == SearchPaletteLayout.barHeight + SearchPaletteLayout.gap
                    + SearchPaletteLayout.cardHeight(itemCount: 0, hasMessage: false))
    }

    @Test func showUsesBorderlessSpotlightPalette() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let settings = ClipboardSettings(defaults: defaults)
        settings.history = true
        let model = ClipboardController(
            settings: settings, board: board,
            worker: ClipboardWorker(directory: root, key: SymmetricKey(size: .bits256)),
            search: HistorySearch(directory: root.appendingPathComponent("Search"), automaticBudget: false),
            source: { "test.app" }
        )
        defer { model.stop() }
        model.show()
        let window = try #require(NSApp.windows.compactMap { $0 as? SearchPaletteWindow }.first)
        #expect(window.styleMask == [.borderless])
        #expect(window.canBecomeKey)
        #expect(window.isOpaque == false)
        #expect(window.frame.width == SearchPaletteLayout.width)
        #expect(window.frame.height == SearchPaletteLayout.windowHeight(itemCount: model.items.count,
                                                                        hasMessage: model.message != nil))
        if let bounds = (window.screen ?? NSScreen.main)?.visibleFrame {
            #expect(abs(window.frame.midX - bounds.midX) <= 1)
            let topInset = min(max(bounds.height * 0.13, 72), 180)
            #expect(abs(window.frame.maxY - (bounds.maxY - topInset)) <= 1)
        }
        window.close()
        model.stop()
    }

    @Test func contentReportsItsHeightForThePalette() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let settings = ClipboardSettings(defaults: defaults)
        settings.history = true
        let model = ClipboardController(
            settings: settings, board: board,
            worker: ClipboardWorker(directory: root, key: SymmetricKey(size: .bits256)),
            search: HistorySearch(directory: root.appendingPathComponent("Search"), automaticBudget: false),
            source: { "test.app" }
        )
        defer { model.stop() }
        let expected = SearchPaletteLayout.windowHeight(itemCount: model.items.count, hasMessage: model.message != nil)
        let panel = SearchPaletteWindow(size: CGSize(width: SearchPaletteLayout.width, height: expected),
                                        rootView: ClipboardPanel(model: model, settings: settings))
        panel.layoutIfNeeded()
        #expect(panel.contentView?.frame.height == expected)
        #expect(panel.contentView?.frame.width == SearchPaletteLayout.width)
        panel.close()
    }
}
