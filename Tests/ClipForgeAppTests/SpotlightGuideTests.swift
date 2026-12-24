import AppKit
import SwiftUI
import Testing
@testable import ClipForgeApp

@MainActor
struct SpotlightGuideTests {
    @Test func firstLaunchAndPermissionRestart() throws {
        let name = "Luma.FirstRun.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let progress = FirstRunProgress(defaults: defaults)
        for authorized in [true, false] {
            #expect(progress.shouldStart(existingInstall: false, authorized: authorized))
            #expect(!progress.shouldStart(existingInstall: true, authorized: authorized))
        }
        progress.mark(.waitingForPermission)
        let restarted = FirstRunProgress(defaults: defaults)
        #expect(!restarted.shouldStart(existingInstall: true, authorized: false))
        #expect(restarted.shouldStart(existingInstall: true, authorized: true))
        for status in [FirstRunProgress.Status.deferred, .skipped, .completed] {
            restarted.mark(status)
            #expect(!progress.shouldStart(existingInstall: true, authorized: true))
            #expect(progress.status == status)
        }
        restarted.mark(.skipped)
        #expect(progress.status == .completed)
    }

    @Test func cardAvoidsHighlightedControlOnOffsetScreens() {
        for origin in [CGPoint.zero, CGPoint(x: -1280, y: 50), CGPoint(x: 140, y: -900), CGPoint(x: 40, y: 1200)] {
            let screen = CGRect(origin: origin, size: CGSize(width: 1280, height: 730))
            for rect in [CGRect(x: 1030, y: 730, width: 30, height: 24),
                         CGRect(x: 690, y: 26, width: 560, height: 46),
                         CGRect(x: 390, y: 450, width: 500, height: 36),
                         CGRect(x: 0, y: 8, width: 280, height: 700)] {
                let target = rect.offsetBy(dx: origin.x, dy: origin.y)
                let card = SpotlightGuide.cardFrame(for: target, size: CGSize(width: 356, height: 176), visible: screen)
                #expect(screen.contains(card))
                #expect(!target.intersects(card))
            }
        }
    }

    @Test func maskLeavesTargetClear() throws {
        _ = NSApplication.shared
        let mask = SpotlightMask(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let target = CGRect(x: 55, y: 460, width: 330, height: 47)
        mask.focus(target, animated: false)
        let shade = try #require(mask.layer?.sublayers?.first as? CAShapeLayer)
        let path = try #require(shade.path)
        #expect(shade.fillRule == .evenOdd)
        #expect(!path.contains(CGPoint(x: target.midX, y: target.midY), using: .evenOdd))
        #expect(path.contains(CGPoint(x: 20, y: 15), using: .evenOdd))
        mask.focus(CGRect(x: 50, y: 35, width: 150, height: 40), animated: true)
        #expect(shade.animation(forKey: "focus") != nil)
    }

    @Test func hintDoesNotInterceptDragAndLeavesOnMouseDown() throws {
        _ = NSApplication.shared
        let rect = CGRect(x: 0, y: 0, width: 800, height: 600)
        let panel = SelectionOverlayController.makeOverlayPanel(contentRect: rect)
        let view = SelectionOverlayView(frame: rect)
        panel.contentView = view
        #expect(view.guideHint == nil)
        view.showGuideHint()
        let hint = try #require(view.guideHint)
        let start = CGPoint(x: hint.frame.midX, y: hint.frame.midY)
        #expect(view.hitTest(start) === view)
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: start, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        view.mouseDown(with: event)
        #expect(view.guideHint == nil)
        #expect(hint.superview == nil)
    }

    @Test func glassCardsFitActionsAndLongHints() {
        _ = NSApplication.shared
        for step in [GuideStep.shortcuts, .result, .menu, .translation] {
            let host = NSHostingView(rootView: GuideCard(
                step: step, message: "点「复制」或按 ⌘C 复制截图。想翻译图片里的文字，可以先设置翻译服务，再点「提取文字」。",
                next: {}, translate: {}, skip: {}
            ))
            let size = host.fittingSize
            #expect(size.width == 372)
            #expect(size.height >= 100 && size.height < 260)
        }
    }

    @Test func translationReturnsToGuideOnlyOnceAndOnlyAfterSave() throws {
        let name = "Luma.GuidedTranslation.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), translationDefaults: defaults)
        model.selectedTab = .translation
        var saves = 0
        model.onGuidedTranslationSaved = { saves += 1 }
        model.saveTranslationSettings()
        model.saveTranslationSettings()
        #expect(saves == 1)
        model.onGuidedTranslationSaved = { saves += 1 }
        model.selectedTab = .general
        model.selectedTab = .translation
        model.saveTranslationSettings()
        #expect(saves == 1)
    }

    @Test func settingsAnchorsAndPreviewOrdering() throws {
        _ = NSApplication.shared
        let name = "Luma.Anchor.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), translationDefaults: defaults)
        let controller = SettingsWindowController(viewModel: model)
        let preview = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        preview.level = .floating
        for tab in [SettingsTab.hotKeys, .translation] {
            let window = controller.prepareWindow(tab: tab, above: preview)
            window.alphaValue = 0
            window.orderFrontRegardless()
            window.layoutIfNeeded()
            #expect(preview.level == .normal)
            let anchor = try #require(tab == .hotKeys ? model.regionPicker : model.providerPicker)
            #expect(anchor.window === window)
            #expect(anchor.visibleRect.width > 40)
            #expect(anchor.visibleRect.height > 10)
            window.close()
            #expect(preview.level == .floating)
        }
    }
}
