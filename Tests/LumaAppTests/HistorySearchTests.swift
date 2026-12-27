import AppKit
import CryptoKit
import LumaCore
import Testing
@testable import LumaApp

private actor SearchReader: OCRRecognizing {
    private(set) var calls = 0
    private var completion: CheckedContinuation<Void, Never>?
    private var start: CheckedContinuation<Void, Never>?

    func waitForStart() async {
        if calls == 0 { await withCheckedContinuation { start = $0 } }
    }

    func finish() { completion?.resume() }

    func recognize(fileURL: URL) async throws -> [OCRLine] {
        calls += 1
        start?.resume()
        await withCheckedContinuation { completion = $0 }
        return [OCRLine(text: "obsolete result", normalizedBounds: .zero, confidence: 1)]
    }

    func recognize(image: CGImage) async throws -> [OCRLine] { throw OCRServiceError.unreadableImage }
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
        ("Docker Desktop 2026" as NSString).draw(at: NSPoint(x: 40, y: 48),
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
        let directory = root.appendingPathComponent("Search")
        let key = SymmetricKey(size: .bits256)
        let store = AssetStore(rootURL: root.appendingPathComponent("Assets"))
        let worker = ClipboardWorker(directory: root.appendingPathComponent("Clips"), key: key)
        let model = ClipboardController(settings: settings, board: board, worker: worker, store: store,
                                        search: HistorySearch(directory: directory, key: key), source: { nil })
        let png = try samplePNG()
        let shot = try await store.importClipboardImage(png)
        await model.apply(.open)
        let longText = String(repeating: "x", count: 500) + " Docker build"
        for item in [ClipContent.text(longText), .link("https://example.org/Docker"),
                     .files([URL(fileURLWithPath: "/tmp/docker.json")]), .png(png)] {
            #expect(ClipboardFormat.write(item, to: board))
            await model.poll()
        }
        #expect(model.items.count == 4)
        model.query = "  dOCker "
        await model.searchTask?.value
        #expect(model.items.count == 5)
        #expect(model.items.contains { $0.id == .screenshot(shot.id) })
        #expect(model.items.contains { $0.excerpt.hasSuffix("Docker build") })
        #expect(!model.searching && !model.incomplete)
        #expect(await store.allAssets().count == 1)
        let cached = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(cached.count == 2)
        for url in cached {
            let bytes = try Data(contentsOf: url)
            #expect(bytes.range(of: Data("Docker".utf8)) == nil)
        }
        let reopened = HistorySearch(directory: directory, key: key)
        let hit = try await reopened.search("Desktop", entries: model.entries, screenshots: [shot])
        #expect(hit.hits.count == 2 && hit.missing.isEmpty)
        let other = HistorySearch(directory: directory, key: SymmetricKey(size: .bits256))
        let miss = try await other.search("Desktop", entries: model.entries, screenshots: [shot])
        #expect(miss.hits.isEmpty && miss.missing.count == 2)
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
        #expect(remaining.count == 1 && remaining.first?.hasPrefix("shot-") == true)
        let actions = ResultActions(imagePasteboard: board)
        model.copyScreenshot = actions.copyImage
        #expect(ClipboardFormat.write(.text("before selection"), to: board))
        model.choose(try #require(model.items.first))
        await model.importTask?.value
        #expect(ClipboardFormat.read(board) == .png(png))
        await model.poll()
        #expect(model.entries.isEmpty)
        settings.history = false
        model.stop()
        model.query = "Desktop"
        await model.searchTask?.value
        #expect(model.items.map(\.id) == [.screenshot(shot.id)])
        try await store.markRedactionSource(shot.id)
        model.screenshotsChanged()
        await model.searchTask?.value
        #expect(model.items.isEmpty)
        await model.pruning?.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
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
        let index = HistorySearch(directory: directory, key: SymmetricKey(size: .bits256), service: reader)
        let model = ClipboardController(settings: ClipboardSettings(defaults: defaults), board: board,
                                        store: store, search: index)
        model.query = "obsolete"
        let pending = model.searchTask
        await reader.waitForStart()
        try await store.remove(shot.id)
        model.screenshotsChanged()
        model.query = "different"
        await reader.finish()
        await pending?.value
        await model.searchTask?.value
        #expect(model.items.isEmpty && !model.searching)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
