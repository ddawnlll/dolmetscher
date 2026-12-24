import AppKit
import DolmetscherCore

final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, enabled: Bool = true, isOn: Bool = false, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(runAction), keyEquivalent: "")
        self.target = self
        self.isEnabled = enabled
        self.state = isOn ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func runAction() {
        handler()
    }
}

final class StatusItemController {
    private let statusItem: NSStatusItem
    private var currentIcon: NSImage?

    var onStart: (() -> Void)?
    var onPause: (() -> Void)?
    var onStop: (() -> Void)?
    var onToggleVisibility: (() -> Void)?
    var onToggleUnlocked: (() -> Void)?
    var onSettings: (() -> Void)?
    var onExit: (() -> Void)?

    init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.isVisible = true
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.imageScaling = .scaleProportionallyDown
        updateMenu(state: .idle, detail: "Idle", overlayVisible: true, overlayUnlocked: false)
    }

    var hasStatusItem: Bool {
        statusItem.button != nil
    }

    var isDisplayed: Bool {
        statusItem.isVisible && statusItem.button != nil && statusItem.button?.image != nil
    }

    private static func statusColor(for state: PipelineState) -> NSColor {
        switch state {
        case .transmitting:
            return NSColor(srgbRed: 34 / 255, green: 197 / 255, blue: 94 / 255, alpha: 1)
        case .monitoringDiscord:
            return NSColor(srgbRed: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1)
        case .connecting, .reconnecting, .waitingForDiscord:
            return NSColor(srgbRed: 245 / 255, green: 158 / 255, blue: 11 / 255, alpha: 1)
        case .paused:
            return NSColor(srgbRed: 96 / 255, green: 165 / 255, blue: 250 / 255, alpha: 1)
        case .error, .limitReached:
            return NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1)
        case .idle:
            return NSColor(srgbRed: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 1)
        }
    }

    private static func statusImage(for state: PipelineState) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        if let symbol = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Dolmetscher")?
            .withSymbolConfiguration(configuration) {
            symbol.isTemplate = true
            return symbol
        }
        return nil
    }

    private static func dotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 5, y: 5, width: 8, height: 8)).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    private static func isActive(_ state: PipelineState) -> Bool {
        switch state {
        case .waitingForDiscord, .monitoringDiscord, .connecting, .transmitting, .reconnecting:
            return true
        default:
            return false
        }
    }

    func updateMenu(state: PipelineState, detail: String, overlayVisible: Bool, overlayUnlocked: Bool) {
        let color = Self.statusColor(for: state)
        let image = Self.statusImage(for: state) ?? Self.dotImage(color: color)
        statusItem.button?.image = image
        statusItem.button?.title = Self.statusImage(for: state) == nil ? "●" : ""
        statusItem.button?.contentTintColor = color
        statusItem.button?.toolTip = "Dolmetscher"
        statusItem.isVisible = true
        currentIcon = image

        let fullTooltip = "Dolmetscher — \(detail)"
        let tooltip = fullTooltip.count > 120 ? String(fullTooltip.prefix(120)) : fullTooltip
        statusItem.button?.toolTip = tooltip

        let menu = NSMenu()
        menu.autoenablesItems = false
        let statusLine = String(detail.count > 76 ? "Dolmetscher — \(detail.prefix(76))…" : "Dolmetscher — \(detail)")
        let statusItemLine = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        statusItemLine.isEnabled = false
        menu.addItem(statusItemLine)
        menu.addItem(.separator())

        let active = Self.isActive(state)
        let paused = state == .paused
        menu.addItem(ActionMenuItem(
            title: paused ? "Resume  (⌥S)" : "Start  (⌥S)",
            enabled: !active,
            handler: { [weak self] in self?.onStart?() }
        ))
        menu.addItem(ActionMenuItem(
            title: "Pause  (⌥S)",
            enabled: active,
            handler: { [weak self] in self?.onPause?() }
        ))
        menu.addItem(ActionMenuItem(
            title: "Stop",
            enabled: state != .idle,
            handler: { [weak self] in self?.onStop?() }
        ))
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(
            title: "Show Overlay  (⌥T)",
            isOn: overlayVisible,
            handler: { [weak self] in self?.onToggleVisibility?() }
        ))
        menu.addItem(ActionMenuItem(
            title: "Unlock Move / Resize  (⌥⇧T)",
            isOn: overlayUnlocked,
            handler: { [weak self] in self?.onToggleUnlocked?() }
        ))
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(
            title: "Settings...",
            handler: { [weak self] in self?.onSettings?() }
        ))
        menu.addItem(ActionMenuItem(
            title: "Exit",
            handler: { [weak self] in self?.onExit?() }
        ))
        statusItem.menu = menu
    }

    deinit {
        NSStatusBar.system.removeStatusItem(statusItem)
    }
}
