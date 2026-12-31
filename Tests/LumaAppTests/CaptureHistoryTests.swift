import AppKit
import LumaCore
import Foundation
import ImageIO
import Testing
@testable import LumaApp

@Test("The idle status menu opens screenshot history directly without recent capture actions")
@MainActor func compactStatusMenu() throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let delegate = LumaAppDelegate(clipboardSettings: ClipboardSettings(defaults: defaults))
    let menu = delegate.makeMenu()
    delegate.menuWillOpen(menu)
    let titles = menu.items.filter { !$0.isHidden && !$0.title.isEmpty }.map(\.title)
    #expect(titles == [
        "区域截图", "全屏截图", "窗口截图", "滚动长截图", "屏幕录制…", "恢复未完成的录屏…",
        "截图历史…", "使用引导…", "设置…", "退出 Luma"
    ])
    let history = try #require(menu.item(withTitle: "截图历史…"))
    #expect(history.submenu == nil)
    #expect(history.target === delegate)
    #expect(history.action == NSSelectorFromString("showHistoryPanel"))
}

private struct HistoryFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: AssetStore
    let source: URL

    init() throws {
        store = AssetStore(rootURL: directory)
        source = directory.appendingPathComponent("source.png")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let context = try #require(CGContext(
            data: nil, width: 200, height: 3200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    func add(_ sequence: Int) async throws -> CaptureAsset {
        try await store.register(CaptureAsset(
            createdAt: Date(timeIntervalSince1970: Double(sequence)), mode: .longCapture,
            pixelWidth: 200, pixelHeight: 3200, scale: 2, fileURL: source
        ))
    }
}

@Test("History lists all readable captures and routes both actions to the selected original across refreshes")
@MainActor func captureHistorySelection() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    var copied: CaptureAsset?
    var saved: CaptureAsset?
    let model = CaptureHistoryModel(copy: { copied = $0; return true }, save: { saved = $0; return true })
    await model.reload(from: fixture.store)
    #expect(!model.isLoading && model.assets.isEmpty)
    let oldest = try await fixture.add(0)
    for i in 1...10 { _ = try await fixture.add(i) }
    await model.reload(from: fixture.store)
    #expect(model.assets.count == 11)
    #expect(model.selectedAsset == model.assets.first)
    #expect(model.assets.last == oldest)
    model.selectedID = oldest.id
    _ = try await fixture.add(11)
    await model.reload(from: fixture.store)
    await model.copySelection()
    await model.saveSelection()
    #expect(copied == oldest)
    #expect(saved == oldest)
    #expect(model.feedback != nil)

    let removed = try await fixture.store.prune(since: .distantPast, before: .now, keeping: [#require(model.selectedAsset).id])
    #expect(removed.count == 11)
    await model.reload(from: fixture.store)
    #expect(model.assets == [oldest])
    model.reset()
    #expect(model.selectedAsset == nil && model.assets.isEmpty && model.feedback == nil)
}

@Test("History never substitutes the latest capture after a missing selection or a cancelled reload")
@MainActor func captureHistoryMissingSelection() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try await fixture.add(1)
    _ = try await fixture.add(2)
    var invocations = 0
    let model = CaptureHistoryModel(copy: { _ in invocations += 1; return true },
                                    save: { _ in invocations += 1; return false })
    await model.reload(from: fixture.store)
    model.selectedID = first.id
    await model.saveSelection()
    #expect(model.feedback == nil)
    try FileManager.default.removeItem(at: #require(first.fileURL))
    await model.reload(from: fixture.store)
    #expect(model.assets.count == 1)
    #expect(model.selectedID == nil)
    await model.copySelection()
    await model.saveSelection()
    #expect(invocations == 1)

    let pending = Task { @MainActor in await model.reload(from: fixture.store) }
    pending.cancel()
    model.reset()
    await pending.value
    #expect(model.isLoading && model.assets.isEmpty)
}

@Test("Long screenshot previews are downsampled and leave the original PNG untouched")
func captureHistoryPreview() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let asset = CaptureAsset(mode: .longCapture, pixelWidth: 200, pixelHeight: 3200, scale: 2, fileURL: fixture.source)
    let original = try Data(contentsOf: fixture.source)
    let image = await HistoryImageLoader.shared.image(for: asset, thumbnail: true)
    #expect(image?.width == 40 && image?.height == 640)
    #expect(try Data(contentsOf: fixture.source) == original)
    try Data("not a PNG".utf8).write(to: fixture.source)
    let failed = await HistoryImageLoader.shared.image(for: asset, thumbnail: true)
    #expect(failed == nil)
}

@Test("Temporary exports protect the original without registering another file, including after restart")
@MainActor func temporaryRedactionHistory() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let original = try await fixture.add(1)
    #expect(original.redactionLabel == nil)
    let legacy = try JSONEncoder().encode(original)
    #expect(!String(decoding: legacy, as: UTF8.self).contains("redactedFromID"))
    #expect(try JSONDecoder().decode(CaptureAsset.self, from: legacy) == original)

    var prompts: [String] = []
    let actions = ResultActions(confirmEarlierVersion: { _, action in prompts.append(action.title); return false })
    actions.protectRedactionSource(original.id)
    try await fixture.store.markRedactionSource(original.id)
    #expect(await !actions.copyImage(asset: original))
    #expect(await !actions.saveImage(asset: original))
    actions.translateImage(asset: original)
    #expect(prompts == ["复制", "保存", "翻译"])
    #expect(actions.translationPreparationTask == nil && actions.activeTextAssets.isEmpty)

    let restored = AssetStore(rootURL: fixture.directory)
    let history = await restored.allAssets()
    #expect(history.count == 1)
    let source = try #require(history.first)
    #expect(source.id == original.id && source.redactionLabel == "打码前原图")
    let afterRestart = ResultActions(confirmEarlierVersion: { _, action in prompts.append(action.title); return false })
    #expect(await !afterRestart.copyImage(asset: source))
    afterRestart.translateImage(asset: source)
    #expect(prompts == ["复制", "保存", "翻译", "复制", "翻译"])
    #expect(afterRestart.translationPreparationTask == nil && afterRestart.activeTextAssets.isEmpty)
}

@Test("A committed redaction labels both versions atomically and survives another edit")
@MainActor func redactedHistoryVersions() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let original = try await fixture.add(1)
    let document = RedactionDocument(items: [
        .init(geometry: .rect(.init(x: 0.2, y: 0.3, width: 0.3, height: 0.3)), style: .solid(.black))
    ])
    var source = original
    for _ in 0..<2 {
        let input = source
        try await RedactionRenderer.withExportedAsset(input, document: document) { rendered in
            #expect(rendered.redactedFromID == input.id)
            source = try await fixture.store.register(rendered)
        }
        #expect(source.redactionLabel == "打码版")
    }
    let history = await AssetStore(rootURL: fixture.directory).allAssets()
    #expect(history.count == 3)
    #expect(history.first { $0.id == original.id }?.redactionLabel == "打码前原图")
    #expect(history.first { $0.id == source.redactedFromID }?.redactionLabel == "较早打码版")
    #expect(history.first { $0.id == source.id }?.redactionLabel == "打码版")
}

@Test("General settings persist retention and confirm before shortening it")
@MainActor func sharedHistoryRetention() throws {
    let suite = "Luma.Retention.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = "ClipForge.historyRetentionDays"
    #expect(HistoryRetention(defaults: defaults).days == 7)
    #expect(defaults.object(forKey: key) == nil)
    #expect(HistoryRetention.options.map { HistoryRetention.label($0) } == ["1 天", "7 天", "30 天", "永久保留"])

    defaults.set(30, forKey: key)
    var prompts: [Int] = []
    var changes: [Int] = []
    let retention = HistoryRetention(defaults: defaults, confirm: {
        prompts.append($0)
        return $0 == 1
    }, onChange: { changes.append(defaults.integer(forKey: key)) })
    let settings = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(), historyRetention: retention,
                                     translationDefaults: defaults)
    #expect(settings.historyRetention.days == 30)
    settings.historyRetention.select(7)
    #expect(prompts == [7] && changes.isEmpty)
    #expect(retention.days == 30 && defaults.integer(forKey: key) == 30)

    retention.select(0)
    settings.historyRetention.select(0)
    settings.historyRetention.select(-1)
    #expect(prompts == [7] && changes == [0])
    #expect(settings.historyRetention.days == 0)
    #expect(HistoryRetention(defaults: defaults).days == 0)

    settings.historyRetention.select(1)
    #expect(retention.days == 1)
    retention.select(7)
    #expect(prompts == [7, 1] && changes == [0, 1, 7])
    #expect(settings.historyRetention.days == 7)
    #expect(HistoryRetention(defaults: defaults).days == 7)
}

@Test("A preview decodes at display size and cannot reappear after dismissal")
@MainActor func resultPreviewMemory() async throws {
    _ = NSApplication.shared
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let asset = try await fixture.add(1)
    let loader = ResultPreviewLoader()
    let reduced = await loader.load(fixture.source, backingScale: 2)
    #expect(reduced?.height == 660)
    #expect((reduced?.width ?? 0) <= 42)
    let actions = ResultActions()
    let controller = CaptureResultToolbarController(
        pinWindowManager: PinWindowManager(resultActions: actions), resultActions: actions
    )
    for waitForImage in [true, false] {
        controller.show(asset: asset, onboarding: true)
        let panel = try #require(controller.previewWindow)
        let load = try #require(controller.loadTask)
        if waitForImage {
            await load.value
            #expect(controller.previewImage != nil)
        }
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        #expect(panel.performKeyEquivalent(with: escape))
        await load.value
        #expect(controller.previewImage == nil)
        #expect(controller.activeAssetID == nil)
        controller.show(asset: asset, onboarding: true)
        let reopened = try #require(controller.previewWindow)
        #expect(reopened !== panel)
        #expect(reopened.performKeyEquivalent(with: escape))
    }
    let url = try #require(asset.fileURL)
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    #expect(CGImageSourceCreateImageAtIndex(source, 0, nil)?.height == 3200)
}

@Test("Closing the editor dismisses its owner exactly once through either route", arguments: [true, false])
@MainActor func releaseBlurEditor(native: Bool) throws {
    var editor: BlurEditorWindowController? = BlurEditorWindowController(
        assetStore: AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
        resultActions: ResultActions()
    )
    let observed = { [weak editor] in editor }
    var count = 0
    editor?.onClose = { closed in
        #expect(editor === closed)
        count += 1
        editor = nil
    }
    if native {
        editor?.windowWillClose(Notification(name: NSWindow.willCloseNotification))
    } else {
        editor?.close()
    }
    #expect(count == 1)
    #expect(observed() == nil)
}

@Test("Switching back cancels overlay eviction, remaining hidden drops the original")
@MainActor func translationImageEviction() async throws {
    _ = NSApplication.shared
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let source = TranslationImageSource(id: UUID(), url: fixture.source, bounds: [])
    let overlay = TranslationOverlay()
    overlay.show(source, labels: [])
    await overlay.loading?.value
    try #require(overlay.hasImage)
    overlay.isHidden = true
    overlay.releaseWhenHidden(after: .milliseconds(10))
    let eviction = try #require(overlay.pendingRelease)
    overlay.isHidden = false
    overlay.show(source, labels: [])
    await eviction.value
    #expect(eviction.isCancelled)
    #expect(overlay.hasImage)
    overlay.isHidden = true
    overlay.releaseWhenHidden(after: .zero)
    await overlay.pendingRelease?.value
    #expect(!overlay.hasImage)
}

@Test("History can only reuse a single selection and preserves multiple selected IDs across refreshes")
@MainActor func captureHistoryReuse() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try await fixture.add(1)
    let second = try await fixture.add(2)
    var actions: [HistoryReuseAction] = []
    let model = CaptureHistoryModel(copy: { _ in Issue.record("Unexpected copy"); return false },
                                    save: { _ in Issue.record("Unexpected save"); return false }) { asset, action in
        #expect(asset == first)
        actions.append(action)
    }
    await model.reload(from: fixture.store)
    model.selectedIDs = [first.id, second.id]
    _ = try await fixture.add(3)
    await model.reload(from: fixture.store)
    #expect(model.selectedIDs == [first.id, second.id])
    #expect(model.selectedAsset == nil)
    await model.copySelection()
    await model.saveSelection()
    model.reuseSelection(.translate)
    #expect(actions.isEmpty)
    model.selectedIDs.remove(second.id)
    for action in HistoryReuseAction.allCases { model.reuseSelection(action) }
    #expect(actions == [.ocr, .translate, .pin, .blur])
}

@Test("Deleting from history confirms the exact selection, skips protected items and never selects a replacement")
@MainActor func captureHistoryDeleteSelection() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try await fixture.add(1)
    let protected = try await fixture.add(2)
    let last = try await fixture.add(3)
    var requests: [Set<UUID>] = []
    let model = CaptureHistoryModel(copy: { _ in false }, save: { _ in false }, onDelete: { ids in
        requests.append(ids)
        return try await fixture.store.remove(ids, keeping: [protected.id])
    })
    await model.reload(from: fixture.store)
    model.selectedIDs = [first.id, protected.id]
    await model.delete(all: false, from: fixture.store) { count, all in
        #expect(count == 2 && !all)
        return false
    }
    #expect(requests.isEmpty && !model.isDeleting)
    await model.delete(all: false, from: fixture.store) { _, _ in true }
    #expect(requests == [[first.id, protected.id]])
    #expect(model.selectedIDs == [protected.id])
    #expect(model.notice?.contains("已跳过 1 条") == true)
    model.notice = nil
    model.selectedID = last.id
    await model.delete(all: false, from: fixture.store) { count, all in
        #expect(count == 1 && !all)
        return true
    }
    #expect(requests.last == [last.id])
    #expect(model.assets == [protected])
    #expect(model.selectedIDs.isEmpty && model.notice == nil)
}

@Test("Clearing history includes missing files but never deletes captures made after the confirmation snapshot")
@MainActor func captureHistoryClearSnapshot() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let missing = try await fixture.add(1)
    try FileManager.default.removeItem(at: #require(missing.fileURL))
    var later: CaptureAsset?
    let model = CaptureHistoryModel(copy: { _ in false }, save: { _ in false }, onDelete: { ids in
        later = try await fixture.add(2)
        #expect(ids == [missing.id])
        return try await fixture.store.remove(ids, keeping: [])
    })
    await model.reload(from: fixture.store)
    #expect(model.assets.isEmpty && model.hasOnlyMissingAssets)
    await model.delete(all: true, from: fixture.store) { count, all in
        #expect(count == 1 && all)
        return true
    }
    let recent = try #require(later)
    #expect(model.assets == [recent] && !model.hasOnlyMissingAssets)
}

@Test("A failed deletion preserves history and cannot report errors in a reopened panel")
@MainActor func captureHistoryDeleteFailure() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let asset = try await fixture.add(1)
    var closePanel: (() -> Void)?
    let model = CaptureHistoryModel(copy: { _ in false }, save: { _ in false }, onDelete: { _ in
        closePanel?()
        throw CocoaError(.fileWriteNoPermission)
    })
    await model.reload(from: fixture.store)
    await model.delete(all: false, from: fixture.store) { _, _ in true }
    #expect(model.assets == [asset] && model.selectedAsset == asset)
    #expect(model.notice?.contains("删除失败") == true && !model.isDeleting)
    closePanel = { [weak model] in model?.reset() }
    await model.delete(all: true, from: fixture.store) { _, _ in true }
    #expect(model.isLoading && model.assets.isEmpty && model.notice == nil)
}

@Test("History pages by 50 and reconciles changed rows without dropping the last selection")
@MainActor func captureHistoryPaging() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    var rows: [CaptureAsset] = []
    for i in 0..<107 { rows.append(try await fixture.add(i)) }
    try FileManager.default.removeItem(at: #require(rows[105].fileURL))
    let model = CaptureHistoryModel(copy: { _ in false }, save: { _ in false }, onDelete: { ids in
        try await fixture.store.remove(ids, keeping: [rows[0].id])
    })
    await model.reload(from: fixture.store)
    #expect(model.assets.count == 50 && model.hasMore)
    #expect(model.selectedAsset == rows.last)
    #expect(model.assets.last == rows[56])
    let cancelled = Task { await model.loadNextPage(from: fixture.store) }
    cancelled.cancel()
    await cancelled.value
    #expect(model.assets.count == 50)
    await model.loadNextPage(from: fixture.store)
    #expect(model.assets.count == 100 && model.hasMore)
    #expect(model.assets.last == rows[6])
    model.selectedIDs = [rows[106].id, rows[6].id]
    let newest = try await fixture.add(107)
    try await fixture.store.markRedactionSource(rows[106].id)
    await model.reload(from: fixture.store, recheckFiles: false)
    #expect(model.assets.count == 101 && model.assets.first == newest)
    #expect(model.assets[1].hasRedactedExport == true)
    #expect(model.selectedIDs == [rows[106].id, rows[6].id])

    await model.delete(all: false, from: fixture.store) { count, all in !all && count == 2 }
    #expect(model.selectedIDs.isEmpty && model.hasMore)
    await model.loadNextPage(from: fixture.store)
    #expect(!model.hasMore && model.assets.count == 105)
    let readable = await fixture.store.recentAssets(limit: 200)
    #expect(model.assets == readable)

    model.reset()
    await model.reload(from: fixture.store)
    #expect(model.assets.count == 50)
    await model.delete(all: true, from: fixture.store) { count, all in all && count == 106 }
    #expect(model.assets == [rows[0]] && !model.hasMore)
    #expect(model.notice?.contains("已跳过 1 条") == true)
}

@Test("Closing history cancels a pending image export and suppresses its feedback")
@MainActor func captureHistoryExportCancellation() async throws {
    let fixture = try HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try await fixture.add(1)
    var started = false
    var cancelled = false
    let model = CaptureHistoryModel(copy: { _ in
        started = true
        try? await Task.sleep(for: .seconds(5))
        cancelled = Task.isCancelled
        return true
    }, save: { _ in false })
    await model.reload(from: fixture.store)
    let request = Task { await model.copySelection() }
    let deadline = ContinuousClock.now + .seconds(2)
    while !started, ContinuousClock.now < deadline { await Task.yield() }
    #expect(started && model.isExporting)
    model.reset()
    await request.value
    #expect(cancelled && !model.isExporting && model.feedback == nil)
}
