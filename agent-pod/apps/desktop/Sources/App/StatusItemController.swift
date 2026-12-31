import AppKit

/// The menu bar item: three dots, a number when sessions wait for the user, and a menu that
/// lists every session that wants attention.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    var onOpen: (() -> Void)?
    var onSelectSession: ((String) -> Void)?
    var onCopyPairingLink: (() -> Void)?
    var onToggleWidget: (() -> Void)?
    var onQuit: (() -> Void)?

    /// Whether the status widget is on, so the menu can show it.
    var isWidgetVisible = false

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var summary = AttentionSummary()
    private var isReachable = false
    private var flashText: String?
    private var flashGeneration = 0

    /// Rows listed per group before the rest is folded into one line.
    private static let rowsPerGroup = 8

    override init() {
        super.init()
        item.autosaveName = "PodStatusItem"
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        if let button = item.button {
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize(for: .small) + 1, weight: .medium)
        }
        render()
    }

    func update(summary: AttentionSummary, isReachable: Bool) {
        guard summary != self.summary || isReachable != self.isReachable else { return }
        self.summary = summary
        self.isReachable = isReachable
        render()
    }

    /// Shows a short confirmation in the menu bar for a moment.
    func flash(_ text: String) {
        flashGeneration += 1
        let generation = flashGeneration
        flashText = text
        render()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard let self, self.flashGeneration == generation else { return }
            self.flashText = nil
            self.render()
        }
    }

    /// One log line that says whether the item made it into the menu bar.
    func logPlacement() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            let button = self.item.button
            let onScreen = button?.window?.screen != nil
            Log.info("Menu bar item: visible \(self.item.isVisible ? "yes" : "no"), on a screen \(onScreen ? "yes" : "no"), width \(Int(button?.frame.width ?? 0))")
        }
    }

    // MARK: - Button

    private func render() {
        guard let button = item.button else { return }
        let waiting = summary.waiting.count
        let running = summary.runningCount
        button.image = StatusItemController.icon(isRunning: isReachable && running > 0, isOffline: !isReachable)

        let title = flashText ?? (isReachable && waiting > 0 ? String(waiting) : "")
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading

        let description: String
        if !isReachable {
            description = "\(ProductName.display) is not running"
        } else if waiting == 0, running == 0 {
            description = "\(ProductName.display): nothing needs you"
        } else {
            description = "\(ProductName.display): \(waiting) waiting for you, \(running) running"
        }
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }

    /// A template image: three dots in a row. Hollow while the daemon is away, and with a short
    /// bar underneath while sessions are running.
    /// Not tied to the main actor: AppKit may call the drawing block on whatever thread draws the image.
    private nonisolated static func icon(isRunning: Bool, isOffline: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { rect in
            let diameter: CGFloat = 4.5
            let gap: CGFloat = 2.5
            let width = diameter * 3 + gap * 2
            let left = (rect.width - width) / 2
            let centerY = isRunning ? rect.midY + 1.5 : rect.midY
            NSColor.black.set()
            for index in 0..<3 {
                let dot = NSRect(
                    x: left + CGFloat(index) * (diameter + gap),
                    y: centerY - diameter / 2,
                    width: diameter,
                    height: diameter
                )
                if isOffline {
                    let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 0.55, dy: 0.55))
                    ring.lineWidth = 1.1
                    ring.stroke()
                } else {
                    NSBezierPath(ovalIn: dot).fill()
                }
            }
            if isRunning {
                let bar = NSRect(x: rect.midX - 3.5, y: centerY - diameter / 2 - 4, width: 7, height: 1.6)
                NSBezierPath(roundedRect: bar, xRadius: 0.8, yRadius: 0.8).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !isReachable {
            menu.addItem(disabled("\(ProductName.display) is not running"))
            menu.addItem(.separator())
        } else if summary.isEmpty {
            let running = summary.runningCount
            menu.addItem(disabled(running == 0 ? "Nothing needs you" : "\(running) running, nothing needs you"))
            menu.addItem(.separator())
        } else {
            addGroup("Waiting for you", summary.waiting, to: menu)
            addGroup("Failed", summary.failed, to: menu)
            addGroup("Finished", summary.finished, to: menu)
        }

        menu.addItem(action("Open \(ProductName.display)", #selector(openPod(_:))))
        let widget = action("Status widget", #selector(toggleWidget(_:)))
        widget.state = isWidgetVisible ? .on : .off
        menu.addItem(widget)
        let pairing = action("Copy phone pairing link", #selector(copyPairingLink(_:)))
        pairing.isEnabled = isReachable
        menu.addItem(pairing)
        menu.addItem(.separator())
        menu.addItem(action("Quit \(ProductName.display)", #selector(quit(_:))))
    }

    private func addGroup(_ title: String, _ rows: [SessionRow], to menu: NSMenu) {
        guard !rows.isEmpty else { return }
        menu.addItem(.sectionHeader(title: title))
        for row in rows.prefix(StatusItemController.rowsPerGroup) {
            let item = action(StatusItemController.title(for: row), #selector(selectSession(_:)))
            item.representedObject = row.id
            if #available(macOS 14.4, *), let detail = TextShaper.shorten(row.detail, limit: 70) {
                item.subtitle = detail
            }
            menu.addItem(item)
        }
        let hidden = rows.count - StatusItemController.rowsPerGroup
        if hidden > 0 {
            menu.addItem(disabled("and \(hidden) more"))
        }
        menu.addItem(.separator())
    }

    /// Project name first, then the session title.
    private static func title(for row: SessionRow) -> String {
        let title = TextShaper.shorten(row.title, limit: 56) ?? row.title
        return row.projectName.isEmpty ? title : "\(row.projectName): \(title)"
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func selectSession(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        onSelectSession?(id)
    }

    @objc private func openPod(_ sender: Any?) {
        onOpen?()
    }

    @objc private func copyPairingLink(_ sender: Any?) {
        onCopyPairingLink?()
    }

    @objc private func toggleWidget(_ sender: Any?) {
        onToggleWidget?()
    }

    @objc private func quit(_ sender: Any?) {
        onQuit?()
    }
}
