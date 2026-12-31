import AppKit
import WebKit

/// The one main window: the web app edge to edge, and a cover for the starting and error states.
/// While the cover shows, a strip where the title bar would be drags the window. Once the page is
/// up it marks its own drag handles (its top bars), so its buttons up there stay clickable.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow

    var onRetry: (() -> Void)? {
        didSet { statusView.onRetry = onRetry }
    }
    /// The first page of a load finished.
    var onPageReady: (() -> Void)?
    /// The first page of a load failed. The text is safe to show.
    var onPageFailure: ((String) -> Void)?

    private let config: PodConfig
    private let appVersion: String
    private let container = NSView()
    private let statusView = StatusView()
    private let dragStrip = DragStripView()
    private var host: WebViewHost?
    private var pendingSessionId: String?
    private var pageZoom: CGFloat
    private var hideAfterFullScreen = false
    /// Counts every time the cover is shown, so a fade that started earlier cannot hide it again.
    private var coverGeneration = 0

    private static let zoomDefaultsKey = "PodPageZoom"
    private static let zoomSteps: [CGFloat] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    private static let fallbackTitlebarHeight: CGFloat = 28
    /// Height of the page's top bars in CSS pixels. The window buttons are centered in it.
    private static let pageTopBarHeight: CGFloat = 44

    init(config: PodConfig, appVersion: String) {
        self.config = config
        self.appVersion = appVersion
        let savedZoom = UserDefaults.standard.double(forKey: MainWindowController.zoomDefaultsKey)
        pageZoom = (0.5...3).contains(savedZoom) ? CGFloat(savedZoom) : 1

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        super.init()

        window.title = ProductName.display
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = false
        window.backgroundColor = Theme.background
        window.minSize = NSSize(width: 920, height: 580)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self

        container.wantsLayer = true
        container.layer?.backgroundColor = Theme.background.cgColor
        container.frame = NSRect(origin: .zero, size: window.frame.size)
        window.contentView = container

        statusView.frame = container.bounds
        statusView.autoresizingMask = [.width, .height]
        container.addSubview(statusView)

        let stripHeight = titlebarHeight()
        dragStrip.frame = NSRect(x: 0, y: container.bounds.height - stripHeight, width: container.bounds.width, height: stripHeight)
        dragStrip.autoresizingMask = [.width, .minYMargin]
        container.addSubview(dragStrip, positioned: .above, relativeTo: statusView)

        window.center()
        // Restores the frame saved by an earlier launch, when there is one.
        window.setFrameAutosaveName("PodMainWindow")
        layoutWindowButtons()
    }

    // MARK: - Showing and hiding

    /// True when the user can see the window right now, so a notification would add nothing.
    var isVisibleToUser: Bool {
        NSApp.isActive && window.isVisible && !window.isMiniaturized
    }

    /// Brings the window to the front on request of the user.
    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Shows the window at launch without taking focus away from another app.
    func showAtLaunch() {
        window.makeKeyAndOrderFront(nil)
    }

    func hide() {
        if window.styleMask.contains(.fullScreen) {
            hideAfterFullScreen = true
            window.toggleFullScreen(nil)
        } else {
            window.orderOut(nil)
        }
    }

    // MARK: - States

    func showStarting(message: String?) {
        statusView.showStarting(message: message)
        revealStatus()
    }

    func showFailure(_ text: FailureText) {
        discardPage()
        statusView.showFailure(text)
        revealStatus()
    }

    /// Loads the paired address in a fresh web view. A fresh view guarantees a real page load,
    /// where reusing one could turn into a jump inside the already loaded document.
    func loadPaired(_ url: URL) {
        discardPage()
        let host = WebViewHost(config: config, chrome: measureChrome(), pageZoom: pageZoom)
        host.onReady = { [weak self] in self?.pageDidLoad() }
        host.onFailure = { [weak self] reason in self?.onPageFailure?(reason) }
        host.onDragRequest = { [weak self] in self?.dragFromPage() }
        host.onZoomRequest = { [weak self] in
            guard let self else { return }
            DragStripView.performTitlebarDoubleClick(in: self.window)
        }
        host.webView.frame = container.bounds
        host.webView.autoresizingMask = [.width, .height]
        container.addSubview(host.webView, positioned: .below, relativeTo: statusView)
        self.host = host
        host.load(url)
    }

    var hasPage: Bool { host != nil }

    func reloadPage() {
        host?.reload()
    }

    /// Shows a session in the web app, now or as soon as the page is ready.
    func selectSession(_ id: String) {
        if let host, host.isReady {
            host.selectSession(id)
        } else {
            pendingSessionId = id
        }
    }

    // MARK: - Page zoom

    func zoomIn() {
        setPageZoom(MainWindowController.zoomSteps.first(where: { $0 > pageZoom + 0.001 }) ?? pageZoom)
    }

    func zoomOut() {
        setPageZoom(MainWindowController.zoomSteps.last(where: { $0 < pageZoom - 0.001 }) ?? pageZoom)
    }

    func resetZoom() {
        setPageZoom(1)
    }

    private func setPageZoom(_ zoom: CGFloat) {
        pageZoom = zoom
        UserDefaults.standard.set(Double(zoom), forKey: MainWindowController.zoomDefaultsKey)
        host?.webView.pageZoom = zoom
        layoutWindowButtons()
        // The insets are in CSS pixels, which change size with the zoom.
        host?.update(chrome: measureChrome())
    }

    // MARK: - Internals

    private func pageDidLoad() {
        let generation = coverGeneration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            statusView.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.coverGeneration == generation else { return }
                self.statusView.isHidden = true
                self.statusView.rest()
            }
        }
        // From here on the page handles dragging through its own top bars.
        dragStrip.isHidden = true
        if let host {
            window.makeFirstResponder(host.webView)
            if let id = pendingSessionId {
                pendingSessionId = nil
                host.selectSession(id)
            }
        }
        onPageReady?()
    }

    private func revealStatus() {
        coverGeneration += 1
        statusView.isHidden = false
        statusView.alphaValue = 1
        dragStrip.isHidden = window.styleMask.contains(.fullScreen)
    }

    private func discardPage() {
        guard let host else { return }
        host.teardown()
        host.webView.removeFromSuperview()
        self.host = nil
    }

    private func titlebarHeight() -> CGFloat {
        let height = window.frame.height - window.contentLayoutRect.height
        return (20...60).contains(height) ? height.rounded() : MainWindowController.fallbackTitlebarHeight
    }

    /// Measures what the page has to leave room for, in CSS pixels at the current zoom.
    private func measureChrome() -> WindowChrome {
        var chrome = WindowChrome()
        chrome.appVersion = appVersion
        chrome.isFullScreen = window.styleMask.contains(.fullScreen)
        chrome.titlebarInset = Int((titlebarHeight() / pageZoom).rounded(.up))
        if let zoomButton = window.standardWindowButton(.zoomButton) {
            let edge = zoomButton.convert(zoomButton.bounds, to: nil).maxX
            if (40...160).contains(edge) {
                chrome.trafficLightInset = Int(((edge + 14) / pageZoom).rounded(.up))
            }
        }
        return chrome
    }

    /// Moves the close, minimize and zoom buttons down so they sit in the middle of the page's
    /// top bar, which is taller than a plain title bar. AppKit puts them back on every title bar
    /// layout, so this runs again after a resize and after leaving full screen.
    private func layoutWindowButtons() {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let center = MainWindowController.pageTopBarHeight * pageZoom / 2
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind), let bar = button.superview else { continue }
            let height = button.frame.height
            let wanted = bar.isFlipped ? center - height / 2 : bar.bounds.height - center - height / 2
            // Stay inside the title bar view, or the buttons stop taking clicks.
            let y = min(max(wanted, 0), max(bar.bounds.height - height, 0))
            if abs(button.frame.origin.y - y) > 0.5 {
                button.setFrameOrigin(NSPoint(x: button.frame.origin.x, y: y))
            }
        }
    }

    /// Starts a window drag for a drag region the page marked itself.
    private func dragFromPage() {
        guard NSEvent.pressedMouseButtons & 1 == 1 else { return }
        if let current = NSApp.currentEvent, current.type == .leftMouseDown || current.type == .leftMouseDragged {
            window.performDrag(with: current)
            return
        }
        // The click was handled in the page process, so the event may be gone by now. Rebuild it.
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: window.mouseLocationOutsideOfEventStream,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) else { return }
        window.performDrag(with: event)
    }

    // MARK: - NSWindowDelegate

    /// Closing only hides the window. The app keeps running in the menu bar.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    func windowDidResize(_ notification: Notification) {
        layoutWindowButtons()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        layoutWindowButtons()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        dragStrip.isHidden = true
        var chrome = measureChrome()
        chrome.isFullScreen = true
        host?.update(chrome: chrome)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        dragStrip.isHidden = statusView.isHidden
        layoutWindowButtons()
        var chrome = measureChrome()
        chrome.isFullScreen = false
        host?.update(chrome: chrome)
        if hideAfterFullScreen {
            hideAfterFullScreen = false
            window.orderOut(nil)
        }
    }
}
