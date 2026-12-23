import AppKit
import SwiftUI
import Testing
@testable import ClipForgeApp

@Test("All tools and redaction styles fit the editor header without shifting controls")
@MainActor func redactionMenuLayout() throws {
    _ = NSApplication.shared
    let sizes = BlurEditorTool.allCases.flatMap { tool in
        BlurStyleKind.allCases.map { style in
            let controls = BlurEditorControls(tool: .constant(tool), style: .constant(style))
            return NSHostingView(rootView: controls).fittingSize
        }
    }
    let first = try #require(sizes.first)
    #expect(first.width > 0 && first.height > 0)
    #expect(first.height <= 32)
    #expect(sizes.allSatisfy { $0 == first })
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
