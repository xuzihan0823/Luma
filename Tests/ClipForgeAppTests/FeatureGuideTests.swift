import AppKit
import SwiftUI
import Testing
@testable import ClipForgeApp

@MainActor
struct FeatureGuideTests {
    private func window() -> NSPanel {
        _ = NSApplication.shared
        let panel = NSPanel(contentRect: CGRect(x: 100, y: 100, width: 920, height: 500),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0
        return panel
    }

    @Test func focusStaysInsideControlAndRespectsClipping() throws {
        final class Anchor: NSView {
            var exposed = CGRect(x: -410, y: -42, width: 920, height: 500)
            override var visibleRect: NSRect { exposed }
        }

        let panel = window()
        defer { panel.close() }
        let anchor = Anchor(frame: CGRect(x: 410, y: 42, width: 160, height: 20))
        panel.contentView?.addSubview(anchor)
        panel.orderFrontRegardless()
        let frame = try #require(SpotlightGuide.targetFrame(anchor))
        #expect(frame == panel.convertToScreen(anchor.frame))
        anchor.exposed = CGRect(x: 32, y: -2, width: 190, height: 110)
        #expect(SpotlightGuide.targetFrame(anchor)?.width == 128)
        anchor.isHidden = true
        #expect(SpotlightGuide.targetFrame(anchor) == nil)
        anchor.isHidden = false
        panel.orderOut(nil)
        #expect(SpotlightGuide.targetFrame(anchor) == nil)
    }

    @Test func firstVisitIsPerFeatureAndManualReplayDoesNotResetOnboarding() throws {
        let name = "Luma.FeatureTour.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let panel = window()
        defer {
            FeatureGuide.current?.dismiss()
            panel.close()
            defaults.removePersistentDomain(forName: name)
        }
        let progress = FirstRunProgress(defaults: defaults)
        progress.mark(.completed)
        let history = FeatureGuide(.history, defaults: defaults)
        let list = NSView(frame: CGRect(x: 0, y: 0, width: 240, height: 500))
        let actions = NSView(frame: CGRect(x: 520, y: 20, width: 260, height: 36))
        panel.contentView?.addSubview(list)
        panel.contentView?.addSubview(actions)
        history.attach(.list, to: list)
        history.attach(.actions, to: actions)
        history.showOnce()
        #expect(FeatureGuide.current == nil)
        panel.orderFrontRegardless()
        history.showOnce()
        #expect(FeatureGuide.current === history)
        history.dismiss(interrupted: true)
        history.showOnce()
        #expect(FeatureGuide.current === history)
        #expect(history.availablePages.map(\.target) == [.list, .actions])
        history.move(to: 1)
        #expect(history.index == 1)
        history.move(to: 0)
        #expect(history.index == 0)

        let pin = FeatureGuide(.pin, defaults: defaults)
        pin.attach(.image, to: list)
        pin.showOnce()
        #expect(FeatureGuide.current === history)
        history.dismiss()
        pin.showOnce()
        #expect(FeatureGuide.current === pin)
        pin.move(to: 1)
        #expect(SpotlightGuide.active == nil)

        let reopened = FeatureGuide(.history, defaults: defaults)
        reopened.attach(.list, to: list)
        reopened.showOnce()
        #expect(FeatureGuide.current == nil)
        reopened.replay()
        #expect(FeatureGuide.current === reopened)
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        NSApplication.shared.sendEvent(escape)
        #expect(FeatureGuide.current == nil)
        #expect(panel.isVisible)
        #expect(progress.status == .completed)
    }

    @Test func editorGuideUsesActualStyleAndBrushControls() {
        for kind in [BlurStyleKind.pixelate, .solid] {
            let panel = window()
            let model = BlurEditorViewModel()
            model.styleKind = kind
            model.tool = kind == .solid ? .brush : .smart
            let toolbar = BlurEditorToolbar(viewModel: model)
            toolbar.install(on: panel)
            panel.orderFrontRegardless()
            panel.layoutIfNeeded()
            let targets = model.guide.availablePages.map(\.target)
            if kind == .solid {
                #expect(targets == [.tools, .style, .color, .brushWidth])
            } else {
                #expect(targets == [.tools, .style, .intensity])
            }
            panel.close()
        }
    }

    @Test func cardsFitWithPreviousAndNextButtons() {
        _ = NSApplication.shared
        for feature in GuideFeature.allCases {
            let pages = feature.pages
            #expect(!pages.isEmpty)
            #expect(Set(pages.map(\.target)).count == pages.count)
            for (index, page) in pages.enumerated() {
                let card = GuideCard(
                    step: .feature(title: page.title, number: index + 1, total: pages.count),
                    message: page.message, next: {}, translate: {}, skip: {}, previous: {}
                )
                let size = NSHostingView(rootView: card).fittingSize
                #expect(size.width == 372)
                #expect(size.height >= 100 && size.height < 260)
            }
        }
    }
}
