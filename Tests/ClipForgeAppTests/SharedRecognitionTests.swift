import AppKit
import ClipForgeCore
import Testing
@testable import ClipForgeApp

private actor CountingReader: OCRRecognizing {
    private(set) var calls = 0
    func recognize(fileURL: URL) async throws -> [OCRLine] {
        calls += 1
        try await Task.sleep(for: .milliseconds(30))
        return [OCRLine(text: "Sample", normalizedBounds: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.1), confidence: 1)]
    }
    func recognize(image: CGImage) async throws -> [OCRLine] { [] }
}

private actor LocalTranslator: TranslationService {
    private(set) var inputs: [String] = []
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        inputs.append(request.sourceText)
        return TranslationResult(translatedText: "Sample translation", targetLanguage: request.targetLanguage)
    }
}

@MainActor
struct SharedRecognitionTests {
    @Test(arguments: [true, false])
    func bothPanelsShareOneRecognitionEvenIfOneCloses(closeOCR: Bool) async throws {
        _ = NSApplication.shared
        let suite = "Luma.SharedRecognition.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let reader = CountingReader()
        let service = LocalTranslator()
        let ocr = OCRResultPanelController()
        let translation = TranslationResultPanelController(translationService: service, translationDefaults: defaults)
        let actions = ResultActions(ocrService: reader, ocrResultPanel: ocr, translationResultPanel: translation)
        let asset = CaptureAsset(mode: .region, pixelWidth: 80, pixelHeight: 40, scale: 1,
                                 fileURL: URL(fileURLWithPath: "/tmp/\(UUID()).png"))
        defer {
            ocr.panel?.close()
            translation.panel?.close()
            defaults.removePersistentDomain(forName: suite)
        }

        actions.recognizeText(asset: asset)
        actions.translateImage(asset: asset)
        if closeOCR { ocr.panel?.close() } else { translation.panel?.close() }
        await actions.ocrTask?.value
        await actions.translationPreparationTask?.value
        await translation.translationTask?.value
        #expect(await reader.calls == 1)
        if closeOCR {
            #expect(ocr.originalText.isEmpty)
            #expect(translation.sourceText == "Sample")
            actions.recognizeText(asset: asset)
            await actions.ocrTask?.value
            #expect(await reader.calls == 1)
            #expect(ocr.originalText == "Sample")
        } else {
            #expect(ocr.originalText == "Sample")
            #expect(await service.inputs.isEmpty)
            ocr.setOriginalTextForTesting("Edited sample")
            actions.recognizeText(asset: asset)
            actions.translateImage(asset: asset)
            await translation.translationTask?.value
            #expect(translation.sourceText == "Edited sample")
            #expect(translation.imageSource == nil)
            #expect(await service.inputs == ["Edited sample"])
            #expect(await reader.calls == 1)
        }
        ocr.panel?.close()
        translation.panel?.close()
        #expect(actions.activeTextAssets.isEmpty)
        actions.recognizeText(asset: asset)
        await actions.ocrTask?.value
        #expect(await reader.calls == 2)
    }

    @Test func expiryRevisionAndLastCancellation() async throws {
        let reader = CountingReader()
        let pool = SharedRecognition(service: reader, lifetime: .milliseconds(40))
        let id = UUID()
        let one = SharedRecognition.Key(id: id, url: URL(fileURLWithPath: "/tmp/a.png"))
        let two = SharedRecognition.Key(id: id, url: URL(fileURLWithPath: "/tmp/b.png"))
        func read(_ key: SharedRecognition.Key) async throws {
            let token = UUID()
            let value = try await pool.request(key, reader: token).value
            pool.release(token, output: value)
        }
        try await read(one)
        try await read(one)
        #expect(await reader.calls == 1)
        try await read(two)
        #expect(await reader.calls == 2)
        try await Task.sleep(for: .milliseconds(100))
        try await read(two)
        #expect(await reader.calls == 3)
        pool.clear(removing: [id])
        try await read(two)
        #expect(await reader.calls == 4)
        let a = UUID(), b = UUID()
        let task = pool.request(one, reader: a)
        let sibling = pool.request(one, reader: b)
        pool.release(a)
        #expect(!task.isCancelled && !sibling.isCancelled)
        pool.release(b)
        #expect(task.isCancelled && sibling.isCancelled)
    }
}
