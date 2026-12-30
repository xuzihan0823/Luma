import AppKit
import CryptoKit
import LumaCore
import Testing
@testable import LumaApp

private actor TagReader {
    private(set) var calls = 0
    func classify() -> [String] {
        calls += 1
        return ["sky", "ocean", "sunset_sunrise"]
    }
}

@MainActor
struct SmartImageSearchTests {
    private func sample() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 90, pixelsHigh: 60,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    @Test func matchesAliasesCategoriesMixedTermsAndTypos() throws {
        var index = ImageTagIndex()
        index.insert("adult_cat kitten", name: "cat")
        index.insert("outdoor sunset_sunrise ocean", name: "coast")
        index.insert("food restaurant", name: "dinner")
        func matches(_ word: String, _ item: String) throws -> Bool {
            index.excerpt(name: item, matching: try index.matches(word)) != nil
        }
        for word in ["猫", "猫咪", "喵星人", "宠物", "动物", "ＣＡＴ", "kitten", "kittne"] {
            #expect(try matches(word, "cat"))
        }
        for word in ["海边", "风景", "海边 夕阳", "beach sunset", "SUNSET", "oceaan", "ocena", "sunse"] {
            #expect(try matches(word, "coast"))
        }
        #expect(try matches("吃的", "dinner"))
        #expect(try index.excerpt(name: "cat", matching: index.matches("宠物")) == "宠物 · 猫")
        #expect(try !matches("海边 小猫", "coast"))
        #expect(try !matches("car", "cat"))
        #expect(try !matches("   ", "cat"))
        #expect(try !matches(String(repeating: "cat", count: 200), "cat"))
        index.remove("cat")
        #expect(try !matches("宠物", "cat"))
    }

    @Test func independentGlobalSearchOptionsWithoutClipboardHistory() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = ClipboardSettings(defaults: defaults)
        #expect(!settings.smartSearch && !settings.imageSearch && !settings.history)
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let shot = try await store.importClipboardImage(sample())
        let folder = root.appendingPathComponent("Search")
        let reader = TagReader()
        let key = SymmetricKey(size: .bits256)
        var indexes: [HistorySearch] = []
        func makeIndex() -> HistorySearch {
            let index = HistorySearch(classifier: { _ in await reader.classify() }, directory: folder,
                                      key: key, automaticBudget: false, reader: { _ in "wordmark" })
            indexes.append(index)
            return index
        }
        let model = ClipboardController(settings: settings, board: board, store: store, search: makeIndex())
        settings.onChange = { [weak model] in model?.applyImageSearchSetting() }
        func settle() async {
            await model.indexTransition?.value
            await model.screenshotSync?.value
            await indexes.last?.waitUntilIdle()
            await model.searchTask?.value
        }
        model.screenshotsChanged()
        await settle()
        #expect(await reader.calls == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        settings.smartSearch = true
        await settle()
        #expect(ClipboardSettings(defaults: defaults).smartSearch)
        #expect(!settings.imageSearch && !model.monitoring && settings.searchMenuTitle != nil)
        model.query = "海边"
        await model.searchTask?.value
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        #expect(model.items.first?.isClassification == true)
        #expect(model.items.first?.excerpt.contains("海边") == true)
        #expect(await reader.calls == 1)
        let name = try #require(HistorySource.screenshot(shot).tagCacheName)
        let ocrName = try #require(HistorySource.screenshot(shot).cacheName)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
        let cache = folder.appendingPathComponent(name)
        let data = try Data(contentsOf: cache)
        #expect(data.range(of: Data("ocean".utf8)) == nil)
        model.query = "wordmark"
        await model.searchTask?.value
        #expect(model.items.isEmpty && model.remaining == 0)

        settings.imageSearch = true
        await settle()
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == [name, ocrName])
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        settings.smartSearch = false
        await settle()
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        #expect(!model.monitoring && settings.searchMenuTitle != nil)
        model.query = "海边"
        await model.searchTask?.value
        #expect(model.items.isEmpty && model.remaining == 0)
        #expect(FileManager.default.fileExists(atPath: cache.path))

        settings.smartSearch = true
        await settle()
        #expect(model.items.count == 1)
        model.query = "wordmark"
        await model.searchTask?.value
        #expect(model.items.count == 1)
        settings.imageSearch = false
        await settle()
        #expect(model.items.isEmpty && model.remaining == 0)
        model.query = "海边"
        await model.searchTask?.value
        #expect(model.items.count == 1)
        #expect(await reader.calls == 1)
        try await store.markRedactionSource(shot.id)
        model.screenshotsChanged()
        await model.screenshotSync?.value
        await model.searchTask?.value
        #expect(model.items.isEmpty && !FileManager.default.fileExists(atPath: cache.path))
        model.stop()
    }

    @Test func stoppingDuringClassificationDiscardsLateLabels() async throws {
        actor Gate {
            private var pending: CheckedContinuation<[String], Never>?
            var started: Bool { pending != nil }
            func read() async -> [String] {
                await withCheckedContinuation { pending = $0 }
            }
            func finish() { pending?.resume(returning: ["cat"]); pending = nil }
        }
        let gate = Gate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let shot = try await store.importClipboardImage(sample())
        let folder = root.appendingPathComponent("Search")
        let index = HistorySearch(classifier: { _ in await gate.read() }, directory: folder,
                                  key: SymmetricKey(size: .bits256), automaticBudget: false)
        await index.synchronize(screenshots: [shot], enabled: false, smart: true, busy: { false }, notify: {})
        for _ in 0..<100 {
            if await gate.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.started)
        let pending = try await index.search("猫", entries: [], screenshots: [shot], imageText: false, smart: true)
        #expect(pending.remaining == 1 && pending.hits.isEmpty)
        await index.stop()
        await gate.finish()
        await index.waitUntilIdle()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func bothIndexesDeduplicateAndRestoreIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let folder = root.appendingPathComponent("Search")
        let key = SymmetricKey(size: .bits256)
        let reader = TagReader()
        let data = try sample()
        let shot = try await store.importClipboardImage(data)
        var clips = try ClipboardHistory(directory: root.appendingPathComponent("Clips"), key: key)
        try clips.record(.png(data), days: 7, limit: 100)
        let entry = try #require(clips.entries.first)
        let index = HistorySearch(classifier: { _ in await reader.classify() }, directory: folder,
                                  key: key, automaticBudget: false) { _ in "printed ocean" }
        await index.synchronize(clips: [entry], smart: true, busy: { false }, notify: {})
        await index.synchronize(screenshots: [shot], smart: true, busy: { false }, notify: {})
        await index.waitUntilIdle()
        #expect(await reader.calls == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 4)
        let both = try await index.search("ocean", entries: [entry], screenshots: [shot], smart: true)
        #expect(both.hits.count == 2 && both.remaining == 0 && !both.incomplete)
        #expect(both.hits.allSatisfy { $0.excerpt == "printed ocean" })
        let tags = try await index.search("海边", entries: [entry], screenshots: [shot], imageText: false, smart: true, filter: .images)
        #expect(tags.hits.count == 2)
        let links = try await index.search("海边", entries: [entry], screenshots: [shot], smart: true, filter: .links)
        #expect(links.hits.isEmpty && links.remaining == 0)
        let textOnly = try await index.search("海边", entries: [entry], screenshots: [shot])
        #expect(textOnly.hits.isEmpty)
        let labelOnly = try await index.search(entry.label, entries: [entry], screenshots: [shot])
        #expect(labelOnly.hits.isEmpty)
        let disabled = try await index.search("printed", entries: [entry], screenshots: [shot], imageText: false, smart: true)
        #expect(disabled.hits.isEmpty)
        let ocrOnly = try await index.search("printed", entries: [entry], screenshots: [shot])
        #expect(ocrOnly.hits.count == 2)
        await index.stop()
        let reopened = HistorySearch(directory: folder, key: key, automaticBudget: false) { _ in
            Issue.record("Enabling OCR alone should reuse its own cache")
            return ""
        }
        await reopened.synchronize(screenshots: [shot], busy: { false }, notify: {})
        await reopened.waitUntilIdle()
        let text = try await reopened.search("printed", entries: [], screenshots: [shot])
        #expect(text.hits.count == 1)
        await reopened.synchronize(screenshots: [], busy: { false }, notify: {})
        await reopened.synchronize(clips: [], enabled: false, busy: { false }, notify: {})
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"] != nil))
    func nativeClassifierAcceptsFileAndClipboardAndReleasesHelper() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"])
        let helper = VisionWorker(executable: URL(fileURLWithPath: path), idleDelay: .milliseconds(350),
                                  timeout: .seconds(18), background: true)
        let png = try sample()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try png.write(to: url)
        for request in [VisionWorker.Request.classify(file: url, png: nil), .classify(file: nil, png: png)] {
            guard case let .tags(tags) = try await helper.exchange(request) else {
                Issue.record("No classification reply")
                return
            }
            #expect(tags.count <= SmartImageClassifier.limit)
        }
        try await Task.sleep(for: .milliseconds(700))
        #expect(await !helper.running)
    }
}
