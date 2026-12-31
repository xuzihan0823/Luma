import CryptoKit
import Foundation
import LumaCore

enum HistoryFilter: CaseIterable, Sendable {
    case favorites, images, links, files

    func includes(_ entry: ClipboardEntry) -> Bool {
        switch self {
        case .favorites: return entry.favorite
        case .images: return entry.content.isImage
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

    var cacheName: String? { cacheStem.map { $0 + ".lumaocr" } }
    var tagCacheName: String? { cacheStem.map { $0 + ".lumatags" } }

    // Clipboard entries are immutable by ID. AssetStore assigns a new filename on replacement.
    fileprivate var cacheStem: String? {
        switch self {
        case .clipboard(let item):
            guard item.content.isImage else { return nil }
            return "clip-\(item.id)"
        case .screenshot(let asset):
            guard asset.hasRedactedExport != true, let url = asset.fileURL else { return nil }
            return "shot-\(asset.id)-\(url.deletingPathExtension().lastPathComponent)"
        }
    }
}

struct HistoryHit: Identifiable, Sendable {
    let source: HistorySource
    let excerpt: String
    var isClassification = false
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
    typealias Classifier = @Sendable (HistorySource) async throws -> [String]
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
    private let classifier: Classifier?
    private var tags = ImageTagIndex()
    private let automaticBudget: Bool
    private lazy var budget = HistoryIndexBudget()
    private let started = Date()
    private var key: SymmetricKey?
    private var table: HistoryTextIndex?
    private var live: [String: HistorySource] = [:]
    private var indexed: [String: Data] = [:]
    // One bucket per image, shared by the OCR and tag records of all copies.
    // Keep every source so deletion or an unreadable cache can fall through.
    private var namesByDigest: [Data: Set<String>] = [:]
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
    private var clipboard: ClipboardWorker?

    init(classifier: Classifier? = nil, directory: URL = AssetStore.defaultRootURL.deletingLastPathComponent().appendingPathComponent("Search"),
         key: SymmetricKey? = nil, automaticBudget: Bool = true, reader: Reader? = nil) {
        self.directory = directory
        self.key = key
        self.automaticBudget = automaticBudget
        self.reader = reader
        self.classifier = classifier
    }

    private func recognize(_ source: HistorySource, classify: Bool) async throws -> String {
        if classify, let classifier { return try await classifier(source).joined(separator: " ") }
        if !classify, let reader { return try await reader(source) }
        let file: URL?, png: Data?
        switch source {
        case .screenshot(let asset): file = asset.fileURL; png = nil
        case .clipboard(let entry):
            guard let clipboard else { throw OCRServiceError.unreadableImage }
            file = nil
            png = try await clipboard.imageData(for: entry.id)
            try Task.checkCancellation()
            guard !stopped, let name = classify ? source.tagCacheName : source.cacheName, live[name] != nil else {
                throw CancellationError()
            }
        }
        let helper = self.helper ?? VisionWorker(idleDelay: .seconds(4), timeout: .seconds(18), background: true)
        self.helper = helper
        if classify {
            guard case let .tags(labels) = try await helper.exchange(.classify(file: file, png: png)) else {
                throw OCRServiceError.unreadableImage
            }
            return labels.joined(separator: " ")
        }
        guard case let .text(text) = try await helper.exchange(.index(file: file, png: png)) else {
            throw OCRServiceError.unreadableImage
        }
        return text
    }

    func stop() async {
        stopped = true
        runner?.cancel()
        live.removeAll()
        pending.removeAll()
        indexed.removeAll()
        namesByDigest.removeAll()
        overflow.removeAll()
        tags = ImageTagIndex()
        table = nil
        key = nil
        await helper?.stop()
        helper = nil
        clipboard = nil
    }

    func waitUntilIdle() async { await runner?.value }

    func synchronize(clips: [ClipboardEntry]? = nil, worker: ClipboardWorker? = nil, screenshots: [CaptureAsset]? = nil,
                     enabled: Bool = true, smart: Bool = false, busy: @escaping Busy, notify: @escaping Notify) {
        guard !stopped, !Task.isCancelled else { return }
        if clips != nil { clipboard = worker }
        let prefix = clips != nil ? "clip-" : "shot-"
        let sources = clips?.map(HistorySource.clipboard) ?? (screenshots ?? []).map(HistorySource.screenshot)
        // A settings change replaces this actor. Restore only enabled indexes, but
        // remove orphaned files for both kinds even while recognition is disabled.
        if (!enabled && !smart) || restored.insert(prefix).inserted,
           let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let valid = Set(sources.compactMap(\.cacheStem))
            for name in files where name.hasPrefix(prefix) {
                let isTag = name.hasSuffix(".lumatags")
                guard isTag || name.hasSuffix(".lumaocr") else { continue }
                let original = String(name.dropLast(isTag ? ".lumatags".count : ".lumaocr".count))
                if !valid.contains(original) { removeCache(name) }
                else if isTag ? smart : enabled { onDisk.insert(name) }
            }
        }
        guard enabled || smart else { return }
        var incoming = Set<String>()
        var changed = false
        func track(_ name: String, _ source: HistorySource) {
            incoming.insert(name)
            if live[name] == nil { changed = true }
            live[name] = source
        }
        for source in sources {
            guard let stem = source.cacheStem else { continue }
            if enabled { track(stem + ".lumaocr", source) }
            if smart { track(stem + ".lumatags", source) }
        }
        let deleted = live.keys.filter { $0.hasPrefix(prefix) && !incoming.contains($0) }
        for name in deleted {
            let removed = live.removeValue(forKey: name)
            if let digest = indexed.removeValue(forKey: name), !digest.isEmpty {
                namesByDigest[digest]?.remove(name)
                if namesByDigest[digest]?.isEmpty == true { namesByDigest[digest] = nil }
            }
            overflow.remove(name)
            failed.remove(name)
            retried.remove(name)
            onDisk.remove(name)
            if name.hasSuffix(".lumatags") { tags.remove(name) } else { table?.remove(name) }
            removeCache(name)
            // A disabled sibling cache may still exist from an earlier session.
            if let base = removed?.cacheName, !enabled { removeCache(base) }
            if let sibling = removed?.tagCacheName, !smart { removeCache(sibling) }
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
        // Rehydrate existing records before considering any expensive recognition, including on battery.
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
            let classify = name.hasSuffix(".lumatags")
            let record: Record?
            if onDisk.remove(name) != nil {
                record = cached(name)
                guard record != nil else { rebuildQueue(); continue }
            } else {
                // A clipboard digest or indexed sibling can identify an exact copy
                // without reading image bytes or waking Vision.
                record = reuseKnownDuplicate(source, name: name, classify: classify)
            }
            if let record {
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
                let digest: Data
                if let known = knownDigest(source, classify: classify) { digest = known }
                else { digest = try await Self.digest(source) }
                try Task.checkCancellation()
                guard live[name] != nil else { continue }
                let text: String
                if let duplicate = cachedDuplicate(digest, classify: classify) {
                    text = duplicate.text
                } else {
                    text = try await recognize(source, classify: classify)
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
            // Synchronization can reorder the queue during recognition.
            if pending.last == name { pending.removeLast() }
            else if let position = pending.lastIndex(of: name) { pending.remove(at: position) }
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

    private func knownDigest(_ source: HistorySource, classify: Bool) -> Data? {
        if case .clipboard(let entry) = source, case .storedPNG(_, let digest) = entry.content { return digest }
        let sibling = classify ? source.cacheName : source.tagCacheName
        guard let sibling, let digest = indexed[sibling], !digest.isEmpty else { return nil }
        return digest
    }

    private func reuseKnownDuplicate(_ source: HistorySource, name: String, classify: Bool) -> Record? {
        guard let digest = knownDigest(source, classify: classify),
              let copy = cachedDuplicate(digest, classify: classify),
              (try? save(copy, name: name)) != nil else { return nil }
        return copy
    }

    private func cachedDuplicate(_ digest: Data, classify: Bool) -> Record? {
        guard let names = namesByDigest[digest] else { return nil }
        for name in names where name.hasSuffix(".lumatags") == classify {
            if let record = cached(name), record.digest == digest { return record }
        }
        return nil
    }

    private func insert(_ record: Record, name: String) {
        indexed[name] = record.digest
        // Legacy records have no digest and cannot be used for deduplication.
        if !record.digest.isEmpty { namesByDigest[record.digest, default: []].insert(name) }
        if name.hasSuffix(".lumatags") {
            tags.insert(record.text, name: name)
            return
        }
        if table == nil { table = HistoryTextIndex() }
        if table?.insert(record.text, name: name) != true { overflow.insert(name) }
    }

    private static func digest(_ source: HistorySource) async throws -> Data {
        var hash = SHA256()
        switch source {
        case .clipboard: throw OCRServiceError.unreadableImage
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
                imageText: Bool = true, smart: Bool = false, filter: HistoryFilter? = nil) throws -> Batch {
        guard filter != .images || smart else { return Batch() }
        let useText = imageText && filter?.canMatchImageText != false
        let useTags = smart && filter?.canMatchImageText != false
        let useIndex = useText || useTags
        let matchingTags = useTags ? try tags.matches(query) : []
        let candidates = useText ? try table?.matches(query) : nil
        var batch = Batch()
        let dateFormat = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        func lookup(_ source: HistorySource) {
            guard let stem = source.cacheStem else { return }
            var waiting = false
            func indexedResult(_ key: String) -> Bool {
                if indexed[key] != nil { return true }
                if failed.contains(key) { batch.incomplete = true } else { waiting = true }
                return false
            }
            var hit: HistoryHit?
            if useTags {
                let key = stem + ".lumatags"
                if indexedResult(key), let label = tags.excerpt(name: key, matching: matchingTags) {
                    hit = HistoryHit(source: source, excerpt: label, isClassification: true)
                }
            }
            let name = stem + ".lumaocr"
            if useText, indexedResult(name), candidates?.contains(name) != false || overflow.contains(name) {
                if let record = cached(name) {
                    hit = HistoryHit.match(source, text: record.text, query: query) ?? hit
                } else { batch.incomplete = true }
            }
            if waiting { batch.remaining += 1 }
            guard let hit else { return }
            if case let .screenshot(asset) = source {
                guard let url = asset.fileURL, FileManager.default.isReadableFile(atPath: url.path) else { return }
            }
            batch.hits.append(hit)
        }
        for entry in entries {
            try Task.checkCancellation()
            guard filter?.includes(entry) != false else { continue }
            let source = HistorySource.clipboard(entry)
            // In OCR-only search the generic “Image” label is not recognized text.
            if entry.content.isImage, useText && !useTags {
                lookup(source)
                continue
            }
            let label = filter == .images ? "\(entry.label) · \(entry.date.formatted(dateFormat))" : entry.label
            if let hit = HistoryHit.match(source, text: label, query: query) {
                batch.hits.append(hit)
            } else if useIndex, entry.content.isImage {
                lookup(source)
            }
        }
        guard filter == .images || (filter == nil && useIndex) else { return batch }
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
