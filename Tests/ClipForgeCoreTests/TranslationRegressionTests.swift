import ClipForgeCore
import Foundation
import Testing

struct TranslationRegressionTests {
    @Test func credentialsAreBoundToNormalizedOrigins() throws {
        func account(_ url: String) throws -> TranslationKeyAccount? {
            try TranslationKeyAccount(settings: .init(provider: .openAICompatible, openAIBaseURL: url))
        }
        let original = try #require(try account("https://api.example.org/v1"))
        #expect(original.name != "apiKey.openAICompatible")
        #expect(try account(" HTTPS://API.EXAMPLE.ORG:443/v1/chat/completions/ ") == original)
        #expect(try account("https://api.example.org/other/path") == original)
        #expect(try account("https://api.example.org:8443/v1") != original)
        #expect(try account("https://api.example.org.example.net/v1") != original)
        #expect(try account("http://localhost:9000") != account("https://localhost:9000"))
        #expect(try account("https://[2001:db8::1]") == account("https://[2001:db8:0:0:0:0:0:1]:443/v1"))
        #expect(try TranslationKeyAccount(settings: .init(provider: .deepL))?.name == "apiKey.deepL")
        #expect(try TranslationKeyAccount(settings: .init(provider: .googleTranslate))?.name == "apiKey.googleTranslate")
        #expect(try TranslationKeyAccount(settings: .defaults) == nil)
    }

    @Test(arguments: ["localhost", "127.0.0.1", "127.0.0.2", "[::1]", "[0:0:0:0:0:0:0:1]"])
    func allowsLoopbackHTTP(host: String) throws {
        let base = "http://\(host):11434/v1/"
        let url = try OpenAICompatibleTranslationService.resolveEndpointURL(from: base)
        #expect(url.absoluteString == base + "chat/completions")
    }

    @Test(arguments: [
        "http://api.example.org/v1", "http://localhost.example.org", "http://127.0.0.1.example.org",
        "http://localhost@remote.example", "https://user:pass@remote.example", "http://192.168.0.8",
        "http://[::2]", "http://[127.0.0.1]", "https://example.org:65536", "https://example.org:0", "file:///tmp", ""
    ])
    func rejectsInvalidOriginsBeforeCommittingKeys(url: String) throws {
        let suite = "Luma.InvalidEndpoint.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TranslationSettings(provider: .openAICompatible, openAIBaseURL: url)
        #expect(throws: TranslationError.self) {
            try settings.save(to: defaults) { Issue.record("Unexpected credential write") }
        }
        #expect(defaults.data(forKey: TranslationSettings.userDefaultsKey) == nil)
    }
}

private actor ModelListClient: TranslationHTTPClient {
    let json: String
    let status: Int
    private(set) var requests: [URLRequest] = []

    init(_ json: String, status: Int = 200) {
        self.json = json
        self.status = status
    }

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

extension TranslationRegressionTests {
    @Test func modelDiscoveryUsesValidatedEndpointWithoutChatPayload() async throws {
        let client = ModelListClient(#"{"data":[{"id":"provider/b"},{"id":" a "},{"id":"a"},{},{"id":" "}]}"#)
        let base = "https://gateway.example/team/v1/chat/completions/?version=1"
        let service = OpenAICompatibleTranslationService(
            configuration: .init(baseURL: base, apiKey: " example ", model: ""), httpClient: client
        )
        #expect(try await service.fetchModels() == ["a", "provider/b"])
        let request = try #require(await client.requests.first)
        #expect(request.url?.absoluteString == "https://gateway.example/team/v1/models?version=1")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example")
        let key = try OpenAICompatibleTranslationService.modelListKey(for: base)
        #expect(try OpenAICompatibleTranslationService.modelListKey(for: "HTTPS://GATEWAY.example:443/team/v1/") == key)
        #expect(try OpenAICompatibleTranslationService.modelListKey(for: "https://gateway.example/other/v1") != key)
    }

    @Test func discoveryRejectsUnsafeOrMissingCredentialsAndReportsBadResponses() async throws {
        let client = ModelListClient(#"{"data":[]}"#)
        for (url, key) in [("https://gateway.example", ""), ("http://gateway.example", "example")] {
            let service = OpenAICompatibleTranslationService(
                configuration: .init(baseURL: url, apiKey: key, model: ""), httpClient: client
            )
            await #expect(throws: TranslationError.self) { try await service.fetchModels() }
        }
        #expect(await client.requests.isEmpty)
        let config = OpenAICompatibleTranslationService.Configuration(baseURL: "http://[::1]:11434/v1/", apiKey: "", model: "")
        #expect(try await OpenAICompatibleTranslationService(configuration: config, httpClient: client).fetchModels().isEmpty)
        let request = try #require(await client.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        for invalid in [ModelListClient("{}", status: 401), ModelListClient("invalid")] {
            await #expect(throws: TranslationError.self) {
                try await OpenAICompatibleTranslationService(configuration: config, httpClient: invalid).fetchModels()
            }
        }
    }
}

extension TranslationRegressionTests {
    @Test func modelListsRoundTripWithoutBreakingOlderSettings() throws {
        let suite = "Luma.ModelList.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = TranslationSettings(provider: .openAICompatible, openAIModel: "legacy")
        #expect(settings.save(to: defaults))
        settings = TranslationSettings.load(from: defaults)
        #expect(settings.modelLists == nil)
        #expect(settings.openAIModel == "legacy")
        var models = OpenAIModelList()
        for id in ["legacy", " second ", "second", "  "] { models.add(id) }
        #expect(models.ids == ["legacy", "second"])
        models.select("second")
        models.select("missing")
        #expect(models.selected == "second")
        settings.modelLists = ["example": models]
        settings.openAIModel = models.selected
        #expect(settings.save(to: defaults))
        #expect(TranslationSettings.load(from: defaults) == settings)
        models.remove("second")
        #expect(models.selected == "legacy")
        models.remove("legacy")
        #expect(models.selected.isEmpty)
        settings.openAIModel = models.selected
        #expect(!settings.save(to: defaults))
        #expect(TranslationSettings.load(from: defaults).openAIModel == "second")
    }
}
