import Foundation

public protocol CaptureProvider: Sendable {
    func capture(mode: CaptureMode) async throws -> CaptureAsset
}

@MainActor
public final class CaptureCoordinator {
    public private(set) var state: CaptureSessionState = .idle
    public private(set) var lastError: CaptureError?

    public var requiresPermissionGuide: Bool {
        lastError == .permissionDenied
    }

    public private(set) var latestAsset: CaptureAsset?

    private let provider: any CaptureProvider
    private let assetStore: AssetStore
    private var isRunning = false

    public init(provider: any CaptureProvider, assetStore: AssetStore) {
        self.provider = provider
        self.assetStore = assetStore
    }

    @discardableResult
    public func start(_ command: CaptureCommand) async -> CaptureAsset? {
        guard !isRunning else {
            lastError = .busy
            return nil
        }

        isRunning = true
        lastError = nil
        defer { isRunning = false }

        let mode = command.mode
        state = .checkingPermission
        state = .capturing(mode)

        do {
            let asset = try await provider.capture(mode: mode)
            state = .processing(mode)
            let registered = try await assetStore.registerCapture(asset)
            latestAsset = registered
            lastError = nil
            state = .ready(registered)
            return registered
        } catch is CancellationError {
            lastError = .cancelled
            state = .failed(CaptureError.cancelled.localizedDescription)
        } catch {
            lastError = (error as? CaptureError) ?? .unavailable(error.localizedDescription)
            state = .failed(error.localizedDescription)
        }
        return nil
    }

    public func reset() {
        lastError = nil
        latestAsset = nil
        state = .idle
    }

    public func restoreLatest(removing ids: Set<UUID> = []) async {
        if let latestAsset, ids.contains(latestAsset.id) {
            self.latestAsset = nil
            if case .ready = state { state = .idle }
        }
        guard latestAsset == nil else { return }
        let recent = await assetStore.recentAssets(limit: 1).first
        if latestAsset == nil { latestAsset = recent }
    }

    public func useRegisteredAsset(_ asset: CaptureAsset) {
        latestAsset = asset
        if !isRunning {
            state = .ready(asset)
            lastError = nil
        }
    }

    /// Registers a rendered derivative and makes it the current result while retaining the original asset in the store.
    @discardableResult
    public func replaceLatestAsset(_ asset: CaptureAsset) async throws -> CaptureAsset {
        let registered = try await assetStore.register(asset)
        useRegisteredAsset(registered)
        return registered
    }
}

private extension CaptureCommand {
    var mode: CaptureMode {
        switch self {
        case .region:
            return .region
        case .display:
            return .display
        case .window:
            return .window
        case .longCapture:
            return .longCapture
        }
    }
}
