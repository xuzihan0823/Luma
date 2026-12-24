import ClipForgeCore
import Foundation
import Testing
@testable import ClipForgeApp

@Test func targetedRereadRetainsUnrelatedEmailAndDigits() {
    let text = "Report ìJ#ì2* from 287 user287@example.com"
    let alt = "Report 订单记录 from 287 user28@example.com"
    #expect(OCRReading.repairHan(text, alternative: alt) == "Report 订单记录 from 287 user287@example.com")
    #expect(OCRReading.repairHan("Report iJ #ì2& from 287", alternative: alt) == "Report 订单记录 from 287")
    #expect(OCRReading.repairHan(text, alternative: "Other 数据 from 123") == text)
    #expect(OCRReading.repairHan("Crème brûlée", alternative: "焦糖布丁") == "Crème brûlée")
    #expect(OCRReading.technical("release zip", alternative: "release.zip", code: false, urlContinuation: true) == "release.zip")
    #expect(OCRReading.technical("release zip", alternative: "release.zip", code: false, urlContinuation: false) == "release zip")
    #expect(OCRReading.technical("邮箱 12dev@example.com", alternative: "Other 12 dev@example.com",
                                 code: false, urlContinuation: false) == "邮箱 12 dev@example.com")
}

@Test func partialWordsAcrossHorizontalTilesAreJoined() {
    func line(_ text: String, x: Double, width: Double, y: Double = 0.4) -> OCRLine {
        OCRLine(text: text, normalizedBounds: CGRect(x: x, y: y, width: width, height: 0.05), confidence: 1)
    }
    var result = OCRLineCollector()
    result.append([line("Alpha bravo charlie delta ech?", x: 0, width: 0.3)], horizontal: true)
    result.append([line("vo charlie delta echo foxtrot golf", x: 0.09, width: 0.34)], horizontal: true)
    result.append([line("o foxtrot golf hotel", x: 0.29, width: 0.20),
                   line("separate line", x: 0.3, width: 0.25, y: 0.5)], horizontal: true)
    #expect(result.lines.map(\.text) == ["Alpha bravo charlie delta echo foxtrot golf hotel", "separate line"])
    #expect(abs((result.lines.first?.normalizedBounds.maxX ?? 0) - 0.49) < 0.001)
}

@Test func verticalDuplicatePrefersUnclippedLine() {
    var result = OCRLineCollector()
    let small = OCRLine(text: "clipped longer", normalizedBounds: CGRect(x: 0, y: 0.5, width: 0.8, height: 0.02), confidence: 1)
    let full = OCRLine(text: "correct", normalizedBounds: CGRect(x: 0, y: 0.49, width: 0.8, height: 0.04), confidence: 0.8)
    result.append([small], horizontal: false)
    result.append([full], horizontal: false)
    #expect(result.lines == [full])
}

@Test func primaryOCRSurvivesLanguageRepair() {
    let line = OCRLine(text: "订单记录", normalizedBounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       confidence: 0.7, originalText: "ìJ#ì2*")
    let output = OCRTextLayout.prepare([line])
    #expect(output.original == "ìJ#ì2*")
    #expect(output.smart == "订单记录")
    #expect(!OCRReading.suspicious("The C# programming language"))
}

@Test func stitchedLineRetainsFirstReadingBeforeRepair() throws {
    let left = OCRLine(text: "订单记录 bravo charlie delta ech?", normalizedBounds: CGRect(x: 0, y: 0, width: 0.3, height: 0.05),
                       confidence: 1, originalText: "ìJ#ì2* bravo charlie delta ech?")
    let right = OCRLine(text: "vo charlie delta echo foxtrot golf", normalizedBounds: CGRect(x: 0.09, y: 0, width: 0.34, height: 0.05),
                        confidence: 1)
    let joined = try #require(OCRLineCollector.stitch(left, right))
    #expect(joined.originalText == "ìJ#ì2* bravo charlie delta echo foxtrot golf")
    #expect(joined.text == "订单记录 bravo charlie delta echo foxtrot golf")
}

@Test func startupEnglishRereadRequiresMatchingProse() {
    #expect(OCRReading.preferFastLatin("The morning lignt falls.", alternative: "The morning light falls."))
    for (primary, other) in [
        ("Network timeout after 30 seconds.", "Netsvork timeout after 30 seconds."),
        ("Pay 123 dollars", "Pay 124 dollars"),
        ("Send mail to dev@example.org", "Send mail to dex@example.org"),
        ("Open https://example.org today", "Open https://example.com today"),
        ("Check this file", "Check this pile!"),
        ("Luma 文字识别 2026", "Luma 文字识别 2025"),
        ("Read this file", "Read that book")
    ] {
        #expect(!OCRReading.preferFastLatin(primary, alternative: other))
    }
}
