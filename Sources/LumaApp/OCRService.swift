import LumaCore
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import os
@preconcurrency import Vision

enum OCRServiceError: LocalizedError, Equatable {
    case missingFile
    case unreadableImage
    case timedOut

    var errorDescription: String? {
        switch self {
        case .timedOut:
            return L10n.text("文字识别超时，请重试或缩小截图范围。")
        case .missingFile:
            return L10n.text("截图文件不存在或无法读取。请重新截图。")
        case .unreadableImage:
            return L10n.text("截图文件不是有效的 PNG 图像。请重新截图。")
        }
    }
}

protocol OCRRecognizing: Sendable {
    func recognize(fileURL: URL) async throws -> [OCRLine]
    func recognize(image: CGImage) async throws -> [OCRLine]
}

// A successful probe in another process cannot guarantee that the first real
// image won't trigger a separate Vision compilation in this process.
struct OCRModelPreparation {
    private(set) var worker: Process?
    private(set) var verified = false
    private var hasRecognizedText = false
    private var attempts = 0
    private var stopped = false

    var workersEnabled: Bool { attempts > 0 && !stopped }
    var useStartupModel: Bool { !hasRecognizedText || !verified }
    var needsRetry: Bool { !stopped && attempts == 1 && worker == nil && !verified }

    mutating func begin(_ process: Process) -> Bool {
        guard !stopped, worker == nil, !verified, attempts < 2 else { return false }
        worker = process
        attempts += 1
        return true
    }

    mutating func finish(_ process: Process, succeeded: Bool) {
        guard worker === process else { return }
        worker = nil
        verified = succeeded
    }

    mutating func stop() -> Process? {
        stopped = true
        defer { worker = nil }
        return worker
    }

    mutating func didRecognizeText() {
        hasRecognizedText = true
    }
}

struct VisionOCRService: OCRRecognizing {
    static let preferredLanguages = [
        "zh-Hans",
        "zh-Hant",
        "en-US",
        "ja-JP",
        "ko-KR",
        "fr-FR",
        "de-DE",
        "es-ES"
    ]

    /// Downscale oversized screenshots above 6 MP while keeping narrow/long
    /// captures readable (never shrinking the shorter edge below 1400 px).
    static let maxPixelBudget: Int64 = 6_000_000
    static let minProtectedShortEdge = 1400

    private static let ocrQueue = DispatchQueue(label: "com.clipforge.ocr", qos: .userInitiated)
    private static let preparation = OSAllocatedUnfairLock(initialState: OCRModelPreparation())
    static let prepareArgument = "--prepare-ocr-models"
    static var workersEnabled: Bool { preparation.withLock { $0.workersEnabled } }
    static var modelsVerified: Bool { preparation.withLock { $0.verified } }
    static var isPreparingModels: Bool { preparation.withLock { $0.worker != nil } }

    static func scaledDimensions(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0 else { return nil }
        let pixels = Int64(width) * Int64(height)
        guard pixels > maxPixelBudget else { return nil }
        let shortEdge = min(width, height)
        guard shortEdge > minProtectedShortEdge else { return nil }

        let areaScale = sqrt(Double(maxPixelBudget) / Double(pixels))
        let minScale = Double(minProtectedShortEdge) / Double(shortEdge)
        let scale = max(areaScale, minScale)
        guard scale < 0.98 else { return nil }

        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        return (targetWidth, targetHeight)
    }

    // Vision serializes detector work even across different queues in the same process.
    // Prime revision 2 in the serving process before launching the separate synthetic probe.
    static func warmUp(primeDetector: Bool = true) {
        guard let executable = Bundle.main.executableURL else { return }
        let worker = Process()
        worker.executableURL = executable
        worker.arguments = [prepareArgument]
        // Match foreground recognition so Vision exercises the same execution path.
        worker.qualityOfService = .userInitiated
        worker.terminationHandler = { finished in
            let success = finished.terminationReason == .exit && finished.terminationStatus == 0
            preparation.withLock { $0.finish(finished, succeeded: success) }
        }
        guard preparation.withLock({ $0.begin(worker) }) else { return }
        Task(priority: .userInitiated) {
            if primeDetector { _ = try? await VisionWorker.ocr.exchange(.prime) }
            guard preparation.withLock({ $0.worker === worker }) else { return }
            do {
                try worker.run()
                // A stuck synthetic probe must not stay resident indefinitely.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90) {
                    if preparation.withLock({ $0.worker === worker }), worker.isRunning { worker.terminate() }
                }
                if !preparation.withLock({ $0.worker === worker }), worker.isRunning { worker.terminate() }
            } catch {
                preparation.withLock { $0.finish(worker, succeeded: false) }
            }
        }
    }

    static func stopWarmUp() {
        Task {
            await VisionWorker.ocr.stop()
            await VisionWorker.redaction.stop()
        }
        let worker = preparation.withLock { $0.stop() }
        if let worker, worker.isRunning { worker.terminate() }
    }

    // Mirror the sequence used by the app. A single short, monolingual request
    // can succeed without exercising the models used by real mixed-script lines.
    static func prepareModels(startup: Bool = false) throws {
        if startup {
            // Only load the fast first-capture revision here. Keep the full mixed
            // text verification in the separate probe, off the first request path.
            let seed = try sampleImage(width: 400, height: 100, lines: ["Luma 文字识别 2026"])
            try VNImageRequestHandler(cgImage: seed, options: [:]).perform([makeTextRequest(startup: true)])
            return
        }
        let short = try sampleImage(width: 1350, height: 402, lines: [
            "Luma 文字识别测试 2026 Test sample", "Local 文字识别测试 2026 Sample",
            "Luma 本地识别 2026 Local text", "Luma 中英文混排 2026 Test sample",
            "Local 截图文字测试 2026 Sample"
        ])
        _ = try performRecognition(on: short, startup: true, checkCancellation: {})

        let long = try sampleImage(width: 1440, height: 580, lines: [
            "Luma 2026 使用本地模型识别截图中的文字，支持中文与 English 混合排版。",
            "Local text recognition is ready. The morning light falls across the library and the garden.",
            "这是一段较长的中文示例文字，用来验证截图中的文字能否正确读取。",
            "The quick brown fox jumps over the lazy dog.", "Local 2026",
            "文字识别与排版测试", "https://example.org/local"
        ])
        for image in [short, long] {
            let lines = try performRecognition(on: image, startup: false, checkCancellation: {})
            guard lines.contains(where: { OCRReading.containsHan($0.text) }),
                  lines.contains(where: { $0.text.localizedCaseInsensitiveContains("local") }),
                  lines.contains(where: { $0.text.contains("2026") }) else {
                throw OCRServiceError.unreadableImage
            }
        }
        // Exercise the Korean recognizer in the disposable probe, never in
        // the app or on the critical path of the startup detector.
        if let seed = try? sampleImage(width: 620, height: 110, lines: ["오늘은 날씨가 좋습니다"]) {
            _ = try? reread(seed, languages: ["ko-KR", "en-US"], {})
        }
    }

    private static func sampleImage(width: Int, height: Int, lines: [String]) throws -> CGImage {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw OCRServiceError.unreadableImage
        }
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 32, nil)
        for (index, text) in lines.enumerated() {
            let line = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
            context.textPosition = CGPoint(x: 38, y: 42 + index * 80)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
        }
        guard let image = context.makeImage() else { throw OCRServiceError.unreadableImage }
        return image
    }

    // A single pass in the expendable background helper. Never fall back to decoding
    // an unbounded full-resolution long capture when thumbnail generation fails.
    static func indexSource(file: URL?, png: Data?) throws -> CGImageSource {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource?
        if let file, file.isFileURL {
            source = CGImageSourceCreateWithURL(file as CFURL, options)
        } else if let png, png.count <= ClipboardHistory.maxItemBytes {
            source = CGImageSourceCreateWithData(png as CFData, options)
        } else { throw OCRServiceError.missingFile }
        guard let source else { throw OCRServiceError.unreadableImage }
        return source
    }

    static func indexText(file: URL?, png: Data?, progress: () throws -> Void) throws -> String {
        let source = try indexSource(file: file, png: png)
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = info[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw OCRServiceError.unreadableImage
        }
        let scale = min(1, sqrt(3_000_000 / (Double(width) * Double(height))))
        let limit = max(1, Int(min(16384, Double(max(width, height)) * scale)))
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { throw OCRServiceError.unreadableImage }
        var lines = OCRLineCollector()
        try VisionTile.scan(image, checkCancellation: progress) { tile, crop in
            // Keep the low-cost first-capture model throughout the indexing burst. Switching
            // revisions in this short-lived helper can repeatedly cold-compile the full model.
            let request = makeTextRequest(startup: true)
            try VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
            let observations = (request.results ?? []).compactMap { observation -> OCRLine? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return OCRLine(text: candidate.string, normalizedBounds: tile.globalBounds(observation.boundingBox),
                               confidence: candidate.confidence)
            }
            lines.append(observations, horizontal: tile.rect.width < tile.size.width)
        }
        return lines.lines.map(\.text).joined(separator: " ")
    }

    static func readFile(_ url: URL, startup: Bool, progress: @escaping () throws -> Void,
                         provisional: @escaping ([OCRLine]) throws -> Void) throws -> [OCRLine] {
        try performRecognition(on: loadPreparedImage(at: url), startup: startup, checkCancellation: {},
                               progress: progress, provisional: provisional)
    }

    func recognize(fileURL: URL) async throws -> [OCRLine] {
        if Self.workersEnabled {
            let startup = Self.preparation.withLock { $0.useStartupModel }
            let reply: VisionWorker.Reply?
            do {
                reply = try await VisionWorker.ocr.exchange(.recognize(fileURL, startup: startup))
            } catch OCRServiceError.timedOut {
                // Running the same stalled model inside the app would bypass the deadline.
                throw OCRServiceError.timedOut
            } catch {
                reply = nil
            }
            try Task.checkCancellation()
            if case .lines(let lines) = reply {
                Self.recordRecognition(lines, startup: startup)
                return lines
            }
            // Preserve local recognition if the helper cannot launch or exits unexpectedly.
        }
        return try await VisionTile.run(on: Self.ocrQueue) { check in
            let image = try Self.loadPreparedImage(at: fileURL)
            return try Self.performRecognition(on: image, checkCancellation: check)
        }
    }

    func recognize(image: CGImage) async throws -> [OCRLine] {
        try await VisionTile.run(on: Self.ocrQueue) { check in
            let prepared = Self.preparedImage(from: image)
            return try Self.performRecognition(on: prepared, checkCancellation: check)
        }
    }

    private static func loadPreparedImage(at url: URL) throws -> CGImage {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw OCRServiceError.missingFile
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw OCRServiceError.unreadableImage
        }

        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           let target = scaledDimensions(width: width, height: height) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(target.width, target.height)
            ]
            if let downscaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return downscaled
            }
        }

        guard let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRServiceError.unreadableImage
        }
        return preparedImage(from: fullImage)
    }

    static func preparedImage(from image: CGImage) -> CGImage {
        guard let target = scaledDimensions(width: image.width, height: image.height) else {
            return image
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: target.width,
            height: target.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        return context.makeImage() ?? image
    }

    static func makeTextRequest(startup: Bool) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        if startup { request.revision = VNRecognizeTextRequestRevision2 }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = !startup

        if let supported = try? request.supportedRecognitionLanguages() {
            let filtered = preferredLanguages.filter { supported.contains($0) }
            if filtered.isEmpty == false {
                request.recognitionLanguages = filtered
            }
        } else {
            request.recognitionLanguages = ["zh-Hans", "en-US"]
        }
        return request
    }

    private static func performRecognition(on image: CGImage, checkCancellation: () throws -> Void) throws -> [OCRLine] {
        // Pin one model for the entire capture, including retries and overlapping tiles.
        let startup = preparation.withLock { $0.useStartupModel }
        let lines = try performRecognition(on: image, startup: startup, checkCancellation: checkCancellation)
        try checkCancellation()
        recordRecognition(lines, startup: startup)
        return lines
    }

    private static func recordRecognition(_ lines: [OCRLine], startup: Bool) {
        if startup {
            let retry = preparation.withLock { state in
                if !lines.isEmpty { state.didRecognizeText() }
                return state.needsRetry
            }
            if retry { warmUp(primeDetector: false) }
        }
    }

    private static func performRecognition(on image: CGImage, startup: Bool,
                                           checkCancellation: () throws -> Void,
                                           progress: (() throws -> Void)? = nil,
                                           provisional: (([OCRLine]) throws -> Void)? = nil) throws -> [OCRLine] {
        var result = OCRLineCollector()
        // Supplementary passes run only in a supervised process, so a cold
        // model can never hold the first result hostage.
        var recovery = provisional == nil ? nil : OCRLanguageRecovery()
        var first = true
        try VisionTile.scan(image, checkCancellation: checkCancellation) { tile, crop in
            if !first { try progress?() }
            first = false
            var lines = try read(tile, crop: crop, startup: startup, recovery: &recovery,
                                 checkCancellation: checkCancellation)
            // A large blank margin can make Vision miss every line. Retry just the empty
            // tile once, with overlap so text crossing the split can be recovered.
            if lines.isEmpty, max(crop.width, crop.height) >= 1024 {
                var retry = OCRLineCollector()
                for part in tile.strips(count: 2) {
                    try checkCancellation()
                    guard let subimage = image.cropping(to: part.rect) else { throw OCRServiceError.unreadableImage }
                    let recovered = try read(part, crop: subimage, startup: startup, recovery: &recovery,
                                             checkCancellation: checkCancellation)
                    retry.append(recovered, horizontal: part.rect.width < tile.rect.width)
                }
                lines = retry.lines
            }
            result.append(lines, horizontal: tile.size.width > tile.rect.width)
            if recovery != nil && OCRLanguageRecovery.needsRead(crop, tile: tile, lines: lines) {
                recovery?.pending.append(tile)
            }
        }
        guard let recovery, !recovery.pending.isEmpty || !recovery.tails.isEmpty else { return result.lines }
        try provisional?(result.lines)
        var lines = result.lines
        for tail in recovery.tails {
            guard let crop = image.cropping(to: tail.pixels) else { continue }
            let words = try reread(crop, languages: ["ko-KR", "en-US"], {})
            if words.count == 1, let word = words.first?.topCandidates(1).first {
                tail.apply(word, to: &lines)
            }
        }
        for tile in recovery.pending {
            try autoreleasepool {
                guard let crop = image.cropping(to: tile.rect) else { return }
                for script in [OCRLanguageRecovery.Script.korean, .japanese] {
                    let languages = [script == .korean ? "ko-KR" : "ja-JP", "en-US"]
                    let observations = try reread(crop, languages: languages, {})
                    let candidates = observations.compactMap { item -> OCRLine? in
                        guard let best = item.topCandidates(1).first else { return nil }
                        return OCRLine(text: best.string, normalizedBounds: tile.globalBounds(item.boundingBox),
                                       confidence: best.confidence)
                    }
                    OCRLanguageRecovery.merge(candidates, script: script, into: &lines)
                    if !OCRLanguageRecovery.needsRead(crop, tile: tile, lines: lines) { break }
                }
            }
        }
        return lines
    }

    private static func read(_ tile: VisionTile, crop: CGImage, startup: Bool,
                             recovery: inout OCRLanguageRecovery?,
                             checkCancellation: () throws -> Void) throws -> [OCRLine] {
        let request = makeTextRequest(startup: startup)
        try VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
        let observations = request.results ?? []
        let texts = observations.map { $0.topCandidates(1).first?.string ?? "" }
        let code = texts.contains { $0.hasPrefix("def ") || $0.hasPrefix("func ") || $0.hasSuffix("{") }
        let technical = code || texts.contains { $0.contains("://") || $0.contains("@") }
        let retryHan = !startup && texts.contains(where: OCRReading.suspicious)
        let retryLatin = technical || (startup && texts.contains { !$0.isEmpty && !OCRReading.containsHan($0) })
        let han = try retryHan ? reread(crop, languages: ["zh-Hans", "zh-Hant", "en-US"], checkCancellation) : []
        let latin = try retryLatin ? reread(crop, languages: ["en-US"], fast: startup, checkCancellation) : []
        var lines: [OCRLine] = []
        for (index, observation) in observations.enumerated() {
            guard let candidate = observation.topCandidates(1).first,
                  !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let box = observation.boundingBox
            var text = candidate.string
            if let alternate = matchingText(box, in: han) {
                text = OCRReading.repairHan(text, alternative: alternate)
            }
            if let alternate = matchingText(box, in: latin) {
                let continuation = index > 0 && texts[index - 1].contains("://")
                if startup && !code && OCRReading.preferFastLatin(text, alternative: alternate) {
                    text = alternate
                } else {
                    text = OCRReading.technical(text, alternative: alternate, code: code, urlContinuation: continuation)
                }
            }
            if code && (text.contains("›") || text.contains("‹")) {
                let ascii = text.replacingOccurrences(of: "›", with: ">").replacingOccurrences(of: "‹", with: "<")
                if observation.topCandidates(3).contains(where: { $0.string == ascii }) { text = ascii }
            }
            // Vision ranges apply only to the unchanged first reading.
            if !code && text == candidate.string {
                recovery?.inspect(candidate, box: box, tile: tile)
                text = OCRSpacing.restore(candidate, bounds: box, in: crop)
            }
            lines.append(OCRLine(text: text, normalizedBounds: tile.globalBounds(box),
                                 confidence: candidate.confidence, originalText: candidate.string))
        }
        return lines
    }

    private static func reread(_ image: CGImage, languages: [String], fast: Bool = false,
                               _ check: () throws -> Void) throws -> [VNRecognizedTextObservation] {
        try check()
        let request = VNRecognizeTextRequest()
        if fast { request.revision = VNRecognizeTextRequestRevision2 }
        request.recognitionLevel = fast ? .fast : .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = languages.count > 1
        request.automaticallyDetectsLanguage = false
        // Missing language assets must not discard a successful first pass.
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return request.results ?? []
        } catch {
            return []
        }
    }

    private static func matchingText(_ box: CGRect, in results: [VNRecognizedTextObservation]) -> String? {
        let match = results.first { other in
            let rect = other.boundingBox
            let shared = box.intersection(rect)
            return !shared.isEmpty && shared.height >= 0.65 * max(box.height, rect.height)
                && shared.width >= 0.75 * max(box.width, rect.width)
        }
        return match?.topCandidates(1).first?.string
    }
}
