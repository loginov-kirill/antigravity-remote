import AppKit
import WebKit

/// Owns one web view and everything that decides what it may do: where it may navigate, what
/// leaves for the browser, dialogs, file pickers and downloads.
@MainActor
final class WebViewHost: NSObject {
    let webView: WKWebView
    /// True once the first page has finished loading.
    private(set) var isReady = false

    var onReady: (() -> Void)?
    /// The first page could not be loaded. The text is safe to show.
    var onFailure: ((String) -> Void)?
    /// The page asked to drag the window by one of its own drag regions.
    var onDragRequest: (() -> Void)?
    /// The page reported a double click on one of its drag regions.
    var onZoomRequest: (() -> Void)?

    private let policy: NavigationPolicy
    private let messageProxy: ScriptMessageProxy
    private var chrome: WindowChrome
    private var limiter = OpenRateLimiter()
    private var recentCrashes: [Date] = []

    init(config: PodConfig, chrome: WindowChrome, pageZoom: CGFloat) {
        self.policy = NavigationPolicy(origin: config.origin)
        self.chrome = chrome
        self.messageProxy = ScriptMessageProxy()

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.applicationNameForUserAgent = "PodDesktop/\(chrome.appVersion)"
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = true
        WebViewHost.allowScriptedCopy(configuration.preferences)
        configuration.userContentController.add(messageProxy, name: PageScript.messageHandlerName)
        configuration.userContentController.addUserScript(WebViewHost.userScript(chrome))

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.allowsMagnification = false
        webView.underPageBackgroundColor = Theme.background
        webView.pageZoom = pageZoom
        WebViewHost.makeBackgroundTransparent(webView)
        #if DEBUG
        webView.isInspectable = true
        #endif

        super.init()
        messageProxy.host = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    func load(_ url: URL) {
        // The address may carry the pairing token. It is never logged.
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func reload() {
        webView.reload()
    }

    /// Detaches the web view from this object so both can be released.
    func teardown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: PageScript.messageHandlerName)
        messageProxy.host = nil
        onReady = nil
        onFailure = nil
        onDragRequest = nil
        onZoomRequest = nil
    }

    /// Publishes new window measurements to the current page and to every page loaded later.
    func update(chrome: WindowChrome) {
        guard chrome != self.chrome else { return }
        self.chrome = chrome
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WebViewHost.userScript(chrome))
        webView.evaluateJavaScript(PageScript.chrome(chrome), completionHandler: nil)
    }

    /// Asks the web app to show a session. The app may still be starting, so this tries for a few seconds.
    func selectSession(_ id: String, attempt: Int = 0) {
        webView.evaluateJavaScript(PageScript.selectSession(id)) { [weak self] result, _ in
            if (result as? Bool) == true { return }
            guard attempt < 20 else {
                Log.info("The page did not take the session selection: window.__pod.selectSession is not there")
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.selectSession(id, attempt: attempt + 1)
            }
        }
    }

    // MARK: - Setup helpers

    private static func userScript(_ chrome: WindowChrome) -> WKUserScript {
        WKUserScript(source: PageScript.documentStart(chrome), injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    /// `navigator.clipboard` works on its own for the daemon origin. This switch also lets the
    /// older `document.execCommand('copy')` path work. WebKit has no public setting for it, so it
    /// is only touched when this WebKit has it. Reading the clipboard from scripts stays off.
    private static func allowScriptedCopy(_ preferences: WKPreferences) {
        guard preferences.responds(to: NSSelectorFromString("_setJavaScriptCanAccessClipboard:")) else { return }
        preferences.setValue(true, forKey: "javaScriptCanAccessClipboard")
    }

    /// Lets the dark window show through until the page paints, also during reloads.
    private static func makeBackgroundTransparent(_ webView: WKWebView) {
        guard webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) else { return }
        webView.setValue(false, forKey: "drawsBackground")
    }

    // MARK: - Leaving the app

    private func openExternally(_ url: URL) {
        guard NavigationPolicy.isSafeExternal(url) else { return }
        guard limiter.allow(at: ProcessInfo.processInfo.systemUptime) else {
            Log.info("Too many links opened at once, ignoring one")
            return
        }
        NSWorkspace.shared.open(url)
    }

    fileprivate func handleMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let command = message.body as? String else { return }
        let origin = message.frameInfo.securityOrigin
        guard origin.protocol == "http", origin.host == PodConfig.loopbackHost, origin.port == policy.origin.port else { return }
        switch command {
        case "drag": onDragRequest?()
        case "zoom": onZoomRequest?()
        default:
            if command.hasPrefix(PageScript.errorPrefix) {
                Log.error("Page: " + String(command.dropFirst(PageScript.errorPrefix.count).prefix(400)))
            }
        }
    }

    private var visibleWindow: NSWindow? {
        guard let window = webView.window, window.isVisible else { return nil }
        return window
    }
}

/// Breaks the retain cycle between the web view's content controller and the host.
private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var host: WebViewHost?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.handleMessage(message)
    }
}

// MARK: - Navigation

extension WebViewHost: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        let decision = policy.decide(
            url: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
            opensNewWindow: navigationAction.targetFrame == nil
        )
        switch decision {
        case .allow:
            decisionHandler(.allow)
        case .openExternally(let url):
            openExternally(url)
            decisionHandler(.cancel)
        case .cancel:
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        // Anything the web view cannot display becomes a download instead of a blank page.
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let firstLoad = !isReady
        isReady = true
        // WebKit reports the navigation as finished before the page's own script has run,
        // so the facts are read a moment later, when the web app is up.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            self?.logPageFacts()
        }
        if firstLoad { onReady?() }
    }

    private func logPageFacts() {
        webView.evaluateJavaScript(PageScript.diagnostics) { result, _ in
            let facts = result as? [String: Any] ?? [:]
            func yesNo(_ key: String) -> String { (facts[key] as? Bool) == true ? "yes" : "no" }
            let inset = (facts["titlebarInset"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "not set"
            Log.info(
                "Page loaded (desktop class: \(yesNo("desktopClass")), titlebar inset: \(inset), "
                    + "secure context: \(yesNo("secureContext")), clipboard: \(yesNo("clipboard")), "
                    + "session bridge: \(yesNo("sessionBridge")), pairing fragment consumed: \(yesNo("fragmentConsumed")))"
            )
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let failure = error as NSError
        // Cancelled loads and loads that turned into a download are not failures.
        if failure.domain == NSURLErrorDomain, failure.code == NSURLErrorCancelled { return }
        if failure.domain == "WebKitErrorDomain", failure.code == 102 { return }
        Log.error("The page could not be loaded (\(failure.domain) \(failure.code))")
        if !isReady { onFailure?(failure.localizedDescription) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain, failure.code == NSURLErrorCancelled { return }
        Log.error("The page stopped loading (\(failure.domain) \(failure.code))")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        recentCrashes = recentCrashes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard recentCrashes.count <= 3 else {
            Log.error("The page process keeps stopping, giving up on reloading it")
            onFailure?("The page stopped working several times in a row.")
            return
        }
        Log.info("The page process stopped, reloading")
        webView.reload()
    }
}

// MARK: - Windows, dialogs, file pickers

extension WebViewHost: WKUIDelegate {
    /// There are no pop-up windows: whatever asked for one opens in the default browser.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            openExternally(url)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let window = visibleWindow else {
            completionHandler()
            return
        }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        Task { @MainActor in
            _ = await alert.beginSheetModal(for: window)
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard let window = visibleWindow else {
            completionHandler(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        Task { @MainActor in
            let response = await alert.beginSheetModal(for: window)
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard let window = visibleWindow else {
            completionHandler(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        Task { @MainActor in
            let response = await alert.beginSheetModal(for: window)
            completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    /// `<input type=file>`
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor ([URL]?) -> Void
    ) {
        guard let window = visibleWindow else {
            completionHandler(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.resolvesAliases = true
        Task { @MainActor in
            let response = await panel.beginSheetModal(for: window)
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }
}

// MARK: - Downloads

extension WebViewHost: WKDownloadDelegate {
    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor (URL?) -> Void
    ) {
        guard let window = visibleWindow else {
            completionHandler(nil)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        Task { @MainActor in
            let answer = await panel.beginSheetModal(for: window)
            guard answer == .OK, let destination = panel.url else {
                completionHandler(nil)
                return
            }
            // The panel already asked before replacing a file, and a download needs a free path.
            try? FileManager.default.removeItem(at: destination)
            completionHandler(destination)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain, failure.code == NSURLErrorCancelled { return }
        Log.error("A download failed (\(failure.domain) \(failure.code))")
        NSSound.beep()
    }
}
