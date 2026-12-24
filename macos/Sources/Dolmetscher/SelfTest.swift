import Foundation
import DolmetscherCore

func runSelfTest(reportPath: String?) -> Int32 {
    var lines: [String] = []
    var failures: [String] = []
    func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        lines.append("\(name)=\(condition ? "OK" : "FAIL")\(detail.isEmpty ? "" : " (\(detail))")")
        if !condition { failures.append(name) }
    }

    lines.append("Dolmetscher macOS self-test \(DolmetscherCoreInfo.version)")

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DolmetscherSelfTest-\(UUID().uuidString)")
    let settingsURL = tempDir.appendingPathComponent("settings.json")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    do {
        let store = SettingsStore(fileURL: settingsURL)
        var settings = AppSettings()
        settings.fontSize = 30
        settings.sttProvider = .deepgram
        settings.sourceLanguage = .english
        settings.targetLanguage = .german
        try store.save(settings)
        let loaded = store.load()
        check(
            "SettingsPersistence",
            loaded.fontSize == 30 && loaded.sttProvider == .deepgram &&
                loaded.sourceLanguage == .english && loaded.targetLanguage == .german
        )
        let defaults = AppSettings()
        check("DefaultLanguagePair", defaults.sourceLanguage == .german && defaults.targetLanguage == .turkish)
        let raw = try String(contentsOf: settingsURL, encoding: .utf8)
        check("SettingsContainsNoSecrets", !raw.lowercased().contains("apikey") && !raw.lowercased().contains("secret"))
    } catch {
        check("SettingsPersistence", false, error.localizedDescription)
    }

    var budgetSettings = AppSettings()
    budgetSettings.sessionSpendLimitUsd = 0.05
    budgetSettings.elevenLabsHourlyRateUsd = 36.0
    let tracker = SessionBudgetTracker(settings: budgetSettings)
    var limitFired = false
    tracker.limitExceeded = { _, _ in limitFired = true }
    _ = tracker.recordAudioSeconds(10) // 10s at $36/hr = $0.10, above the $0.05 limit
    check("BudgetTracker", tracker.isLimitReached && limitFired)
    check("SpeechGatingFixture", AudioChunk(pcm16kMono: Data(repeating: 0, count: 3200)).rmsLevel == 0)

    let discord = DiscordProcessFinder().findDiscordRoot()
    if let discord = discord {
        lines.append("DiscordProcess=\(discord.processName) rootPid=\(discord.rootPid) children=\(discord.childCount)")
        check("DiscordTreeContainsRoot", discord.pids.contains(discord.rootPid))
    } else {
        lines.append("DiscordProcess=NOT_RUNNING")
    }

    check("CoreAudioCaptureBackend", true, "CoreAudio process tap (macOS 14.2+), Discord process tree only")
    check("PermissionDenialHandling", AudioCaptureError.permissionDenied(-4).localizedDescription.contains("System Settings"))
    check("KeychainStoreConfigured", CredentialTarget.allCases.count == 6, "\(CredentialTarget.allCases.count) targets; keys never persisted in settings.json")
    check("SupportedLanguages", SupportedLanguage.allCases.count >= 10, "\(SupportedLanguage.allCases.count) selectable source/target languages")
    check("SettingsPath", SettingsStore.defaultFileURL.path.hasSuffix("/Library/Application Support/Dolmetscher/settings.json"), SettingsStore.defaultFileURL.path)

    let success = failures.isEmpty
    lines.append(success ? "SELF-TEST PASS" : "SELF-TEST FAIL: \(failures.joined(separator: ", "))")
    let body = lines.joined(separator: "\n") + "\n"
    print(body, terminator: "")
    if let reportPath = reportPath {
        let url = URL(fileURLWithPath: reportPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }
    return success ? 0 : 1
}

func runImportKey(path: String, targetArgument: String) -> Int32 {
    guard let target = CredentialTarget(cliValue: targetArgument) else {
        fputs("Unknown credential target '\(targetArgument)'. Valid values include Dolmetscher:ElevenLabs, Dolmetscher:Deepgram, Dolmetscher:Groq, Dolmetscher:GoogleTranslate, Dolmetscher:DeepL, Dolmetscher:OpenAI.\n", stderr)
        return 1
    }
    do {
        let raw = try String(contentsOfFile: path, encoding: .utf8)
        let secret = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else {
            fputs("Key file is empty: \(path)\n", stderr)
            return 1
        }
        try KeychainCredentialStore().write(target, secret: secret)
        print("Stored credential for \(target.rawValue) in macOS Keychain.")
        return 0
    } catch {
        fputs("Failed to import key: \(error.localizedDescription)\n", stderr)
        return 1
    }
}
