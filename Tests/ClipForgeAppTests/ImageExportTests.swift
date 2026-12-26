import AppKit
import ClipForgeCore
import Testing
@testable import ClipForgeApp

struct ImageExportTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Luma-export-\(UUID())")
    private var source: URL { folder.appendingPathComponent("source.png") }
    private var destination: URL { folder.appendingPathComponent("saved.png") }
    private var asset: CaptureAsset {
        CaptureAsset(mode: .region, pixelWidth: 16, pixelHeight: 16, scale: 1, fileURL: source)
    }
    private let marked = RedactionDocument(items: [
        .init(geometry: .rect(.init(x: 0, y: 0, width: 1, height: 1)), style: .solid(.black))
    ])

    private func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("previous".utf8).write(to: destination)
    }

    @Test func atomicSaveCancellationAndReplacement() async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data(repeating: 0x6a, count: 5 * 1024 * 1024 + 55)
        try bytes.write(to: source)
        let progress = Progress(totalUnitCount: -1)
        let observer = progress.observe(\.completedUnitCount) { progress, _ in
            if progress.completedUnitCount > 0 { progress.cancel() }
        }
        defer { observer.invalidate() }
        await #expect(throws: CancellationError.self) {
            try await ImageExportWorker.shared.save(source, to: destination, progress: progress)
        }
        #expect(progress.completedUnitCount > 0 && progress.completedUnitCount < bytes.count)
        #expect(try Data(contentsOf: destination) == Data("previous".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        try await ImageExportWorker.shared.save(source, to: destination, progress: Progress(totalUnitCount: -1))
        #expect(try Data(contentsOf: destination) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func saveProtectsOriginalIncludingAlternatePaths() async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("original".utf8).write(to: source)
        let alias = folder.appendingPathComponent("alias.png")
        let hardlink = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        try FileManager.default.linkItem(at: source, to: hardlink)
        for target in [source, alias, hardlink, AssetStore.defaultRootURL.appendingPathComponent("test.png")] {
            await #expect(throws: ImageExportWorker.Failure.self) {
                try await ImageExportWorker.shared.validateDestination(target, protecting: source)
            }
        }
        try await ImageExportWorker.shared.validateDestination(destination, protecting: source)
    }

    @Test func failedSourceAndFailedRenameLeaveNoStagingFile() async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: source)
        await #expect(throws: ImageExportWorker.Failure.self) {
            try await ImageExportWorker.shared.save(source, to: destination, progress: Progress(totalUnitCount: -1))
        }
        #expect(try Data(contentsOf: destination) == Data("previous".utf8))
        try Data("replacement".utf8).write(to: source)
        let directory = folder.appendingPathComponent("existing-directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        await #expect(throws: POSIXError.self) {
            try await ImageExportWorker.shared.save(source, to: directory, progress: Progress(totalUnitCount: -1))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 3)
        #expect(try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }

    @Test @MainActor func cancelledSaveDoesNotRenderAndProtectsSourceWhileChoosingPath() async {
        // Missing input would fail immediately if rendering started before choosing a path.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        weak var owner: ResultActions?
        var selectionCount = 0
        let actions = ResultActions(imagePasteboard: board, chooseSaveURL: { selected in
            selectionCount += 1
            #expect(owner?.activeExportAssets == [selected.id])
            return nil
        })
        owner = actions
        #expect(await !actions.exportImage(asset, document: marked, action: .save))
        #expect(selectionCount == 1)
        #expect(actions.activeExportAssets.isEmpty)
    }

    @Test @MainActor func clipboardChangedDuringPreparationPreservesNewerContents() async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let previous = board.changeCount
        board.clearContents()
        #expect(board.setString("newer", forType: .string))
        let name = board.name.rawValue
        do {
            try await ImageExportWorker.shared.copy(destination, to: name, changeCount: previous,
                                                    progress: Progress(totalUnitCount: -1))
            Issue.record("Expected stale copy to be rejected")
        } catch is CancellationError {}
        #expect(board.string(forType: .string) == "newer")
        #expect(board.data(forType: .png) == nil)
    }

    @MainActor private func writeWhitePNG() throws -> Data {
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let pixels = try #require(image.bitmapData)
        pixels.initialize(repeating: 255, count: image.bytesPerRow * image.pixelsHigh)
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: source)
        return bytes
    }

    @Test @MainActor func closingOwnerOrCancellingProgressStopsPendingRedactedCopy() async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try writeWhitePNG()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(board.setString("keep", forType: .string))
        let count = board.changeCount
        for viaProgress in [true, false] {
            let feedback = ImageExportProgress()
            let (started, signal) = AsyncStream<URL>.makeStream()
            let owner = Task {
                defer { signal.finish() }
                try await feedback.perform {
                    try await RedactionRenderer.withExportedAsset(asset, document: marked) { derivative in
                        let url = try #require(derivative.fileURL)
                        signal.yield(url)
                        // Stand in for a slow export before the clipboard commit.
                        try await Task.sleep(for: .seconds(2))
                        try await ImageExportWorker.shared.copy(url, to: board.name.rawValue, changeCount: count,
                                                                progress: feedback.progress)
                    }
                }
            }
            var temporary: URL?
            for await url in started {
                temporary = url
                #expect(FileManager.default.fileExists(atPath: url.path))
                if viaProgress { feedback.progress.cancel() } else { owner.cancel() }
                break
            }
            do {
                try await owner.value
                Issue.record("Expected cancellation")
            } catch is CancellationError {}
            let file = try #require(temporary)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(board.changeCount == count)
            #expect(board.string(forType: .string) == "keep")
            #expect(try Data(contentsOf: source) == original)
        }
    }

    @Test @MainActor func redactedCopyAndSaveFinishBeforeTemporaryFileRemoval() async throws {
        try prepare()
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bytes = try writeWhitePNG()
        let actions = ResultActions(imagePasteboard: board, chooseSaveURL: { _ in destination })
        let original = asset
        #expect(await actions.exportImage(original, document: marked, action: .copy))
        #expect(await actions.exportImage(original, document: marked, action: .save))
        let copied = try #require(board.data(forType: .png))
        for data in [copied, try Data(contentsOf: destination)] {
            let bitmap = try #require(NSBitmapImageRep(data: data))
            let pixel = try #require(bitmap.colorAt(x: 8, y: 8)?.usingColorSpace(.deviceRGB))
            #expect(pixel.redComponent < 0.17 && pixel.alphaComponent > 0.95)
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(actions.activeExportAssets.isEmpty)
    }
}
