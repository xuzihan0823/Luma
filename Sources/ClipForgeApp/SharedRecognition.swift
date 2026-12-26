import ClipForgeCore
import Foundation

/// The two panels own independent requests. Only Vision and layout are shared.
@MainActor
final class SharedRecognition {
    struct Key: Equatable, Hashable {
        let id: UUID
        let url: URL // AssetStore gives each revision a fresh URL.
    }

    private struct Job {
        let task: Task<OCRTextLayout.Output, Error>
        var readers: Set<UUID>
    }

    private let service: any OCRRecognizing
    private var pending: [Key: Job] = [:]
    private var cached: (key: Key, output: OCRTextLayout.Output)?
    private var expiry: Task<Void, Never>?
    private let lifetime: Duration

    init(service: any OCRRecognizing, lifetime: Duration = .seconds(20)) {
        self.service = service
        self.lifetime = lifetime
    }

    /// Subscribe synchronously so closing either panel immediately after opening
    /// the other cannot cancel work already requested by the new panel.
    func request(_ key: Key, reader: UUID) -> Task<OCRTextLayout.Output, Error> {
        if let cached, cached.key == key { return Task { cached.output } }
        if let job = pending[key] {
            pending[key]?.readers.insert(reader)
            return job.task
        }
        let task = Task.detached(priority: .userInitiated) { [service] in
            try Task.checkCancellation()
            let lines = try await service.recognize(fileURL: key.url)
            try Task.checkCancellation()
            return OCRTextLayout.prepare(lines)
        }
        pending[key] = Job(task: task, readers: [reader])
        return task
    }

    func release(_ reader: UUID, output: OCRTextLayout.Output? = nil) {
        guard let key = pending.first(where: { $0.value.readers.contains(reader) })?.key else { return }
        pending[key]?.readers.remove(reader)
        if pending[key]?.readers.isEmpty == true {
            let job = pending.removeValue(forKey: key)
            if output == nil { job?.task.cancel() }
        }
        // Never persist text or retain image data. Bound the one-entry cache for long captures.
        guard let output, !output.smart.isEmpty, lifetime > .zero,
              output.smart.utf8.count + output.original.utf8.count <= 256 * 1024,
              output.smartBounds.count + output.originalBounds.count <= 4096 else { return }
        clear()
        cached = (key, output)
        expiry = Task { [weak self, lifetime] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard !Task.isCancelled else { return }
            self?.cached = nil
        }
    }

    func clear(removing ids: Set<UUID>? = nil) {
        if let ids, let cached, !ids.contains(cached.key.id) { return }
        expiry?.cancel()
        expiry = nil
        cached = nil
    }
}
