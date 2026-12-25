import AppKit
import ClipForgeCore
import ImageIO
import Testing
@testable import ClipForgeApp

@Test("Closed result panels release their controllers and reopen empty")
@MainActor func idleTextPanels() throws {
    _ = NSApplication.shared
    let actions = ResultActions()
    let original = OCRTextLayout.prepare([OCRLine(text: "Sample", normalizedBounds: .zero, confidence: 1)])
    weak var ocr: OCRResultPanelController?
    weak var translation: TranslationResultPanelController?
    autoreleasepool {
        ocr = actions.ocrResultPanel
        ocr?.show(output: original)
        ocr?.panel?.close()
        translation = actions.translationResultPanel
        translation?.showPreparedSource("Sample", autoTranslate: false)
        translation?.panel?.close()
    }
    #expect(ocr == nil)
    #expect(translation == nil)
    #expect(actions.activeTextAssets.isEmpty)
    #expect(actions.ocrResultPanel.originalText.isEmpty)
    #expect(actions.translationResultPanel.sourceText.isEmpty)
}

@Test("The worker pipe preserves long OCR text, original readings and coordinates")
func visionPipeRoundTrip() async throws {
    let pipe = Pipe()
    let lines = (0..<2048).map { index in
        OCRLine(text: "Local 合成测试 \(index)", normalizedBounds: CGRect(x: 0.15, y: 0.25, width: 0.4, height: 0.05),
                confidence: 0.95, originalText: "Original \(index)")
    }
    let sending = Task.detached {
        defer { try? pipe.fileHandleForWriting.close() }
        try VisionPipe.write(VisionWorker.Reply.lines(lines), to: pipe.fileHandleForWriting)
    }
    let response = try VisionPipe.read(VisionWorker.Reply.self, from: pipe.fileHandleForReading)
    try await sending.value
    guard case .lines(let result) = response else { Issue.record("Expected lines"); return }
    #expect(result == lines)
}

@Test("A truncated frame or impossible length cannot produce a partial OCR result")
func rejectInvalidVisionFrame() throws {
    for bytes: [UInt8] in [[0, 0], [0, 0, 0, 4, 1], [255, 255, 255, 255]] {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()
        #expect(throws: CocoaError.self) {
            try VisionPipe.read(VisionWorker.Reply.self, from: pipe.fileHandleForReading)
        }
    }
}

@Test("Cancellation interrupts an unanswered pipe without waiting for the detector")
func cancelVisionPipe() async throws {
    let pipe = Pipe()
    let task = Task.detached {
        try VisionPipe.read(VisionWorker.Reply.self, from: pipe.fileHandleForReading, cancellable: true)
    }
    try await Task.sleep(for: .milliseconds(20))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test("Real helper stays ready until first use, expires, and restarts for OCR or redaction",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"] != nil))
@MainActor func isolatedVisionLifecycle() async throws {
    let executable = try #require(ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"])
    let worker = VisionWorker(executable: URL(fileURLWithPath: executable), idleDelay: .milliseconds(250))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Luma local \(UUID()).png")
    defer { try? FileManager.default.removeItem(at: url) }
    let context = try #require(CGContext(data: nil, width: 780, height: 160, bitsPerComponent: 8,
                                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor.white)
    context.fill(CGRect(x: 0, y: 0, width: 780, height: 160))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    ("Local 2026 文字识别测试" as NSString).draw(at: NSPoint(x: 40, y: 48),
        withAttributes: [.font: NSFont.systemFont(ofSize: 35), .foregroundColor: NSColor.black])
    NSGraphicsContext.restoreGraphicsState()
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    guard case .ready = try await worker.exchange(.prime) else { Issue.record("Warm-up failed"); return }
    try await Task.sleep(for: .milliseconds(400))
    #expect(await worker.running)
    for _ in 0..<2 {
        guard case .lines(let lines) = try await worker.exchange(.recognize(url, startup: false)) else {
            Issue.record("File OCR failed"); return
        }
        #expect(lines.contains { $0.text.contains("2026") && OCRReading.containsHan($0.text) })
        try await Task.sleep(for: .milliseconds(450))
        #expect(await !worker.running)
        await worker.prepareForCapture()
    }
    // A new selection renews the idle deadline. The old timer cannot kill
    // the detector while the user is still selecting the next screenshot.
    try await Task.sleep(for: .milliseconds(160))
    await worker.prepareForCapture()
    try await Task.sleep(for: .milliseconds(160))
    #expect(await worker.running)
    try await Task.sleep(for: .milliseconds(300))
    #expect(await !worker.running)
    guard case .targets(let targets) = try await worker.exchange(.detect(url, cold: true)) else {
        Issue.record("Redaction failed"); return
    }
    #expect(targets.textLines.contains { $0.text.contains("2026") })
    await worker.stop()
    #expect(await !worker.running)
}

@Test("A helper that exits before replying cannot leave the connection alive")
func visionWorkerEarlyExit() async {
    let worker = VisionWorker(executable: URL(fileURLWithPath: "/usr/bin/false"))
    for _ in 0..<2 {
        await #expect(throws: (any Error).self) { try await worker.exchange(.prime) }
        #expect(await !worker.running)
    }
}
