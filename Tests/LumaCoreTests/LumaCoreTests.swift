import Foundation
import Testing
@testable import LumaCore

private actor SequenceProvider: CaptureProvider {
    enum Outcome: Sendable {
        case success(CaptureAsset)
        case failure(String)
        case permissionDenied
        case cancelled
    }

    private var outcomes: [Outcome]
    private let delayNanoseconds: UInt64

    init(outcomes: [Outcome], delayNanoseconds: UInt64 = 0) {
        self.outcomes = outcomes
        self.delayNanoseconds = delayNanoseconds
    }

    func capture(mode: CaptureMode) async throws -> CaptureAsset {
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        guard outcomes.isEmpty == false else {
            throw CaptureError.unavailable("测试 provider 没有更多结果。")
        }
        switch outcomes.removeFirst() {
        case let .success(asset):
            return asset
        case let .failure(message):
            throw CaptureError.unavailable(message)
        case .permissionDenied:
            throw CaptureError.permissionDenied
        case .cancelled:
            throw CancellationError()
        }
    }
}

@Test("CaptureCommand maps to the expected mode")
func commandMapsToMode() {
    #expect(CaptureCommand.region == .region)
    #expect(CaptureCommand.display == .display)
    #expect(CaptureCommand.window == .window)
    #expect(CaptureCommand.longCapture == .longCapture)
}

@Test("CaptureAsset preserves lightweight metadata")
func assetMetadata() {
    let asset = CaptureAsset(mode: .region, pixelWidth: 1200, pixelHeight: 800, scale: 2)
    #expect(asset.pixelWidth == 1200)
    #expect(asset.pixelHeight == 800)
    #expect(asset.scale == 2)
    #expect(asset.fileURL == nil)
}

@Test("Pin sizing keeps Retina screenshots at their logical 1:1 size")
func pinSizingUsesRetinaLogicalSize() {
    let size = PinWindowSizing.logicalImageSize(
        pixelWidth: 2400,
        pixelHeight: 1600,
        scale: 2,
        fallback: CGSize(width: 10, height: 10)
    )
    #expect(size == CGSize(width: 1200, height: 800))
    #expect(PinWindowSizing.fittedSize(logicalSize: size, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000)) == size)
}

@Test("Pin sizing does not enlarge small screenshots")
func pinSizingDoesNotEnlargeSmallImages() {
    let size = CGSize(width: 240, height: 120)
    #expect(PinWindowSizing.fittedSize(logicalSize: size, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000)) == size)
}

@Test("Pin sizing scales oversized screenshots proportionally into the visible frame")
func pinSizingFitsOversizedImages() {
    let size = PinWindowSizing.fittedSize(
        logicalSize: CGSize(width: 2400, height: 1200),
        visibleFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
        margin: 16
    )
    #expect(abs(size.width - 1168) < 0.001)
    #expect(abs(size.height - 584) < 0.001)
}

@Test("Pin scroll zoom scales smoothly around anchor and respects min/max bounds")
func pinScrollZoomPreservesAspectAndClamps() {
    #expect(PinWindowSizing.scrollZoomFactor(deltaY: 0, isPrecise: true) == 1)
    #expect(PinWindowSizing.scrollZoomFactor(deltaY: 20, isPrecise: true) > 1)
    #expect(PinWindowSizing.scrollZoomFactor(deltaY: -20, isPrecise: true) < 1)

    let base = CGSize(width: 400, height: 200)
    let current = CGRect(x: 100, y: 100, width: 400, height: 200)
    let anchor = CGPoint(x: 200, y: 150) // 25% from left, 25% from bottom
    let zoomed = PinWindowSizing.zoomedFrame(
        currentFrame: current,
        baseSize: base,
        scaleFactor: 2.0,
        anchorInScreen: anchor
    )
    #expect(abs(zoomed.width - 800) < 0.001)
    #expect(abs(zoomed.height - 400) < 0.001)
    #expect(abs(zoomed.minX - 0) < 0.001)
    #expect(abs(zoomed.minY - 50) < 0.001)

    let clampedMin = PinWindowSizing.zoomedFrame(
        currentFrame: current,
        baseSize: base,
        scaleFactor: 0.01,
        anchorInScreen: nil
    )
    #expect(abs(clampedMin.width - 80) < 0.001)
    #expect(abs(clampedMin.height - 40) < 0.001)

    let clampedMax = PinWindowSizing.zoomedFrame(
        currentFrame: current,
        baseSize: base,
        scaleFactor: 20.0,
        anchorInScreen: nil
    )
    #expect(abs(clampedMax.width - 2000) < 0.001)
    #expect(abs(clampedMax.height - 1000) < 0.001)
}

@Test("Pin cascaded origin offsets additional pins inside the visible frame")
func pinCascadedOriginAvoidsExactOverlap() {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let size = CGSize(width: 400, height: 300)
    let first = PinWindowSizing.cascadedOrigin(size: size, visibleFrame: visible, existingFrames: [])
    #expect(first == CGPoint(x: 520, y: 300))

    let second = PinWindowSizing.cascadedOrigin(
        size: size,
        visibleFrame: visible,
        existingFrames: [CGRect(origin: first, size: size)]
    )
    #expect(second == CGPoint(x: 548, y: 272))
}

@Test("Shortcut matching supports characters, physical key codes, and exact Command modifiers")
func shortcutMatchingUsesKeyCodeFallback() {
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "c", keyCode: 0, command: true, option: false, control: false, shift: false) == .copy)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "中", keyCode: 35, command: true, option: false, control: false, shift: false) == .pin)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "x", keyCode: 1, command: true, option: false, control: false, shift: false) == .save)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "t", keyCode: 0, command: true, option: false, control: false, shift: false) == .translate)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "中", keyCode: 17, command: true, option: false, control: false, shift: false) == .translate)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "t", keyCode: 17, command: true, option: true, control: false, shift: false) == nil)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "o", keyCode: 31, command: true, option: true, control: false, shift: false) == nil)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: nil, keyCode: 53, command: false, option: false, control: false, shift: false) == .close)
}

@Test("Redaction coordinates convert between top-left, Vision and pixels")
func redactionCoordinateConversions() {
    let rect = NormalizedRect(visionRect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
    #expect(abs(rect.x - 0.1) < 0.0001)
    #expect(abs(rect.y - 0.4) < 0.0001)
    #expect(abs(rect.visionRect.minX - 0.1) < 0.0001)
    #expect(abs(rect.visionRect.minY - 0.2) < 0.0001)
    #expect(abs(rect.visionRect.width - 0.3) < 0.0001)
    #expect(abs(rect.visionRect.height - 0.4) < 0.0001)
    let pixels = rect.pixelRect(width: 1000, height: 500)
    #expect(abs(pixels.minX - 100) < 0.001)
    #expect(abs(pixels.minY - 200) < 0.001)
    #expect(NormalizedRect(x: -1, y: 2, width: 4, height: 4) == NormalizedRect(x: 0, y: 1, width: 1, height: 0))
}

@Test("Redaction document supports editing and undo redo")
func redactionDocumentEditing() {
    var document = RedactionDocument()
    let item = document.add(geometry: .rect(NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)))
    #expect(document.items.count == 1)
    document.setStyle(.pixelate, for: item.id)
    document.setIntensity(0.25, for: item.id)
    document.moveRect(id: item.id, by: CGPoint(x: 0.1, y: -0.05))
    #expect(document.item(id: item.id)?.style == .pixelate)
    document.resizeRect(id: item.id, to: NormalizedRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3))
    document.undo()
    #expect(document.canRedo)
    document.redo()
    document.remove(id: item.id)
    #expect(document.items.isEmpty)
    document.undo()
    #expect(document.items.count == 1)
    document.clear()
    #expect(document.items.isEmpty)

    // Verify single-step predicate removal + undo
    let phone = RedactionItem(geometry: .rect(NormalizedRect(x: 0.1, y: 0.1, width: 0.1, height: 0.05)), source: .smartSensitive(.phone))
    let email = RedactionItem(geometry: .rect(NormalizedRect(x: 0.3, y: 0.1, width: 0.2, height: 0.05)), source: .smartSensitive(.email))
    let manual = RedactionItem(geometry: .rect(NormalizedRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)), source: .manual)
    document.addAll([phone, email, manual])
    document.removeAll { if case .smartSensitive = $0.source { return true }; return false }
    #expect(document.items.map(\.id) == [manual.id])
    document.undo()
    #expect(document.items.count == 3)
}

@Test("Sensitive detector identifies supported secrets without normal text false positives")
func sensitiveDetectorCoverage() {
    let input = "手机号 13812345678, mail user@example.com, 身份证 11010519491231002X, IP 192.168.0.1, password: hunter2, sk-proj-abcdefghijklmnopqrstuvwxyz123456, https://example.com?a=1&token=urlSecret987"
    let matches = SensitiveTextDetector().detect(in: input)
    let categories = Set(matches.map(\.category))
    #expect(categories.contains(.phone))
    #expect(categories.contains(.email))
    #expect(categories.contains(.identityCard))
    #expect(categories.contains(.ipAddress))
    #expect(categories.contains(.passwordValue))
    #expect(categories.contains(.apiKeyToken))
    #expect(categories.contains(.urlSensitiveParameter))
    #expect(SensitiveTextDetector().detect(in: "hello world 12345 normal text").isEmpty)
}

@Test("Redaction settings persist in an isolated defaults suite")
func redactionSettingsPersistence() {
    let suite = "LumaTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = RedactionSettings(recentStyle: .solid(.gray), intensity: 0.42, brushWidth: 0.08, solidFill: .gray)
    #expect(settings.save(to: defaults))
    #expect(RedactionSettings.load(from: defaults) == settings)
}

@Test("Command B matches the blur shortcut")
func blurShortcutMatches() {
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "b", keyCode: 11, command: true, option: false, control: false, shift: false) == .blur)
    #expect(LumaShortcutMatcher.match(charactersIgnoringModifiers: "b", keyCode: 11, command: true, option: true, control: false, shift: false) == nil)
}

@Test("Empty long capture input is rejected")
func emptyLongCaptureInput() {
    let engine = SwiftOverlapEngine()
    #expect(throws: CaptureError.self) {
        try engine.findOverlap(previous: Data(), current: Data([1]))
    }
}

@Test("Pixel mapper converts Retina selection into image coordinates")
func pixelMapperConvertsRetinaSelection() {
    let mapper = PixelCoordinateMapper(pointSize: CGSize(width: 100, height: 80), scale: 2)
    let result = mapper.pixelRect(for: CGRect(x: 10, y: 20, width: 30, height: 15))
    #expect(result == CGRect(x: 20, y: 90, width: 60, height: 30))
}

@Test("AssetStore persists managed files and removes them")
func assetStorePersistsAndRemovesFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)", isDirectory: true)
    let source = root.appendingPathComponent("source.png")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("png fixture".utf8).write(to: source)
    defer { try? FileManager.default.removeItem(at: root) }

    let asset = CaptureAsset(mode: .region, pixelWidth: 20, pixelHeight: 10, scale: 2, fileURL: source)
    let store = AssetStore(rootURL: root.appendingPathComponent("Assets", isDirectory: true))
    let registered = try await store.register(asset)
    #expect(registered.fileURL != source)
    #expect(registered.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)

    let reloaded = AssetStore(rootURL: root.appendingPathComponent("Assets", isDirectory: true))
    let persisted = await reloaded.asset(for: asset.id)
    #expect(persisted == registered)

    try await reloaded.remove(asset.id)
    #expect(await reloaded.asset(for: asset.id) == nil)
    if let managedURL = registered.fileURL {
        #expect(FileManager.default.fileExists(atPath: managedURL.path) == false)
    }
}

@Test("AssetStore sorts persisted assets by creation time")
func assetStoreSortsAssets() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AssetStore(rootURL: root)
    let older = CaptureAsset(createdAt: Date(timeIntervalSince1970: 1), mode: .region, pixelWidth: 1, pixelHeight: 1, scale: 1)
    let newer = CaptureAsset(createdAt: Date(timeIntervalSince1970: 2), mode: .display, pixelWidth: 1, pixelHeight: 1, scale: 1)
    _ = try await store.register(older)
    _ = try await store.register(newer)
    #expect(await store.allAssets().map(\.id) == [newer.id, older.id])
}

@Test("CaptureCoordinator succeeds and can be started again")
@MainActor
func coordinatorCanRetryAfterSuccess() async throws {
    let asset = CaptureAsset(mode: .region, pixelWidth: 10, pixelHeight: 10, scale: 1)
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)"))
    let coordinator = CaptureCoordinator(
        provider: SequenceProvider(outcomes: [.success(asset), .success(asset)]),
        assetStore: store
    )

    await coordinator.start(.region)
    #expect(coordinator.state == .ready(asset))
    await coordinator.start(.display)
    #expect(coordinator.state == .ready(asset))
}

@Test("CaptureCoordinator reports failure and allows retry")
@MainActor
func coordinatorRetriesAfterFailure() async throws {
    let asset = CaptureAsset(mode: .region, pixelWidth: 10, pixelHeight: 10, scale: 1)
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)"))
    let coordinator = CaptureCoordinator(
        provider: SequenceProvider(outcomes: [.failure("测试失败"), .success(asset)]),
        assetStore: store
    )

    await coordinator.start(.region)
    #expect(coordinator.state == .failed("测试失败"))
    await coordinator.start(.region)
    #expect(coordinator.state == .ready(asset))
}

@Test("CaptureCoordinator maps cancellation to a failed cancelled state")
@MainActor
func coordinatorHandlesCancellation() async throws {
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)"))
    let coordinator = CaptureCoordinator(
        provider: SequenceProvider(outcomes: [.cancelled]),
        assetStore: store
    )

    await coordinator.start(.longCapture)
    #expect(coordinator.state == .failed(CaptureError.cancelled.localizedDescription))
    #expect(coordinator.lastError == .cancelled)
}

@Test("CaptureCoordinator exposes the permission guide path after denial")
@MainActor
func coordinatorRequiresPermissionGuideAfterDenial() async throws {
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)"))
    let coordinator = CaptureCoordinator(
        provider: SequenceProvider(outcomes: [.permissionDenied]),
        assetStore: store
    )

    await coordinator.start(.region)
    #expect(coordinator.requiresPermissionGuide)
    #expect(coordinator.lastError == .permissionDenied)
}

@Test("CaptureCoordinator keeps the active state when a second start is busy")
@MainActor
func coordinatorReportsBusyWithoutOverwritingActiveCapture() async throws {
    let asset = CaptureAsset(mode: .region, pixelWidth: 10, pixelHeight: 10, scale: 1)
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("LumaTests-\(UUID().uuidString)"))
    let coordinator = CaptureCoordinator(
        provider: SequenceProvider(outcomes: [.success(asset)], delayNanoseconds: 100_000_000),
        assetStore: store
    )

    let first = Task { @MainActor in await coordinator.start(.region) }
    try await Task.sleep(nanoseconds: 10_000_000)
    await coordinator.start(.display)
    #expect(coordinator.state == .capturing(.region))
    #expect(coordinator.lastError == .busy)
    #expect(await first.value == asset)
    #expect(coordinator.state == .ready(asset))
}

@Test("Long capture frame gate serializes work and enforces its limit")
func longCaptureFrameGateSerializesAndLimits() {
    var gate = LongCaptureFrameGate(initialFrameCount: 1, maxFrames: 2)
    #expect(gate.beginCapture() == .started)
    #expect(gate.beginCapture() == .busy)
    gate.finishCapture(succeeded: true)
    #expect(gate.frameCount == 2)
    #expect(gate.beginCapture() == .limitReached)
    gate.cancelCapture()
    #expect(gate.isCapturing == false)
}

@Test("Long capture frame gate leaves frame count unchanged after failure")
func longCaptureFrameGateHandlesFailure() {
    var gate = LongCaptureFrameGate(initialFrameCount: 1, maxFrames: 3)
    #expect(gate.beginCapture() == .started)
    gate.finishCapture(succeeded: false)
    #expect(gate.frameCount == 1)
    #expect(gate.canCapture)
}

@Test("Screen recording permission status provides clear user-facing copy")
func screenRecordingPermissionStatusCopy() {
    #expect(ScreenRecordingPermissionStatus.unchecked.title == "尚未检查")
    for status in [ScreenRecordingPermissionStatus.unchecked, .authorized, .needsRestart] {
        #expect(status.message.contains("Luma"))
    }
    #expect(ScreenRecordingPermissionStatus.denied.message.contains("屏幕录制权限"))
    #expect(ScreenRecordingPermissionStatus.authorized.isAuthorized)
    #expect(ScreenRecordingPermissionStatus.needsRestart.message.contains("重新启动"))
    #expect(ScreenRecordingPermissionStatus.checkFailed.isAuthorized == false)
}

@Test("Translation errors expose stable user-facing descriptions")
func translationErrorDescriptions() {
    #expect(TranslationError.emptyInput.localizedDescription == "没有可翻译的文字。")
    #expect(TranslationError.unavailable.localizedDescription == "当前设备无法使用系统翻译。")
    #expect(TranslationError.cancelled.localizedDescription == "翻译已取消。")
    #expect(TranslationError.failed("服务错误").localizedDescription == "服务错误")
}

@Test("Translation request sequence accepts only the latest request")
func translationRequestSequenceProtectsLatestResult() {
    var sequence = TranslationRequestSequence()
    let firstRequest = sequence.begin()
    let secondRequest = sequence.begin()

    #expect(sequence.isCurrent(firstRequest) == false)
    #expect(sequence.isCurrent(secondRequest))
}

private actor MockTranslationHTTPClient: TranslationHTTPClient {
    private let statusCode: Int
    private let responseData: Data
    private(set) var lastRequest: URLRequest?

    init(statusCode: Int = 200, json: String) {
        self.statusCode = statusCode
        self.responseData = Data(json.utf8)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (responseData, response)
    }
}

@Test("GeneralSettings persists save directory and validates existence")
func generalSettingsPersistenceAndResolution() throws {
    let suiteName = "LumaTests.General.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("LumaSaveDir-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let saved = GeneralSettings(defaultSaveDirectoryPath: tempDir.path)
    #expect(saved.save(to: defaults))

    let reloaded = GeneralSettings.load(from: defaults)
    #expect(reloaded.defaultSaveDirectoryPath == tempDir.path)
    #expect(reloaded.resolvedSaveDirectoryURL()?.path == tempDir.path)

    let missing = GeneralSettings(defaultSaveDirectoryPath: tempDir.appendingPathComponent("nonexistent").path)
    #expect(missing.resolvedSaveDirectoryURL() == nil)
}

@Test("TranslationSettings persists preferences and sanitizes target language")
func translationSettingsPersistenceAndSanitization() throws {
    let suiteName = "LumaTests.Translation.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let settings = TranslationSettings(
        provider: .openAICompatible,
        sourceLanguage: .auto,
        targetLanguage: .auto,
        openAIBaseURL: "  https://api.deepseek.com/v1  ",
        openAIModel: "  deepseek-chat  ",
        deepLEndpointMode: .pro
    )
    #expect(settings.save(to: defaults))

    let reloaded = TranslationSettings.load(from: defaults)
    #expect(reloaded.provider == .openAICompatible)
    #expect(reloaded.sourceLanguage == .auto)
    #expect(reloaded.targetLanguage == .en)
    #expect(reloaded.openAIBaseURL == "https://api.deepseek.com/v1")
    #expect(reloaded.openAIModel == "deepseek-chat")
    #expect(reloaded.deepLEndpointMode == .pro)
}

@Test("OpenAI-compatible service builds chat completion request and parses translation")
func openAICompatibleTranslationWorks() async throws {
    let client = MockTranslationHTTPClient(
        json: #"{"choices":[{"message":{"content":"Hello, Luma!"}}]}"#
    )
    let service = OpenAICompatibleTranslationService(
        configuration: .init(
            baseURL: "https://api.openai.com/v1/",
            apiKey: "sk-test-key",
            model: "gpt-4o-mini"
        ),
        httpClient: client
    )

    let result = try await service.translate(
        TranslationRequest(sourceText: "你好，Luma！", sourceLanguage: nil, targetLanguage: "en")
    )
    #expect(result.translatedText == "Hello, Luma!")

    let request = try #require(await client.lastRequest)
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-key")
}

@Test("OpenAI-compatible service allows empty key on localhost and rejects empty key on remote host")
func openAICompatibleLoopbackAndValidation() async throws {
    let remoteService = OpenAICompatibleTranslationService(
        configuration: .init(baseURL: "https://api.openai.com/v1", apiKey: "", model: "gpt-4o-mini"),
        httpClient: MockTranslationHTTPClient(json: "{}")
    )
    await #expect(throws: TranslationError.self) {
        _ = try await remoteService.translate(TranslationRequest(sourceText: "hello", targetLanguage: "zh-Hans"))
    }

    let localClient = MockTranslationHTTPClient(
        json: #"{"choices":[{"message":{"content":"你好"}}]}"#
    )
    let localService = OpenAICompatibleTranslationService(
        configuration: .init(baseURL: "http://127.0.0.1:11434/v1", apiKey: "", model: "qwen2.5:7b"),
        httpClient: localClient
    )
    let result = try await localService.translate(TranslationRequest(sourceText: "hello", targetLanguage: "zh-Hans"))
    #expect(result.translatedText == "你好")
    let request = try #require(await localClient.lastRequest)
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
}

@Test("DeepL service auto-selects Free or Pro endpoint and parses response")
func deepLTranslationAndEndpointResolution() async throws {
    #expect(
        DeepLTranslationService.resolveEndpointURL(apiKey: "abc:fx", mode: .auto).absoluteString
            == "https://api-free.deepl.com/v2/translate"
    )
    #expect(
        DeepLTranslationService.resolveEndpointURL(apiKey: "abc-pro", mode: .auto).absoluteString
            == "https://api.deepl.com/v2/translate"
    )
    #expect(
        DeepLTranslationService.resolveEndpointURL(apiKey: "abc-pro", mode: .free).absoluteString
            == "https://api-free.deepl.com/v2/translate"
    )

    let client = MockTranslationHTTPClient(
        json: #"{"translations":[{"detected_source_language":"ZH","text":"Good morning"}]}"#
    )
    let service = DeepLTranslationService(
        configuration: .init(apiKey: "key123:fx", endpointMode: .auto),
        httpClient: client
    )
    let result = try await service.translate(
        TranslationRequest(sourceText: "早上好", sourceLanguage: nil, targetLanguage: "en")
    )
    #expect(result.translatedText == "Good morning")
    #expect(result.sourceLanguage == "ZH")

    let request = try #require(await client.lastRequest)
    #expect(request.url?.absoluteString == "https://api-free.deepl.com/v2/translate")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key key123:fx")
}

@Test("Google Translate service sends API key header and parses translated text")
func googleTranslationWorks() async throws {
    let client = MockTranslationHTTPClient(
        json: #"{"data":{"translations":[{"translatedText":"你好世界","detectedSourceLanguage":"en"}]}}"#
    )
    let service = GoogleTranslationService(
        configuration: .init(apiKey: "AIza-test"),
        httpClient: client
    )
    let result = try await service.translate(
        TranslationRequest(sourceText: "Hello world", sourceLanguage: nil, targetLanguage: "zh-Hans")
    )
    #expect(result.translatedText == "你好世界")
    #expect(result.sourceLanguage == "en")

    let request = try #require(await client.lastRequest)
    #expect(request.value(forHTTPHeaderField: "X-Goog-Api-Key") == "AIza-test")
    let bodyData = try #require(request.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    #expect(body["target"] as? String == "zh-CN")
    #expect(body["format"] as? String == "text")
    #expect(body["source"] == nil)
}

private func makeSyntheticPage(width: Int, totalHeight: Int) -> Data {
    var bytes = Data(count: width * totalHeight * 4)
    bytes.withUnsafeMutableBytes { raw in
        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        for y in 0..<totalHeight {
            // Deterministic varied row patterns resembling text/UI lines.
            let lineBlock = (y / 14)
            let isTextRow = (y % 14) >= 3 && (y % 14) <= 10
            let rowSeed = (lineBlock &* 73 &+ y &* 11) & 0xFF
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let inText = isTextRow && ((x + rowSeed) % max(7, (lineBlock % 19) + 7)) < 4
                let value: UInt8 = inText ? UInt8(30 + ((x * 3 + lineBlock * 17) % 120)) : 244
                ptr[idx] = value
                ptr[idx + 1] = value
                ptr[idx + 2] = value
                ptr[idx + 3] = 255
            }
        }
    }
    return bytes
}

private func sliceSyntheticPage(
    _ page: Data,
    width: Int,
    yOffset: Int,
    viewportHeight: Int,
    scrollbarAtTop: Bool = false
) -> Data {
    let rowBytes = width * 4
    let start = yOffset * rowBytes
    var slice = Data(page[start..<(start + viewportHeight * rowBytes)])
    // Simulate a moving scrollbar thumb on the rightmost 8% edge.
    slice.withUnsafeMutableBytes { raw in
        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        let barStartX = Int(Double(width) * 0.93)
        let thumbYRange = scrollbarAtTop ? 10..<70 : (viewportHeight - 80)..<(viewportHeight - 20)
        for y in thumbYRange {
            for x in barStartX..<width {
                let idx = (y * width + x) * 4
                ptr[idx] = 90
                ptr[idx + 1] = 90
                ptr[idx + 2] = 90
                ptr[idx + 3] = 255
            }
        }
    }
    return slice
}

@Test("BidirectionalOverlapMatcher detects exact downward, upward, and unchanged scroll shifts")
func bidirectionalOverlapMatcherDetectsExactShifts() throws {
    let width = 320
    let viewportHeight = 400
    let page = makeSyntheticPage(width: width, totalHeight: 1200)

    let frameA = sliceSyntheticPage(page, width: width, yOffset: 300, viewportHeight: viewportHeight, scrollbarAtTop: true)
    let frameDown = sliceSyntheticPage(page, width: width, yOffset: 437, viewportHeight: viewportHeight, scrollbarAtTop: false)
    let frameUp = sliceSyntheticPage(page, width: width, yOffset: 207, viewportHeight: viewportHeight, scrollbarAtTop: false)
    let frameTooFar = sliceSyntheticPage(page, width: width, yOffset: 760, viewportHeight: viewportHeight, scrollbarAtTop: false)

    let sigA = try #require(LumaFrameSignature.fromPixelBuffer(data: frameA, width: width, height: viewportHeight, bytesPerRow: width * 4))
    let sigDown = try #require(LumaFrameSignature.fromPixelBuffer(data: frameDown, width: width, height: viewportHeight, bytesPerRow: width * 4))
    let sigUp = try #require(LumaFrameSignature.fromPixelBuffer(data: frameUp, width: width, height: viewportHeight, bytesPerRow: width * 4))
    let sigTooFar = try #require(LumaFrameSignature.fromPixelBuffer(data: frameTooFar, width: width, height: viewportHeight, bytesPerRow: width * 4))

    let matcher = BidirectionalOverlapMatcher()

    #expect(matcher.match(previous: sigA, current: sigA) == .unchanged)

    if case let .scrolledDown(pixels, confidence, _) = matcher.match(previous: sigA, current: sigDown) {
        #expect(pixels == 137)
        #expect(confidence > 0.85)
    } else {
        Issue.record("Expected exact downward scroll match of 137px")
    }

    if case let .scrolledUp(pixels, confidence, _) = matcher.match(previous: sigA, current: sigUp) {
        #expect(pixels == 93)
        #expect(confidence > 0.85)
    } else {
        Issue.record("Expected exact upward scroll match of 93px")
    }

    #expect(matcher.match(previous: sigA, current: sigTooFar) == .noMatch)
}

@Test("BidirectionalOverlapMatcher isolates scrolling band between sticky header and chat composer footer")
func bidirectionalOverlapMatcherExcludesStickyHeaderAndFooter() throws {
    let width = 320
    let viewportHeight = 480
    let headerHeight = 36
    let footerHeight = 120
    let scrollingHeight = viewportHeight - headerHeight - footerHeight
    let page = makeSyntheticPage(width: width, totalHeight: 1200)

    func makeChatFrame(scrollY: Int) -> Data {
        var data = Data(count: width * viewportHeight * 4)
        let rowBytes = width * 4
        data.withUnsafeMutableBytes { dstRaw in
            page.withUnsafeBytes { srcRaw in
                guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                // Static top header (fixed dark bar with border)
                for y in 0..<headerHeight {
                    let shade: UInt8 = y == headerHeight - 1 ? 80 : 38
                    for x in 0..<width {
                        let idx = (y * width + x) * 4
                        dst[idx] = shade; dst[idx + 1] = shade; dst[idx + 2] = shade; dst[idx + 3] = 255
                    }
                }
                // Middle scrolling chat messages
                for y in 0..<scrollingHeight {
                    let srcOffset = (scrollY + y) * rowBytes
                    let dstOffset = (headerHeight + y) * rowBytes
                    memcpy(dst.advanced(by: dstOffset), src.advanced(by: srcOffset), rowBytes)
                }
                // Static bottom chat composer box
                for y in (viewportHeight - footerHeight)..<viewportHeight {
                    let localY = y - (viewportHeight - footerHeight)
                    let shade: UInt8 = (localY == 12 || localY == footerHeight - 12) ? 110 : 48
                    for x in 0..<width {
                        let idx = (y * width + x) * 4
                        dst[idx] = shade; dst[idx + 1] = shade; dst[idx + 2] = shade; dst[idx + 3] = 255
                    }
                }
            }
        }
        return data
    }

    let sig0 = try #require(LumaFrameSignature.fromPixelBuffer(data: makeChatFrame(scrollY: 100), width: width, height: viewportHeight, bytesPerRow: width * 4))
    let sig1 = try #require(LumaFrameSignature.fromPixelBuffer(data: makeChatFrame(scrollY: 184), width: width, height: viewportHeight, bytesPerRow: width * 4))

    let matcher = BidirectionalOverlapMatcher()
    let match = matcher.match(previous: sig0, current: sig1)
    if case let .scrolledDown(pixels, confidence, activeBand) = match {
        #expect(pixels == 84)
        #expect(confidence > 0.85)
        #expect(activeBand.lowerBound >= headerHeight)
        #expect(activeBand.upperBound <= viewportHeight - footerHeight)

        let layout = ScrollSeamLayout(
            frameHeight: viewportHeight,
            activeTop: activeBand.lowerBound,
            activeBottom: activeBand.upperBound
        )
        #expect(layout.topSeamY >= headerHeight)
        #expect(layout.bottomSeamY < viewportHeight - footerHeight)
    } else {
        Issue.record("Expected exact downward shift of 84px inside sticky header/footer bounds")
    }
}

@Test("LongCaptureCanvasTracker expands bidirectionally without duplicating revisited regions")
func longCaptureCanvasTrackerHandlesBidirectionalScrollWithoutDuplication() {
    var tracker = LongCaptureCanvasTracker(frameHeight: 400, maxTotalHeight: 1000)
    let band = 0..<400
    #expect(tracker.totalHeight == 400)
    #expect(tracker.viewportTop == 0)

    // Scroll down 150px -> appends 150px to bottom.
    #expect(tracker.apply(.scrolledDown(pixels: 150, confidence: 0.95, activeBand: band)) == .appendBottom(pixelHeight: 150))
    #expect(tracker.totalHeight == 550)
    #expect(tracker.viewportTop == 150)

    // Scroll back up 80px -> still inside captured region, zero duplication.
    #expect(tracker.apply(.scrolledUp(pixels: 80, confidence: 0.95, activeBand: band)) == .none)
    #expect(tracker.totalHeight == 550)
    #expect(tracker.viewportTop == 70)

    // Scroll up 170px -> 100px past original top, prepends 100px.
    #expect(tracker.apply(.scrolledUp(pixels: 170, confidence: 0.95, activeBand: band)) == .prependTop(pixelHeight: 100))
    #expect(tracker.totalHeight == 650)
    #expect(tracker.viewportTop == 0)

    // Scroll down 250px -> still inside captured range (0+250+400 == 650), zero duplication.
    #expect(tracker.apply(.scrolledDown(pixels: 250, confidence: 0.95, activeBand: band)) == .none)
    #expect(tracker.totalHeight == 650)
    #expect(tracker.viewportTop == 250)

    // Scroll down 200px -> extends 200px past bottom (total 850 <= 1000).
    #expect(tracker.apply(.scrolledDown(pixels: 200, confidence: 0.95, activeBand: band)) == .appendBottom(pixelHeight: 200))
    #expect(tracker.totalHeight == 850)

    // Exceeding maxTotalHeight returns limitReached without mutating height.
    #expect(tracker.apply(.scrolledDown(pixels: 200, confidence: 0.95, activeBand: band)) == .limitReached)
    #expect(tracker.totalHeight == 850)
}
