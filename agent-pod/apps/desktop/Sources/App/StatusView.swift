import AppKit

/// Covers the window while the daemon starts, and explains what went wrong when it does not.
/// It is opaque and dark, so the window never flashes white before the page paints.
final class StatusView: NSView {
    var onRetry: (() -> Void)?

    private let mark = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let logLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Theme.background.cgColor
        // The background is always dark, whatever the system appearance is.
        appearance = NSAppearance(named: .darkAqua)

        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = Theme.primaryText
        titleLabel.alignment = .center

        messageLabel.font = .systemFont(ofSize: 13)
        messageLabel.textColor = Theme.secondaryText
        messageLabel.alignment = .center
        messageLabel.isSelectable = true

        logLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logLabel.textColor = Theme.tertiaryText
        logLabel.alignment = .left
        logLabel.isSelectable = true
        logLabel.maximumNumberOfLines = 10
        logLabel.lineBreakMode = .byTruncatingTail

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false

        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .large
        retryButton.keyEquivalent = "\r"
        retryButton.target = self
        retryButton.action = #selector(retry(_:))

        mark.image = NSApp.applicationIconImage
        mark.imageScaling = .scaleProportionallyUpOrDown
        mark.setAccessibilityElement(false)
        mark.widthAnchor.constraint(equalToConstant: 84).isActive = true
        mark.heightAnchor.constraint(equalToConstant: 84).isActive = true

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [mark, titleLabel, messageLabel, spinner, logLabel, retryButton] as [NSView] {
            stack.addArrangedSubview(view)
        }
        stack.setCustomSpacing(18, after: mark)
        stack.setCustomSpacing(14, after: messageLabel)
        stack.setCustomSpacing(18, after: logLabel)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
            messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            logLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
        ])
        showStarting(message: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("StatusView is created in code")
    }

    func showStarting(message: String?) {
        titleLabel.stringValue = "Starting \(ProductName.display)"
        messageLabel.stringValue = message ?? ""
        messageLabel.isHidden = message == nil
        logLabel.isHidden = true
        retryButton.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
    }

    func showFailure(_ text: FailureText) {
        titleLabel.stringValue = text.title
        messageLabel.stringValue = text.message
        messageLabel.isHidden = text.message.isEmpty
        logLabel.stringValue = text.log
        logLabel.isHidden = text.log.isEmpty
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        retryButton.isHidden = false
    }

    /// Stops the spinner once the view is out of sight.
    func rest() {
        spinner.stopAnimation(nil)
    }

    @objc private func retry(_ sender: Any?) {
        onRetry?()
    }

    // Clicks on the cover must not reach the page underneath.
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// A thin transparent strip over the top of the window, shown with the starting and error
/// states so there is something to grab the window by. It is hidden once the page is up:
/// the page marks its own drag handles and keeps the buttons in its top bars clickable.
final class DragStripView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            DragStripView.performTitlebarDoubleClick(in: window)
        } else {
            window.performDrag(with: event)
        }
    }

    /// Double-clicking a title bar zooms the window unless the user chose otherwise in System Settings.
    static func performTitlebarDoubleClick(in window: NSWindow) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }
}
