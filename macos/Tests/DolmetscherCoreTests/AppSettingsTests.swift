import Foundation
import Testing
@testable import DolmetscherCore

final class AppSettingsTests: XCTestCase {
    func testDefaultsMatchWindowsDefaults() async throws {
        let s = AppSettings()
        XCTAssertEqual(s.fontSize, 22.0)
        XCTAssertEqual(s.overlayOpacity, 0.88)
        XCTAssertEqual(s.windowWidth, 820.0)
        XCTAssertEqual(s.windowHeight, 156.0)
        XCTAssertEqual(s.sttProvider, .deepgram)
        XCTAssertEqual(s.deepgramModel, "nova-3")
        XCTAssertEqual(s.commitStrategy, "turn_prediction")
        XCTAssertEqual(s.vadSilenceThresholdSecs, 0.35)
        XCTAssertEqual(s.sourceLanguage, .german)
        XCTAssertEqual(s.targetLanguage, .turkish)
        XCTAssertEqual(s.translationProvider, .googleFast)
        XCTAssertEqual(s.openAiModel, "gpt-4o-mini")
        XCTAssertEqual(s.sessionSpendLimitUsd, 1.00)
        XCTAssertEqual(s.elevenLabsHourlyRateUsd, 0.40)
    }

    func testClampBoundsAndInvalidValues() async throws {
        var s = AppSettings()
        s.fontSize = 2
        s.overlayOpacity = 2
        s.windowWidth = 100
        s.windowHeight = 2000
        s.sessionSpendLimitUsd = 0
        s.elevenLabsHourlyRateUsd = 0
        s.vadSilenceThresholdSecs = 9
        s.commitStrategy = "unknown"
        s.openAiModel = "   "
        s.deepgramModel = ""
        let c = s.clamped()
        XCTAssertEqual(c.fontSize, 12)
        XCTAssertEqual(c.overlayOpacity, 1.0)
        XCTAssertEqual(c.windowWidth, 340)
        XCTAssertEqual(c.windowHeight, 720)
        XCTAssertEqual(c.sessionSpendLimitUsd, 0.05)
        XCTAssertEqual(c.elevenLabsHourlyRateUsd, 0.01)
        XCTAssertEqual(c.vadSilenceThresholdSecs, 3.0)
        XCTAssertEqual(c.commitStrategy, "turn_prediction")
        XCTAssertEqual(c.openAiModel, "gpt-4o-mini")
        XCTAssertEqual(c.deepgramModel, "nova-3")
    }

    func testSaveLoadRoundTripAndAtomicPersistence() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DolmetscherTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SettingsStore(fileURL: tempDir.appendingPathComponent("settings.json"))

        var s = AppSettings()
        s.fontSize = 30
        s.overlayOpacity = 0.75
        s.windowLeft = 120
        s.windowTop = 240
        s.windowWidth = 900
        s.windowHeight = 200
        s.sttProvider = .groqCloud
        s.translationProvider = .deepL
        s.commitStrategy = "vad"
        s.sourceLanguage = .english
        s.targetLanguage = .german
        s.sessionSpendLimitUsd = 2.5
        s.elevenLabsHourlyRateUsd = 1.25
        s.myMemoryEmail = "test@example.com"
        try store.save(s)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))

        let loaded = store.load()
        XCTAssertEqual(loaded.fontSize, 30)
        XCTAssertEqual(loaded.overlayOpacity, 0.75)
        XCTAssertEqual(loaded.windowLeft, 120)
        XCTAssertEqual(loaded.windowTop, 240)
        XCTAssertEqual(loaded.windowWidth, 900)
        XCTAssertEqual(loaded.windowHeight, 200)
        XCTAssertEqual(loaded.sttProvider, .groqCloud)
        XCTAssertEqual(loaded.translationProvider, .deepL)
        XCTAssertEqual(loaded.commitStrategy, "vad")
        XCTAssertEqual(loaded.sourceLanguage, .english)
        XCTAssertEqual(loaded.targetLanguage, .german)
        XCTAssertEqual(loaded.sessionSpendLimitUsd, 2.5)
        XCTAssertEqual(loaded.elevenLabsHourlyRateUsd, 1.25)
        XCTAssertEqual(loaded.myMemoryEmail, "test@example.com")
    }

    func testLoadMissingOrCorruptReturnsDefaults() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DolmetscherTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: file)
        XCTAssertEqual(store.load(), AppSettings())

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(store.load(), AppSettings())
    }

    func testDecodePartialJSONFillsDefaults() async throws {
        let json = #"{"fontSize": 28, "sttProvider": "ElevenLabs", "sourceLanguage": "en", "targetLanguage": "de"}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.fontSize, 28)
        XCTAssertEqual(decoded.sttProvider, .elevenLabs)
        XCTAssertEqual(decoded.sourceLanguage, .english)
        XCTAssertEqual(decoded.targetLanguage, .german)
        XCTAssertEqual(decoded.deepgramModel, "nova-3")
        XCTAssertEqual(decoded.translationProvider, .googleFast)
        XCTAssertEqual(decoded.sessionSpendLimitUsd, 1.0)

        let legacy = #"{"fontSize": 20, "autoBidirectional": true}"#
        let legacyDecoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(legacyDecoded.sourceLanguage, .german)
        XCTAssertEqual(legacyDecoded.targetLanguage, .turkish)

        let invalid = #"{"sourceLanguage": "xx", "targetLanguage": "zz"}"#
        let invalidDecoded = try JSONDecoder().decode(AppSettings.self, from: Data(invalid.utf8))
        XCTAssertEqual(invalidDecoded.sourceLanguage, .german)
        XCTAssertEqual(invalidDecoded.targetLanguage, .turkish)
    }

    func testDefaultPathsAreByApplicationSupport() async throws {
        let path = SettingsStore.defaultFileURL.path
        XCTAssertTrue(path.hasSuffix("/Library/Application Support/Dolmetscher/settings.json"), path)
        XCTAssertTrue(SettingsStore.lockFileURL.path.hasSuffix("/Library/Application Support/Dolmetscher/instance.lock"))
    }
}
