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

    public var latestAsset: CaptureAsset? {
        guard case let .ready(asset) = state else { return nil }
        return asset
    }

    private let provider: any CaptureProvider
    private let assetStore: AssetStore
    private var isRunning = false

    public init(provider: any CaptureProvider, assetStore: AssetStore) {
        self.provider = provider
        self.assetStore = assetStore
    }

    public func start(_ command: CaptureCommand) async {
        guard !isRunning else {
            lastError = .busy
            return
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
            let registered = try await assetStore.register(asset)
            state = .ready(registered)
        } catch is CancellationError {
            lastError = .cancelled
            state = .failed(CaptureError.cancelled.localizedDescription)
        } catch {
            lastError = (error as? CaptureError) ?? .unavailable(error.localizedDescription)
            state = .failed(error.localizedDescription)
        }
    }

    public func reset() {
        lastError = nil
        state = .idle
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
