import Foundation

public struct BudgetSnapshot: Equatable, Sendable {
    public let audioSeconds: Double
    public let translatedChars: Int
    public let spendUsd: Double
    public let limitUsd: Double

    public init(audioSeconds: Double, translatedChars: Int, spendUsd: Double, limitUsd: Double) {
        self.audioSeconds = audioSeconds
        self.translatedChars = translatedChars
        self.spendUsd = spendUsd
        self.limitUsd = limitUsd
    }
}

public final class SessionBudgetTracker {
    private let lock = NSLock()
    private var streamedAudioSeconds: Double = 0
    private var translatedChars: Int = 0
    private var estimatedSpendUsd: Double = 0
    private var limitReached = false

    public private(set) var limitUsd: Double
    public private(set) var hourlySttRateUsd: Double

    /// Called outside the internal lock whenever the estimated spend crosses the configured limit.
    public var limitExceeded: ((_ spendUsd: Double, _ limitUsd: Double) -> Void)?

    public init(settings: AppSettings) {
        limitUsd = settings.sessionSpendLimitUsd
        hourlySttRateUsd = settings.elevenLabsHourlyRateUsd
    }

    public func updateConfig(_ settings: AppSettings) {
        lock.lock()
        defer { lock.unlock() }
        limitUsd = settings.sessionSpendLimitUsd
        hourlySttRateUsd = settings.elevenLabsHourlyRateUsd
    }

    public func reset() {
        lock.lock()
        streamedAudioSeconds = 0
        translatedChars = 0
        estimatedSpendUsd = 0
        limitReached = false
        lock.unlock()
    }

    /// Records streamed STT audio. Returns false once the spending cap has been reached.
    @discardableResult
    public func recordAudioSeconds(_ seconds: Double) -> Bool {
        var triggered = false
        var spend = 0.0
        var limit = 0.0
        lock.lock()
        streamedAudioSeconds += seconds
        estimatedSpendUsd += (seconds / 3600.0) * hourlySttRateUsd
        spend = estimatedSpendUsd
        limit = limitUsd
        if !limitReached && spend >= limit {
            limitReached = true
            triggered = true
        }
        lock.unlock()

        if triggered {
            limitExceeded?(spend, limit)
        }
        return !triggered && !isLimitReached
    }

    public func recordTranslation(charCount: Int, provider: TranslationProviderKind) {
        var triggered = false
        var spend = 0.0
        var limit = 0.0
        lock.lock()
        translatedChars += charCount
        let ratePerChar: Double
        switch provider {
        case .googleCloud: ratePerChar = 20.0 / 1_000_000.0
        case .deepL: ratePerChar = 25.0 / 1_000_000.0
        case .openAI: ratePerChar = 2.0 / 1_000_000.0
        case .googleFast, .myMemory: ratePerChar = 0.0
        }
        estimatedSpendUsd += Double(charCount) * ratePerChar
        spend = estimatedSpendUsd
        limit = limitUsd
        if !limitReached && spend >= limit {
            limitReached = true
            triggered = true
        }
        lock.unlock()

        if triggered {
            limitExceeded?(spend, limit)
        }
    }

    public var isLimitReached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return limitReached
    }

    public func snapshot() -> BudgetSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return BudgetSnapshot(
            audioSeconds: streamedAudioSeconds,
            translatedChars: translatedChars,
            spendUsd: estimatedSpendUsd,
            limitUsd: limitUsd
        )
    }
}
