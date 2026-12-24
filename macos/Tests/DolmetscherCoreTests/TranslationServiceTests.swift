import Foundation
import Testing
@testable import DolmetscherCore

final class TranslationServiceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        GoogleFastTranslationProvider.resetCooldown()
    }

    override func tearDown() {
        GoogleFastTranslationProvider.resetCooldown()
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func header(_ name: String, in request: MockRequest) -> String? {
        request.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func testMyMemorySuccessAndHTMLDecoding() async throws {
        let credentials = InMemoryCredentialStore()
        let session = makeMockSession()
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.url.host, "api.mymemory.translated.net")
            XCTAssertEqual(request.url.path, "/get")
            let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first(where: { $0.name == "q" })?.value, "Hallo Welt")
            XCTAssertEqual(items.first(where: { $0.name == "langpair" })?.value, "de|tr")
            XCTAssertEqual(items.first(where: { $0.name == "de" })?.value, "user@example.com")
            return (200, [:], Data(#"{"responseData":{"translatedText":"Merhaba &amp; selam"}}"#.utf8))
        }
        let factory = TranslationProviderFactory(session: session, credentials: credentials)
        let provider = MyMemoryTranslationProvider(session: session, email: "user@example.com")
        let result = try await provider.translateGermanToTurkish("Hallo Welt")
        XCTAssertEqual(result, "Merhaba & selam")
        XCTAssertEqual(factory.cache.get(kind: .myMemory, sourceLang: "de", targetLang: "tr", text: "Hallo Welt"), nil)
    }

    func testGoogleFastParsesNestedArrayResponse() async throws {
        let session = makeMockSession()
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.url.host, "translate.googleapis.com")
            XCTAssertEqual(request.url.path, "/translate_a/t")
            let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first(where: { $0.name == "client" })?.value, "dict-chrome-ex")
            XCTAssertEqual(items.first(where: { $0.name == "sl" })?.value, "de")
            XCTAssertEqual(items.first(where: { $0.name == "tl" })?.value, "tr")
            XCTAssertEqual(items.first(where: { $0.name == "q" })?.value, "Hallo Welt")
            return (200, [:], Data(#"[["Merhaba &quot;Welt&quot;", "de"]]"#.utf8))
        }
        let credentials = InMemoryCredentialStore()
        let factory = TranslationProviderFactory(session: session, credentials: credentials)
        var settings = translationSettings(provider: .googleFast)
        settings.myMemoryEmail = "user@example.com"
        let provider = factory.create(settings)
        let result = try await provider.translateGermanToTurkish("Hallo Welt")
        XCTAssertEqual(result, #"Merhaba "Welt""#)
    }

    func testGoogleFastFallsBackToMyMemoryOnFailure() async throws {
        let session = makeMockSession()
        MockURLProtocol.setHandler { request in
            if request.url.host == "translate.googleapis.com" {
                return (500, [:], Data("google down".utf8))
            }
            XCTAssertEqual(request.url.host, "api.mymemory.translated.net")
            return (200, [:], Data(#"{"responseData":{"translatedText":"Merhaba"}}"#.utf8))
        }
        let credentials = InMemoryCredentialStore()
        let factory = TranslationProviderFactory(session: session, credentials: credentials)
        let provider = factory.create(translationSettings(provider: .googleFast))
        let result = try await provider.translateGermanToTurkish("Hallo")
        XCTAssertEqual(result, "Merhaba")
        XCTAssertEqual(MockURLProtocol.requests.count, 2)
    }

    func testGoogleFast429CooldownFallsBackDirectlyNextTime() async throws {
        let session = makeMockSession()
        MockURLProtocol.setHandler { request in
            if request.url.host == "translate.googleapis.com" {
                return (429, [:], Data("rate limited".utf8))
            }
            return (200, [:], Data(#"{"responseData":{"translatedText":"Merhaba"}}"#.utf8))
        }
        let factory = TranslationProviderFactory(session: session, credentials: InMemoryCredentialStore())
        let provider = factory.create(translationSettings(provider: .googleFast))
        _ = try await provider.translateGermanToTurkish("eins")
        _ = try await provider.translateGermanToTurkish("zwei")
        let hosts = MockURLProtocol.requests.map { $0.url.host }
        XCTAssertEqual(hosts, ["translate.googleapis.com", "api.mymemory.translated.net", "api.mymemory.translated.net"])
    }

    func testGoogleCloudTranslationRequestAndMissingKey() async throws {
        let session = makeMockSession()
        let credentials = InMemoryCredentialStore()
        let factory = TranslationProviderFactory(session: session, credentials: credentials)
        let provider = factory.create(translationSettings(provider: .googleCloud))

        do {
            _ = try await provider.translateGermanToTurkish("Hallo")
            XCTFail("expected missing key error")
        } catch let error as TranslationError {
            XCTAssertEqual(error, .missingAPIKey("Google Cloud Translation"))
            XCTAssertTrue(error.localizedDescription.contains("macOS Keychain"))
        }
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)

        try credentials.write(.googleTranslate, secret: "gcp-test-key")
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.host, "translation.googleapis.com")
            let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first(where: { $0.name == "key" })?.value, "gcp-test-key")
            XCTAssertEqual(self.header("Content-Type", in: request), "application/json")
            let body = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any]
            XCTAssertEqual(body?["q"] as? String, "Hallo")
            XCTAssertEqual(body?["source"] as? String, "de")
            XCTAssertEqual(body?["target"] as? String, "tr")
            XCTAssertEqual(body?["format"] as? String, "text")
            return (200, [:], Data(#"{"data":{"translations":[{"translatedText":"Merhaba &quot;dünya&quot;"}]}}"#.utf8))
        }
        let result = try await provider.translateGermanToTurkish("Hallo")
        XCTAssertEqual(result, #"Merhaba "dünya""#)
        XCTAssertEqual(MockURLProtocol.requests.count, 1)
    }

    func testDeepLFreeAndProEndpointsWithAuthHeader() async throws {
        let session = makeMockSession()
        let credentials = InMemoryCredentialStore()
        let factory = TranslationProviderFactory(session: session, credentials: credentials)
        let provider = factory.create(translationSettings(provider: .deepL))

        try credentials.write(.deepL, secret: "abc:fx")
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.host, "api-free.deepl.com")
            XCTAssertEqual(request.url.path, "/v2/translate")
            XCTAssertEqual(self.header("Authorization", in: request), "DeepL-Auth-Key abc:fx")
            let body = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any]
            XCTAssertEqual(body?["text"] as? [String], ["Hallo"])
            XCTAssertEqual(body?["source_lang"] as? String, "DE")
            XCTAssertEqual(body?["target_lang"] as? String, "TR")
            return (200, [:], Data(#"{"translations":[{"text":"Merhaba"}]}"#.utf8))
        }
        let translated = try await provider.translateGermanToTurkish("Hallo")
        XCTAssertEqual(translated, "Merhaba")

        try credentials.write(.deepL, secret: "pro-key")
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.url.host, "api.deepl.com")
            XCTAssertEqual(self.header("Authorization", in: request), "DeepL-Auth-Key pro-key")
            return (200, [:], Data(#"{"translations":[{"text":"Merhaba pro"}]}"#.utf8))
        }
        let translatedPro = try await provider.translateGermanToTurkish("Hallo")
        XCTAssertEqual(translatedPro, "Merhaba pro")

        MockURLProtocol.setHandler { request in
            let body = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any]
            XCTAssertEqual(body?["source_lang"] as? String, "DE")
            XCTAssertEqual(body?["target_lang"] as? String, "EN-US")
            return (200, [:], Data(#"{"translations":[{"text":"Hello"}]}"#.utf8))
        }
        let translatedEnglish = try await provider.translate("Hallo", sourceLang: "de", targetLang: "en")
        XCTAssertEqual(translatedEnglish, "Hello")
    }

    func testDeepLMissingKey() async throws {
        let factory = TranslationProviderFactory(session: makeMockSession(), credentials: InMemoryCredentialStore())
        let provider = factory.create(translationSettings(provider: .deepL))
        do {
            _ = try await provider.translateGermanToTurkish("Hallo")
            XCTFail("expected missing key")
        } catch let error as TranslationError {
            XCTAssertEqual(error, .missingAPIKey("DeepL"))
            XCTAssertTrue(error.localizedDescription.contains("macOS Keychain"))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testOpenAIRequestAndResponse() async throws {
        let session = makeMockSession()
        let credentials = InMemoryCredentialStore()
        try credentials.write(.openAI, secret: "sk-test")
        let factory = TranslationProviderFactory(session: session, credentials: credentials)
        let provider = factory.create(translationSettings(provider: .openAI, openAiModel: "gpt-custom"))
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.host, "api.openai.com")
            XCTAssertEqual(request.url.path, "/v1/chat/completions")
            XCTAssertEqual(self.header("Authorization", in: request), "Bearer sk-test")
            let body = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any]
            XCTAssertEqual(body?["model"] as? String, "gpt-custom")
            XCTAssertEqual(body?["max_tokens"] as? Int, 256)
            let messages = body?["messages"] as? [[String: String]]
            XCTAssertEqual(messages?.count, 2)
            XCTAssertEqual(messages?.first?["role"], "system")
            XCTAssertTrue(messages?.first?["content"]?.contains("German") ?? false)
            XCTAssertTrue(messages?.first?["content"]?.contains("Turkish") ?? false)
            XCTAssertEqual(messages?.last?["content"], "Hallo")
            return (200, [:], Data(#"{"choices":[{"message":{"content":"Merhaba"}}]}"#.utf8))
        }
        let translated = try await provider.translateGermanToTurkish("Hallo")
        XCTAssertEqual(translated, "Merhaba")
        XCTAssertEqual(provider.displayName, "OpenAI (gpt-custom)")
        XCTAssertEqual(OpenAiTranslationProvider.buildSystemPrompt(sourceLang: "tr", targetLang: "de").contains("Turkish-to-German"), true)
    }

    func testProviderFactoryCacheAndClear() async throws {
        let factory = TranslationProviderFactory(session: makeMockSession(), credentials: InMemoryCredentialStore())
        XCTAssertNil(factory.cached(kind: .myMemory, sourceLang: "de", targetLang: "tr", text: "Hallo"))
        factory.putCached(kind: .myMemory, sourceLang: "de", targetLang: "tr", text: "Hallo", translated: "Merhaba")
        XCTAssertEqual(factory.cached(kind: .myMemory, sourceLang: "de", targetLang: "tr", text: " Hallo "), "Merhaba")
        factory.clearSessionCache()
        XCTAssertNil(factory.cached(kind: .myMemory, sourceLang: "de", targetLang: "tr", text: "Hallo"))
    }

    func testHTMLDecoderHandlesNamedDecimalAndHexEntities() async throws {
        XCTAssertEqual(HTMLEntityDecoder.decode("a &amp; b &lt; c &gt; d &quot;e&quot; &#39;f&#39;"), "a & b < c > d \"e\" 'f'")
        XCTAssertEqual(HTMLEntityDecoder.decode("&#65;&#x42;"), "AB")
        XCTAssertEqual(HTMLEntityDecoder.decode("&amp;quot;"), "&quot;")
        XCTAssertEqual(HTMLEntityDecoder.decode("plain text"), "plain text")
    }
}
