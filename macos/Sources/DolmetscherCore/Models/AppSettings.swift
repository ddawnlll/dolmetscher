import Foundation

public enum SttProviderKind: String, Codable, CaseIterable, Hashable, Sendable {
    case elevenLabs = "ElevenLabs"
    case deepgram = "Deepgram"
    case groqCloud = "GroqCloud"

    public var displayName: String {
        switch self {
        case .elevenLabs: return "ElevenLabs (scribe_v3_live)"
        case .deepgram: return "Deepgram (nova-3)"
        case .groqCloud: return "Groq Cloud (Free · whisper-large-v3-turbo)"
        }
    }
}

public enum TranslationProviderKind: String, Codable, CaseIterable, Hashable, Sendable {
    case googleFast = "GoogleFast"
    case myMemory = "MyMemory"
    case googleCloud = "GoogleCloud"
    case deepL = "DeepL"
    case openAI = "OpenAI"

    public var displayName: String {
        switch self {
        case .googleFast: return "Google Fast (Free · ~100ms)"
        case .myMemory: return "MyMemory (No Key)"
        case .googleCloud: return "Google Cloud Translation"
        case .deepL: return "DeepL"
        case .openAI: return "OpenAI"
        }
    }
}

public enum SupportedLanguage: String, Codable, CaseIterable, Hashable, Sendable {
    case german = "de"
    case english = "en"
    case turkish = "tr"
    case spanish = "es"
    case french = "fr"
    case italian = "it"
    case portuguese = "pt"
    case dutch = "nl"
    case polish = "pl"
    case russian = "ru"
    case ukrainian = "uk"
    case arabic = "ar"
    case japanese = "ja"
    case korean = "ko"
    case chinese = "zh"

    public var englishName: String {
        switch self {
        case .german: return "German"
        case .english: return "English"
        case .turkish: return "Turkish"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .dutch: return "Dutch"
        case .polish: return "Polish"
        case .russian: return "Russian"
        case .ukrainian: return "Ukrainian"
        case .arabic: return "Arabic"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .chinese: return "Chinese"
        }
    }

    public var displayName: String {
        "\(englishName) (\(rawValue))"
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var fontSize: Double = 22.0
    public var overlayOpacity: Double = 0.88
    public var windowLeft: Double? = nil
    public var windowTop: Double? = nil
    public var windowWidth: Double = 820.0
    public var windowHeight: Double = 156.0

    public var sttProvider: SttProviderKind = .deepgram
    public var deepgramModel: String = "nova-3"
    public var commitStrategy: String = "turn_prediction"
    public var vadSilenceThresholdSecs: Double = 0.35

    /// Source language spoken in Discord and target language for the overlay translation.
    /// Defaults to German -> Turkish.
    public var sourceLanguage: SupportedLanguage = .german
    public var targetLanguage: SupportedLanguage = .turkish

    public var translationProvider: TranslationProviderKind = .googleFast
    public var openAiModel: String = "gpt-4o-mini"
    public var myMemoryEmail: String = ""

    public var sessionSpendLimitUsd: Double = 1.00
    public var elevenLabsHourlyRateUsd: Double = 0.40

    public init() {}

    enum CodingKeys: String, CodingKey {
        case fontSize, overlayOpacity, windowLeft, windowTop, windowWidth, windowHeight
        case sttProvider, deepgramModel, commitStrategy, vadSilenceThresholdSecs
        case sourceLanguage, targetLanguage
        case translationProvider, openAiModel, myMemoryEmail
        case sessionSpendLimitUsd, elevenLabsHourlyRateUsd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? d.fontSize
        overlayOpacity = try c.decodeIfPresent(Double.self, forKey: .overlayOpacity) ?? d.overlayOpacity
        windowLeft = try c.decodeIfPresent(Double.self, forKey: .windowLeft)
        windowTop = try c.decodeIfPresent(Double.self, forKey: .windowTop)
        windowWidth = try c.decodeIfPresent(Double.self, forKey: .windowWidth) ?? d.windowWidth
        windowHeight = try c.decodeIfPresent(Double.self, forKey: .windowHeight) ?? d.windowHeight
        sttProvider = try c.decodeIfPresent(SttProviderKind.self, forKey: .sttProvider) ?? d.sttProvider
        deepgramModel = try c.decodeIfPresent(String.self, forKey: .deepgramModel) ?? d.deepgramModel
        commitStrategy = try c.decodeIfPresent(String.self, forKey: .commitStrategy) ?? d.commitStrategy
        vadSilenceThresholdSecs = try c.decodeIfPresent(Double.self, forKey: .vadSilenceThresholdSecs) ?? d.vadSilenceThresholdSecs
        sourceLanguage = (try? c.decodeIfPresent(SupportedLanguage.self, forKey: .sourceLanguage)) ?? d.sourceLanguage
        targetLanguage = (try? c.decodeIfPresent(SupportedLanguage.self, forKey: .targetLanguage)) ?? d.targetLanguage
        translationProvider = try c.decodeIfPresent(TranslationProviderKind.self, forKey: .translationProvider) ?? d.translationProvider
        openAiModel = try c.decodeIfPresent(String.self, forKey: .openAiModel) ?? d.openAiModel
        myMemoryEmail = try c.decodeIfPresent(String.self, forKey: .myMemoryEmail) ?? d.myMemoryEmail
        sessionSpendLimitUsd = try c.decodeIfPresent(Double.self, forKey: .sessionSpendLimitUsd) ?? d.sessionSpendLimitUsd
        elevenLabsHourlyRateUsd = try c.decodeIfPresent(Double.self, forKey: .elevenLabsHourlyRateUsd) ?? d.elevenLabsHourlyRateUsd
    }

    public func clamped() -> AppSettings {
        var s = self
        s.fontSize = min(max(s.fontSize, 12.0), 48.0)
        s.overlayOpacity = min(max(s.overlayOpacity, 0.25), 1.0)
        s.windowWidth = min(max(s.windowWidth, 340.0), 2400.0)
        s.windowHeight = min(max(s.windowHeight, 96.0), 720.0)
        s.sessionSpendLimitUsd = min(max(s.sessionSpendLimitUsd, 0.05), 500.0)
        s.elevenLabsHourlyRateUsd = min(max(s.elevenLabsHourlyRateUsd, 0.01), 50.0)
        s.vadSilenceThresholdSecs = min(max(s.vadSilenceThresholdSecs, 0.3), 3.0)
        if s.commitStrategy != "turn_prediction" && s.commitStrategy != "vad" {
            s.commitStrategy = "turn_prediction"
        }
        if s.openAiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            s.openAiModel = "gpt-4o-mini"
        }
        if s.deepgramModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            s.deepgramModel = "nova-3"
        }
        s.openAiModel = s.openAiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        s.deepgramModel = s.deepgramModel.trimmingCharacters(in: .whitespacesAndNewlines)
        s.myMemoryEmail = s.myMemoryEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }
}

public final class SettingsStore {
    public let fileURL: URL

    public init(fileURL: URL = SettingsStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public static var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Dolmetscher", isDirectory: true)
    }

    public static var defaultFileURL: URL {
        applicationSupportDirectory.appendingPathComponent("settings.json")
    }

    public static var lockFileURL: URL {
        applicationSupportDirectory.appendingPathComponent("instance.lock")
    }

    public func load() -> AppSettings {
        do {
            let data = try Data(contentsOf: fileURL)
            let loaded = try JSONDecoder().decode(AppSettings.self, from: data)
            return loaded.clamped()
        } catch {
            return AppSettings()
        }
    }

    public func save(_ settings: AppSettings) throws {
        let clamped = settings.clamped()
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(clamped)
        try data.write(to: fileURL, options: .atomic)
    }
}
