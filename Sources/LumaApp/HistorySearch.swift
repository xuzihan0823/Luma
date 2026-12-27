import CryptoKit
import Foundation
import LumaCore

enum HistoryFilter: CaseIterable, Sendable {
    case favorites, images, links, files

    func includes(_ entry: ClipboardEntry) -> Bool {
        switch self {
        case .favorites: return entry.favorite
        case .images: if case .png = entry.content { return true }
        case .links: if case .link = entry.content { return true }
        case .files: if case .files = entry.content { return true }
        }
        return false
    }

    var canMatchImageText: Bool { self == .favorites || self == .images }
}

enum HistorySource: Sendable, Identifiable {
    enum ID: Hashable, Sendable {
        case clipboard(UUID), screenshot(UUID)
    }

    case clipboard(ClipboardEntry)
    case screenshot(CaptureAsset)

    var id: ID {
        switch self {
        case .clipboard(let item): .clipboard(item.id)
        case .screenshot(let asset): .screenshot(asset.id)
        }
    }

    var date: Date {
        switch self {
        case .clipboard(let item): item.date
        case .screenshot(let asset): asset.createdAt
        }
    }

    // Clipboard entries are immutable by ID. AssetStore assigns a new filename on replacement.
    var cacheName: String? {
        switch self {
        case .clipboard(let item):
            guard case .png = item.content else { return nil }
            return "clip-\(item.id).lumaocr"
        case .screenshot(let asset):
            guard asset.hasRedactedExport != true, let url = asset.fileURL else { return nil }
            return "shot-\(asset.id)-\(url.deletingPathExtension().lastPathComponent).lumaocr"
        }
    }
}

struct HistoryHit: Identifiable, Sendable {
    let source: HistorySource
    let excerpt: String
    var id: HistorySource.ID { source.id }

    static func match(_ source: HistorySource, text: String, query: String) -> Self? {
        guard !query.isEmpty, let range = text.range(of: query, options: [.caseInsensitive, .widthInsensitive],
                                                    locale: .current) else { return nil }
        let start = text.index(range.lowerBound, offsetBy: -20, limitedBy: text.startIndex) ?? text.startIndex
        let part = text[start...].prefix(160).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return Self(source: source, excerpt: (start == text.startIndex ? "" : "…") + part)
    }
}

/// History changes own the indexing queue. A query never starts, waits for or cancels Vision.
actor HistorySearch {
    typealias Reader = @Sendable (HistorySource) async throws -> String
    typealias Busy = @MainActor @Sendable () -> Bool
    typealias Notify = @MainActor @Sendable () -> Void

    struct Batch: Sendable {
        var hits: [HistoryHit] = []
        var remaining = 0
        var incomplete = false
    }

    private struct Record: Codable {
        let digest: Data
        let text: String
    }

    private let directory: URL
    private let reader: Reader?
    private let automaticBudget: Bool
    private lazy var budget = HistoryIndexBudget()
    private let started = Date()
    private var key: SymmetricKey?
    private var table: HistoryTextIndex?
    private var live: [String: HistorySource] = [:]
    private var indexed: [String: Data] = [:]
    private var overflow = Set<String>()
    private var failed = Set<String>()
    private var retried = Set<String>()
    private var nextAllowed = ContinuousClock.now
    private var restored = Set<String>()
    private var onDisk = Set<String>()
    private var pending: [String] = []
    private var runner: Task<Void, Never>?
    private var waiting = false
    private var stopped = false
    private var helper: VisionWorker?

    init(directory: URL = AssetStore.defaultRootURL.deletingLastPathComponent().appendingPathComponent("Search"),
         key: SymmetricKey? = nil, automaticBudget: Bool = true, reader: Reader? = nil) {
        self.directory = directory
        self.key = key
        self.automaticBudget = automaticBudget
        self.reader = reader
    }

    private func recognize(_ source: HistorySource) async throws -> String {
        if let reader { return try await reader(source) }
        let request: VisionWorker.Request
        switch source {
        case .screenshot(let asset): request = .index(file: asset.fileURL, png: nil)
        case .clipboard(let entry):
            guard case .png(let data) = entry.content else { throw OCRServiceError.unreadableImage }
            request = .index(file: nil, png: data)
        }
        let helper = self.helper ?? VisionWorker(idleDelay: .seconds(4), timeout: .seconds(18), background: true)
        self.helper = helper
        guard case let .text(text) = try await helper.exchange(request) else { throw OCRServiceError.unreadableImage }
        return text
    }

    func stop() async {
        stopped = true
        runner?.cancel()
        live.removeAll()
        pending.removeAll()
        indexed.removeAll()
        table = nil
        key = nil
        await helper?.stop()
        helper = nil
    }

    func waitUntilIdle() async { await runner?.value }

    func synchronize(clips: [ClipboardEntry]? = nil, screenshots: [CaptureAsset]? = nil,
                     enabled: Bool = true, busy: @escaping Busy, notify: @escaping Notify) {
        guard !stopped, !Task.isCancelled else { return }
        let prefix = clips != nil ? "clip-" : "shot-"
        let sources = clips?.map(HistorySource.clipboard) ?? (screenshots ?? []).map(HistorySource.screenshot)
        // While disabled only remove orphaned cache files. Never load image text, open
        // the keychain, or retain clipboard images for indexing.
        if !enabled {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
            let names = Set(sources.compactMap(\.cacheName))
            for file in files where file.hasPrefix(prefix) && file.hasSuffix(".lumaocr") && !names.contains(file) {
                removeCache(file)
            }
            return
        }
        var incoming = Set<String>()
        var changed = false
        for source in sources {
            guard let name = source.cacheName else { continue }
            incoming.insert(name)
            if live[name] == nil { changed = true }
            live[name] = source
        }
        let deleted = live.keys.filter { $0.hasPrefix(prefix) && !incoming.contains($0) }
        for name in deleted {
            live[name] = nil
            indexed[name] = nil
            overflow.remove(name)
            failed.remove(name)
            retried.remove(name)
            onDisk.remove(name)
            table?.remove(name)
            removeCache(name)
        }
        if restored.insert(prefix).inserted,
           let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for name in files where name.hasPrefix(prefix) && name.hasSuffix(".lumaocr") {
                if incoming.contains(name) { onDisk.insert(name) } else { removeCache(name) }
            }
        }
        if live.isEmpty { table = nil }
        guard changed || !deleted.isEmpty else { return }
        rebuildQueue()
        if waiting {
            runner?.cancel()
            runner = nil
            waiting = false
        }
        guard runner == nil, !pending.isEmpty else { return }
        runner = Task(priority: .background) { await self.run(busy: busy, notify: notify) }
    }

    private func rebuildQueue() {
        pending = live.filter { indexed[$0.key] == nil && !failed.contains($0.key) }
            .sorted { lhs, rhs in
                let a = onDisk.contains(lhs.key), b = onDisk.contains(rhs.key)
                return a == b ? lhs.value.date < rhs.value.date : b
            }.map(\.key)
    }

    private func run(busy: Busy, notify: @escaping Notify) async {
        defer { if !Task.isCancelled { runner = nil } }
        // Rehydrate existing records before considering any expensive OCR, including on battery.
        var lastNotification = ContinuousClock.now
        var changed = false
        while !Task.isCancelled, let name = pending.last, let source = live[name] {
            if key == nil { key = try? ClipboardKey.load(create: true, account: "history-search") }
            guard key != nil else {
                waiting = true
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                waiting = false
                continue
            }
            if onDisk.remove(name) != nil {
                guard let record = cached(name) else { rebuildQueue(); continue }
                insert(record, name: name)
                pending.removeLast()
                changed = true
                if lastNotification.duration(to: .now) > .milliseconds(300) {
                    await notify()
                    changed = false
                    lastNotification = .now
                } else { await Task.yield() }
                continue
            }
            let backfill = source.date < started
            if automaticBudget {
                if ContinuousClock.now < nextAllowed {
                    try? await Task.sleep(until: nextAllowed, tolerance: .milliseconds(150), clock: .continuous)
                    guard !Task.isCancelled, pending.last == name else { continue }
                }
                let foregroundBusy = await busy()
                guard !Task.isCancelled else { return }
                guard pending.last == name else { continue }
                if foregroundBusy || !budget.permitsWork(backfill: backfill) {
                    waiting = true
                    if changed { await notify(); changed = false }
                    try? await Task.sleep(for: .seconds(backfill ? 10 : 3), tolerance: .milliseconds(500))
                    if Task.isCancelled { return }
                    waiting = false
                    continue
                }
            }
            guard pending.last == name, live[name] != nil else { continue }
            let begin = ContinuousClock.now
            var retry = false
            do {
                let digest = try await Self.digest(source)
                try Task.checkCancellation()
                guard live[name] != nil else { continue }
                let text: String
                if let duplicate = indexed.first(where: { $0.value == digest })?.key,
                   let record = cached(duplicate) {
                    text = record.text
                } else {
                    text = try await recognize(source)
                }
                try Task.checkCancellation()
                guard live[name] != nil else { continue }
                let record = Record(digest: digest, text: text)
                try save(record, name: name)
                insert(record, name: name)
            } catch {
                guard !Task.isCancelled else { return }
                if live[name] != nil {
                    // A busy Vision service may reject a request. Retry only once, after other jobs.
                    retry = retried.insert(name).inserted
                    if !retry { failed.insert(name) }
                }
            }
            pending.removeAll { $0 == name }
            if retry { pending.insert(name, at: 0) } else { retried.remove(name) }
            if automaticBudget {
                let elapsed = begin.duration(to: .now)
                let minimum = Duration.milliseconds(backfill ? 2400 : 1500)
                let delay = min(.seconds(12), max(minimum, elapsed * (backfill ? 4 : 2)))
                nextAllowed = ContinuousClock.now.advanced(by: delay)
            }
            changed = false
            await notify()
        }
        if changed && !Task.isCancelled { Task { @MainActor in notify() } }
    }

    private func insert(_ record: Record, name: String) {
        indexed[name] = record.digest
        if table == nil { table = HistoryTextIndex() }
        if table?.insert(record.text, name: name) != true { overflow.insert(name) }
    }

    private static func digest(_ source: HistorySource) async throws -> Data {
        var hash = SHA256()
        switch source {
        case .clipboard(let entry):
            guard case .png(let png) = entry.content else { throw OCRServiceError.unreadableImage }
            hash.update(data: png)
        case .screenshot(let asset):
            guard let url = asset.fileURL, url.isFileURL,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw OCRServiceError.missingFile
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
        }
        return Data(hash.finalize())
    }

    private func cached(_ name: String) -> Record? {
        guard let key, let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        if let bytes = try? AES.GCM.open(box, using: key, authenticating: Data(("v2:" + name).utf8)) {
            return try? PropertyListDecoder().decode(Record.self, from: bytes)
        }
        // Previous releases stored the UTF-8 text alone. Never re-run OCR just for migration.
        guard let bytes = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)),
              let text = String(data: bytes, encoding: .utf8) else { return nil }
        return Record(digest: Data(), text: text)
    }

    private func save(_ record: Record, name: String) throws {
        guard let key else { throw ClipboardHistory.Failure.invalidArchive }
        let bytes = try PropertyListEncoder().encode(record)
        let data = try AES.GCM.seal(bytes, using: key, authenticating: Data(("v2:" + name).utf8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let encrypted = data.combined else { throw ClipboardHistory.Failure.invalidArchive }
        try encrypted.write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    private func removeCache(_ name: String) {
        let url = directory.appendingPathComponent(name)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func search(_ query: String, entries: [ClipboardEntry], screenshots: [CaptureAsset],
                imageText: Bool = true, filter: HistoryFilter? = nil) throws -> Batch {
        let useIndex = imageText && filter?.canMatchImageText != false
        let candidates = useIndex ? try table?.matches(query) : nil
        var batch = Batch()
        let dateFormat = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        func lookup(_ source: HistorySource) {
            guard let name = source.cacheName else { return }
            guard indexed[name] != nil else {
                if failed.contains(name) { batch.incomplete = true } else { batch.remaining += 1 }
                return
            }
            guard candidates?.contains(name) != false || overflow.contains(name) else { return }
            if case let .screenshot(asset) = source {
                guard let url = asset.fileURL, FileManager.default.isReadableFile(atPath: url.path) else { return }
            }
            guard let record = cached(name) else { batch.incomplete = true; return }
            if let hit = HistoryHit.match(source, text: record.text, query: query) { batch.hits.append(hit) }
        }
        for entry in entries {
            try Task.checkCancellation()
            guard filter?.includes(entry) != false else { continue }
            let source = HistorySource.clipboard(entry)
            let label = filter == .images ? "\(entry.label) · \(entry.date.formatted(dateFormat))" : entry.label
            if let hit = HistoryHit.match(source, text: label, query: query) {
                batch.hits.append(hit)
            } else if useIndex, case .png = entry.content {
                lookup(source)
            }
        }
        guard filter == .images || (filter == nil && imageText) else { return batch }
        for asset in screenshots {
            try Task.checkCancellation()
            guard asset.hasRedactedExport != true, let url = asset.fileURL else { continue }
            let source = HistorySource.screenshot(asset)
            if filter == .images {
                let label = "\(asset.previewTitle) · \(asset.createdAt.formatted(dateFormat))"
                if let hit = HistoryHit.match(source, text: label, query: query) {
                    if FileManager.default.isReadableFile(atPath: url.path) { batch.hits.append(hit) }
                    continue
                }
            }
            if useIndex { lookup(source) }
        }
        return batch
    }
}
