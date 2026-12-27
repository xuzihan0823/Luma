import CryptoKit
import Foundation
import ImageIO
import LumaCore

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

    static func recent(_ entry: ClipboardEntry) -> Self {
        Self(source: .clipboard(entry), excerpt: String(entry.label.prefix(220)))
    }

    static func match(_ source: HistorySource, text: String, query: String) -> Self? {
        guard !query.isEmpty, let range = text.range(of: query, options: [.caseInsensitive, .widthInsensitive],
                                                    locale: .current) else { return nil }
        let start = text.index(range.lowerBound, offsetBy: -20, limitedBy: text.startIndex) ?? text.startIndex
        let part = text[start...].prefix(160).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return Self(source: source, excerpt: (start == text.startIndex ? "" : "…") + part)
    }
}

/// The encrypted cache is disposable. Only live history records can produce hits.
actor HistorySearch {
    struct Batch: Sendable {
        var hits: [HistoryHit] = []
        var missing: [HistorySource] = []
    }

    private let directory: URL
    private let service: any OCRRecognizing
    private var key: SymmetricKey?

    init(directory: URL = AssetStore.defaultRootURL.deletingLastPathComponent().appendingPathComponent("Search"),
         key: SymmetricKey? = nil, service: any OCRRecognizing = VisionOCRService()) {
        self.directory = directory
        self.key = key
        self.service = service
    }

    func search(_ query: String, entries: [ClipboardEntry], screenshots: [CaptureAsset]) throws -> Batch {
        var batch = Batch()
        if key == nil, !screenshots.isEmpty || entries.contains(where: { HistorySource.clipboard($0).cacheName != nil }) {
            key = try? ClipboardKey.load(create: true, account: "history-search")
        }
        for entry in entries {
            try Task.checkCancellation()
            let source = HistorySource.clipboard(entry)
            if let hit = HistoryHit.match(source, text: entry.label, query: query) {
                batch.hits.append(hit)
            } else if case .png = entry.content {
                lookup(source, query: query, batch: &batch)
            }
        }
        for asset in screenshots {
            try Task.checkCancellation()
            guard asset.hasRedactedExport != true, let url = asset.fileURL, url.isFileURL,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isReadableFile(atPath: url.path) else { continue }
            lookup(.screenshot(asset), query: query, batch: &batch)
        }
        batch.missing.sort { $0.date > $1.date }
        return batch
    }

    private func lookup(_ source: HistorySource, query: String, batch: inout Batch) {
        guard let name = source.cacheName else { return }
        guard let key, let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let box = try? AES.GCM.SealedBox(combined: data),
              let bytes = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)),
              let text = String(data: bytes, encoding: .utf8) else {
            batch.missing.append(source)
            return
        }
        if let hit = HistoryHit.match(source, text: text, query: query) { batch.hits.append(hit) }
    }

    func recognize(_ source: HistorySource, query: String) async throws -> HistoryHit? {
        try Task.checkCancellation()
        guard let name = source.cacheName else { return nil }
        let lines: [OCRLine]
        switch source {
        case .screenshot(let asset):
            guard let url = asset.fileURL else { return nil }
            lines = try await service.recognize(fileURL: url)
        case .clipboard(let entry):
            guard case .png(let data) = entry.content,
                  let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                throw OCRServiceError.unreadableImage
            }
            lines = try await service.recognize(image: image)
        }
        try Task.checkCancellation()
        let text = lines.map(\.text).joined(separator: " ")
        // If Keychain or disk is unavailable the current query still works entirely in memory.
        if let key, let data = try? AES.GCM.seal(Data(text.utf8), using: key,
                                               authenticating: Data(name.utf8)).combined {
            try Task.checkCancellation()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
        return HistoryHit.match(source, text: text, query: query)
    }

    func pruneClipboard(_ entries: [ClipboardEntry]) {
        prune(prefix: "clip-", keeping: Set(entries.compactMap { HistorySource.clipboard($0).cacheName }))
    }

    func pruneScreenshots(_ assets: [CaptureAsset]) {
        prune(prefix: "shot-", keeping: Set(assets.compactMap { HistorySource.screenshot($0).cacheName }))
    }

    private func prune(prefix: String, keeping live: Set<String>) {
        guard !Task.isCancelled,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".lumaocr") && !live.contains(name) {
            let url = directory.appendingPathComponent(name)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
