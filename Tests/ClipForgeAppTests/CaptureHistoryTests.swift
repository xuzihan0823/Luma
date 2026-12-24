import ClipForgeCore
import Foundation
import ImageIO
import Testing
@testable import ClipForgeApp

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
    model.copySelection()
    model.saveSelection()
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
    model.saveSelection()
    #expect(model.feedback == nil)
    try FileManager.default.removeItem(at: #require(first.fileURL))
    await model.reload(from: fixture.store)
    #expect(model.assets.count == 1)
    #expect(model.selectedID == nil)
    model.copySelection()
    model.saveSelection()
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
    let actions = ResultActions(confirmEarlierVersion: { _, action in prompts.append(action); return false })
    actions.protectRedactionSource(original.id)
    try await fixture.store.markRedactionSource(original.id)
    #expect(!actions.copyImage(asset: original))
    #expect(!actions.saveImage(asset: original))
    #expect(prompts == ["复制", "保存"])

    let restored = AssetStore(rootURL: fixture.directory)
    let history = await restored.allAssets()
    #expect(history.count == 1)
    let source = try #require(history.first)
    #expect(source.id == original.id && source.redactionLabel == "打码前原图")
    let afterRestart = ResultActions(confirmEarlierVersion: { _, action in prompts.append(action); return false })
    #expect(!afterRestart.copyImage(asset: source))
    #expect(prompts.count == 3)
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
