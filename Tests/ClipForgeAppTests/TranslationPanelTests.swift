import AppKit
import ClipForgeCore
import Testing
@testable import ClipForgeApp

private actor StreamStub: TranslationService {
    let started = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var inputs: [String] = []
    private let pause: Bool
    private let failAt: Int?

    init(pause: Bool = false, failAt: Int? = nil) {
        self.pause = pause
        self.failAt = failAt
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        Issue.record("The panel should request streaming output.")
        throw TranslationError.unavailable
    }

    func translate(_ request: TranslationRequest, onDelta: @escaping TranslationDelta) async throws -> TranslationResult {
        inputs.append(request.sourceText)
        await onDelta("partial")
        if pause {
            await withCheckedContinuation { continuation in
                pending = continuation
                started.continuation.yield(())
            }
        }
        if failAt == inputs.count { throw TranslationError.failed("incomplete") }
        return TranslationResult(translatedText: request.sourceText.uppercased(), targetLanguage: request.targetLanguage)
    }

    func finish() {
        pending?.resume()
        pending = nil
    }
}

private actor HeldOCR: OCRRecognizing {
    let started = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<[OCRLine], Never>?
    func recognize(fileURL: URL) async throws -> [OCRLine] {
        await withCheckedContinuation { continuation in
            pending = continuation
            started.continuation.yield(())
        }
    }
    func recognize(image: CGImage) async throws -> [OCRLine] { [] }
    func finish() {
        pending?.resume(returning: [OCRLine(text: "sample", normalizedBounds: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1), confidence: 1)])
        pending = nil
    }
}

@MainActor
struct TranslationPanelTests {
    private func withPanel(_ service: StreamStub,
                           run: @MainActor (TranslationResultPanelController, UserDefaults) async throws -> Void) async throws {
        _ = NSApplication.shared
        let name = "Luma.Panel.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: name))
        let controller = TranslationResultPanelController(translationService: service, translationDefaults: prefs)
        defer {
            controller.panel?.close()
            prefs.removePersistentDomain(forName: name)
        }
        try await run(controller, prefs)
    }

    @Test func streamingPreviewIsNotCopyableAndStaleResultsCannotReturn() async throws {
        let service = StreamStub(pause: true)
        try await withPanel(service) { panel, _ in
            var starts = service.started.stream.makeAsyncIterator()
            panel.showPreparedSource("sample")
            let task = try #require(panel.translationTask)
            _ = await starts.next()
            #expect(panel.displayedTranslation == "partial")
            #expect(!panel.canCopy)
            panel.setSourceTextForTesting("changed")
            await service.finish()
            await task.value
            #expect(task.isCancelled)
            #expect(panel.translatedText.isEmpty)
            #expect(panel.pairs.isEmpty)
            #expect(!panel.canCopy)
        }
    }

    @Test func longDocumentPreservesBilingualRowsAndOverlayPositions() async throws {
        let service = StreamStub()
        try await withPanel(service) { panel, _ in
            let text = (1...50).map { "row \($0)" }.joined(separator: "\n")
            let bounds = (0..<50).map { CGRect(x: 0.2, y: Double($0) / 50, width: 0.4, height: 0.015) }
            let source = TranslationImageSource(id: UUID(), url: URL(fileURLWithPath: "/tmp/\(UUID()).png"), bounds: bounds)
            panel.showPreparedSource(text, image: source)
            await panel.translationTask?.value
            #expect(await service.inputs.count == 3)
            #expect(panel.translatedText == text.uppercased())
            #expect(panel.displayedTranslation == panel.translatedText)
            #expect(panel.canCopy && panel.canShowOverlay)
            #expect(panel.pairs.count == 50)
            let labels = try #require(source.labels(for: panel.pairs))
            #expect(labels[24].rect == bounds[24])
            #expect(labels[24].text == "ROW 25")
            let batch = try #require(TranslationBatch.split("a\nb").first)
            #expect(source.labels(for: batch.pairs(for: "combined")) == nil)
            panel.setSourceTextForTesting("edited")
            #expect(!panel.canShowOverlay)
        }
    }

    @Test func failedBatchStopsLaterRequestsAndCannotBeCopiedAsComplete() async throws {
        let service = StreamStub(failAt: 2)
        try await withPanel(service) { panel, _ in
            panel.showPreparedSource(String(repeating: "abcdef", count: 850))
            await panel.translationTask?.value
            #expect(await service.inputs.count == 2)
            #expect(panel.statusMessage.contains("第 2 段失败"))
            #expect(panel.translatedText.isEmpty)
            #expect(!panel.canCopy && !panel.canShowOverlay)
        }
    }

    @Test func providerChangeDuringOCRRequiresAnotherExplicitTranslation() async throws {
        let service = StreamStub()
        try await withPanel(service) { panel, prefs in
            let ocr = HeldOCR()
            var starts = ocr.started.stream.makeAsyncIterator()
            let actions = ResultActions(ocrService: ocr, translationResultPanel: panel)
            let asset = CaptureAsset(mode: .region, pixelWidth: 800, pixelHeight: 400, scale: 1,
                                     fileURL: URL(fileURLWithPath: "/tmp/\(UUID()).png"))
            actions.translateImage(asset: asset)
            _ = await starts.next()
            #expect(actions.activeTextAssets.contains(asset.id))
            #expect(TranslationSettings(provider: .openAICompatible, targetLanguage: .ja).save(to: prefs))
            actions.refreshTranslationSettings()
            await ocr.finish()
            await actions.translationPreparationTask?.value
            #expect(panel.sourceText == "sample")
            #expect(panel.translationTask == nil)
            #expect(await service.inputs.isEmpty)
            panel.translateText()
            await panel.translationTask?.value
            #expect(await service.inputs == ["sample"])
            #expect(panel.canShowOverlay)
            panel.panel?.close()
            #expect(actions.activeTextAssets.isEmpty)
        }
    }
}

extension TranslationPanelTests {
    @Test func overlaySamplesOriginalBackgroundAndKeepsScreenshotIntact() async throws {
        let bitmap = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8,
                                           bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor.white)
        bitmap.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        bitmap.setFillColor(CGColor.black)
        bitmap.fill(CGRect(x: 0, y: 100, width: 300, height: 100))
        let image = try #require(bitmap.makeImage())
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Luma.\(UUID()).png")
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let source = TranslationImageSource(id: UUID(), url: file, bounds: [
            CGRect(x: 0.1, y: 0.15, width: 0.7, height: 0.2), CGRect(x: 0.1, y: 0.6, width: 0.7, height: 0.2)
        ])
        let preview = await source.preview()
        let (_, colors) = try #require(preview)
        #expect(colors[0].components?.first == 0)
        #expect(colors[1].components?.first == 1)
        #expect(try Data(contentsOf: file) == png)
    }
}

extension TranslationPanelTests {
    @Test func choosingAnotherModelCancelsLiveRequestAndKeepsSavedDefault() async throws {
        let service = StreamStub(pause: true)
        try await withPanel(service) { panel, prefs in
            var starts = service.started.stream.makeAsyncIterator()
            var settings = TranslationSettings(provider: .openAICompatible, openAIModel: "first")
            let key = try OpenAICompatibleTranslationService.modelListKey(for: settings.openAIBaseURL)
            var list = OpenAIModelList()
            list.add("first")
            list.add("second")
            settings.modelLists = [key: list]
            #expect(settings.save(to: prefs))
            panel.showPreparedSource("sample")
            let task = try #require(panel.translationTask)
            _ = await starts.next()
            #expect(panel.modelPopup.itemTitles == ["first", "second"])
            panel.modelPopup.selectItem(withTitle: "second")
            _ = panel.modelPopup.sendAction(panel.modelPopup.action, to: panel.modelPopup.target)
            await service.finish()
            await task.value
            #expect(task.isCancelled)
            #expect(panel.currentTranslationSettings().openAIModel == "second")
            #expect(TranslationSettings.load(from: prefs).openAIModel == "first")
            #expect(panel.translatedText.isEmpty && !panel.canCopy)
        }
    }
}

extension TranslationPanelTests {
    private func select(_ provider: TranslationProviderKind, in panel: TranslationResultPanelController) {
        let popup = panel.providerPopup
        popup.selectItem(withTitle: provider.displayName)
        #expect(popup.sendAction(popup.action, to: popup.target))
        #expect(panel.currentTranslationSettings().provider == provider)
    }

    @Test func switchingProviderCancelsStreamWithoutResendingText() async throws {
        let service = StreamStub(pause: true)
        try await withPanel(service) { panel, prefs in
            #expect(TranslationSettings(provider: .deepL).save(to: prefs))
            var starts = service.started.stream.makeAsyncIterator()
            panel.showPreparedSource("sample")
            let task = try #require(panel.translationTask)
            _ = await starts.next()
            select(.googleTranslate, in: panel)
            await service.finish()
            await task.value
            #expect(task.isCancelled)
            #expect(panel.translationTask == nil)
            #expect(panel.sourceText == "sample")
            #expect(panel.translatedText.isEmpty && !panel.canCopy)
            #expect(!panel.displayedTranslation.contains("partial"))
            #expect(await service.inputs == ["sample"])
            #expect(TranslationSettings.load(from: prefs).provider == .deepL)
        }
    }

    @Test func providerAndModelAreLocalToTheCurrentSource() async throws {
        let service = StreamStub()
        try await withPanel(service) { panel, prefs in
            var settings = TranslationSettings(provider: .googleTranslate, targetLanguage: .ja, openAIModel: "first")
            let key = try OpenAICompatibleTranslationService.modelListKey(for: settings.openAIBaseURL)
            var list = OpenAIModelList()
            list.add("first")
            list.add("second")
            settings.modelLists = [key: list]
            #expect(settings.save(to: prefs))
            panel.showLoading()
            #expect(!panel.providerPopup.isEnabled)
            panel.showPreparedSource("sample", autoTranslate: false)
            #expect(panel.providerPopup.isEnabled)
            #expect(panel.providerPopup.itemTitles == TranslationProviderKind.allCases.map(\.displayName))
            #expect(panel.modelPopup.isHiddenOrHasHiddenAncestor)
            select(.openAICompatible, in: panel)
            #expect(!panel.modelPopup.isHiddenOrHasHiddenAncestor)
            panel.modelPopup.selectItem(withTitle: "second")
            select(.apple, in: panel)
            #expect(panel.modelPopup.isHiddenOrHasHiddenAncestor)
            #expect(try TranslationKeyAccount(settings: panel.currentTranslationSettings()) == nil)
            select(.openAICompatible, in: panel)
            #expect(panel.currentTranslationSettings().openAIModel == "second")
            #expect(panel.currentTranslationSettings().targetLanguage == .ja)
            #expect(await service.inputs.isEmpty)
            panel.translateText()
            await panel.translationTask?.value
            #expect(panel.canCopy)
            select(.deepL, in: panel)
            #expect(!panel.canCopy && panel.pairs.isEmpty)
            #expect(TranslationSettings.load(from: prefs) == settings)
            panel.showPreparedSource("new", autoTranslate: false)
            #expect(panel.currentTranslationSettings() == settings)
        }
    }

    @Test func providerAndLanguageAnimateOnOpenAndSelectionOnly() async throws {
        let service = StreamStub()
        try await withPanel(service) { panel, prefs in
            let settings = TranslationSettings(provider: .deepL, targetLanguage: .en)
            #expect(settings.save(to: prefs))
            panel.showPreparedSource("sample", autoTranslate: false)
            let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            for (popup, title) in [(panel.providerPopup, TranslationProviderKind.googleTranslate.displayName),
                                   (panel.targetPopup, TranslationLanguage.ja.displayName)] {
                let control: NSView
                if #available(macOS 26, *) {
                    control = try #require(popup.enclosingGlass)
                } else {
                    control = popup
                }
                let layer = try #require(control.layer)
                #expect(layer.animation(forKey: "translationPopupBounce") == nil)
                NotificationCenter.default.post(name: NSPopUpButton.willPopUpNotification, object: popup)
                #expect((layer.animation(forKey: "translationPopupBounce") != nil) == motion)
                #expect(popup.layer?.animation(forKey: "translationPopupFade") == nil)
                layer.removeAnimation(forKey: "translationPopupBounce")

                popup.selectItem(withTitle: title)
                #expect(popup.sendAction(popup.action, to: popup.target))
                #expect((layer.animation(forKey: "translationPopupBounce") != nil) == motion)
                #expect((popup.layer?.animation(forKey: "translationPopupFade") != nil) == motion)
                #expect(CATransform3DIsIdentity(layer.transform))
                #expect(popup.layer?.opacity == 1)
            }
            #expect(panel.currentTranslationSettings().provider == .googleTranslate)
            #expect(panel.currentTranslationSettings().targetLanguage == .ja)
            #expect(TranslationSettings.load(from: prefs) == settings)
            #expect(panel.translationTask == nil)
            #expect(await service.inputs.isEmpty)
        }
    }

    @Test func minimumWindowFitsToolbarAndLongModelMenu() async throws {
        try await withPanel(StreamStub()) { panel, prefs in
            let model = String(repeating: "long-model-", count: 20)
            #expect(TranslationSettings(provider: .openAICompatible, openAIModel: model).save(to: prefs))
            panel.showPreparedSource("sample")
            await panel.translationTask?.value
            let window = try #require(panel.panel)
            window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
            window.layoutIfNeeded()
            let items = try #require(window.toolbar?.visibleItems)
            let modes = try #require(items.compactMap { $0.view as? NSSegmentedControl }.first)
            #expect(items.contains { $0.action == #selector(FeatureGuide.replay) })
            #expect(modes.isEnabled(forSegment: 1))
            #expect(!modes.isEnabled(forSegment: 2))
            let provider = panel.providerPopup.convert(panel.providerPopup.bounds, to: nil)
            let menu = panel.modelPopup.convert(panel.modelPopup.bounds, to: nil)
            #expect(provider.maxY <= window.contentLayoutRect.maxY)
            #expect(provider.maxX < menu.minX && menu.width > 60)
            #expect(panel.currentTranslationSettings().openAIModel == model)
            if #available(macOS 26, *) {
                #expect(panel.providerPopup.enclosingGlass != nil)
                #expect(panel.modelPopup.enclosingGlass != nil)
            }
        }
    }
}

@available(macOS 26, *)
private extension NSView {
    var enclosingGlass: NSGlassEffectView? {
        (self as? NSGlassEffectView) ?? superview?.enclosingGlass
    }
}
