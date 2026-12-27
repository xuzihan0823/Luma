import Foundation

/// The same normalized origin guards both credential lookup and HTTP redirects.
struct TranslationOrigin: Equatable {
    let identifier: String
    let isLoopback: Bool

    init(_ url: URL) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              var host = parts.encodedHost?.lowercased(), !host.isEmpty, !host.contains("%"),
              parts.user == nil, parts.password == nil,
              parts.rangeOfPort == nil || parts.port != nil,
              (1...65535).contains(parts.port ?? 443) else {
            throw TranslationError.invalidConfiguration(L10n.text("请填写有效的翻译服务地址，不要在地址中包含账号或密码。"))
        }
        if host.hasPrefix("[") {
            var address = in6_addr()
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard host.hasSuffix("]"), inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &address) == 1,
                  let normalized = inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) else {
                throw TranslationError.invalidConfiguration(L10n.text("翻译服务的 IPv6 地址无效。"))
            }
            host = "[\(String(cString: normalized))]"
        }
        var ipv4 = in_addr()
        let localIPv4 = host.hasPrefix("127.") && inet_pton(AF_INET, host, &ipv4) == 1
        isLoopback = host == "localhost" || localIPv4 || host == "[::1]"
        guard scheme == "https" || isLoopback else {
            throw TranslationError.invalidConfiguration(L10n.text("远程翻译服务必须使用 HTTPS。仅本机回环地址允许使用 HTTP。"))
        }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        identifier = "\(scheme)://\(host):\(port)"
    }
}

private final class TranslationRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url, let target = request.url,
              let origin = try? TranslationOrigin(original),
              (try? TranslationOrigin(target)) == origin else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

public typealias TranslationLineHandler = @Sendable (String) async throws -> Void

public protocol TranslationHTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func stream(_ request: URLRequest, onLine: @escaping TranslationLineHandler) async throws -> (Data, HTTPURLResponse)
}

public extension TranslationHTTPClient {
    func stream(_ request: URLRequest, onLine: @escaping TranslationLineHandler) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }
}

public struct URLSessionTranslationHTTPClient: TranslationHTTPClient {
    private let timeoutInterval: TimeInterval

    public init(timeoutInterval: TimeInterval = 30) {
        self.timeoutInterval = timeoutInterval
    }

    public func stream(
        _ request: URLRequest, onLine: @escaping TranslationLineHandler
    ) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: TranslationRedirectDelegate())
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.failed(L10n.text("收到无效的网络响应。"))
        }
        if (200..<300).contains(http.statusCode), http.mimeType == "text/event-stream" {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                try await onLine(line)
                if line.trimmingCharacters(in: .whitespaces) == "data: [DONE]" { break }
            }
            return (Data(), http)
        }
        // Some compatible servers ignore stream=true and return ordinary JSON.
        var body = Data()
        for try await byte in bytes { body.append(byte) }
        return (body, http)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var timedRequest = request
        if timedRequest.timeoutInterval <= 0 {
            timedRequest.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await URLSession.shared.data(for: timedRequest, delegate: TranslationRedirectDelegate())
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationError.failed(L10n.text("收到无效的网络响应。"))
        }
        return (data, httpResponse)
    }
}

// MARK: - OpenAI-Compatible Provider

public struct OpenAICompatibleTranslationService: TranslationService {
    public struct Configuration: Equatable, Sendable {
        public let baseURL: String
        public let apiKey: String
        public let model: String

        public init(baseURL: String, apiKey: String, model: String) {
            self.baseURL = baseURL
            self.apiKey = apiKey
            self.model = model
        }
    }

    private let configuration: Configuration
    private let httpClient: any TranslationHTTPClient

    public init(
        configuration: Configuration,
        httpClient: any TranslationHTTPClient = URLSessionTranslationHTTPClient()
    ) {
        self.configuration = configuration
        self.httpClient = httpClient
    }

    public func fetchModels() async throws -> [String] {
        let request = try authorizedRequest(resource: "/models")
        let (data, response) = try await performHTTP(request, via: httpClient)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.mapHTTPError(statusCode: response.statusCode, data: data)
        }
        struct ListResponse: Decodable {
            struct Model: Decodable { let id: String? }
            let data: [Model]
        }
        guard let list = try? JSONDecoder().decode(ListResponse.self, from: data) else {
            throw TranslationError.failed(L10n.text("无法解析模型列表，请检查接口地址或手动添加模型。"))
        }
        let ids = list.data.compactMap { $0.id?.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Set(ids.filter { !$0.isEmpty }).sorted()
    }

    private func authorizedRequest(resource: String) throws -> URLRequest {
        let (endpoint, origin) = try Self.resolveEndpoint(from: configuration.baseURL, resource: resource)
        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if apiKey.isEmpty && !origin.isLoopback {
            throw TranslationError.invalidConfiguration(L10n.text("请先在设置中填写 OpenAI 兼容接口的 API Key。"))
        }
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 30
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    public func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await chat(request, delta: nil)
    }

    public func translate(
        _ request: TranslationRequest, onDelta: @escaping TranslationDelta
    ) async throws -> TranslationResult {
        try await chat(request, delta: onDelta)
    }

    private func chat(_ request: TranslationRequest, delta: TranslationDelta?) async throws -> TranslationResult {
        guard request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw TranslationError.emptyInput
        }

        var urlRequest = try authorizedRequest(resource: "/chat/completions")
        let model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.isEmpty == false else {
            throw TranslationError.invalidConfiguration(L10n.text("请先在设置中填写模型名称（例如 gpt-4o-mini）。"))
        }

        let targetLang = TranslationLanguage.fromIdentifier(request.targetLanguage)
        let targetDescription = targetLang.map { "\($0.promptName) (\($0.rawValue))" } ?? request.targetLanguage
        let sourceDescription: String
        if let sourceLang = TranslationLanguage.fromIdentifier(request.sourceLanguage), sourceLang != .auto {
            sourceDescription = " from \(sourceLang.promptName) (\(sourceLang.rawValue))"
        } else {
            sourceDescription = ""
        }

        let systemPrompt = "You are a precise translation engine. Translate the user's text\(sourceDescription) into \(targetDescription). Keep one output line per input line in the same order. Preserve paragraph breaks, list structure, and inline code or symbols. Output ONLY the translated text without explanations, notes, or surrounding quotes."

        struct ChatMessage: Encodable {
            let role: String
            let content: String
        }
        struct ChatPayload: Encodable {
            let model: String
            let stream: Bool?
            let temperature: Double
            let messages: [ChatMessage]
        }

        let payload = ChatPayload(
            model: model,
            stream: delta == nil ? nil : true,
            temperature: 0.1,
            messages: [
                ChatMessage(role: "system", content: systemPrompt),
                ChatMessage(role: "user", content: request.sourceText)
            ]
        )

        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(payload)

        let data: Data
        let response: HTTPURLResponse
        if let delta {
            let events = ChatEvents()
            (data, response) = try await httpClient.stream(urlRequest) { line in
                if let text = try await events.consume(line) { await delta(text) }
            }
            try Task.checkCancellation()
            if (200..<300).contains(response.statusCode), data.isEmpty {
                let text = try await events.finish()
                return TranslationResult(translatedText: text, sourceLanguage: request.sourceLanguage,
                                         targetLanguage: request.targetLanguage)
            }
            if [400, 422].contains(response.statusCode),
               let message = extractErrorMessage(from: data)?.lowercased(), message.contains("stream"),
               message.contains("unsupported") || message.contains("not support") {
                return try await chat(request, delta: nil)
            }
        } else {
            (data, response) = try await performHTTP(urlRequest, via: httpClient)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.mapHTTPError(statusCode: response.statusCode, data: data)
        }

        struct ChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
                let finish_reason: String?
            }
            let choices: [Choice]
        }

        let decoded: ChatResponse
        do {
            decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        } catch {
            throw TranslationError.failed(L10n.text("无法解析 OpenAI 兼容接口返回的数据。"))
        }

        try checkFinishReason(decoded.choices.first?.finish_reason)
        guard let content = decoded.choices.first?.message.content?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              content.isEmpty == false else {
            throw TranslationError.failed(L10n.text("翻译接口返回了空内容。"))
        }

        return TranslationResult(
            translatedText: content,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage
        )
    }

    public static func resolveEndpointURL(from rawBaseURL: String) throws -> URL {
        try resolveEndpoint(from: rawBaseURL).url
    }

    // Separate model catalogs for different API paths on the same gateway.
    public static func modelListKey(for baseURL: String) throws -> String {
        let (url, origin) = try resolveEndpoint(from: baseURL)
        return origin.identifier + url.path(percentEncoded: true)
    }

    static func resolveEndpoint(
        from rawBaseURL: String, resource: String = "/chat/completions"
    ) throws -> (url: URL, origin: TranslationOrigin) {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            throw TranslationError.invalidConfiguration(L10n.text("请先在设置中填写 OpenAI 兼容接口的 Base URL。"))
        }

        guard var parts = URLComponents(string: trimmed), parts.fragment == nil else {
            throw TranslationError.invalidConfiguration(L10n.text("Base URL 格式无效。"))
        }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let chatPath = "/chat/completions"
        if path.hasSuffix(chatPath) { path.removeLast(chatPath.count) }
        parts.percentEncodedPath = path + resource
        guard let url = parts.url else {
            throw TranslationError.invalidConfiguration(L10n.text("Base URL 格式无效。"))
        }
        return (url, try TranslationOrigin(url))
    }

    private static func mapHTTPError(statusCode: Int, data: Data) -> TranslationError {
        if let message = extractErrorMessage(from: data) {
            return .failed(L10n.text("OpenAI 接口错误（HTTP \(statusCode)）：\(message)"))
        }
        if statusCode == 401 || statusCode == 403 {
            return .failed(L10n.text("OpenAI API Key 无效或无访问权限（HTTP \(statusCode)）。"))
        }
        return .failed(L10n.text("OpenAI 接口请求失败（HTTP \(statusCode)）。"))
    }
}

private func checkFinishReason(_ reason: String?) throws {
    guard let reason, !reason.isEmpty, reason.lowercased() != "stop" else { return }
    if ["length", "max_tokens"].contains(reason.lowercased()) {
        throw TranslationError.failed(L10n.text("模型输出达到长度限制，译文不完整。请缩短原文或更换模型。"))
    }
    throw TranslationError.failed(L10n.text("模型未正常完成翻译（\(reason)）。"))
}

private actor ChatEvents {
    struct Event: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [Choice]
    }

    var text = ""
    var completed = false

    func consume(_ line: String) throws -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if value == "[DONE]" { completed = true; return nil }
        let data = Data(value.utf8)
        guard let event = try? JSONDecoder().decode(Event.self, from: data) else {
            throw TranslationError.failed(extractErrorMessage(from: data) ?? L10n.text("无法解析流式翻译响应。"))
        }
        guard let choice = event.choices.first else { return nil }
        try checkFinishReason(choice.finish_reason)
        if choice.finish_reason?.lowercased() == "stop" { completed = true }
        guard let delta = choice.delta?.content, !delta.isEmpty else { return nil }
        text += delta
        return delta
    }

    func finish() throws -> String {
        guard completed else { throw TranslationError.failed(L10n.text("翻译连接中断，译文不完整。")) }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw TranslationError.failed(L10n.text("翻译接口返回了空内容。")) }
        return result
    }
}

// MARK: - DeepL Provider

public struct DeepLTranslationService: TranslationService {
    public struct Configuration: Equatable, Sendable {
        public let apiKey: String
        public let endpointMode: DeepLEndpointMode

        public init(apiKey: String, endpointMode: DeepLEndpointMode = .auto) {
            self.apiKey = apiKey
            self.endpointMode = endpointMode
        }
    }

    private let configuration: Configuration
    private let httpClient: any TranslationHTTPClient

    public init(
        configuration: Configuration,
        httpClient: any TranslationHTTPClient = URLSessionTranslationHTTPClient()
    ) {
        self.configuration = configuration
        self.httpClient = httpClient
    }

    public func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        guard request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw TranslationError.emptyInput
        }

        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard apiKey.isEmpty == false else {
            throw TranslationError.invalidConfiguration(L10n.text("请先在设置中填写 DeepL API Key。"))
        }

        let endpoint = Self.resolveEndpointURL(apiKey: apiKey, mode: configuration.endpointMode)
        let targetCode = TranslationLanguage.fromIdentifier(request.targetLanguage)?.deepLTargetCode
            ?? request.targetLanguage.uppercased()
        let sourceCode = TranslationLanguage.fromIdentifier(request.sourceLanguage)?.deepLSourceCode

        struct DeepLPayload: Encodable {
            let text: [String]
            let target_lang: String
            let source_lang: String?
        }

        let payload = DeepLPayload(
            text: [request.sourceText],
            target_lang: targetCode,
            source_lang: sourceCode
        )

        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await performHTTP(urlRequest, via: httpClient)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.mapHTTPError(statusCode: response.statusCode, data: data)
        }

        struct DeepLResponse: Decodable {
            struct Item: Decodable {
                let detected_source_language: String?
                let text: String
            }
            let translations: [Item]
        }

        let decoded: DeepLResponse
        do {
            decoded = try JSONDecoder().decode(DeepLResponse.self, from: data)
        } catch {
            throw TranslationError.failed(L10n.text("无法解析 DeepL 返回的数据。"))
        }

        guard let item = decoded.translations.first else {
            throw TranslationError.failed(L10n.text("DeepL 返回了空的翻译结果。"))
        }

        return TranslationResult(
            translatedText: item.text,
            sourceLanguage: item.detected_source_language ?? request.sourceLanguage,
            targetLanguage: request.targetLanguage
        )
    }

    public static func resolveEndpointURL(apiKey: String, mode: DeepLEndpointMode) -> URL {
        let useFree: Bool
        switch mode {
        case .auto:
            useFree = apiKey.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(":fx")
        case .free:
            useFree = true
        case .pro:
            useFree = false
        }
        let urlString = useFree
            ? "https://api-free.deepl.com/v2/translate"
            : "https://api.deepl.com/v2/translate"
        return URL(string: urlString)!
    }

    private static func mapHTTPError(statusCode: Int, data: Data) -> TranslationError {
        if statusCode == 403 {
            return .failed(L10n.text("DeepL API Key 无效，或 Free / Pro 接口模式不匹配。"))
        }
        if statusCode == 456 {
            return .failed(L10n.text("DeepL 翻译配额已用尽。"))
        }
        if let message = extractErrorMessage(from: data) {
            return .failed(L10n.text("DeepL 接口错误（HTTP \(statusCode)）：\(message)"))
        }
        return .failed(L10n.text("DeepL 请求失败（HTTP \(statusCode)）。"))
    }
}

// MARK: - Google Cloud Translation v2 Provider

public struct GoogleTranslationService: TranslationService {
    public struct Configuration: Equatable, Sendable {
        public let apiKey: String

        public init(apiKey: String) {
            self.apiKey = apiKey
        }
    }

    private let configuration: Configuration
    private let httpClient: any TranslationHTTPClient

    public init(
        configuration: Configuration,
        httpClient: any TranslationHTTPClient = URLSessionTranslationHTTPClient()
    ) {
        self.configuration = configuration
        self.httpClient = httpClient
    }

    public func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        guard request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw TranslationError.emptyInput
        }

        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard apiKey.isEmpty == false else {
            throw TranslationError.invalidConfiguration(L10n.text("请先在设置中填写 Google Translate API Key。"))
        }

        let targetCode = TranslationLanguage.fromIdentifier(request.targetLanguage)?.googleCode
            ?? request.targetLanguage
        let sourceCode = TranslationLanguage.fromIdentifier(request.sourceLanguage)?.googleCode

        struct GooglePayload: Encodable {
            let q: String
            let target: String
            let source: String?
            let format: String
        }

        let payload = GooglePayload(
            q: request.sourceText,
            target: targetCode,
            source: sourceCode,
            format: "text"
        )

        let endpoint = URL(string: "https://translation.googleapis.com/language/translate/v2")!
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        urlRequest.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await performHTTP(urlRequest, via: httpClient)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.mapHTTPError(statusCode: response.statusCode, data: data)
        }

        struct GoogleResponse: Decodable {
            struct Payload: Decodable {
                struct Item: Decodable {
                    let translatedText: String
                    let detectedSourceLanguage: String?
                }
                let translations: [Item]
            }
            let data: Payload
        }

        let decoded: GoogleResponse
        do {
            decoded = try JSONDecoder().decode(GoogleResponse.self, from: data)
        } catch {
            throw TranslationError.failed(L10n.text("无法解析 Google Translate 返回的数据。"))
        }

        guard let item = decoded.data.translations.first else {
            throw TranslationError.failed(L10n.text("Google Translate 返回了空的翻译结果。"))
        }

        return TranslationResult(
            translatedText: item.translatedText,
            sourceLanguage: item.detectedSourceLanguage ?? request.sourceLanguage,
            targetLanguage: request.targetLanguage
        )
    }

    private static func mapHTTPError(statusCode: Int, data: Data) -> TranslationError {
        if let message = extractErrorMessage(from: data) {
            return .failed(L10n.text("Google Translate 错误（HTTP \(statusCode)）：\(message)"))
        }
        if statusCode == 400 || statusCode == 403 {
            return .failed(L10n.text("Google Translate API Key 无效或未启用 Cloud Translation API（HTTP \(statusCode)）。"))
        }
        return .failed(L10n.text("Google Translate 请求失败（HTTP \(statusCode)）。"))
    }
}

// MARK: - Shared HTTP Helpers

private func performHTTP(
    _ request: URLRequest,
    via client: any TranslationHTTPClient
) async throws -> (Data, HTTPURLResponse) {
    do {
        return try await client.send(request)
    } catch let error as TranslationError {
        throw error
    } catch is CancellationError {
        throw TranslationError.cancelled
    } catch let urlError as URLError where urlError.code == .cancelled {
        throw TranslationError.cancelled
    } catch {
        throw TranslationError.failed(L10n.text("网络请求失败：\(error.localizedDescription)"))
    }
}

private func extractErrorMessage(from data: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    if let errorDict = object["error"] as? [String: Any],
       let message = errorDict["message"] as? String,
       message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
        return message.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let message = object["message"] as? String,
       message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
        return message.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
}
