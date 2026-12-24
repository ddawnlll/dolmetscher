import Foundation
import Security

public enum CredentialTarget: String, Codable, CaseIterable, Sendable {
    case elevenLabs = "Dolmetscher:ElevenLabs"
    case deepgram = "Dolmetscher:Deepgram"
    case groq = "Dolmetscher:Groq"
    case googleTranslate = "Dolmetscher:GoogleTranslate"
    case deepL = "Dolmetscher:DeepL"
    case openAI = "Dolmetscher:OpenAI"

    public var shortName: String {
        switch self {
        case .elevenLabs: return "ElevenLabs"
        case .deepgram: return "Deepgram"
        case .groq: return "Groq"
        case .googleTranslate: return "GoogleCloud"
        case .deepL: return "DeepL"
        case .openAI: return "OpenAI"
        }
    }

    public init?(cliValue: String) {
        let trimmed = cliValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = CredentialTarget(rawValue: trimmed) {
            self = exact
            return
        }
        switch trimmed.lowercased() {
        case "elevenlabs", "11labs": self = .elevenLabs
        case "deepgram": self = .deepgram
        case "groq", "groqcloud": self = .groq
        case "googletranslate", "googlecloud", "google": self = .googleTranslate
        case "deepl": self = .deepL
        case "openai": self = .openAI
        default: return nil
        }
    }
}

public protocol CredentialStore: AnyObject {
    func read(_ target: CredentialTarget) -> String?
    func write(_ target: CredentialTarget, secret: String) throws
    func delete(_ target: CredentialTarget)
    func has(_ target: CredentialTarget) -> Bool
}

public extension CredentialStore {
    func has(_ target: CredentialTarget) -> Bool {
        guard let value = read(target) else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public enum KeychainError: Error, LocalizedError {
    case unexpectedStatus(OSStatus, operation: String)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status, let operation):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain \(operation) failed (\(status)): \(message)"
        }
    }
}

/// Stores API keys as generic passwords in the user's macOS login Keychain.
public final class KeychainCredentialStore: CredentialStore {
    public static let defaultService = "com.ddawnlll.dolmetscher.macos"
    private let service: String

    public init(service: String = KeychainCredentialStore.defaultService) {
        self.service = service
    }

    private func baseQuery(for target: CredentialTarget) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: target.rawValue
        ]
    }

    public func read(_ target: CredentialTarget) -> String? {
        var query = baseQuery(for: target)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func write(_ target: CredentialTarget, secret: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            delete(target)
            return
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw KeychainError.unexpectedStatus(errSecParam, operation: "encode")
        }

        let query = baseQuery(for: target)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus, operation: "update")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecAttrLabel as String] = "Dolmetscher API credential"
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus, operation: "add")
        }
    }

    public func delete(_ target: CredentialTarget) {
        let status = SecItemDelete(baseQuery(for: target) as CFDictionary)
        _ = status
    }
}

public final class InMemoryCredentialStore: CredentialStore {
    private let lock = NSLock()
    private var values: [CredentialTarget: String] = [:]

    public init(initial: [CredentialTarget: String] = [:]) {
        var cleaned: [CredentialTarget: String] = [:]
        for (key, value) in initial {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { cleaned[key] = trimmed }
        }
        values = cleaned
    }

    public func read(_ target: CredentialTarget) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[target]
    }

    public func write(_ target: CredentialTarget, secret: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }
        if trimmed.isEmpty {
            values.removeValue(forKey: target)
        } else {
            values[target] = trimmed
        }
    }

    public func delete(_ target: CredentialTarget) {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: target)
    }
}
