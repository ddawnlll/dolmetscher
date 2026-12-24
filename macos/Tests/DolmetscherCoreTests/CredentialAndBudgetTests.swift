import Foundation
import Testing
@testable import DolmetscherCore

final class CredentialAndBudgetTests: XCTestCase {
    func testInMemoryCredentialStoreNormalizesAndDeletes() async throws {
        let store = InMemoryCredentialStore()
        XCTAssertFalse(store.has(.deepgram))
        try store.write(.deepgram, secret: "  secret-key  ")
        XCTAssertEqual(store.read(.deepgram), "secret-key")
        XCTAssertTrue(store.has(.deepgram))
        try store.write(.deepgram, secret: "   ")
        XCTAssertNil(store.read(.deepgram))
        XCTAssertFalse(store.has(.deepgram))

        let initial = InMemoryCredentialStore(initial: [.groq: " gsk_test ", .openAI: ""])
        XCTAssertEqual(initial.read(.groq), "gsk_test")
        XCTAssertNil(initial.read(.openAI))
    }

    func testKeychainCredentialStoreRoundTrip() async throws {
        let store = KeychainCredentialStore(service: "com.ddawnlll.dolmetscher.tests.\(UUID().uuidString)")
        defer { store.delete(.deepgram) }
        try store.write(.deepgram, secret: "  keychain-roundtrip-secret  ")
        XCTAssertEqual(store.read(.deepgram), "keychain-roundtrip-secret")
        XCTAssertTrue(store.has(.deepgram))
        try store.write(.deepgram, secret: "   ")
        XCTAssertNil(store.read(.deepgram))
        XCTAssertFalse(store.has(.deepgram))
    }

    func testCredentialTargetsAndCLIValues() async throws {
        XCTAssertEqual(CredentialTarget.elevenLabs.rawValue, "Dolmetscher:ElevenLabs")
        XCTAssertEqual(CredentialTarget.deepgram.rawValue, "Dolmetscher:Deepgram")
        XCTAssertEqual(CredentialTarget.groq.rawValue, "Dolmetscher:Groq")
        XCTAssertEqual(CredentialTarget.googleTranslate.rawValue, "Dolmetscher:GoogleTranslate")
        XCTAssertEqual(CredentialTarget.deepL.rawValue, "Dolmetscher:DeepL")
        XCTAssertEqual(CredentialTarget.openAI.rawValue, "Dolmetscher:OpenAI")
        XCTAssertEqual(CredentialTarget(cliValue: "Dolmetscher:DeepL"), .deepL)
        XCTAssertEqual(CredentialTarget(cliValue: "groq"), .groq)
        XCTAssertEqual(CredentialTarget(cliValue: "googlecloud"), .googleTranslate)
        XCTAssertNil(CredentialTarget(cliValue: "unknown"))
    }

    func testSavedSettingsFileNeverContainsSecrets() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DolmetscherTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: file)
        let credentials = InMemoryCredentialStore()
        try credentials.write(.deepgram, secret: "dg-super-secret-value")
        try store.save(AppSettings())
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(raw.contains("dg-super-secret-value"))
        XCTAssertFalse(raw.lowercased().contains("apikey"))
        XCTAssertFalse(raw.lowercased().contains("secret"))
        XCTAssertFalse(raw.lowercased().contains("deepgramkey"))
    }

    func testBudgetAudioAccountingAndLimitCallback() async throws {
        var settings = AppSettings()
        settings.elevenLabsHourlyRateUsd = 3.6
        settings.sessionSpendLimitUsd = 0.09
        let tracker = SessionBudgetTracker(settings: settings)
        var callbacks: [(Double, Double)] = []
        tracker.limitExceeded = { spend, limit in callbacks.append((spend, limit)) }

        XCTAssertTrue(tracker.recordAudioSeconds(50))   // 0.05 USD
        let snap1 = tracker.snapshot()
        XCTAssertEqual(snap1.spendUsd, 0.05, accuracy: 0.0001)
        XCTAssertEqual(snap1.audioSeconds, 50, accuracy: 0.0001)
        XCTAssertFalse(tracker.isLimitReached)

        XCTAssertFalse(tracker.recordAudioSeconds(50))  // reaches 0.10 USD, above 0.09 limit
        XCTAssertTrue(tracker.isLimitReached)
        XCTAssertEqual(callbacks.count, 1)
        if let callback = callbacks.first {
            XCTAssertEqual(callback.0, 0.10, accuracy: 0.0001)
            XCTAssertEqual(callback.1, 0.09, accuracy: 0.0001)
        }

        XCTAssertFalse(tracker.recordAudioSeconds(10))
        XCTAssertEqual(callbacks.count, 1)

        tracker.reset()
        XCTAssertFalse(tracker.isLimitReached)
        XCTAssertEqual(tracker.snapshot().spendUsd, 0)
        XCTAssertEqual(tracker.snapshot().audioSeconds, 0)
    }

    func testBudgetTranslationRatesAndConfigUpdate() async throws {
        var settings = AppSettings()
        settings.sessionSpendLimitUsd = 100
        let tracker = SessionBudgetTracker(settings: settings)
        tracker.recordTranslation(charCount: 1_000_000, provider: .googleCloud)
        XCTAssertEqual(tracker.snapshot().spendUsd, 20, accuracy: 0.0001)
        tracker.recordTranslation(charCount: 1_000_000, provider: .deepL)
        XCTAssertEqual(tracker.snapshot().spendUsd, 45, accuracy: 0.0001)
        tracker.recordTranslation(charCount: 1_000_000, provider: .openAI)
        XCTAssertEqual(tracker.snapshot().spendUsd, 47, accuracy: 0.0001)
        tracker.recordTranslation(charCount: 1_000_000, provider: .googleFast)
        tracker.recordTranslation(charCount: 1_000_000, provider: .myMemory)
        XCTAssertEqual(tracker.snapshot().spendUsd, 47, accuracy: 0.0001)
        XCTAssertEqual(tracker.snapshot().translatedChars, 5_000_000)

        settings.sessionSpendLimitUsd = 2.0
        settings.elevenLabsHourlyRateUsd = 0.01
        tracker.updateConfig(settings)
        XCTAssertEqual(tracker.limitUsd, 2.0)
        XCTAssertEqual(tracker.hourlySttRateUsd, 0.01)
    }

    func testBudgetLimitTriggeredByTranslation() async throws {
        var settings = AppSettings()
        settings.sessionSpendLimitUsd = 1.0
        let tracker = SessionBudgetTracker(settings: settings)
        var fired = false
        tracker.limitExceeded = { _, _ in fired = true }
        tracker.recordTranslation(charCount: 50_000, provider: .googleCloud) // 1.0 USD
        XCTAssertTrue(tracker.isLimitReached)
        XCTAssertTrue(fired)
    }

    func testSingleInstanceLockRejectsSecondHolderAndReleases() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DolmetscherLock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lockURL = dir.appendingPathComponent("instance.lock")
        guard let first = SingleInstanceLock(path: lockURL) else {
            XCTFail("first lock acquisition failed")
            return
        }
        XCTAssertTrue(first.isHeld)
        XCTAssertNil(SingleInstanceLock(path: lockURL), "second lock must be rejected")

        first.release()
        XCTAssertFalse(first.isHeld)
        guard let third = SingleInstanceLock(path: lockURL) else {
            XCTFail("lock should be acquirable after release")
            return
        }
        XCTAssertTrue(third.isHeld)
        third.release()
    }
}
