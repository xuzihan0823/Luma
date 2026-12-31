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

    @Test func showUsesBorderlessSpotlightPalette() async throws {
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
            search: HistorySearch(directory: root.appendingPathComponent("Search"), automaticBudget: false)
        )
        defer { model.stop() }
        await model.apply(.open)
        #expect(ClipboardFormat.write(.text("needle"), to: board))
        await model.poll()
        #expect(model.entries.count == 1)
        model.show()
        let window = try #require(NSApp.windows.compactMap { $0 as? SearchPaletteWindow }.first)
        #expect(window.styleMask == [.borderless])
        #expect(window.canBecomeKey)
        #expect(window.isOpaque == false)
        #expect(window.frame.width == SearchPaletteLayout.width)
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        #expect(model.items.isEmpty)
        if let bounds = (window.screen ?? NSScreen.main)?.visibleFrame {
            #expect(abs(window.frame.midX - bounds.midX) <= 1)
            let topInset = min(max(bounds.height * 0.13, 72), 180)
            #expect(abs(window.frame.maxY - (bounds.maxY - topInset)) <= 1)
        }
        let top = window.frame.maxY
        model.toggleFilter(.links)
        #expect(model.filter == .links && model.items.isEmpty)
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        model.toggleFilter(.links)
        model.query = "  \n\t"
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        #expect(model.searchTask == nil && model.items.isEmpty)
        model.query = "missing"
        await model.searchTask?.value
        #expect(model.items.isEmpty)
        #expect(window.frame.height == SearchPaletteLayout.windowHeight(itemCount: 0, hasMessage: false))
        #expect(window.frame.maxY == top)
        model.query = ""
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        model.query = "need"
        await model.searchTask?.value
        #expect(model.items.first?.excerpt == "needle")
        #expect(window.frame.height == SearchPaletteLayout.windowHeight(itemCount: 1, hasMessage: false))
        model.selected = model.items.first?.id
        model.query = " "
        #expect(model.items.isEmpty && model.selected == nil)
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        model.query = "needle"
        let pending = try #require(model.searchTask)
        model.query = ""
        await pending.value
        #expect(model.items.isEmpty && !model.searching)
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        #expect(window.frame.maxY == top)
        model.toggleFilter(.favorites)
        model.toggleClipboardHistory()
        #expect(model.browsingClipboard && model.filter == nil && !model.hasQuery)
        #expect(model.items.map(\.excerpt) == ["needle"] && model.searchTask == nil)
        #expect(window.frame.height == SearchPaletteLayout.windowHeight(itemCount: 1, hasMessage: false))
        model.toggleFilter(.favorites)
        #expect(model.items.isEmpty && model.showsResults)
        await model.apply(.favorite(try #require(model.entries.first).id))
        #expect(model.items.count == 1)
        model.toggleClipboardHistory()
        #expect(!model.showsResults && model.items.isEmpty && model.filter == nil)
        #expect(window.frame.height == SearchPaletteLayout.barHeight)
        model.query = "missing"
        let previous = try #require(model.searchTask)
        model.toggleClipboardHistory()
        model.query = ""
        await previous.value
        #expect(model.items.map(\.excerpt) == ["needle"] && !model.searching)
        await model.apply(.delete(Set(model.entries.map(\.id))))
        #expect(model.items.isEmpty && model.showsResults)
        #expect(window.frame.height == SearchPaletteLayout.windowHeight(itemCount: 0, hasMessage: false))
        #expect(window.frame.maxY == top)
        var opened = false
        model.onShowScreenshotHistory = {
            #expect(!window.isVisible)
            opened = true
        }
        model.showScreenshotHistory()
        model.onShowScreenshotHistory = nil
        #expect(opened && !model.browsingClipboard && !model.showsResults)
        settings.history = false
        model.toggleClipboardHistory()
        #expect(!model.browsingClipboard)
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
            search: HistorySearch(directory: root.appendingPathComponent("Search"), automaticBudget: false)
        )
        defer { model.stop() }
        let expected = SearchPaletteLayout.barHeight
        let panel = SearchPaletteWindow(size: CGSize(width: SearchPaletteLayout.width, height: expected),
                                        rootView: ClipboardPanel(model: model, settings: settings))
        panel.layoutIfNeeded()
        #expect(panel.contentView?.frame.height == expected)
        #expect(panel.contentView?.frame.width == SearchPaletteLayout.width)
        panel.close()
    }
}
