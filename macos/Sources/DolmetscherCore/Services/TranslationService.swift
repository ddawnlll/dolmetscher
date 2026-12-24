import Foundation

public protocol TranslationProvider {
    var displayName: String { get }
    func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String
}

public extension TranslationProvider {
    func translateGermanToTurkish(_ germanText: String) async throws -> String {
        try await translate(germanText, sourceLang: "de", targetLang: "tr")
    }
}

public enum TranslationError: Error, LocalizedError, Equatable {
    case missingAPIKey(String)
    case invalidResponse(String)
    case httpStatus(provider: String, status: Int, body: String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "\(provider) API key is not set in macOS Keychain."
        case .invalidResponse(let provider):
            return "Unexpected \(provider) translation response."
        case .httpStatus(let provider, let status, let body):
            let suffix = body.isEmpty ? "" : ": \(body)"
            return "\(provider) HTTP \(status)\(suffix)"
        }
    }
}

public enum HTMLEntityDecoder {
    public static func decode(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var result = decodeNumericEntities(input)
        let namedBeforeAmp: [(String, String)] = [
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&nbsp;", " ")
        ]
        for (entity, replacement) in namedBeforeAmp {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        result = result.replacingOccurrences(of: "&amp;", with: "&")
        return result
    }

    private static func decodeNumericEntities(_ input: String) -> String {
        var output = ""
        let chars = Array(input)
        var i = 0
        while i < chars.count {
            if chars[i] == "&", i + 2 < chars.count, chars[i + 1] == "#" {
                var j = i + 2
                var radix = 10
                if j < chars.count, chars[j] == "x" || chars[j] == "X" {
                    radix = 16
                    j += 1
                }
                var digits = ""
                while j < chars.count {
                    let c = chars[j]
                    let isDigit = c.isNumber || (radix == 16 && c.isHexDigit)
                    if !isDigit { break }
                    digits.append(c)
                    j += 1
                }
                if !digits.isEmpty, j < chars.count, chars[j] == ";",
                   let code = UInt32(digits, radix: radix), let scalar = UnicodeScalar(code) {
                    output.append(Character(scalar))
                    i = j + 1
                    continue
                }
            }
            output.append(chars[i])
            i += 1
        }
        return output
    }
}

public final class TranslationCache {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private let maxEntries: Int

    public init(maxEntries: Int = 160) {
        self.maxEntries = maxEntries
    }

    private func key(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String) -> String {
        "\(kind.rawValue):\(sourceLang):\(targetLang):\(text.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    public func get(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key(kind: kind, sourceLang: sourceLang, targetLang: targetLang, text: text)]
    }

    public func put(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String, translated: String) {
        lock.lock()
        defer { lock.unlock() }
        if storage.count > maxEntries { storage.removeAll(keepingCapacity: false) }
        storage[key(kind: kind, sourceLang: sourceLang, targetLang: targetLang, text: text)] = translated
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll(keepingCapacity: false)
    }
}

public enum TranslationHTTP {
    public static func makeSession(timeout: TimeInterval = 6.0) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 4.0
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"
        ]
        return URLSession(configuration: configuration)
    }

    static func googleLanguageCode(_ code: String) -> String {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "zh" { return "zh-CN" }
        return lower
    }

    static func validateResponse(provider: String, data: Data, response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.invalidResponse(provider)
        }
        guard (200..<300).contains(http.statusCode) else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            let body = raw.count > 300 ? String(raw.prefix(300)) : raw
            throw TranslationError.httpStatus(provider: provider, status: http.statusCode, body: body)
        }
    }
}

public protocol TranslationProviding: AnyObject {
    func create(_ settings: AppSettings) -> TranslationProvider
    func cached(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String) -> String?
    func putCached(kind: TranslationProviderKind, sourceLang: String, targetLang: String, text: String, translated: String)
    func clearSessionCache()
    func warmUp(_ kind: TranslationProviderKind) async
}

public extension TranslationProviding {
    func cached(kind: TranslationProviderKind, text: String) -> String? {
        cached(kind: kind, sourceLang: "de", targetLang: "tr", text: text)
    }

    func putCached(kind: TranslationProviderKind, text: String, translated: String) {
        putCached(kind: kind, sourceLang: "de", targetLang: "tr", text: text, translated: translated)
    }
}

public final class TranslationProviderFactory: TranslationProviding {
    private let session: URLSession
    private let credentials: CredentialStore
    public let cache: TranslationCache

    public init(
        session: URLSession = TranslationHTTP.makeSession(),
        credentials: CredentialStore = KeychainCredentialStore(),
        cache: TranslationCache = TranslationCache()
    ) {
        self.session = session
        self.credentials = credentials
        self.cache = cache
    }

    public func create(_ settings: AppSettings) -> TranslationProvider {
        switch settings.translationProvider {
        case .googleFast:
            return GoogleFastTranslationProvider(
                session: session,
                fallback: MyMemoryTranslationProvider(session: session, email: settings.myMemoryEmail)
            )
        case .myMemory:
            return MyMemoryTranslationProvider(session: session, email: settings.myMemoryEmail)
        case .googleCloud:
            return GoogleCloudTranslationProvider(session: session, credentials: credentials)
        case .deepL:
            return DeepLTranslationProvider(session: session, credentials: credentials)
        case .openAI:
            return OpenAiTranslationProvider(session: session, credentials: credentials, model: settings.openAiModel)
        }
    }

    public func cached(kind: TranslationProviderKind, sourceLang: String = "de", targetLang: String = "tr", text: String) -> String? {
        cache.get(kind: kind, sourceLang: sourceLang, targetLang: targetLang, text: text)
    }

    public func putCached(kind: TranslationProviderKind, sourceLang: String = "de", targetLang: String = "tr", text: String, translated: String) {
        cache.put(kind: kind, sourceLang: sourceLang, targetLang: targetLang, text: text, translated: translated)
    }

    public func clearSessionCache() {
        cache.clear()
    }

    public func warmUp(_ kind: TranslationProviderKind) async {
        await warmUp(kind, timeout: 3.0)
    }

    public func warmUp(_ kind: TranslationProviderKind, timeout: TimeInterval) async {
        let endpoint: String
        switch kind {
        case .googleFast: endpoint = "https://translate.googleapis.com/"
        case .googleCloud: endpoint = "https://translation.googleapis.com/"
        case .deepL: endpoint = "https://api-free.deepl.com/"
        case .openAI: endpoint = "https://api.openai.com/"
        case .myMemory: endpoint = "https://api.mymemory.translated.net/"
        }
        guard let url = URL(string: endpoint) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        _ = try? await session.data(for: request)
    }
}

public final class GoogleFastTranslationProvider: TranslationProvider {
    private static let cooldownLock = NSLock()
    private static var cooldownUntil: Date = .distantPast

    private let session: URLSession
    private let fallback: MyMemoryTranslationProvider

    public var displayName: String { "Google Fast" }

    public init(session: URLSession, fallback: MyMemoryTranslationProvider) {
        self.session = session
        self.fallback = fallback
    }

    public static func resetCooldown() {
        cooldownLock.lock()
        cooldownUntil = .distantPast
        cooldownLock.unlock()
    }

    private static func isInCooldown() -> Bool {
        cooldownLock.lock()
        defer { cooldownLock.unlock() }
        return Date() < cooldownUntil
    }

    private static func startCooldown(seconds: TimeInterval = 60) {
        cooldownLock.lock()
        cooldownUntil = Date().addingTimeInterval(seconds)
        cooldownLock.unlock()
    }

    public func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        if Self.isInCooldown() {
            return try await fallback.translate(text, sourceLang: sourceLang, targetLang: targetLang)
        }

        do {
            var components = URLComponents(string: "https://translate.googleapis.com/translate_a/t")!
            components.queryItems = [
                URLQueryItem(name: "client", value: "dict-chrome-ex"),
                URLQueryItem(name: "sl", value: TranslationHTTP.googleLanguageCode(sourceLang)),
                URLQueryItem(name: "tl", value: TranslationHTTP.googleLanguageCode(targetLang)),
                URLQueryItem(name: "q", value: text)
            ]
            guard let url = components.url else {
                throw TranslationError.invalidResponse(displayName)
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.8
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                Self.startCooldown()
                return try await fallback.translate(text, sourceLang: sourceLang, targetLang: targetLang)
            }
            try TranslationHTTP.validateResponse(provider: displayName, data: data, response: response)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [Any],
                  let first = root.first else {
                throw TranslationError.invalidResponse(displayName)
            }
            let raw: String?
            if let direct = first as? String {
                raw = direct
            } else if let array = first as? [Any], let nested = array.first as? String {
                raw = nested
            } else {
                raw = nil
            }
            if let raw = raw {
                return HTMLEntityDecoder.decode(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            throw TranslationError.invalidResponse(displayName)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            return try await fallback.translate(text, sourceLang: sourceLang, targetLang: targetLang)
        }
    }
}

public struct MyMemoryTranslationProvider: TranslationProvider {
    private let session: URLSession
    private let email: String

    public var displayName: String { "MyMemory" }

    public init(session: URLSession, email: String) {
        self.session = session
        self.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")!
        var items = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(
                name: "langpair",
                value: "\(TranslationHTTP.googleLanguageCode(sourceLang))|\(TranslationHTTP.googleLanguageCode(targetLang))"
            )
        ]
        if !email.isEmpty {
            items.append(URLQueryItem(name: "de", value: email))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw TranslationError.invalidResponse(displayName)
        }
        let (data, response) = try await session.data(from: url)
        try TranslationHTTP.validateResponse(provider: displayName, data: data, response: response)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseData = root["responseData"] as? [String: Any],
              let translated = responseData["translatedText"] as? String else {
            throw TranslationError.invalidResponse(displayName)
        }
        return HTMLEntityDecoder.decode(translated).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public final class GoogleCloudTranslationProvider: TranslationProvider {
    private let session: URLSession
    private let credentials: CredentialStore

    public var displayName: String { "Google Cloud Translation" }

    public init(session: URLSession, credentials: CredentialStore) {
        self.session = session
        self.credentials = credentials
    }

    public func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        guard let key = credentials.read(.googleTranslate), !key.isEmpty else {
            throw TranslationError.missingAPIKey(displayName)
        }
        var components = URLComponents(string: "https://translation.googleapis.com/language/translate/v2")!
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components.url else {
            throw TranslationError.invalidResponse(displayName)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "q": text,
            "source": TranslationHTTP.googleLanguageCode(sourceLang),
            "target": TranslationHTTP.googleLanguageCode(targetLang),
            "format": "text"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: request)
        try TranslationHTTP.validateResponse(provider: displayName, data: data, response: response)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObject = root["data"] as? [String: Any],
              let translations = dataObject["translations"] as? [[String: Any]],
              let translated = translations.first?["translatedText"] as? String else {
            throw TranslationError.invalidResponse(displayName)
        }
        return HTMLEntityDecoder.decode(translated).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public final class DeepLTranslationProvider: TranslationProvider {
    private let session: URLSession
    private let credentials: CredentialStore

    public var displayName: String { "DeepL" }

    public init(session: URLSession, credentials: CredentialStore) {
        self.session = session
        self.credentials = credentials
    }

    static func sourceLanguageCode(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    static func targetLanguageCode(_ code: String) -> String {
        switch code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "en": return "EN-US"
        case "pt": return "PT-PT"
        default: return code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }
    }

    public func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        guard let key = credentials.read(.deepL), !key.isEmpty else {
            throw TranslationError.missingAPIKey(displayName)
        }
        let endpoint = key.lowercased().hasSuffix(":fx")
            ? "https://api-free.deepl.com/v2/translate"
            : "https://api.deepl.com/v2/translate"
        guard let url = URL(string: endpoint) else {
            throw TranslationError.invalidResponse(displayName)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "text": [text],
            "source_lang": Self.sourceLanguageCode(sourceLang),
            "target_lang": Self.targetLanguageCode(targetLang)
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: request)
        try TranslationHTTP.validateResponse(provider: displayName, data: data, response: response)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let translations = root["translations"] as? [[String: Any]],
              let translated = translations.first?["text"] as? String else {
            throw TranslationError.invalidResponse(displayName)
        }
        return translated.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public final class OpenAiTranslationProvider: TranslationProvider {
    private let session: URLSession
    private let credentials: CredentialStore
    private let model: String

    public var displayName: String { "OpenAI (\(model))" }

    public init(session: URLSession, credentials: CredentialStore, model: String) {
        self.session = session
        self.credentials = credentials
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmed.isEmpty ? "gpt-4o-mini" : trimmed
    }

    public static func languageName(for code: String) -> String {
        let lowered = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let language = SupportedLanguage(rawValue: lowered) {
            return language.englishName
        }
        return code.uppercased()
    }

    public static func buildSystemPrompt(sourceLang: String, targetLang: String) -> String {
        let src = languageName(for: sourceLang)
        let dst = languageName(for: targetLang)
        return "You are a real-time \(src)-to-\(dst) voice chat interpreter for Discord. " +
            "Translate the spoken \(src) sentence into natural, idiomatic everyday \(dst). " +
            "Preserve slang, idioms, humor, tone, and conversational meaning instead of literal word-for-word translation. " +
            "Output ONLY the \(dst) translation with no quotes or explanations."
    }

    public func translate(_ text: String, sourceLang: String, targetLang: String) async throws -> String {
        guard let key = credentials.read(.openAI), !key.isEmpty else {
            throw TranslationError.missingAPIKey(displayName)
        }
        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw TranslationError.invalidResponse(displayName)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.2,
            "max_tokens": 256,
            "messages": [
                ["role": "system", "content": Self.buildSystemPrompt(sourceLang: sourceLang, targetLang: targetLang)],
                ["role": "user", "content": text]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: request)
        try TranslationHTTP.validateResponse(provider: displayName, data: data, response: response)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw TranslationError.invalidResponse(displayName)
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
