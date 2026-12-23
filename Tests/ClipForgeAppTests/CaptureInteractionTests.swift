import AppKit
import SwiftUI
import Testing
@testable import ClipForgeApp

@Test("Tool hints resize on one line and return to their original width")
@MainActor func redactionHintLayout() {
    struct Hint: View {
        let tool: BlurEditorTool
        @Namespace private var namespace

        var body: some View {
            BlurEditorToolHint(tool: tool, namespace: namespace)
        }
    }

    _ = NSApplication.shared
    let host = NSHostingView(rootView: Hint(tool: .smart))
    let original = host.fittingSize
    #expect(original.height == 26)
    for tool in [BlurEditorTool.brush, .rectangle, .smart] {
        host.rootView = Hint(tool: tool)
        let size = host.fittingSize
        #expect(size.height == original.height)
        #expect(size.width > 0)
        if tool == .smart {
            #expect(size == original)
        } else {
            #expect(size.width < original.width)
        }
    }
}

@Test("Redaction toolbar expands only for the brush and locks during export")
@MainActor func redactionMenuLayout() throws {
    _ = NSApplication.shared
    let model = BlurEditorViewModel()
    let controller = BlurEditorToolbar(viewModel: model)
    let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 840, height: 540),
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: false
    )
    panel.title = "智能模糊"
    panel.isReleasedWhenClosed = false
    defer { panel.close() }
    controller.install(on: panel)
    panel.subtitle = "3840 × 2160"
    panel.layoutIfNeeded()
    let toolbar = try #require(panel.toolbar)
    let group = try #require(toolbar.items.compactMap { $0 as? NSToolbarItemGroup }.first)
    let popup = try #require(toolbar.items.compactMap { $0.view as? NSPopUpButton }.first)
    let parameters = try #require(toolbar.items.last?.view)
    #expect(group.controlRepresentation == .expanded)
    #expect(popup.itemTitles == BlurStyleKind.allCases.map(\.title))
    #expect(group.subitems.count == BlurEditorTool.allCases.count)

    for (index, tool) in BlurEditorTool.allCases.enumerated() {
        model.tool = tool
        #expect(group.selectedIndex == index)
        for style in BlurStyleKind.allCases {
            model.styleKind = style
            panel.layoutIfNeeded()
            #expect(popup.titleOfSelectedItem == style.title)
            #expect(parameters.fittingSize == NSSize(width: tool == .brush ? 274 : 160, height: 36))
            #expect(toolbar.visibleItems?.count == toolbar.items.count)
        }
    }
    group.selectedIndex = 1
    #expect(NSApp.sendAction(try #require(group.action), to: group.target, from: group))
    #expect(model.tool == .rectangle)
    panel.layoutIfNeeded()
    #expect(parameters.fittingSize.width == 160)
    model.isExporting = true
    #expect(!group.isEnabled && !popup.isEnabled)
    model.isExporting = false
    #expect(group.isEnabled && popup.isEnabled)
    withExtendedLifetime(controller) {}
}

@Test("Window positions are flipped once around the primary screen, including vertically stacked displays")
func windowCoordinates() {
    for (screenY, appKitY) in [(20, 780), (-500, 1300), (1080, -280)] {
        let frame = CGRect(x: -480, y: screenY, width: 400, height: 280)
        let window = WindowCaptureCandidate(id: 10, frame: frame, title: "", applicationName: "", layer: 0)
        #expect(window.appKitFrame(primaryMaxY: 1080) == CGRect(x: -480, y: appKitY, width: 400, height: 280))
        let upperLeft = CGRect(x: -1280, y: 1080, width: 1280, height: 720)
        let local = window.localized(to: upperLeft, primaryMaxY: 1080)
        if screenY == -500 {
            #expect(local?.frame == CGRect(x: 800, y: 220, width: 400, height: 280))
        } else {
            #expect(local == nil)
        }
    }
}

@Test("A conflicting key neither disables other commands nor discards previous working bindings")
@MainActor func hotKeyConflicts() {
    var active = Set<HotKeyOption>()
    var busy: Set<HotKeyOption> = [.commandShift4]
    var attempts = 0
    let manager = GlobalHotKeyManager { option, _ in
        attempts += 1
        guard !busy.contains(option), active.insert(option).inserted else { return nil }
        return { active.remove(option) }
    }
    var saved = HotKeyPreferences.defaults
    saved.window = .commandShift4
    manager.registerDefaults(saved)
    #expect(manager.unavailable == [.window])
    #expect(active == [.commandControl2, .commandControl3, .commandControl5])
    #expect(manager.apply(.defaults))
    #expect(manager.unavailable.isEmpty)
    #expect(active.count == 4)
    let before = attempts
    var swap = HotKeyPreferences.defaults
    swap.region = .commandControl3
    swap.display = .commandControl2
    #expect(manager.apply(swap))
    #expect(attempts == before)
    busy.insert(.commandOption3)
    var changed = swap
    changed.region = .commandOption2
    changed.display = .commandOption3
    #expect(!manager.apply(changed))
    #expect(manager.preferences == swap)
    #expect(active == [.commandControl2, .commandControl3, .commandControl4, .commandControl5])
    manager.stop()
    #expect(active.isEmpty)
}
