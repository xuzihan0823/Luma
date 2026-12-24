import ClipForgeCore
import Foundation
import Testing

private actor EventClient: TranslationHTTPClient {
    let events: [String]
    var requests: [URLRequest] = []
    var received = ""
    init(_ events: [String]) { self.events = events }

    func record(_ value: String) { received += value }

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(events.joined().utf8), response)
    }

    func stream(_ request: URLRequest, onLine: @escaping TranslationLineHandler) async throws -> (Data, HTTPURLResponse) {
        let (_, response) = try send(request)
        for event in events { try await onLine(event) }
        return (Data(), response)
    }
}

struct TranslationBatchTests {
    @Test func batchesKeepRowsAndAvoidSplittingGraphemes() throws {
        let input = "First\n\nSecond\n" + String(repeating: "测试👩🏽‍💻。", count: 900) + "\nlast"
        let chunks = TranslationBatch.split(input)
        #expect(chunks.map { $0.separator + $0.text }.joined() == input)
        #expect(chunks.allSatisfy { $0.text.count <= 1600 })
        #expect(chunks[0].pairs(for: "一\n\n二").map(\.row) == [0, 1])
        #expect(chunks[0].pairs(for: "合并").first?.row == nil)
        #expect(chunks[1].pairs(for: "example").first?.row == 2)
        #expect(chunks[2].pairs(for: "next").first?.row == 2)
        #expect(chunks.last?.pairs(for: "末尾").first?.row == 3)
        #expect(TranslationBatch.split("   \n ").isEmpty)
        #expect(TranslationBatch.split("first word second", limit: 12).map(\.text) == ["first word ", "second"])
        let many = TranslationBatch.split(Array(repeating: "row", count: 49).joined(separator: "\n"))
        #expect(many.count == 3)
        #expect(many.last?.pairs(for: "末行").first?.row == 48)
    }

    private let request = TranslationRequest(sourceText: "sample", targetLanguage: "zh-Hans")
    private func service(_ client: EventClient) -> OpenAICompatibleTranslationService {
        .init(configuration: .init(baseURL: "http://localhost:9000/v1", apiKey: "", model: "demo"), httpClient: client)
    }

    @Test func streamedContentAndTerminalEvents() async throws {
        let client = EventClient([
            ": ping", #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"测"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"试"},"finish_reason":"stop"}]}"#,
            #"data: {"choices":[]}"#, "data: [DONE]"
        ])
        let result = try await service(client).translate(request) { await client.record($0) }
        #expect(await client.received == "测试")
        #expect(result.translatedText == "测试")
        let body = try #require(await client.requests.first?.httpBody)
        let payload = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["stream"] as? Bool == true)
    }

    @Test func rejectsInterruptedFilteredAndTruncatedResponses() async {
        for end in ["", "data: invalid", #"data: {"error":{"message":"interrupted"}}"#,
                    #"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#,
                    #"data: {"choices":[{"delta":{},"finish_reason":"content_filter"}]}"#] {
            let client = EventClient([#"data: {"choices":[{"delta":{"content":"partial"}}]}"#, end])
            await #expect(throws: TranslationError.self) {
                try await service(client).translate(request) { _ in }
            }
        }
        let client = EventClient([#"{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}]}"#])
        await #expect(throws: TranslationError.self) { try await service(client).translate(request) }
    }
}
