import Foundation
import Testing
@testable import ClipForgeCore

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
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)", isDirectory: true)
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
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)", isDirectory: true)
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
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)"))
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
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)"))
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
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)"))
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
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)"))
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
    let store = AssetStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("ClipForgeTests-\(UUID().uuidString)"))
    let coordinator = CaptureCoordinator(
        provider: SequenceProvider(outcomes: [.success(asset)], delayNanoseconds: 100_000_000),
        assetStore: store
    )

    let first = Task { @MainActor in await coordinator.start(.region) }
    try await Task.sleep(nanoseconds: 10_000_000)
    await coordinator.start(.display)
    #expect(coordinator.state == .capturing(.region))
    #expect(coordinator.lastError == .busy)
    await first.value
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
    #expect(ScreenRecordingPermissionStatus.denied.message.contains("屏幕录制权限"))
    #expect(ScreenRecordingPermissionStatus.authorized.isAuthorized)
    #expect(ScreenRecordingPermissionStatus.needsRestart.message.contains("重新启动"))
    #expect(ScreenRecordingPermissionStatus.checkFailed.isAuthorized == false)
}
