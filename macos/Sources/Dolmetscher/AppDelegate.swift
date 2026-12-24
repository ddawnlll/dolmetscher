import AppKit
import Combine
import DolmetscherCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    let settingsStore: SettingsStore
    let credentialStore: CredentialStore
    var settings = AppSettings()
    let model = AppModel()

    var pipeline: PipelineCoordinator!
    var overlayController: OverlayWindowController!
    var statusItemController: StatusItemController!
    var hotkeyManager: HotkeyManager!
    var settingsController: SettingsWindowController?
    var instanceLock: SingleInstanceLock?
    var spendTimer: Timer?

    private let smokeReportPath: String?
    private var smokeSettingsWindowVisible = false

    init(smokeReportPath: String?) {
        self.smokeReportPath = smokeReportPath
        if smokeReportPath != nil {
            self.credentialStore = InMemoryCredentialStore()
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("DolmetscherSmoke-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("settings.json")
            self.settingsStore = SettingsStore(fileURL: tempFile)
        } else {
            self.credentialStore = KeychainCredentialStore()
            self.settingsStore = SettingsStore()
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let lock = SingleInstanceLock(path: SettingsStore.lockFileURL) else {
            if smokeReportPath != nil {
                writeSmokeReport(success: false, lines: ["singleInstanceLock=false"])
                exit(1)
            }
            exit(0)
        }
        instanceLock = lock

        settings = settingsStore.load()
        model.applySettings(settings)
        model.limitUsd = settings.sessionSpendLimitUsd

        pipeline = PipelineCoordinator(settings: settings, credentials: credentialStore)
        pipeline.stateChanged = { [weak self] state, detail in
            DispatchQueue.main.async {
                self?.handlePipelineState(state, detail)
            }
        }
        pipeline.subtitleUpdated = { [weak self] update in
            DispatchQueue.main.async {
                self?.model.applySubtitle(update)
            }
        }
        pipeline.audioLevelUpdated = { [weak self] level in
            DispatchQueue.main.async {
                self?.model.audioLevel = level
            }
        }

        overlayController = OverlayWindowController(
            model: model,
            settings: settings,
            onFrameChanged: { [weak self] frame in
                self?.saveOverlayFrame(frame)
            },
            onVisibilityChanged: { [weak self] _ in
                self?.refreshMenu()
            }
        )

        statusItemController = StatusItemController()
        statusItemController.onStart = { [weak self] in
            self?.pipeline.start()
            self?.refreshMenu()
        }
        statusItemController.onPause = { [weak self] in
            self?.pipeline.pause()
            self?.refreshMenu()
        }
        statusItemController.onStop = { [weak self] in
            self?.pipeline.stop()
            self?.refreshMenu()
        }
        statusItemController.onToggleVisibility = { [weak self] in
            self?.toggleOverlayVisibility()
        }
        statusItemController.onToggleUnlocked = { [weak self] in
            self?.toggleOverlayUnlock()
        }
        statusItemController.onSettings = { [weak self] in
            self?.openSettings()
        }
        statusItemController.onExit = { [weak self] in
            self?.exitApplication()
        }

        hotkeyManager = HotkeyManager()
        hotkeyManager.onToggleVisibility = { [weak self] in
            self?.toggleOverlayVisibility()
        }
        hotkeyManager.onToggleUnlock = { [weak self] in
            self?.toggleOverlayUnlock()
        }
        hotkeyManager.onToggleStartPause = { [weak self] in
            self?.toggleStartPause()
        }

        overlayController.show()
        refreshMenu()

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshSpendingSnapshot()
        }
        spendTimer = timer
        RunLoop.main.add(timer, forMode: .common)

        if smokeReportPath != nil {
            scheduleSmokeCheck()
            return
        }

        if hasSttKey(settings) {
            pipeline.start()
        }
    }

    private func hasSttKey(_ settings: AppSettings) -> Bool {
        switch settings.sttProvider {
        case .deepgram: return credentialStore.has(.deepgram)
        case .groqCloud: return credentialStore.has(.groq)
        case .elevenLabs: return credentialStore.has(.elevenLabs)
        }
    }

    private func handlePipelineState(_ state: PipelineState, _ detail: String) {
        model.pipelineState = state
        model.statusDetail = detail
        refreshSpendingSnapshot()
        refreshMenu()
    }

    private func refreshSpendingSnapshot() {
        guard let pipeline = pipeline else { return }
        let snapshot = pipeline.budget.snapshot()
        model.spendUsd = snapshot.spendUsd
        model.limitUsd = snapshot.limitUsd
    }

    private func refreshMenu() {
        guard let statusItemController = statusItemController, let pipeline = pipeline else { return }
        statusItemController.updateMenu(
            state: pipeline.state,
            detail: pipeline.statusDetail,
            overlayVisible: model.overlayVisible,
            overlayUnlocked: model.overlayUnlocked
        )
    }

    private func saveOverlayFrame(_ frame: NSRect) {
        settings.windowLeft = Double(frame.origin.x)
        settings.windowTop = Double(frame.origin.y)
        settings.windowWidth = Double(frame.size.width)
        settings.windowHeight = Double(frame.size.height)
        try? settingsStore.save(settings)
    }

    private func toggleOverlayVisibility() {
        overlayController.toggleVisibility()
        refreshMenu()
    }

    private func toggleOverlayUnlock() {
        overlayController.setUnlocked(!model.overlayUnlocked)
        refreshMenu()
    }

    private func toggleStartPause() {
        if pipeline.isRunning {
            pipeline.pause()
        } else {
            pipeline.start()
        }
        refreshMenu()
    }

    private func runtimeInfoString() -> String {
        let discord = DiscordProcessFinder().findDiscordRoot()
        let discordString: String
        if let discord = discord {
            discordString = "\(discord.processName) (PID \(discord.rootPid), \(discord.childCount) children)"
        } else {
            discordString = "Discord not running"
        }
        let snapshot = pipeline.budget.snapshot()
        let session = String(format: "$%.3f / $%.2f", snapshot.spendUsd, snapshot.limitUsd)
        let pair = "\(settings.sourceLanguage.englishName) → \(settings.targetLanguage.englishName)"
        return "Languages: \(pair) · STT: \(settings.sttProvider.rawValue) · \(discordString) · Session: \(session)"
    }

    private func openSettings() {
        if let existing = settingsController, let window = existing.window, window.isVisible {
            bringSettingsWindowToFront(window)
            return
        }
        let controller = SettingsWindowController(
            settings: settings,
            credentialStore: credentialStore,
            runtimeInfo: runtimeInfoString(),
            onSave: { [weak self] updated, secrets in
                guard let self = self else { return }
                for target in CredentialTarget.allCases {
                    if let secret = secrets[target], !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        try self.credentialStore.write(target, secret: secret)
                    }
                }
                let clamped = updated.clamped()
                try self.settingsStore.save(clamped)
                self.settings = clamped
                self.model.applySettings(clamped)
                self.overlayController.applySettings(clamped)
                self.pipeline.updateSettings(clamped)
                self.refreshMenu()
            },
            onResetBudget: { [weak self] in
                guard let self = self else { return "" }
                self.pipeline.budget.reset()
                let snapshot = self.pipeline.budget.snapshot()
                self.model.spendUsd = snapshot.spendUsd
                self.model.limitUsd = snapshot.limitUsd
                let session = String(format: "$%.3f / $%.2f", snapshot.spendUsd, snapshot.limitUsd)
                let discord = DiscordProcessFinder().findDiscordRoot()
                let discordString = discord.map { "\($0.processName) (PID \($0.rootPid), \($0.childCount) children)" } ?? "Discord not running"
                let pair = "\(self.settings.sourceLanguage.englishName) → \(self.settings.targetLanguage.englishName)"
                return "Languages: \(pair) · STT: \(self.settings.sttProvider.rawValue) · \(discordString) · Session: \(session)"
            },
            onClosed: { [weak self] in
                self?.settingsController = nil
            }
        )
        settingsController = controller
        controller.showWindow(nil)
        if let window = controller.window {
            bringSettingsWindowToFront(window)
        }
    }

    private func activateApplication() {
        NSApp.activate()
        _ = NSRunningApplication.current.activate(options: [.activateAllWindows])
    }

    private func bringSettingsWindowToFront(_ window: NSWindow) {
        window.orderFrontRegardless()
        window.makeKey()
        attemptActivation(for: window, remaining: 8)
    }

    private func attemptActivation(for window: NSWindow, remaining: Int) {
        guard remaining > 0 else { return }
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        activateApplication()
        if NSApp.isActive {
            window.makeKey()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak window] in
            guard let self = self, let window = window else { return }
            self.attemptActivation(for: window, remaining: remaining - 1)
        }
    }

    private func exitApplication() {
        spendTimer?.invalidate()
        spendTimer = nil
        pipeline?.stop(clearSubtitles: false)
        overlayController?.window?.close()
        NSApp.terminate(nil)
    }

    private func scheduleSmokeCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            self.openSettings()
            if let window = self.settingsController?.window {
                self.smokeSettingsWindowVisible = window.isVisible && window.contentView != nil
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.finishSmokeCheck()
        }
    }

    private func finishSmokeCheck() {
        let overlayVisible = overlayController.panel.isVisible
        let overlayLocked = overlayController.panel.ignoresMouseEvents && !model.overlayUnlocked
        let statusItemPresent = statusItemController.hasStatusItem
        let statusItemDisplayed = statusItemController.isDisplayed
        let hotkeysRegistered = hotkeyManager.allRegistered
        let lockHeld = instanceLock?.isHeld == true
        let settingsWindowRendered = settingsController?.window?.contentView != nil && smokeSettingsWindowVisible
        let pipelineInitialized = pipeline != nil
        let success = overlayVisible && overlayLocked && statusItemPresent && statusItemDisplayed && hotkeysRegistered &&
            lockHeld && settingsWindowRendered && pipelineInitialized

        let lines = [
            "overlayVisible=\(overlayVisible)",
            "overlayLocked=\(overlayLocked)",
            "statusItem=\(statusItemPresent)",
            "statusItemDisplayed=\(statusItemDisplayed)",
            "hotkeysRegistered=\(hotkeyManager.registeredCount)/3",
            "singleInstanceLock=\(lockHeld)",
            "settingsWindowRendered=\(settingsWindowRendered)",
            "pipelineInitialized=\(pipelineInitialized)",
            "settingsPath=\(settingsStore.fileURL.path)"
        ]
        writeSmokeReport(success: success, lines: lines)
        exit(success ? 0 : 1)
    }

    private func writeSmokeReport(success: Bool, lines: [String]) {
        var output = [success ? "SMOKE_OK" : "SMOKE_FAILED"]
        output.append(contentsOf: lines)
        let body = output.joined(separator: "\n") + "\n"
        print(body, terminator: "")
        guard let path = smokeReportPath else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }

    func applicationWillTerminate(_ notification: Notification) {
        spendTimer?.invalidate()
        spendTimer = nil
        instanceLock?.release()
        instanceLock = nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }
}
