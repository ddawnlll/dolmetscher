import AppKit
import CoreGraphics
import SwiftUI
import DolmetscherCore

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class OverlayWindowController: NSWindowController, NSWindowDelegate {
    private let model: AppModel
    private let onFrameChanged: (NSRect) -> Void
    private let onVisibilityChanged: (Bool) -> Void
    private var optionPollTimer: Timer?
    private var optionHeld = false

    init(
        model: AppModel,
        settings: AppSettings,
        onFrameChanged: @escaping (NSRect) -> Void,
        onVisibilityChanged: @escaping (Bool) -> Void
    ) {
        self.model = model
        self.onFrameChanged = onFrameChanged
        self.onVisibilityChanged = onVisibilityChanged

        let frame = Self.restoredFrame(settings: settings)
        let panel = OverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Dolmetscher"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = true
        panel.minSize = NSSize(width: 340, height: 96)

        let hostingView = NSHostingView(rootView: OverlayView(model: model))
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView
        panel.setFrame(frame, display: true)

        super.init(window: panel)
        panel.delegate = self
        refreshInteraction()

        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            self?.pollOptionKey()
        }
        optionPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var panel: NSPanel {
        guard let panel = window as? NSPanel else {
            fatalError("Overlay window is not an NSPanel")
        }
        return panel
    }

    private static func restoredFrame(settings: AppSettings) -> NSRect {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(max(CGFloat(settings.windowWidth), 340), visible.width)
        let height = min(max(CGFloat(settings.windowHeight), 96), visible.height)
        if let left = settings.windowLeft, let top = settings.windowTop {
            let x = min(max(CGFloat(left), visible.minX), max(visible.minX, visible.maxX - 120))
            let y = min(max(CGFloat(top), visible.minY), max(visible.minY, visible.maxY - 60))
            return NSRect(x: x, y: y, width: width, height: height)
        }
        let x = visible.midX - width / 2.0
        let y = visible.minY + 36.0
        return NSRect(x: x, y: y, width: width, height: height)
    }

    deinit {
        optionPollTimer?.invalidate()
    }

    private func pollOptionKey() {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let held = flags.contains(.maskAlternate)
        guard held != optionHeld else { return }
        optionHeld = held
        refreshInteraction()
    }

    private func refreshInteraction() {
        let interactive = model.overlayUnlocked || optionHeld
        panel.ignoresMouseEvents = !interactive
        panel.isMovableByWindowBackground = interactive
        let transient = optionHeld && !model.overlayUnlocked
        if model.overlayOptionHeld != transient {
            model.overlayOptionHeld = transient
        }
    }

    func show() {
        panel.orderFrontRegardless()
        model.overlayVisible = true
        onVisibilityChanged(true)
    }

    func toggleVisibility() {
        if panel.isVisible {
            panel.orderOut(nil)
            model.overlayVisible = false
        } else {
            panel.orderFrontRegardless()
            model.overlayVisible = true
        }
        onVisibilityChanged(model.overlayVisible)
    }

    func setUnlocked(_ unlocked: Bool) {
        model.overlayUnlocked = unlocked
        refreshInteraction()
        if unlocked {
            panel.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self = self, self.model.overlayUnlocked else { return }
                NSApp.activate()
                _ = NSRunningApplication.current.activate(options: [.activateAllWindows])
                self.panel.makeKeyAndOrderFront(nil)
                self.panel.makeKey()
            }
        } else if panel.isKeyWindow {
            panel.resignKey()
        }
    }

    func applySettings(_ settings: AppSettings) {
        model.applySettings(settings)
    }

    func windowDidMove(_ notification: Notification) {
        onFrameChanged(panel.frame)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        onFrameChanged(panel.frame)
    }
}
