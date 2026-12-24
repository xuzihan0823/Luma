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
        #expect(model.models.ids.isEmpty)
        model.addModel("local-model")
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
        panel.setSourceTextForTesting("sample")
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

private actor ModelTestClient: TranslationHTTPClient {
    let started = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var requests: [URLRequest] = []
    private(set) var models: [String] = []
    private let pause: Bool

    init(pause: Bool = false) {
        self.pause = pause
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        if pause && requests.count == 1 {
            // Simulate a client that finishes even after its caller cancels.
            await withCheckedContinuation { continuation in
                pending = continuation
                started.continuation.yield(())
            }
        }
        let json: String
        var status = 200
        if request.httpMethod == "GET" {
            json = #"{"data":[{"id":"good"},{"id":"unsupported"}]}"#
        } else {
            let data = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try #require(body["model"] as? String)
            models.append(id)
            if id == "unsupported" {
                status = 400
                json = #"{"error":{"message":"no chat support"}}"#
            } else {
                json = #"{"choices":[{"message":{"content":"sample result"}}]}"#
            }
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(json.utf8), response)
    }

    func resume() {
        pending?.resume()
        pending = nil
    }
}

extension TranslationUITests {
    @Test func modelDiscoveryAndSelectionPersistPerGatewayPath() async throws {
        let suite = "Luma.ModelCatalog.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = "https://gateway.example/team/v1"
        let legacy = TranslationSettings(provider: .openAICompatible, openAIBaseURL: base, openAIModel: "legacy")
        #expect(legacy.save(to: defaults))
        let client = ModelTestClient()
        let keys = MemoryKeys()
        let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), keyStore: keys,
                                      translationDefaults: defaults, httpClient: client)
        #expect(model.models.ids == ["legacy"])
        model.currentAPIKeyBinding.wrappedValue = "draft"
        model.discoverModels()
        await model.discoveryTask?.value
        #expect(model.discoveredModels == ["good", "unsupported"])
        #expect(model.models.ids == ["legacy"])
        #expect(await client.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer draft")
        model.addModel("good")
        model.selectModel("good")
        model.openAIBaseURL = "https://gateway.example/other/v1"
        #expect(model.discoveredModels.isEmpty)
        #expect(model.models.ids.isEmpty)
        model.addModel("manual")
        #expect(TranslationSettings.load(from: defaults) == legacy)
        keys.state.withLock { $0.failWrite = 1 }
        model.saveTranslationSettings()
        #expect(TranslationSettings.load(from: defaults) == legacy)
        model.saveTranslationSettings()
        model.reloadAll()
        #expect(model.models.ids == ["manual"])
        model.openAIBaseURL = base + "/chat/completions/"
        #expect(model.models.ids == ["legacy", "good"])
        #expect(model.models.selected == "good")
        #expect(model.currentAPIKeyBinding.wrappedValue == "draft")
        model.removeModel("good")
        #expect(model.models.selected == "legacy")
        model.removeModel("legacy")
        model.saveTranslationSettings()
        #expect(model.translationStatus?.isError == true)
        #expect(TranslationSettings.load(from: defaults).openAIModel == "manual")
    }

    @Test func modelTestsContinueAfterFailureAndNeverChangeDefault() async throws {
        let suite = "Luma.ModelTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = ModelTestClient()
        let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), keyStore: MemoryKeys(),
                                      translationDefaults: defaults, httpClient: client)
        model.translationProvider = .openAICompatible
        model.openAIBaseURL = "http://localhost:11434/v1"
        for id in ["first", "unsupported", "good"] { model.addModel(id) }
        model.selectModel("good")
        model.testAllModels()
        await model.testTask?.value
        #expect(await client.models == ["first", "unsupported", "good"])
        #expect(model.modelResults["unsupported"]?.isError == true)
        #expect(model.modelResults["good"]?.message.contains("sample result") == true)
        #expect(model.translationStatus?.isError == true)
        model.testModel("first")
        await model.testTask?.value
        model.testTranslation()
        await model.testTask?.value
        #expect(await client.models == ["first", "unsupported", "good", "first", "good"])
        #expect(model.modelResults.count == 3)
        #expect(model.models.selected == "good")
        #expect(TranslationSettings.load(from: defaults) == .defaults)
        model.targetLanguage = .fr
        #expect(model.modelResults.isEmpty)
    }

    @Test func staleCatalogAndBatchResponsesAreDiscarded() async throws {
        let suite = "Luma.ModelCancellation.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for discovery in [true, false] {
            let client = ModelTestClient(pause: true)
            var starts = client.started.stream.makeAsyncIterator()
            let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), keyStore: MemoryKeys(),
                                          translationDefaults: defaults, httpClient: client)
            model.translationProvider = .openAICompatible
            model.currentAPIKeyBinding.wrappedValue = "example"
            model.addModel("second")
            if discovery { model.discoverModels() } else { model.testAllModels() }
            let task = try #require(discovery ? model.discoveryTask : model.testTask)
            _ = await starts.next()
            #expect(await client.requests.count == 1)
            if discovery {
                model.currentAPIKeyBinding.wrappedValue = "new"
            } else {
                model.openAIBaseURL = "https://other.example/v1"
            }
            await client.resume()
            await task.value
            #expect(task.isCancelled)
            #expect(await client.requests.count == 1)
            #expect(model.discoveredModels.isEmpty)
            #expect(model.discoveryError == nil)
            #expect(model.modelResults.isEmpty)
            #expect(!model.isTestingTranslation)
            #expect(model.translationStatus == nil)
        }
    }

    @Test func savedModelReceivesSmartOCRTextOnlyAfterTranslationAction() async throws {
        struct SampleOCR: OCRRecognizing {
            func recognize(fileURL: URL) async throws -> [OCRLine] {
                [OCRLine(text: "Sample text", normalizedBounds: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.1), confidence: 1)]
            }
            func recognize(image: CGImage) async throws -> [OCRLine] { [] }
        }
        let suite = "Luma.ModelOCR.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryKeys()
        let client = ModelTestClient()
        let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), keyStore: keys,
                                      translationDefaults: defaults, httpClient: client)
        model.translationProvider = .openAICompatible
        model.currentAPIKeyBinding.wrappedValue = "example"
        model.addModel("chosen")
        model.selectModel("chosen")
        model.saveTranslationSettings()
        let service = ConfiguredTranslationService(
            overrideConfiguration: .init(settings: TranslationSettings.load(from: defaults), apiKey: nil),
            httpClient: client, keyStore: keys
        )
        let panel = TranslationResultPanelController(translationService: service, translationDefaults: defaults)
        let actions = ResultActions(ocrService: SampleOCR(), translationResultPanel: panel)
        let asset = CaptureAsset(mode: .region, pixelWidth: 800, pixelHeight: 600, scale: 2,
                                 fileURL: URL(fileURLWithPath: "/tmp/luma-model-\(UUID()).png"))
        #expect(await client.requests.isEmpty)
        actions.translateImage(asset: asset)
        await actions.translationPreparationTask?.value
        await panel.translationTask?.value
        #expect(panel.translatedText == "sample result")
        #expect(await client.models == ["chosen"])
        let data = try #require(await client.requests.first?.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages.last == ["role": "user", "content": "Sample text"])
    }
}
