import AppKit
import SwiftUI
import DolmetscherCore

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let onClosed: () -> Void

    init(
        settings: AppSettings,
        credentialStore: CredentialStore,
        runtimeInfo: String,
        onSave: @escaping (AppSettings, [CredentialTarget: String]) throws -> Void,
        onResetBudget: @escaping () -> String,
        onClosed: @escaping () -> Void
    ) {
        self.onClosed = onClosed
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 760),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        let view = SettingsView(
            settings: settings,
            credentialStore: credentialStore,
            runtimeInfo: runtimeInfo,
            onSave: onSave,
            onResetBudget: onResetBudget,
            onRequestClose: { [weak window] in
                window?.close()
            }
        )
        window.title = "Dolmetscher Settings"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: view)
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        onClosed()
    }
}
