import ClipForgeCore
import CoreGraphics
import Foundation
import Testing
import os
@testable import ClipForgeApp

private final class MemoryKeys: TranslationKeyStore {
    struct State {
        var keys: [String: String] = [:]
        var writes = 0
        var failReads = false
        var failWrite: Int?
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func loadAPIKey(for account: TranslationKeyAccount) throws -> String? {
        try state.withLock {
            if $0.failReads { throw TranslationError.failed("read error") }
            return $0.keys[account.name]
        }
    }

    func saveAPIKey(_ value: String?, for account: TranslationKeyAccount) throws {
        try state.withLock {
            $0.writes += 1
            if $0.writes == $0.failWrite { throw TranslationError.failed("write error") }
            $0.keys[account.name] = value
        }
    }
}

private actor OfflineClient: TranslationHTTPClient {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(#"{"choices":[{"message":{"content":"test result"}}]}"#.utf8), response)
    }
}

private actor DelayedTranslation: TranslationService {
    let started = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<Void, Never>?

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        // Simulate a service which ignores cancellation and delivers a result anyway.
        await withCheckedContinuation { continuation in
            pending = continuation
            started.continuation.yield(())
        }
        return TranslationResult(translatedText: "previous", targetLanguage: request.targetLanguage)
    }

    func finish() {
        pending?.resume()
        pending = nil
    }
}

@MainActor
struct TranslationUITests {
    @Test func switchingOriginsNeverReusesAnotherKey() async throws {
        let suite = "Luma.KeyBinding.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GlobalHotKeyManager()
        defer { manager.stop() }
        let keys = MemoryKeys()
        let client = OfflineClient()
        keys.state.withLock { $0.keys["apiKey.openAICompatible"] = "unbound" }
        let model = SettingsViewModel(hotKeyManager: manager, keyStore: keys, translationDefaults: defaults, httpClient: client)
        model.translationProvider = .openAICompatible
        let first = model.currentAPIKeyBinding
        #expect(first.wrappedValue.isEmpty)
        first.wrappedValue = "first"
        model.saveTranslationSettings()
        model.showAPIKeyPlaintext = true
        model.applyOpenAIPreset(baseURL: "https://new.example/v1", model: "example")
        #expect(!model.showAPIKeyPlaintext)
        first.wrappedValue = "late edit"
        #expect(model.currentAPIKeyBinding.wrappedValue.isEmpty)
        model.testTranslation()
        await model.testTask?.value
        #expect(model.translationStatus?.isError == true)
        #expect(await client.requests.isEmpty)

        model.currentAPIKeyBinding.wrappedValue = "second"
        model.saveTranslationSettings()
        let service = ConfiguredTranslationService(
            overrideConfiguration: .init(settings: TranslationSettings.load(from: defaults), apiKey: nil),
            httpClient: client, keyStore: keys
        )
        _ = try await service.translate(.init(sourceText: "test", targetLanguage: "en"))
        let request = try #require(await client.requests.first)
        #expect(request.url?.host == "new.example")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer second")
        model.openAIBaseURL = "http://127.0.0.1:11434/v1"
        model.testTranslation()
        await model.testTask?.value
        #expect(await client.requests.count == 2)
        #expect(await client.requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
        model.openAIBaseURL = TranslationSettings.defaultOpenAIBaseURL
        #expect(model.currentAPIKeyBinding.wrappedValue == "first")
        model.saveTranslationSettings()
        #expect(keys.state.withLock { $0.writes } == 2)
        #expect(keys.state.withLock { $0.keys["apiKey.openAICompatible"] } == "unbound")
    }

    @Test func failedReadAndWritePreserveStoredKeysAndPreferences() throws {
        let suite = "Luma.KeyRecovery.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GlobalHotKeyManager()
        defer { manager.stop() }
        let keys = MemoryKeys()
        let original = ["apiKey.deepL": "existing"]
        keys.state.withLock { $0.keys = original; $0.failReads = true }
        var saves = 0
        let model = SettingsViewModel(hotKeyManager: manager, keyStore: keys, translationDefaults: defaults, httpClient: OfflineClient()) { saves += 1 }
        model.translationProvider = .deepL
        #expect(model.keyReadError != nil)
        model.saveTranslationSettings()
        #expect(model.translationStatus?.isError == true)
        #expect(keys.state.withLock { $0.writes } == 0)
        keys.state.withLock { $0.failReads = false; $0.failWrite = 2 }
        model.serviceChanged()
        #expect(model.currentAPIKeyBinding.wrappedValue == "existing")
        model.currentAPIKeyBinding.wrappedValue = ""
        model.translationProvider = .googleTranslate
        model.currentAPIKeyBinding.wrappedValue = "new"
        model.saveTranslationSettings()
        #expect(model.translationStatus?.isError == true)
        #expect(keys.state.withLock { $0.keys } == original)
        #expect(TranslationSettings.load(from: defaults) == .defaults)
        #expect(saves == 0)
        model.saveTranslationSettings()
        #expect(keys.state.withLock { $0.keys } == ["apiKey.googleTranslate": "new"])
        #expect(TranslationSettings.load(from: defaults).provider == .googleTranslate)
        #expect(saves == 1)
    }

    @Test func changingInputsDiscardsPendingTestsAndOCR() async throws {
        let suite = "Luma.TranslationState.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GlobalHotKeyManager()
        defer { manager.stop() }
        let model = SettingsViewModel(hotKeyManager: manager, keyStore: MemoryKeys(), translationDefaults: defaults, httpClient: OfflineClient())
        model.translationProvider = .openAICompatible
        model.currentAPIKeyBinding.wrappedValue = "example"
        model.testTranslation()
        let staleTest = try #require(model.testTask)
        model.targetLanguage = .fr
        await staleTest.value
        #expect(staleTest.isCancelled)
        #expect(!model.isTestingTranslation)
        #expect(model.translationStatus == nil)

        let service = DelayedTranslation()
        var starts = service.started.stream.makeAsyncIterator()
        let panel = TranslationResultPanelController(translationService: service, translationDefaults: defaults)
        panel.translateText()
        _ = await starts.next()
        await service.finish()
        await panel.translationTask?.value
        #expect(panel.translatedText == "previous")
        panel.invalidateTranslation()
        #expect(panel.translatedText.isEmpty)
        panel.translateText()
        let staleResult = try #require(panel.translationTask)
        _ = await starts.next()
        #expect(TranslationSettings(provider: .deepL).save(to: defaults))
        panel.refreshTranslationSettings(resetTargetLanguage: true)
        await service.finish()
        await staleResult.value
        #expect(staleResult.isCancelled)
        #expect(panel.translatedText.isEmpty)
    }

    @Test func ocrDownscalingPreservesSmallAndNarrowCaptures() {
        #expect(VisionOCRService.scaledDimensions(width: 1400, height: 900) == nil)
        #expect(VisionOCRService.scaledDimensions(width: 1200, height: 12_000) == nil)

        let fiveK = VisionOCRService.scaledDimensions(width: 5120, height: 2880)
        #expect(fiveK != nil)
        if let fiveK {
            #expect(fiveK.width < 5120 && fiveK.height < 2880)
            #expect(min(fiveK.width, fiveK.height) >= VisionOCRService.minProtectedShortEdge)
        }

        let wideLong = VisionOCRService.scaledDimensions(width: 2800, height: 10_000)
        #expect(wideLong?.width == 1400)
        #expect(wideLong?.height == 5000)
    }

    @Test func ocrShowsLoadingImmediatelyDeduplicatesClicksAndHandsOffToTranslation() async throws {
        let suite = "Luma.OCRFlow.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        actor ControlledOCR: OCRRecognizing {
            let started = AsyncStream<Void>.makeStream()
            private(set) var calls = 0
            private var pending: CheckedContinuation<[OCRLine], Error>?

            func recognize(fileURL: URL) async throws -> [OCRLine] {
                calls += 1
                return try await withCheckedThrowingContinuation { continuation in
                    pending = continuation
                    started.continuation.yield(())
                }
            }

            func recognize(image: CGImage) async throws -> [OCRLine] { [] }

            func finish(with lines: [OCRLine]) {
                pending?.resume(returning: lines)
                pending = nil
            }
        }

        let ocr = ControlledOCR()
        var ocrStarts = ocr.started.stream.makeAsyncIterator()
        let translation = DelayedTranslation()
        var translationStarts = translation.started.stream.makeAsyncIterator()

        let ocrPanel = OCRResultPanelController()
        let translationPanel = TranslationResultPanelController(translationService: translation, translationDefaults: defaults)
        let actions = ResultActions(
            ocrService: ocr,
            ocrResultPanel: ocrPanel,
            translationResultPanel: translationPanel
        )
        let asset = CaptureAsset(
            mode: .region,
            pixelWidth: 800,
            pixelHeight: 600,
            scale: 2,
            fileURL: URL(fileURLWithPath: "/tmp/luma-test-\(UUID()).png")
        )

        actions.recognizeText(asset: asset)
        #expect(ocrPanel.isRecognizing)
        #expect(!translationPanel.isPreparingSource)
        _ = await ocrStarts.next()

        // Clicking OCR again for the same asset should not restart Vision.
        actions.recognizeText(asset: asset)
        #expect(await ocr.calls == 1)

        // Sending to translation must not fire while OCR is still recognizing.
        ocrPanel.sendToTranslation()
        #expect(translationPanel.translationTask == nil)

        await ocr.finish(with: [
            OCRLine(text: "Hello OCR", normalizedBounds: .zero, confidence: 0.99)
        ])
        await actions.ocrTask?.value
        #expect(!ocrPanel.isRecognizing)
        #expect(ocrPanel.originalText == "Hello OCR")
        #expect(translationPanel.translationTask == nil)

        // Editing extracted text and explicitly handing off starts translation in the dedicated panel.
        ocrPanel.setOriginalTextForTesting("Hello Edited OCR")
        #expect(ocrPanel.originalText == "Hello Edited OCR")

        ocrPanel.sendToTranslation()
        #expect(translationPanel.sourceText == "Hello Edited OCR")
        _ = await translationStarts.next()
        await translation.finish()
        await translationPanel.translationTask?.value
        #expect(translationPanel.translatedText == "previous")
    }

    @Test func translateImageRunsIndependentlyFromOCRAndAutoTranslates() async throws {
        let suite = "Luma.TranslateFlow.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        actor ControlledOCR: OCRRecognizing {
            let started = AsyncStream<Void>.makeStream()
            private(set) var calls = 0
            private var pending: CheckedContinuation<[OCRLine], Error>?

            func recognize(fileURL: URL) async throws -> [OCRLine] {
                calls += 1
                return try await withCheckedThrowingContinuation { continuation in
                    pending = continuation
                    started.continuation.yield(())
                }
            }

            func recognize(image: CGImage) async throws -> [OCRLine] { [] }

            func finish(with lines: [OCRLine]) {
                pending?.resume(returning: lines)
                pending = nil
            }
        }

        let ocr = ControlledOCR()
        var ocrStarts = ocr.started.stream.makeAsyncIterator()
        let translation = DelayedTranslation()
        var translationStarts = translation.started.stream.makeAsyncIterator()

        let ocrPanel = OCRResultPanelController()
        let translationPanel = TranslationResultPanelController(translationService: translation, translationDefaults: defaults)
        let actions = ResultActions(
            ocrService: ocr,
            ocrResultPanel: ocrPanel,
            translationResultPanel: translationPanel
        )
        let asset = CaptureAsset(
            mode: .region,
            pixelWidth: 800,
            pixelHeight: 600,
            scale: 2,
            fileURL: URL(fileURLWithPath: "/tmp/luma-translate-test-\(UUID()).png")
        )

        actions.translateImage(asset: asset)
        #expect(translationPanel.isPreparingSource)
        #expect(!ocrPanel.isRecognizing)
        _ = await ocrStarts.next()

        // Clicking translate again for the same asset reuses the in-flight preparation.
        actions.translateImage(asset: asset)
        #expect(await ocr.calls == 1)

        // Manual translate must not fire while source text is still being prepared.
        translationPanel.translateText()
        #expect(translationPanel.translationTask == nil)

        await ocr.finish(with: [
            OCRLine(
                text: "Translate wrapped text cleanly",
                normalizedBounds: CGRect(x: 0.08, y: 0.80, width: 0.80, height: 0.03),
                confidence: 0.99
            ),
            OCRLine(
                text: "into a single sentence.",
                normalizedBounds: CGRect(x: 0.08, y: 0.76, width: 0.42, height: 0.03),
                confidence: 0.99
            )
        ])
        await actions.translationPreparationTask?.value
        #expect(!translationPanel.isPreparingSource)
        #expect(translationPanel.sourceText == "Translate wrapped text cleanly into a single sentence.")
        #expect(ocrPanel.originalText.isEmpty)

        // Dedicated translate entry automatically starts translation after preparation finishes.
        _ = await translationStarts.next()
        await translation.finish()
        await translationPanel.translationTask?.value
        #expect(translationPanel.translatedText == "previous")

        // Editing source text updates source text and clears stale translation.
        translationPanel.setSourceTextForTesting("Translate edited")
        #expect(translationPanel.sourceText == "Translate edited")
        #expect(translationPanel.translatedText.isEmpty)
    }
}
