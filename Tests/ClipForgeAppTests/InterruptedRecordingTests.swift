import AVFoundation
import ClipForgeCore
import Testing
@testable import ClipForgeApp

struct InterruptedRecordingTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func diskSpaceWarningDoesNotTreatMissingCapacityAsLow() {
        #expect(!RecordingDiskSpace.isLow(nil))
        #expect(!RecordingDiskSpace.isLow(-1))
        #expect(RecordingDiskSpace.isLow(0))
        #expect(RecordingDiskSpace.isLow(999_999_999))
        #expect(!RecordingDiskSpace.isLow(1_000_000_000))
    }

    @Test func limitsDiscoveryToOwnedNamesAndRefusesReplacedFiles() throws {
        let manager = FileManager.default
        defer { try? manager.removeItem(at: dir) }
        let file = try RecordingFile(directory: dir)
        let nested = try RecordingFile(directory: dir.appendingPathComponent("nested"))
        let link = try RecordingFile(directory: dir)
        let hardLink = try RecordingFile(directory: dir)
        let bytes = Data("corrupt".utf8)
        try bytes.write(to: file.temporary)
        try bytes.write(to: nested.temporary)
        try bytes.write(to: file.destination)
        try bytes.write(to: dir.appendingPathComponent(".other.recording.mp4"))
        try bytes.write(to: dir.appendingPathComponent(".\(UUID()).recording.mp4"))
        try manager.createSymbolicLink(at: link.temporary, withDestinationURL: file.destination)
        try manager.linkItem(at: file.destination, to: hardLink.temporary)
        let alias = dir.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: nested.temporary.deletingLastPathComponent())
        let found = InterruptedRecording.find(in: [dir, alias], pending: [file.temporary, link.temporary])
        try #require(found.count == 1)
        let item = found[0]
        #expect(item.url == file.temporary)
        let lock = try #require(file.holdForRecording())
        #expect(InterruptedRecording.find(in: [dir], pending: []).isEmpty)
        #expect(throws: CaptureError.self) { try item.validate() }
        try lock.close()
        try item.validate()
        try manager.removeItem(at: file.temporary)
        try manager.createSymbolicLink(at: file.temporary, withDestinationURL: file.destination)
        #expect(throws: CaptureError.self) { try item.recover() }
        #expect(throws: CaptureError.self) {
            try item.moveToTrash { _ in Issue.record("Must not trash a replacement") }
        }
        #expect(try Data(contentsOf: file.destination) == bytes)
    }

    @Test @MainActor func remembersCustomPathAndPreservesUnreadableRecordingUntilExplicitDiscard() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "RecordingRecovery.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = RecordingSettings(defaults: defaults)
        settings.folder = dir
        let file = try RecordingFile(directory: dir)
        try Data([0, 1, 2]).write(to: file.temporary)
        settings.setPending(file.temporary, true)
        settings.resetFolder()
        let relaunched = RecordingSettings(defaults: defaults)
        let item = try #require(InterruptedRecording.find(in: [], pending: relaunched.pendingRecordings).first)
        await #expect(throws: (any Error).self) { try await item.playableAsset() }
        #expect(try Data(contentsOf: file.temporary) == Data([0, 1, 2]))
        let trash = dir.appendingPathComponent("fake-trash")
        try item.moveToTrash { try FileManager.default.moveItem(at: $0, to: trash) }
        settings.setPending(item.url, false)
        #expect(relaunched.pendingRecordings.isEmpty)
        #expect(try Data(contentsOf: trash) == Data([0, 1, 2]))
    }

    @Test func previewsAndRecoversLegacyMP4CapturedBeforeWriterFinalization() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try RecordingFile(directory: dir)
        let writer = try RecordingWriter(url: file.temporary, width: 320, height: 200,
                                         options: .init(fps: 5)) { Issue.record("\($0)") }
        let lock = try #require(file.holdForRecording())
        writer.begin(at: 100)
        for i in 0..<75 {
            try writer.queue.sync {
                var buffer: CVPixelBuffer?
                try #require(CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
                let image = try #require(buffer)
                CVPixelBufferLockBaseAddress(image, [])
                memset(CVPixelBufferGetBaseAddress(image), Int32(i), CVPixelBufferGetDataSize(image))
                CVPixelBufferUnlockBaseAddress(image, [])
                try writer.appendVideo(image, host: 100 + Double(i) / 5)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try await writer.pause(at: 115)
        // Snapshot the incomplete fragmented MP4, without calling finishWriting.
        let legacy = dir.appendingPathComponent(".\(UUID()).recording.mp4")
        try FileManager.default.copyItem(at: file.temporary, to: legacy)
        try await writer.finish()
        #expect(InterruptedRecording.find(in: [dir], pending: [], includeLegacy: false).isEmpty)
        let items = InterruptedRecording.find(in: [dir], pending: [])
        try #require(items.count == 1)
        try lock.close()
        let item = items[0]
        #expect(item.url == legacy)
        let asset = try await item.playableAsset()
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 0 && duration <= 15.1)
        let (frame, _) = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
        #expect(frame.width == 320 && frame.height == 200)
        let saved = try item.recover()
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(saved.deletingLastPathComponent().path == dir.path)
        #expect(saved.lastPathComponent.hasPrefix("Luma "))
        #expect(try await AVURLAsset(url: saved).load(.isPlayable))
    }
}
