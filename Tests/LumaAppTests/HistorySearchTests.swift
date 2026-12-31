import AppKit
import CryptoKit
import LumaCore
import Testing
@testable import LumaApp

private actor SearchReader {
    private(set) var calls = 0
    private var completion: CheckedContinuation<Void, Never>?
    private var start: CheckedContinuation<Void, Never>?

    func waitForStart() async {
        if calls == 0 { await withCheckedContinuation { start = $0 } }
    }

    func finish() { completion?.resume() }

    func recognize() async -> String {
        calls += 1
        start?.resume()
        await withCheckedContinuation { completion = $0 }
        return "obsolete result"
    }
}

private actor ReadCounter {
    private(set) var reads = 0

    func read(_ source: HistorySource, worker: ClipboardWorker) async throws -> String {
        reads += 1
        switch source {
        case .screenshot(let asset): return try VisionOCRService.indexText(file: asset.fileURL, png: nil, progress: {})
        case .clipboard(let entry):
            let data = try await worker.imageData(for: entry.id)
            return try VisionOCRService.indexText(file: nil, png: data, progress: {})
        }
    }
}

@MainActor
struct HistorySearchTests {
    private func samplePNG() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 780, height: 160, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: 780, height: 160))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        ("Docker Desktop 文字识别 2026" as NSString).draw(at: NSPoint(x: 40, y: 48),
            withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    @Test func unifiedResultsAndEncryptedCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let settings = ClipboardSettings(defaults: defaults)
        settings.history = true
        settings.imageSearch = true
        settings.smartSearch = true
        let directory = root.appendingPathComponent("Search")
        let key = SymmetricKey(size: .bits256)
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let worker = ClipboardWorker(directory: root.appendingPathComponent("Clips"), key: key)
        let reader = ReadCounter()
        let index = HistorySearch(classifier: { _ in [] }, directory: directory, key: key, automaticBudget: false) {
            try await reader.read($0, worker: worker)
        }
        let model = ClipboardController(settings: settings, board: board, worker: worker, store: store,
                                        search: index)
        let png = try samplePNG()
        let shot = try await store.importClipboardImage(png)
        model.screenshotsChanged()
        await model.screenshotSync?.value
        await index.waitUntilIdle()
        #expect(await reader.reads == 1)
        await model.apply(.open)
        let longText = String(repeating: "x", count: 500) + " Docker build"
        for item in [ClipContent.text(longText), .link("https://example.org/Docker"),
                     .files([URL(fileURLWithPath: "/tmp/docker.json")]), .png(png)] {
            #expect(ClipboardFormat.write(item, to: board))
            await model.poll()
        }
        await index.waitUntilIdle()
        #expect(model.entries.count == 4)
        #expect(model.items.isEmpty && model.searchTask == nil)
        #expect(await reader.reads == 1)
        model.query = "  dOCker "
        await model.searchTask?.value
        #expect(model.items.count == 5)
        #expect(model.items.contains { $0.id == .screenshot(shot.id) })
        #expect(model.items.contains { $0.excerpt.hasSuffix("Docker build") })
        #expect(!model.searching && !model.incomplete)
        model.toggleFilter(.images)
        await model.searchTask?.value
        #expect(model.items.count == 2)
        #expect(model.items.contains { $0.id == .screenshot(shot.id) })
        #expect(await reader.reads == 1)
        model.toggleFilter(.images)
        await model.searchTask?.value
        #expect(model.items.count == 5)
        model.toggleClipboardHistory()
        await model.searchTask?.value
        #expect(model.query == "  dOCker " && model.items.count == 4)
        #expect(!model.items.contains { $0.id == .screenshot(shot.id) })
        model.query = ""
        #expect(model.items.map(\.id) == model.entries.map { .clipboard($0.id) })
        #expect(model.items.allSatisfy { $0.excerpt.count <= 160 })
        model.toggleClipboardHistory()
        model.query = "  dOCker "
        await model.searchTask?.value
        #expect(model.items.count == 5)
        #expect(await store.allAssets().count == 1)
        let cached = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(cached.count == 4)
        for url in cached {
            let bytes = try Data(contentsOf: url)
            #expect(bytes.range(of: Data("Docker".utf8)) == nil)
        }
        let reopened = HistorySearch(directory: directory, key: key, automaticBudget: false) { try await reader.read($0, worker: worker) }
        await reopened.synchronize(clips: model.entries, busy: { false }, notify: {})
        await reopened.synchronize(screenshots: [shot], busy: { false }, notify: {})
        await reopened.waitUntilIdle()
        #expect(await reader.reads == 1)
        let hit = try await reopened.search("Desktop", entries: model.entries, screenshots: [shot])
        #expect(hit.hits.count == 2 && hit.remaining == 0)
        let other = HistorySearch(directory: directory, key: SymmetricKey(size: .bits256), automaticBudget: false) {
            _ in throw OCRServiceError.unreadableImage
        }
        await other.synchronize(clips: model.entries, busy: { false }, notify: {})
        await other.synchronize(screenshots: [shot], busy: { false }, notify: {})
        await other.waitUntilIdle()
        let miss = try await other.search("Desktop", entries: model.entries, screenshots: [shot])
        #expect(miss.hits.isEmpty && miss.incomplete)
        let panel = GlassPanelWindow(title: "Test", initialSize: CGSize(width: 470, height: 330),
                                     rootView: ClipboardPanel(model: model, settings: settings))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.layoutIfNeeded()
        #expect(panel.contentView?.frame.width == 470)
        panel.close()
        await model.apply(.delete(Set(model.entries.map(\.id))))
        await model.searchTask?.value
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining.count == 2 && remaining.allSatisfy { $0.hasPrefix("shot-") })
        let actions = ResultActions(imagePasteboard: board)
        model.copyScreenshot = actions.copyImage
        #expect(ClipboardFormat.write(.text("before selection"), to: board))
        model.choose(try #require(model.items.first))
        await model.importTask?.value
        #expect(ClipboardFormat.read(board) == .png(png))
        await model.poll()
        #expect(model.entries.isEmpty)
        settings.history = false
        model.query = "Desktop"
        await model.searchTask?.value
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        try await store.markRedactionSource(shot.id)
        model.screenshotsChanged()
        await model.searchTask?.value
        #expect(model.items.isEmpty)
        await model.screenshotSync?.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func imageFilterRequiresSmartSearchAndResetsWhenDisabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let settings = ClipboardSettings(defaults: defaults)
        settings.history = true
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let worker = ClipboardWorker(directory: root.appendingPathComponent("Clips"), key: SymmetricKey(size: .bits256))
        let reader = ReadCounter()
        let key = SymmetricKey(size: .bits256)
        let directory = root.appendingPathComponent("Search")
        let smartIndex = HistorySearch(classifier: { _ in ["cat"] }, directory: directory,
                                       key: key, automaticBudget: false) { try await reader.read($0, worker: worker) }
        let model = ClipboardController(settings: settings, board: board, worker: worker, store: store,
            search: settings.smartSearch ? smartIndex : HistorySearch(directory: directory, key: key, automaticBudget: false))
        settings.onChange = { [weak model] in model?.applyImageSearchSetting() }
        let png = try samplePNG()
        let shot = try await store.importClipboardImage(png)
        await model.apply(.open)
        for item in [ClipContent.text("needle"), .link("https://example.org/needle"),
                     .files([URL(fileURLWithPath: "/tmp/needle.pdf")]), .png(png)] {
            #expect(ClipboardFormat.write(item, to: board))
            await model.poll()
        }
        let text = try #require(model.entries.first { $0.content == .text("needle") })
        await model.apply(.favorite(text.id))
        model.toggleFilter(.favorites)
        #expect(model.items.isEmpty && model.searchTask == nil)
        model.query = "needle"
        await model.searchTask?.value
        #expect(model.items.map(\.id) == [.clipboard(text.id)])
        model.selected = model.items.first?.id
        model.toggleFilter(.links)
        #expect(model.selected == nil && model.items.isEmpty)
        await model.searchTask?.value
        #expect(model.items.map(\.excerpt) == ["https://example.org/needle"])
        model.toggleFilter(.favorites)
        let previous = model.searchTask
        model.toggleFilter(.files)
        await previous?.value
        await model.searchTask?.value
        #expect(model.items.map(\.excerpt) == ["needle.pdf"])
        model.toggleFilter(.files)
        await model.searchTask?.value
        #expect(model.filter == nil && model.items.count == 3)
        model.toggleFilter(.images)
        #expect(model.filter == nil)
        model.query = shot.previewTitle
        await model.searchTask?.value
        #expect(model.items.isEmpty)
        settings.smartSearch = true
        await model.indexTransition?.value
        await model.screenshotSync?.value
        await smartIndex.waitUntilIdle()
        await model.searchTask?.value
        model.toggleFilter(.images)
        #expect(model.filter == .images)
        await model.searchTask?.value
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        model.query = shot.createdAt.formatted(Date.ISO8601FormatStyle(timeZone: .current).year())
        await model.searchTask?.value
        #expect(model.items.count == 2)
        model.query = "猫"
        await model.searchTask?.value
        #expect(model.items.count == 2 && model.items.allSatisfy(\.isClassification))
        model.protectedSources = { [shot.id] }
        model.screenshotsChanged()
        await model.searchTask?.value
        #expect(model.items.count == 1)
        model.protectedSources = { [] }
        try await store.markRedactionSource(shot.id)
        model.screenshotsChanged()
        await model.screenshotSync?.value
        await model.searchTask?.value
        #expect(model.items.count == 1 && model.remaining == 0 && !model.incomplete)
        settings.smartSearch = false
        await model.indexTransition?.value
        await model.searchTask?.value
        #expect(model.filter == nil && model.items.isEmpty)
        model.query = "needle"
        await model.searchTask?.value
        #expect(model.items.count == 3)
        #expect(await reader.reads == 0)
    }

    @Test func optInStopsPendingVisionAndKeepsClipboardSearchAndEncryptedCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let settings = ClipboardSettings(defaults: defaults)
        settings.history = true
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let shot = try await store.importClipboardImage(samplePNG())
        let cache = root.appendingPathComponent("Search")
        let key = SymmetricKey(size: .bits256)
        let worker = ClipboardWorker(directory: root.appendingPathComponent("Clips"), key: key)
        let reader = SearchReader()
        let model = ClipboardController(settings: settings, board: board, worker: worker, store: store,
            search: HistorySearch(directory: cache, key: key, automaticBudget: false) { _ in await reader.recognize() })
        settings.onChange = { [weak model] in model?.applyImageSearchSetting() }
        await model.apply(.open)
        #expect(ClipboardFormat.write(.text("ordinary keyword"), to: board))
        await model.poll()
        #expect(ClipboardFormat.write(.png(try samplePNG()), to: board))
        await model.poll()
        model.screenshotsChanged()
        await model.screenshotSync?.value
        model.query = "keyword"
        await model.searchTask?.value
        #expect(model.items.count == 1 && model.remaining == 0)
        #expect(await reader.calls == 0)
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        settings.imageSearch = true
        await model.indexTransition?.value
        await reader.waitForStart()
        settings.imageSearch = false
        await model.indexTransition?.value
        await reader.finish()
        await model.searchTask?.value
        #expect(model.items.count == 1 && model.remaining == 0 && settings.history)
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let name = try #require(HistorySource.screenshot(shot).cacheName)
        let url = cache.appendingPathComponent(name)
        let encrypted = try AES.GCM.seal(Data("cached keyword".utf8), using: key, authenticating: Data(name.utf8))
        try encrypted.combined?.write(to: url)
        await model.apply(.delete(Set(model.entries.filter { $0.content.isImage }.map(\.id))))
        settings.imageSearch = true
        await model.indexTransition?.value
        await model.screenshotSync?.value
        for _ in 0..<100 where model.items.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.items.count == 2)
        settings.imageSearch = false
        await model.indexTransition?.value
        await model.searchTask?.value
        #expect(model.items.count == 1 && model.remaining == 0 && settings.history)
        #expect(FileManager.default.fileExists(atPath: url.path))
        try await store.remove(shot.id)
        model.screenshotsChanged()
        await model.screenshotSync?.value
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await reader.calls == 1)
    }

    @Test func cancelledRecognitionCannotRestoreRemovedResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let shot = try await store.importClipboardImage(samplePNG())
        let reader = SearchReader()
        let directory = root.appendingPathComponent("Search")
        let index = HistorySearch(classifier: { _ in [] }, directory: directory, key: SymmetricKey(size: .bits256), automaticBudget: false) {
            _ in await reader.recognize()
        }
        let settings = ClipboardSettings(defaults: defaults)
        settings.imageSearch = true
        settings.smartSearch = true
        let model = ClipboardController(settings: settings, board: board, store: store, search: index)
        model.screenshotsChanged()
        await model.screenshotSync?.value
        await reader.waitForStart()
        model.query = "obsolete"
        await model.searchTask?.value
        #expect(model.remaining == 1 && !model.searching)
        model.query = ""
        #expect(await reader.calls == 1)
        try await store.remove(shot.id)
        model.screenshotsChanged()
        model.query = "different"
        await model.screenshotSync?.value
        await reader.finish()
        await index.waitUntilIdle()
        await model.searchTask?.value
        #expect(model.items.isEmpty && !model.searching)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isEmpty)
    }

    @Test func oversizedTextRemainsSearchableWithoutGrowingTheMemoryTable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let shot = try await store.importClipboardImage(samplePNG())
        let text = String(repeating: "x", count: 132 * 1024) + " final line"
        let table = try #require(HistoryTextIndex())
        #expect(!table.insert(text, name: "long"))
        let index = HistorySearch(directory: root, key: SymmetricKey(size: .bits256), automaticBudget: false) { _ in text }
        await index.synchronize(screenshots: [shot], busy: { false }, notify: {})
        await index.waitUntilIdle()
        let result = try await index.search("final", entries: [], screenshots: [shot])
        #expect(result.hits.count == 1 && result.remaining == 0)
    }

    @Test func transientFailureRetriesOnceAndSearchDoesNotRestartFailedWork() async throws {
        actor Attempts {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let shot = try await store.importClipboardImage(samplePNG())
        for succeeds in [false, true] {
            let attempts = Attempts()
            let index = HistorySearch(directory: root, key: SymmetricKey(size: .bits256), automaticBudget: false) { _ in
                let attempt = await attempts.next()
                guard attempt == 2, succeeds else { throw OCRServiceError.timedOut }
                return "available"
            }
            await index.synchronize(screenshots: [shot], busy: { false }, notify: {})
            await index.waitUntilIdle()
            for _ in 0..<3 {
                let batch = try await index.search("available", entries: [], screenshots: [shot])
                #expect(batch.hits.isEmpty != succeeds && batch.incomplete != succeeds)
            }
            #expect(await attempts.count == 2)
        }
    }

    @Test func duplicateCachesStaySeparateAcrossRestoreCorruptionAndRemoval() async throws {
        actor Calls {
            private(set) var count = 0
            func record() { count += 1 }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let png = try samplePNG()
        let first = try await store.importClipboardImage(png)
        let second = try await store.importClipboardImage(png)
        let third = try await store.importClipboardImage(png)
        let directory = root.appendingPathComponent("Search")
        let key = SymmetricKey(size: .bits256)
        let reads = Calls(), classifications = Calls()
        func makeIndex() -> HistorySearch {
            HistorySearch(classifier: { _ in
                await classifications.record()
                return ["cat"]
            }, directory: directory, key: key, automaticBudget: false) { _ in
                await reads.record()
                return "printed ocean"
            }
        }
        func sync(_ index: HistorySearch, _ shots: [CaptureAsset]) async {
            await index.synchronize(screenshots: shots, smart: true, busy: { false }, notify: {})
            await index.waitUntilIdle()
        }
        let initial = makeIndex()
        await sync(initial, [first, second])
        #expect(await reads.count == 1)
        #expect(await classifications.count == 1)
        await initial.stop()

        let restored = makeIndex()
        await sync(restored, [first, second])
        // Only the second copy has usable text, only the first has usable tags.
        let textName = try #require(HistorySource.screenshot(first).cacheName)
        let tagName = try #require(HistorySource.screenshot(second).tagCacheName)
        for name in [textName, tagName] { try Data([0]).write(to: directory.appendingPathComponent(name)) }
        await sync(restored, [first, second, third])
        #expect(await reads.count == 1)
        #expect(await classifications.count == 1)
        await sync(restored, [third])
        let text = try await restored.search("ocean", entries: [], screenshots: [third])
        let tags = try await restored.search("猫", entries: [], screenshots: [third], imageText: false, smart: true)
        #expect(text.hits.map(\.id) == [.screenshot(third.id)])
        #expect(tags.hits.map(\.id) == [.screenshot(third.id)])
        #expect(tags.hits.first?.isClassification == true)
        await sync(restored, [])
        await sync(restored, [first])
        #expect(await reads.count == 2)
        #expect(await classifications.count == 2)
    }

    @Test func knownClipboardDuplicateReusesRestoredResultsWhileVisionIsPaused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let png = try samplePNG()
        let shot = try await store.importClipboardImage(png)
        let directory = root.appendingPathComponent("Search")
        let key = SymmetricKey(size: .bits256)
        var clips = try ClipboardHistory(directory: root.appendingPathComponent("Clips"), key: key)
        try clips.record(.png(png), days: 7, limit: 100)
        let initial = HistorySearch(classifier: { _ in ["cat"] }, directory: directory,
                                    key: key, automaticBudget: false) { _ in "printed ocean" }
        await initial.synchronize(screenshots: [shot], smart: true, busy: { false }, notify: {})
        await initial.waitUntilIdle()
        await initial.stop()

        let index = HistorySearch(directory: directory, key: key)
        await index.synchronize(screenshots: [shot], smart: true, busy: { true }, notify: {})
        await index.waitUntilIdle()
        await index.synchronize(clips: clips.entries, smart: true, busy: { true }, notify: {})
        for _ in 0..<100 {
            let batch = try await index.search("ocean", entries: clips.entries, screenshots: [], smart: true)
            if batch.remaining == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let text = try await index.search("ocean", entries: clips.entries, screenshots: [])
        let tags = try await index.search("猫", entries: clips.entries, screenshots: [], imageText: false, smart: true)
        #expect(text.hits.count == 1 && tags.hits.count == 1)
        await index.stop()
    }

    @Test func fullTextMatchesShortTermsAndLiteralPunctuation() throws {
        let index = try #require(HistoryTextIndex())
        #expect(index.insert("全局搜索 Ｄocker 你好 \"a\" file.log", name: "a"))
        #expect(index.insert("Docker Compose", name: "b"))
        #expect(try index.matches("全") == ["a"])
        #expect(try index.matches("搜索") == ["a"])
        #expect(try index.matches("全局搜") == ["a"])
        #expect(try index.matches("docker") == ["a", "b"])
        #expect(try index.matches("\"a\"") == ["a"])
        #expect(try index.matches("e.lo") == ["a"])
        #expect(try index.matches("OR *") == [])
        index.remove("a")
        #expect(try index.matches("docker") == ["b"])
        #expect(try index.matches("搜索") == [])
        #expect(index.insert("蓝天 ocean", name: "a"))
        #expect(try index.matches("docker") == ["b"])
        #expect(try index.matches("蓝天") == ["a"])
        #expect(try index.matches("ocean") == ["a"])
    }

    @Test func legacyCacheIsSearchableDuringBackfillPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let first = try await store.importClipboardImage(samplePNG())
        let second = try await store.importClipboardImage(samplePNG())
        let key = SymmetricKey(size: .bits256)
        let name = try #require(HistorySource.screenshot(first).cacheName)
        let encrypted = try AES.GCM.seal(Data("past keyword".utf8), using: key, authenticating: Data(name.utf8))
        try encrypted.combined?.write(to: root.appendingPathComponent(name))
        let index = HistorySearch(directory: root, key: key) { _ in
            Issue.record("Foreground work must block background OCR")
            return ""
        }
        await index.synchronize(screenshots: [first, second], busy: { true }, notify: {})
        for _ in 0..<100 {
            let batch = try await index.search("past", entries: [], screenshots: [first, second])
            if batch.remaining == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let result = try await index.search("keyword", entries: [], screenshots: [first, second])
        #expect(result.hits.map(\.id) == [.screenshot(first.id)] && result.remaining == 1)
        await index.stop()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"] != nil))
    func realIndexHelperReadsBothInputTypesAndExpires() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"])
        let helper = VisionWorker(executable: URL(fileURLWithPath: path), idleDelay: .milliseconds(250),
                                  timeout: .seconds(18), background: true)
        let png = try samplePNG()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try png.write(to: url)
        for request in [VisionWorker.Request.index(file: url, png: nil), .index(file: nil, png: png)] {
            guard case let .text(text) = try await helper.exchange(request) else {
                Issue.record("No index data")
                return
            }
            #expect(text.contains("Docker") && OCRReading.containsHan(text))
        }
        try await Task.sleep(for: .milliseconds(550))
        #expect(await !helper.running)
    }
}
