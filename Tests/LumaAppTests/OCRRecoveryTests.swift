import AppKit
import LumaCore
import ImageIO
import Testing
@testable import LumaApp

private let sampleLine = OCRLine(text: "Local", normalizedBounds: CGRect(x: 0.1, y: 0.6, width: 0.45, height: 0.1),
                                 confidence: 1)

@Test func scriptRecoveryRequiresStrongEvidenceAndProtectsExistingText() {
    let other = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1)
    var lines = [sampleLine, OCRLine(text: "!", normalizedBounds: other, confidence: 0.3)]
    let korean = OCRLine(text: "안녕하세요", normalizedBounds: other, confidence: 1)
    OCRLanguageRecovery.merge([
        OCRLine(text: "한국어", normalizedBounds: sampleLine.normalizedBounds, confidence: 1),
        OCRLine(text: "한국어", normalizedBounds: other, confidence: 0.5),
        OCRLine(text: "ABC", normalizedBounds: other, confidence: 1)
    ], script: .korean, into: &lines)
    #expect(lines.count == 2 && lines[0] == sampleLine && lines[1].text == "!")
    OCRLanguageRecovery.merge([korean, korean], script: .korean, into: &lines)
    #expect(lines == [sampleLine, korean])
    let japanese = OCRLine(text: "日本語のテスト", normalizedBounds: CGRect(x: 0, y: 0, width: 0.3, height: 0.1),
                           confidence: 1)
    OCRLanguageRecovery.merge([japanese], script: .japanese, into: &lines)
    #expect(lines == [sampleLine, korean, japanese])
}

@Test func startupEnglishRecoveryAcceptsOneMissingWordBoundaryOnly() {
    #expect(OCRReading.preferFastLatin("The weatheris nice toaay", alternative: "The weather is nice today"))
    #expect(!OCRReading.preferFastLatin("Send report to user42", alternative: "Send report to user 42"))
    #expect(!OCRReading.preferFastLatin("Open https://example.com now", alternative: "Open https://exam ple.com now"))
    #expect(!OCRReading.preferFastLatin("The weatheris nice today", alternative: "The weather is cold today"))
}

@Test func partialFrameTimesOut() throws {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: [0, 0, 0, 8, 1])
    #expect(throws: OCRServiceError.timedOut) {
        try VisionPipe.read(VisionWorker.Reply.self, from: pipe.fileHandleForReading, timeout: .milliseconds(80))
    }
}

// Simulate a hung or crashing subprocess without Vision, a real screenshot or
// the caller's preferences. The fixture only emits pre-encoded test replies.
private func fixture(_ body: String, reply: VisionWorker.Reply) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    let program = dir.appendingPathComponent("helper")
    let payload = dir.appendingPathComponent("helper.reply")
    try Data().write(to: payload)
    let output = try FileHandle(forWritingTo: payload)
    try VisionPipe.write(reply, to: output)
    try output.close()
    try ("#!/bin/sh\necho run >> \"$0.runs\"\n" + body).write(to: program, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
    return program
}

@Test(arguments: ["exit 1", "exec /bin/sleep 5"])
func ocrWorkerRestartsOnceAfterFault(fault: String) async throws {
    let program = try fixture("""
        if [ ! -f "$0.once" ]; then
            touch "$0.once"
            \(fault)
        fi
        /bin/cat "$0.reply"
        """, reply: .lines([sampleLine]))
    defer { try? FileManager.default.removeItem(at: program.deletingLastPathComponent()) }
    let worker = VisionWorker(executable: program, idleDelay: .zero, timeout: .milliseconds(800))
    let result = try await worker.exchange(.recognize(program, startup: false))
    guard case .lines(let lines) = result else { Issue.record("Missing restarted result"); return }
    #expect(lines == [sampleLine])
    #expect(try String(contentsOf: program.appendingPathExtension("runs"), encoding: .utf8) == "run\nrun\n")
    #expect(await !worker.running)
}

@Test func ocrWorkerBoundsRepeatedStalls() async throws {
    let program = try fixture("exec /bin/sleep 5", reply: .failed)
    defer { try? FileManager.default.removeItem(at: program.deletingLastPathComponent()) }
    let worker = VisionWorker(executable: program, timeout: .milliseconds(800))
    await #expect(throws: OCRServiceError.timedOut) {
        try await worker.exchange(.recognize(program, startup: true))
    }
    #expect(try String(contentsOf: program.appendingPathExtension("runs"), encoding: .utf8) == "run\nrun\n")
    #expect(await !worker.running)
}

@Test func optionalLanguageTimeoutKeepsPrimaryReading() async throws {
    let program = try fixture("/bin/cat \"$0.reply\"\nexec /bin/sleep 5", reply: .provisional([sampleLine]))
    defer { try? FileManager.default.removeItem(at: program.deletingLastPathComponent()) }
    let worker = VisionWorker(executable: program, timeout: .seconds(1), recoveryTimeout: .milliseconds(150))
    let reply = try await worker.exchange(.recognize(program, startup: true))
    guard case .lines(let lines) = reply else { Issue.record("Lost primary reading"); return }
    #expect(lines == [sampleLine])
    #expect(await !worker.running)
}

@Test("Fresh OCR workers read Korean rows, mixed scripts and trailing words",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"] != nil &&
                   ProcessInfo.processInfo.environment["LUMA_VISION_TEST"] == "1"))
@MainActor func multilingualFirstRead() async throws {
    let executable = try #require(ProcessInfo.processInfo.environment["LUMA_VISION_WORKER"])
    let worker = VisionWorker(executable: URL(fileURLWithPath: executable))
    let cases = [
        ["오늘은 날씨가 정말 좋습니다", "안녕하세요", "화면에서 텍스트를 추출합니다"],
        ["今天的天气非常好", "The weather is nice today", "きょうはとてもいいてんきです", "오늘은 날씨가 정말 좋습니다"],
        ["中文 English 日本語 한국어", "Hello 世界 こんにちは 안녕하세요"]
    ]
    for (index, phrases) in cases.enumerated() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("OCR-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let (width, height, font, x, y, step) = index == 0 ? (1000, 320, 44, 35, 240, 90) : (1050, 380, 43, 40, 300, 85)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (row, text) in phrases.enumerated() {
            (text as NSString).draw(at: NSPoint(x: x, y: y - step * row),
                withAttributes: [.font: NSFont.systemFont(ofSize: CGFloat(font)), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        guard case .ready = try await worker.exchange(.prime) else { Issue.record("Prime failed"); return }
        for startup in [true, false] {
            guard case .lines(let lines) = try await worker.exchange(.recognize(url, startup: startup)) else {
                Issue.record("Worker failed"); return
            }
            #expect(lines.count == phrases.count)
            let sorted = lines.sorted { $0.normalizedBounds.midY > $1.normalizedBounds.midY }
            for (line, expected) in zip(sorted, phrases) {
                #expect(line.text.filter { !$0.isWhitespace } == expected.filter { !$0.isWhitespace })
            }
        }
        await worker.stop()
    }
}

@Test func missingRowScanIgnoresIconsRulesAndCoveredText() throws {
    let tile = try #require(VisionTile.layout(width: 400, height: 200).first)
    let ctx = try #require(CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8,
                                    bytesPerRow: 400, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
    ctx.setFillColor(CGColor.white)
    ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
    ctx.setFillColor(CGColor.black)
    ctx.fill(CGRect(x: 0, y: 80, width: 400, height: 2))
    for i in 0..<6 { ctx.fill(CGRect(x: 10 + i * 4, y: 10, width: 2, height: 24)) }
    let icon = try #require(ctx.makeImage())
    #expect(!OCRLanguageRecovery.needsRead(icon, tile: tile, lines: []))
    for i in 0..<18 { ctx.fill(CGRect(x: 45 + i * 8, y: 120, width: 4, height: 20)) }
    let text = try #require(ctx.makeImage())
    #expect(OCRLanguageRecovery.needsRead(text, tile: tile, lines: []))
    #expect(!OCRLanguageRecovery.needsRead(text, tile: tile, lines: [sampleLine]))
}

@Test func unusedStartupPrimerExpiresAndCanRestartForCapture() async throws {
    let program = try fixture("/bin/cat \"$0.reply\"\nexec /bin/sleep 5", reply: .ready)
    defer { try? FileManager.default.removeItem(at: program.deletingLastPathComponent()) }
    let worker = VisionWorker(executable: program, idleDelay: .milliseconds(100), primeDelay: .milliseconds(150))
    _ = try await worker.exchange(.prime)
    #expect(await worker.running)
    try await Task.sleep(for: .milliseconds(350))
    #expect(await !worker.running)
    await worker.prepareForCapture()
    #expect(await worker.running)
    try await Task.sleep(for: .milliseconds(300))
    #expect(await !worker.running)
}

@Test func coveredRowsKeepLowConfidenceLanguageRecovery() throws {
    let tile = try #require(VisionTile.layout(width: 80, height: 40).first)
    let ctx = try #require(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8,
                                    bytesPerRow: 80, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
    let image = try #require(ctx.makeImage())
    let box = CGRect(x: 0, y: 0, width: 1, height: 1)
    let strong = OCRLine(text: "中文", normalizedBounds: box, confidence: 1)
    let weak = OCRLine(text: "中文", normalizedBounds: box, confidence: 0.4)
    #expect(!OCRLanguageRecovery.needsRead(image, tile: tile, lines: [strong]))
    #expect(OCRLanguageRecovery.needsRead(image, tile: tile, lines: [strong, weak]))
}
