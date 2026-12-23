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
