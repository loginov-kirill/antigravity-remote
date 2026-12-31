import AppKit

/// Ties the pieces together: daemon lifecycle, the window, the menu bar item and notifications.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private enum Stage {
        case starting
        case ready
        case failed
    }

    private let config: PodConfig
    private let options: LaunchOptions
    private let appVersion: String
    private let client: DaemonClient
    private let supervisor: DaemonSupervisor
    private let monitor: SessionMonitor

    private var windowController: MainWindowController!
    private var statusItem: StatusItemController!
    private var hud: HudController!
    private var notifier: Notifier?

    private var stage = Stage.starting
    private var bootstrapTask: Task<Void, Never>?
    /// Waits out the backoff between two automatic recovery attempts.
    private var recoveryTask: Task<Void, Never>?
    /// Failed attempts in a row, for the backoff. Reset by a page that loads.
    private var recoveryAttempts = 0
    /// The token the current page was paired with.
    private var pairedToken: Secret?
    private var summary = AttentionSummary()
    private var signalSources: [DispatchSourceSignal] = []
    private var activity: NSObjectProtocol?
    private var isTerminating = false
    /// The last line written about the sessions, so the same counts are not logged again.
    private var loggedCounts: String?
    /// A session link that started the app, kept until there is a window to show it in.
    private var linkedSessionId: String?

    init(config: PodConfig, options: LaunchOptions, appVersion: String) {
        self.config = config
        self.options = options
        self.appVersion = appVersion
        client = DaemonClient(config: config)
        supervisor = DaemonSupervisor(config: config, client: client, environment: ProcessInfo.processInfo.environment)
        monitor = SessionMonitor(client: client, tokenFile: config.tokenFile)
        super.init()
    }

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = MainMenu.build(target: self)

        windowController = MainWindowController(config: config, appVersion: appVersion)
        windowController.onRetry = { [weak self] in
            self?.recoveryAttempts = 0
            self?.bootstrap()
        }
        windowController.onPageReady = { [weak self] in self?.pageDidLoad() }
        windowController.onPageFailure = { [weak self] reason in self?.fail(.pageLoad(reason)) }

        statusItem = StatusItemController()
        statusItem.onOpen = { [weak self] in self?.showMainWindow() }
        statusItem.onSelectSession = { [weak self] id in self?.openSession(id) }
        statusItem.onCopyPairingLink = { [weak self] in self?.copyPairingLink() }
        statusItem.onToggleWidget = { [weak self] in self?.hud.toggleVisible() }
        statusItem.onQuit = { NSApp.terminate(nil) }

        hud = HudController()
        hud.onOpen = { [weak self] in self?.showMainWindow() }
        hud.onSelectSession = { [weak self] id in self?.openSession(id) }
        hud.onCopyPairingLink = { [weak self] in self?.copyPairingLink() }
        hud.onPreferencesChange = { [weak self] in self?.refreshStatusItem() }
        hud.onQuit = { NSApp.terminate(nil) }

        if Notifier.isAvailable {
            let notifier = Notifier()
            notifier.onOpenSession = { [weak self] id in self?.openSession(id) }
            self.notifier = notifier
        }

        monitor.onUpdate = { [weak self] update in self?.apply(update) }
        monitor.onReachabilityChange = { [weak self] _ in self?.refreshStatusItem() }
        monitor.onTokenChange = { [weak self] _ in self?.tokenDidChange() }
        monitor.onTick = { [weak self] in self?.checkOwnDaemon() }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(machineWillSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(machineDidWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)

        installSignalHandlers()
        // Watching sessions is the point of running in the menu bar, so do not let App Nap slow
        // the polling down while the window is hidden. The Mac may still go to sleep.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Watching \(ProductName.display) sessions"
        )

        Log.info("\(ProductName.display) desktop \(appVersion) started (port \(config.port), window \(options.startHidden ? "hidden" : "shown"))")
        if !options.startHidden {
            windowController.showAtLaunch()
        }
        if let id = options.initialSessionId {
            windowController.selectSession(id)
        }
        bootstrap()
        if let id = linkedSessionId {
            linkedSessionId = nil
            openSession(id)
        }
        statusItem.logPlacement()
        hud.logPlacement()
        notifier?.logPermission()
    }

    /// `agentpod://session/<id>`, sent by the HUD. A link that starts the app arrives before
    /// `applicationDidFinishLaunching`, when there is no window yet.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let id = urls.lazy.compactMap(DeepLink.sessionId(from:)).first else {
            Log.info("Ignored a link that does not name a session")
            return
        }
        if windowController == nil {
            linkedSessionId = id
        } else {
            openSession(id)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Clicking the Dock icon brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    // MARK: - Startup sequence

    /// Makes sure a daemon answers, reads the token and loads the paired page.
    /// Also what Retry and a reload after an outage run.
    private func bootstrap() {
        bootstrapTask?.cancel()
        recoveryTask?.cancel()
        recoveryTask = nil
        monitor.stop()
        stage = .starting
        windowController.showStarting(message: nil)
        bootstrapTask = Task { [weak self] in
            await self?.runBootstrap()
        }
    }

    private func runBootstrap() async {
        do {
            let ping = try await supervisor.ensureRunning { [weak self] in
                Log.info("No daemon answered, starting one")
                self?.windowController.showStarting(message: "Starting the \(ProductName.display) daemon. The first start can take a moment.")
            }
            try Task.checkCancellation()
            Log.info("Daemon is up (version \(ping.podVersion ?? "unknown"), started by this app: \(supervisor.ownsDaemon ? "yes" : "no"))")

            let token: Secret
            do {
                token = try TokenStore.read(from: config.tokenFile)
            } catch {
                throw StartupFailure.token((error as? TokenError) ?? .unreadable)
            }
            pairedToken = token
            windowController.loadPaired(config.pairedURL(token: token))
            monitor.start(token: token)
        } catch let failure as StartupFailure {
            fail(failure)
        } catch {
            // Cancelled: a newer attempt is already running.
        }
    }

    private func pageDidLoad() {
        stage = .ready
        recoveryAttempts = 0
    }

    private func fail(_ failure: StartupFailure) {
        guard !isTerminating else { return }
        stage = .failed
        monitor.stop()
        let text = FailureText.describe(failure, config: config)
        Log.error("\(text.title): \(text.message)")
        windowController.showFailure(text)
        scheduleRecovery()
    }

    /// Pairing is meant to hold: a daemon that stopped, a page that would not load or a Mac that
    /// lost the port are all temporary, so the app starts over by itself instead of waiting for
    /// the Retry button. The backoff grows to half a minute and never gives up.
    private func scheduleRecovery() {
        guard !isTerminating else { return }
        recoveryTask?.cancel()
        let attempt = recoveryAttempts
        recoveryAttempts += 1
        let seconds = min(30, 2 << min(attempt, 4))
        Log.info("Trying again in \(seconds)s")
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            guard let self, !self.isTerminating, self.stage == .failed else { return }
            self.bootstrap()
        }
    }

    /// The daemon this app started has exited on its own.
    private func checkOwnDaemon() {
        guard !isTerminating, stage != .starting, let failure = supervisor.takeUnexpectedExit() else { return }
        fail(failure)
    }

    // MARK: - Session updates

    private func apply(_ update: SessionMonitor.Update) {
        // Only the counts are worth a line. What a running session is doing changes every poll.
        let counts = update.summary
        let line = "Sessions: \(counts.waiting.count) waiting, \(counts.runningCount) running, \(counts.failed.count) failed, \(counts.finished.count) finished"
        if line != loggedCounts {
            loggedCounts = line
            Log.info(line)
        }
        summary = update.summary
        refreshStatusItem()
        let waiting = update.summary.waiting.count
        NSApp.dockTile.badgeLabel = waiting > 0 ? String(waiting) : nil

        guard let notifier else { return }
        notifier.clear(sessionIds: update.changes.cleared)
        // Nothing to tell when the user is already looking at the window.
        guard !windowController.isVisibleToUser else { return }
        for event in update.changes.events where NotificationText.isEnabled(event.kind, settings: update.settings) {
            notifier.post(event)
        }
    }

    private func refreshStatusItem() {
        statusItem.update(summary: summary, isReachable: monitor.isReachable)
        statusItem.isWidgetVisible = hud.isVisible
        hud.update(summary: summary, isReachable: monitor.isReachable)
        if !monitor.isReachable { NSApp.dockTile.badgeLabel = nil }
    }

    /// The token was rotated. Pair the page again when the user is not in the middle of using it.
    /// Otherwise the next reload, or the next time the window is opened, does it.
    private func tokenDidChange() {
        guard stage == .ready, !windowController.isVisibleToUser else { return }
        repairIfTokenChanged()
    }

    @discardableResult
    private func repairIfTokenChanged() -> Bool {
        guard stage == .ready, let token = try? TokenStore.read(from: config.tokenFile), token != pairedToken else {
            return false
        }
        Log.info("The pairing token changed, pairing the page again")
        bootstrap()
        return true
    }

    // MARK: - Window

    private func showMainWindow() {
        let wasVisible = windowController.window.isVisible
        windowController.show()
        guard stage == .ready else { return }
        if !monitor.isReachable {
            // The daemon went away while the window was closed. Bring it back.
            bootstrap()
        } else if !wasVisible {
            repairIfTokenChanged()
        }
    }

    private func openSession(_ id: String) {
        showMainWindow()
        windowController.selectSession(id)
    }

    // MARK: - Menu actions

    @objc func openMainWindow(_ sender: Any?) {
        showMainWindow()
    }

    @objc func reloadPage(_ sender: Any?) {
        switch stage {
        case .starting:
            return
        case .failed:
            bootstrap()
        case .ready:
            Task { [weak self] in
                guard let self else { return }
                let answer = await self.client.ping()
                guard self.stage == .ready else { return }
                guard case .pod = answer else {
                    // The daemon is gone. Reloading would only show an error page, so start over.
                    self.bootstrap()
                    return
                }
                if !self.repairIfTokenChanged() {
                    self.windowController.reloadPage()
                }
            }
        }
    }

    @objc func toggleStatusWidget(_ sender: Any?) {
        hud.toggleVisible()
    }

    @objc func zoomIn(_ sender: Any?) {
        windowController.zoomIn()
    }

    @objc func zoomOut(_ sender: Any?) {
        windowController.zoomOut()
    }

    @objc func actualSize(_ sender: Any?) {
        windowController.resetZoom()
    }

    // MARK: - Phone pairing

    private func copyPairingLink() {
        Task { [weak self] in
            guard let self else { return }
            guard let token = try? TokenStore.read(from: self.config.tokenFile) else {
                self.inform("\(ProductName.display) is not running", "Open \(ProductName.display) first, then copy the pairing link again.")
                return
            }
            do {
                let pairing = try await self.client.pairing(token: token)
                guard let link = pairing.bestRemoteLink else {
                    self.inform(
                        "Remote access is off",
                        "A phone can only reach this Mac when remote access is turned on. Turn it on in the \(ProductName.display) settings, then copy the link again."
                    )
                    return
                }
                AppDelegate.copySecret(link)
                self.statusItem.flash("Copied")
            } catch DaemonError.http(404) {
                self.inform("Pairing links are not available", "This version of the \(ProductName.display) daemon cannot create pairing links yet.")
            } catch {
                self.inform("\(ProductName.display) did not answer", "Open \(ProductName.display) and try again.")
            }
        }
    }

    /// Puts a link that carries the token on the clipboard, marked so that clipboard history
    /// tools leave it alone. The link itself is never logged.
    private static func copySecret(_ text: String) {
        let entry = NSPasteboardItem()
        entry.setString(text, forType: .string)
        entry.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([entry])
    }

    /// The alert waits for its button in a nested run loop, so it is started from the run loop
    /// and not from a main actor task. Session polling keeps going while it is open.
    private func inform(_ title: String, _ text: String) {
        MainRunLoop.perform {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.addButton(withTitle: "OK")
            NSApp.activate()
            alert.runModal()
        }
    }

    // MARK: - Sleep and wake

    @objc private func machineWillSleep(_ notification: Notification) {
        monitor.pause()
    }

    @objc private func machineDidWake(_ notification: Notification) {
        monitor.resume()
        // The daemon or the page may not have survived the sleep. The web app heals its own
        // socket; a shell that is already on the failure screen needs the push.
        if stage == .failed {
            recoveryAttempts = 0
            bootstrap()
        }
    }

    // MARK: - Quitting

    /// `kill <pid>` and Ctrl+C should quit like the menu does, so a daemon this app started
    /// is stopped on every way out.
    private func installSignalHandlers() {
        signalSources = [SIGTERM, SIGINT].map { number in
            SignalWatcher.watch(number) { NSApp.terminate(nil) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        bootstrapTask?.cancel()
        recoveryTask?.cancel()
        monitor.stop()
        // Only a daemon this app started is stopped. One that was already running stays up.
        guard supervisor.child != nil else {
            Log.info("Quitting (the daemon was not started by this app and keeps running)")
            return .terminateNow
        }
        Log.info("Quitting, stopping the daemon this app started")
        windowController.window.orderOut(nil)
        // Done right here, on purpose. Nothing else has to happen in this app any more, and a
        // wait that depends on other work getting scheduled could leave the daemon running.
        supervisor.stopBlocking(grace: 5)
        Log.info("The daemon has stopped")
        return .terminateNow
    }

    /// The View menu shows whether the status widget is on.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleStatusWidget(_:)) {
            item.state = hud.isVisible ? .on : .off
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        supervisor.stopBlocking(grace: 2)
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
}
