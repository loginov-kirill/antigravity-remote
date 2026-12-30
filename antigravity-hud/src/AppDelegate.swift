import AppKit
import Combine
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static weak var shared: AppDelegate?

    private var statusItem: NSStatusItem!
    private var panelController: HUDPanelController!
    private var cancellables = Set<AnyCancellable>()
    private let menu = NSMenu()
    private var appNapActivity: NSObjectProtocol?

    private let launchAgentLabel = "com.solotounicorn.AntigravityHUD"

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.accessory)

        // Prevent macOS App Nap from suspending our monitor timers when the HUD window auto-hides
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Monitor active Antigravity chats in real time"
        )

        setupStatusItem()
        panelController = HUDPanelController(
            monitor: AntigravityMonitor.shared,
            settings: HUDSettings.shared
        )

        AntigravityMonitor.shared.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusButtonAppearance()
            }
            .store(in: &cancellables)

        CloudFleetMonitor.shared.$activeItems
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusButtonAppearance()
            }
            .store(in: &cancellables)

        ClaudeCodeMonitor.shared.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusButtonAppearance()
            }
            .store(in: &cancellables)

        HUDSettings.shared.$agentProvider
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateStatusButtonAppearance() }
            }
            .store(in: &cancellables)

        HUDSettings.shared.$showCloudAgentsInHUD
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusButtonAppearance()
                WatchBridgeServer.shared.broadcastStatusUpdate()
            }
            .store(in: &cancellables)

        HUDSettings.shared.$hudFleetScope
            .receive(on: RunLoop.main)
            .sink { _ in
                WatchBridgeServer.shared.broadcastStatusUpdate()
            }
            .store(in: &cancellables)

        HUDSettings.shared.$isMuted
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusButtonAppearance()
            }
            .store(in: &cancellables)

        VoiceWakeManager.shared.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusButtonAppearance()
            }
            .store(in: &cancellables)

        _ = VoiceSiriPanelController.shared
        AntigravityMonitor.shared.start()
        AntigravitySidebarPatcher.shared.start()
        WatchBridgeServer.shared.start()
        RemoteTunnelManager.shared.startIfEnabled()
        CloudFleetMonitor.shared.start()
        ClaudeCodeRuntime.shared.reattachDetachedSessions()
        ClaudeCodeMonitor.shared.start()
        QuotaBurnMonitor.shared.start()
        AntigravityMonitor.shared.updateSleepAssertion()
        LocalPortsMonitor.shared.start()
        // Local crash visibility: kqueue watch on ~/Library/Logs/DiagnosticReports plus the
        // dirty-exit marker. It clears the marker itself on NSApplication.willTerminate.
        CrashReportMonitor.shared.start()
        VoiceWakeManager.shared.startIfEnabled()
        Task { await AnalyticsEngine.shared.startBackgroundSync() }
        updateStatusButtonAppearance()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MacWalkAndTalkSessionController.shared.stopMacSession()
        VoiceWakeManager.shared.stop()
        Task { await AnalyticsEngine.shared.stop() }
        LocalPortsMonitor.shared.stop()
        QuotaBurnMonitor.shared.stop()
        CloudFleetMonitor.shared.stop()
        ClaudeCodeMonitor.shared.stop()
        RemoteTunnelManager.shared.stop()
        WatchBridgeServer.shared.stop()
        AntigravitySidebarPatcher.shared.stop()
        AntigravityMonitor.shared.stop()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme?.lowercased() == "antigravity-hud" else { continue }
            let host = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
            if host == "walk-talk" || host == "walktalk" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let autoStart = comps?.queryItems?.first(where: { $0.name == "start" })?.value != "0"
                MacWalkAndTalkWindowController.shared.show(autoStart: autoStart)
            } else if host == "orbit" || host == "voice" || host == "summon" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                if let text = comps?.queryItems?.first(where: { $0.name == "text" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    Task { _ = await VoiceWakeManager.shared.dispatchExternalVoiceText(text) }
                } else {
                    VoiceWakeManager.shared.summonManually(fromExternalTrigger: true)
                }
            }
        }
    }

    // MARK: - Status Bar Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateStatusButtonAppearance()
    }

    private func updateStatusButtonAppearance() {
        guard let button = statusItem.button else { return }
        let monitor = AntigravityMonitor.shared
        let cloud = CloudFleetMonitor.shared
        let claude = ClaudeCodeMonitor.shared
        let isClaudeMode = HUDSettings.shared.isClaudeCodeMode
        let includeCloud = !isClaudeMode && HUDSettings.shared.showCloudAgentsInHUD
        let combinedWaiting = isClaudeMode ? claude.waitingCount : monitor.waitingCount + (includeCloud ? cloud.waitingCount : 0)
        let combinedActive = isClaudeMode ? claude.activeCount : monitor.activeCount + (includeCloud ? (cloud.runningCount + cloud.waitingCount) : 0)
        let hasAnyItems = isClaudeMode ? !claude.items.isEmpty : (!monitor.items.isEmpty || (includeCloud && !cloud.activeItems.isEmpty))

        let symbolName: String
        if VoiceWakeManager.shared.phase.isOverlayVisible {
            symbolName = "waveform"
        } else if combinedWaiting > 0 {
            symbolName = "exclamationmark.bubble.fill"
        } else if combinedActive > 0 {
            symbolName = "sparkles"
        } else if hasAnyItems {
            symbolName = "checkmark.circle.fill"
        } else {
            symbolName = "sparkles"
        }

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Antigravity HUD")?.withSymbolConfiguration(config) {
            img.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
        }

        if combinedActive > 0 {
            button.title = " \(combinedActive)"
        } else {
            button.title = ""
        }

        // Keep tooltip nil: updating NSStatusBarButton.toolTip periodically triggers a macOS AppKit bug
        // where a ghost tooltip gets stuck floating near the mouse cursor.
        button.toolTip = nil
    }

    // MARK: - Dynamic Menu Construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let settings = HUDSettings.shared
        let monitor = AntigravityMonitor.shared
        let waitingCount = monitor.waitingCount + ClaudeCodeMonitor.shared.waitingCount
        let completedCount = monitor.completedCount + ClaudeCodeMonitor.shared.completedCount

        let providerItem = NSMenuItem(
            title: "Default Launch Engine: \(settings.agentProvider.label) (switch to \(settings.agentProvider.toggled.label))",
            action: #selector(toggleAgentProvider),
            keyEquivalent: ""
        )
        providerItem.target = self
        menu.addItem(providerItem)
        menu.addItem(.separator())

        if waitingCount > 0 {
            let openWaiting = NSMenuItem(
                title: "🟠 Open Waiting Chat (\(waitingCount))",
                action: #selector(openNextWaitingChat),
                keyEquivalent: ""
            )
            openWaiting.target = self
            menu.addItem(openWaiting)
        }

        if completedCount > 0 {
            let openCompleted = NSMenuItem(
                title: "🟢 Open Completed Chat (\(completedCount))",
                action: #selector(openNextCompletedChat),
                keyEquivalent: ""
            )
            openCompleted.target = self
            menu.addItem(openCompleted)
        }

        if waitingCount > 0 || completedCount > 0 {
            menu.addItem(.separator())
        }

        let toggleHUD = NSMenuItem(
            title: "Show Widget",
            action: #selector(toggleHUDVisible),
            keyEquivalent: ""
        )
        toggleHUD.target = self
        toggleHUD.state = settings.isHUDVisible ? .on : .off
        menu.addItem(toggleHUD)

        let posItem = NSMenuItem(
            title: "Position: \(settings.dockPosition.shortLabel)",
            action: nil,
            keyEquivalent: ""
        )
        let posSubmenu = NSMenu()
        for pos in HUDDockPosition.allCases {
            let item = NSMenuItem(
                title: pos.label,
                action: #selector(selectDockPosition(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = pos.rawValue
            item.state = (settings.dockPosition == pos) ? .on : .off
            posSubmenu.addItem(item)
        }
        posSubmenu.addItem(.separator())
        let resetPosItem = NSMenuItem(
            title: "Reset Position",
            action: #selector(resetHUDPosition),
            keyEquivalent: ""
        )
        resetPosItem.target = self
        posSubmenu.addItem(resetPosItem)
        posItem.submenu = posSubmenu
        menu.addItem(posItem)

        if settings.dockPosition.isDocked {
            let toggleHover = NSMenuItem(
                title: "Expand Drawer on Hover",
                action: #selector(toggleExpandOnHover),
                keyEquivalent: ""
            )
            toggleHover.target = self
            toggleHover.state = settings.expandDockedOnHover ? .on : .off
            menu.addItem(toggleHover)

            let togglePinDrawer = NSMenuItem(
                title: "Keep Drawer Pinned Open",
                action: #selector(togglePinDockedDrawer),
                keyEquivalent: ""
            )
            togglePinDrawer.target = self
            togglePinDrawer.state = settings.isDrawerPinnedOpen ? .on : .off
            menu.addItem(togglePinDrawer)
        } else {
            let togglePill = NSMenuItem(
                title: "Compact Mini-Pill",
                action: #selector(toggleCompactPill),
                keyEquivalent: ""
            )
            togglePill.target = self
            togglePill.state = settings.isCollapsedToPill ? .on : .off
            menu.addItem(togglePill)
        }

        let toggleExpandList = NSMenuItem(
            title: "Expand All Chats",
            action: #selector(toggleExpandedList),
            keyEquivalent: ""
        )
        toggleExpandList.target = self
        toggleExpandList.state = settings.isListExpanded ? .on : .off
        menu.addItem(toggleExpandList)

        let toggleClickThrough = NSMenuItem(
            title: "Click-through Mode",
            action: #selector(toggleClickThroughMode),
            keyEquivalent: ""
        )
        toggleClickThrough.target = self
        toggleClickThrough.state = settings.isClickThrough ? .on : .off
        menu.addItem(toggleClickThrough)

        if !settings.dockPosition.isDocked {
            let togglePinOnTop = NSMenuItem(
                title: "Always on Top",
                action: #selector(togglePinOnTopMode),
                keyEquivalent: ""
            )
            togglePinOnTop.target = self
            togglePinOnTop.state = settings.isPinnedOnTop ? .on : .off
            menu.addItem(togglePinOnTop)
        }

        let toggleMute = NSMenuItem(
            title: "Mute Sounds",
            action: #selector(toggleMuteSounds),
            keyEquivalent: ""
        )
        toggleMute.target = self
        toggleMute.state = settings.isMuted ? .on : .off
        menu.addItem(toggleMute)

        menu.addItem(.separator())

        let wakeLabel = settings.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Orbit"
            : settings.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let summonVoiceItem = NSMenuItem(
            title: "🎙️ Summon \"\(wakeLabel)\" Voice Chat",
            action: #selector(summonVoiceAssistantNow),
            keyEquivalent: ""
        )
        summonVoiceItem.target = self
        menu.addItem(summonVoiceItem)

        let toggleVoiceWake = NSMenuItem(
            title: "Always-On Mic for \"\(wakeLabel)\"",
            action: #selector(toggleVoiceWakeMode),
            keyEquivalent: ""
        )
        toggleVoiceWake.target = self
        toggleVoiceWake.state = settings.voiceWakeEnabled ? .on : .off
        menu.addItem(toggleVoiceWake)

        let macLive = MacWalkAndTalkSessionController.shared.isLiveOnMac
        let wtActive = macLive || WalkAndTalkEngine.shared.isSessionActive
        let openWalkTalkItem = NSMenuItem(
            title: wtActive ? "🎧 Walk-and-Talk Dispatcher… (Live)" : "🎧 Walk-and-Talk Dispatcher…",
            action: #selector(openWalkAndTalkWindow),
            keyEquivalent: ""
        )
        openWalkTalkItem.target = self
        menu.addItem(openWalkTalkItem)

        let toggleMacWalkTalkItem = NSMenuItem(
            title: macLive ? "Stop Walk-and-Talk Mic on Mac" : "Start Walk-and-Talk Live on Mac",
            action: #selector(toggleWalkAndTalkSession),
            keyEquivalent: ""
        )
        toggleMacWalkTalkItem.target = self
        toggleMacWalkTalkItem.state = macLive ? .on : .off
        menu.addItem(toggleMacWalkTalkItem)

        menu.addItem(.separator())

        let devPorts = LocalPortsMonitor.shared.devPorts
        let portsMenuItem = NSMenuItem(
            title: devPorts.isEmpty ? "🌐 Local Ports (none)" : "🌐 Local Ports (\(devPorts.count))",
            action: nil,
            keyEquivalent: ""
        )
        let portsSubmenu = NSMenu()
        if devPorts.isEmpty {
            let emptyItem = NSMenuItem(title: "No local dev servers detected", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            portsSubmenu.addItem(emptyItem)
        } else {
            for portInfo in devPorts.prefix(12) {
                let statusIcon = portInfo.tunnelURL != nil ? "🌐" : "🟢"
                let projSuffix = portInfo.projectName.map { " · \($0)" } ?? ""
                let portItem = NSMenuItem(
                    title: "\(statusIcon) :\(portInfo.port) — \(portInfo.displayName)\(projSuffix)",
                    action: nil,
                    keyEquivalent: ""
                )
                let actionSub = NSMenu()

                let openLocal = NSMenuItem(
                    title: "Open http://localhost:\(portInfo.port)",
                    action: #selector(handleOpenLocalPort(_:)),
                    keyEquivalent: ""
                )
                openLocal.target = self
                openLocal.tag = portInfo.port
                actionSub.addItem(openLocal)

                if let tunnelURL = portInfo.tunnelURL {
                    let openPublic = NSMenuItem(
                        title: "Open Public HTTPS Preview",
                        action: #selector(handleOpenPublicTunnel(_:)),
                        keyEquivalent: ""
                    )
                    openPublic.target = self
                    openPublic.representedObject = tunnelURL
                    actionSub.addItem(openPublic)

                    let copyPublic = NSMenuItem(
                        title: "Copy Public HTTPS URL",
                        action: #selector(handleCopyPublicTunnel(_:)),
                        keyEquivalent: ""
                    )
                    copyPublic.target = self
                    copyPublic.representedObject = tunnelURL
                    actionSub.addItem(copyPublic)

                    let stopTunnel = NSMenuItem(
                        title: "Stop Public Tunnel",
                        action: #selector(handleStopPortTunnel(_:)),
                        keyEquivalent: ""
                    )
                    stopTunnel.target = self
                    stopTunnel.tag = portInfo.port
                    actionSub.addItem(stopTunnel)
                } else {
                    let startPublic = NSMenuItem(
                        title: portInfo.isTunnelStarting ? "Starting Public Tunnel..." : "Start & Copy Public HTTPS Link",
                        action: #selector(handleStartAndCopyPortTunnel(_:)),
                        keyEquivalent: ""
                    )
                    startPublic.target = self
                    startPublic.tag = portInfo.port
                    startPublic.isEnabled = !portInfo.isTunnelStarting
                    actionSub.addItem(startPublic)
                }

                portItem.submenu = actionSub
                portsSubmenu.addItem(portItem)
            }
        }
        portsSubmenu.addItem(.separator())
        let refreshPorts = NSMenuItem(
            title: "Refresh Local Ports",
            action: #selector(handleRefreshLocalPorts),
            keyEquivalent: ""
        )
        refreshPorts.target = self
        portsSubmenu.addItem(refreshPorts)

        let managePorts = NSMenuItem(
            title: "Manage Ports & Live Previews...",
            action: #selector(openPortsWindow),
            keyEquivalent: ""
        )
        managePorts.target = self
        portsSubmenu.addItem(managePorts)

        portsMenuItem.submenu = portsSubmenu
        menu.addItem(portsMenuItem)

        let tunnel = RemoteTunnelManager.shared
        let tunnelBadge: String
        switch tunnel.state {
        case .running: tunnelBadge = "🌐"
        case .starting, .installing, .verifying: tunnelBadge = "🟠"
        case .error: tunnelBadge = "🔴"
        case .stopped: tunnelBadge = "⚪"
        }
        let qrItem = NSMenuItem(
            title: "\(tunnelBadge) Connect iPhone / QR Code...",
            action: #selector(openQRPairingWindow),
            keyEquivalent: ""
        )
        qrItem.target = self
        menu.addItem(qrItem)

        let analyticsItem = NSMenuItem(
            title: "Analytics...",
            action: #selector(openAnalyticsWindow),
            keyEquivalent: ""
        )
        analyticsItem.target = self
        menu.addItem(analyticsItem)

        let settingsItem = NSMenuItem(
            title: "Settings...",
            action: #selector(openSettingsWindow),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let clientProfiles = AntigravityProfiles.shared.profiles()
        if clientProfiles.count > 1 {
            // One entry per signed-in account; chats and projects are shared, so this only
            // chooses which window comes forward
            let frontProfileId = AntigravityProfiles.frontmostProfileId()
            let clientsItem = NSMenuItem(title: "Antigravity Clients", action: nil, keyEquivalent: "")
            let clientsMenu = NSMenu()
            for profile in clientProfiles {
                let account = AntigravityProfiles.shared.accountUsername(for: profile)
                let isRunning = profile.runningPID != nil
                let badge = isRunning ? (frontProfileId == profile.id ? "🟢" : "🔵") : "⚪"
                let suffix = account.isEmpty ? "not signed in" : account
                let item = NSMenuItem(
                    title: "\(badge) \(profile.label) (\(suffix))",
                    action: #selector(launchAntigravityClient(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = profile.id
                clientsMenu.addItem(item)
            }
            clientsMenu.addItem(.separator())
            let openAllItem = NSMenuItem(
                title: "Open All Clients",
                action: #selector(launchAllAntigravityClients),
                keyEquivalent: ""
            )
            openAllItem.target = self
            clientsMenu.addItem(openAllItem)
            clientsItem.submenu = clientsMenu
            menu.addItem(clientsItem)
        } else {
            let openAgy = NSMenuItem(
                title: "Open Antigravity",
                action: #selector(openAntigravityApp),
                keyEquivalent: ""
            )
            openAgy.target = self
            menu.addItem(openAgy)
        }

        let quitItem = NSMenuItem(
            title: "Quit Antigravity HUD",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func toggleHUDVisible() {
        HUDSettings.shared.isHUDVisible.toggle()
    }

    @objc private func selectDockPosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = HUDDockPosition(rawValue: raw) else { return }
        HUDSettings.shared.dockPosition = pos
    }

    @objc private func toggleExpandOnHover() {
        HUDSettings.shared.expandDockedOnHover.toggle()
    }

    @objc private func togglePinDockedDrawer() {
        HUDSettings.shared.isDrawerPinnedOpen.toggle()
    }

    @objc private func openNextWaitingChat() {
        if !AntigravityMonitor.shared.activateNextChat(for: .waiting) {
            _ = ClaudeCodeMonitor.shared.cycle(.waiting)
        }
    }

    @objc private func openNextCompletedChat() {
        if !AntigravityMonitor.shared.activateNextChat(for: .completed) {
            _ = ClaudeCodeMonitor.shared.cycle(.completed)
        }
    }

    @objc private func toggleAgentProvider() {
        let settings = HUDSettings.shared
        settings.agentProvider = settings.agentProvider.toggled
    }

    @objc private func toggleCompactPill() {
        HUDSettings.shared.isCollapsedToPill.toggle()
    }

    @objc private func toggleExpandedList() {
        HUDSettings.shared.isListExpanded.toggle()
    }

    @objc private func toggleAlwaysShowWhenIdle() {
        HUDSettings.shared.alwaysShowWhenIdle.toggle()
    }

    @objc private func toggleClickThroughMode() {
        HUDSettings.shared.isClickThrough.toggle()
    }

    @objc private func togglePinOnTopMode() {
        HUDSettings.shared.isPinnedOnTop.toggle()
    }

    @objc private func toggleMuteSounds() {
        HUDSettings.shared.isMuted.toggle()
    }

    @objc private func toggleVoiceWakeMode() {
        HUDSettings.shared.voiceWakeEnabled.toggle()
    }

    @objc private func summonVoiceAssistantNow() {
        VoiceWakeManager.shared.summonManually()
    }

    @objc private func openWalkAndTalkWindow() {
        MacWalkAndTalkWindowController.shared.show(autoStart: false)
    }

    @objc private func toggleWalkAndTalkSession() {
        if MacWalkAndTalkSessionController.shared.isLiveOnMac {
            MacWalkAndTalkSessionController.shared.stopMacSession()
        } else {
            MacWalkAndTalkWindowController.shared.show(autoStart: true)
        }
    }

    @objc private func selectHoldDuration(_ sender: NSMenuItem) {
        HUDSettings.shared.completionHoldSeconds = sender.tag
        AntigravityMonitor.shared.refresh()
    }

    @objc private func selectSidebarLimit(_ sender: NSMenuItem) {
        AntigravitySidebarPatcher.shared.applyLimit(sender.tag)
    }

    @objc private func toggleSidebarHideTopNav() {
        let next = !HUDSettings.shared.sidebarHideTopNav
        AntigravitySidebarPatcher.shared.setHideTopNav(next)
    }

    @objc private func toggleSidebarCompactMode() {
        let next = !HUDSettings.shared.sidebarCompactMode
        AntigravitySidebarPatcher.shared.setCompactMode(next)
    }

    @objc private func toggleSidebarInlineSeeAll() {
        let next = !HUDSettings.shared.sidebarInlineSeeAll
        AntigravitySidebarPatcher.shared.setInlineSeeAll(next)
    }

    @objc private func toggleCompletionSound() {
        HUDSettings.shared.playCompletionSound.toggle()
    }

    @objc private func toggleBackgroundTasks() {
        HUDSettings.shared.showBackgroundTasks.toggle()
        AntigravityMonitor.shared.refresh()
    }

    @objc private func resetHUDPosition() {
        HUDSettings.shared.isHUDVisible = true
        panelController.resetPositionToTopRight()
    }

    @objc private func openAntigravityApp() {
        let dummy = ChatActivity(
            id: "",
            title: "",
            projectName: "",
            projectId: "",
            workspacePath: nil,
            stepCount: 0,
            activeSubagents: 0,
            currentAction: "",
            actionIcon: "",
            phase: .running,
            startedAt: nil,
            lastModifiedAt: Date(),
            appDataDir: ""
        )
        AntigravityMonitor.shared.activateConversation(dummy)
    }

    @objc private func launchAntigravityClient(_ sender: NSMenuItem) {
        guard let profileId = sender.representedObject as? String else { return }
        AntigravityProfiles.launch(profileId: profileId)
    }

    @objc private func launchAllAntigravityClients() {
        // Bring the primary client forward last so focus ends up where the user expects
        for profile in AntigravityProfiles.shared.profiles() where !profile.isPrimary {
            AntigravityProfiles.launch(profileId: profile.id, activate: false)
        }
        for profile in AntigravityProfiles.shared.profiles() where profile.isPrimary {
            AntigravityProfiles.launch(profileId: profile.id)
        }
    }

    func resetHUDPositionFromSettings() {
        resetHUDPosition()
    }

    @objc private func openSettingsWindow() {
        SettingsWindowController.shared.show(tab: .account)
    }

    @objc private func openAnalyticsWindow() {
        SettingsWindowController.shared.show(tab: .analytics)
    }

    @objc private func openPortsWindow() {
        SettingsWindowController.shared.show(tab: .ports)
    }

    @objc private func handleOpenLocalPort(_ sender: NSMenuItem) {
        let port = sender.tag
        if let url = URL(string: "http://localhost:\(port)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleOpenPublicTunnel(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let url = URL(string: str) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func handleCopyPublicTunnel(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(str, forType: .string)
    }

    @objc private func handleStartAndCopyPortTunnel(_ sender: NSMenuItem) {
        let port = sender.tag
        Task {
            let res = await RemoteTunnelManager.shared.openDevTunnel(port: port)
            if res.ok, let urlStr = res.url {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(urlStr, forType: .string)
                HUDSettings.playSound(named: "Pop")
            }
        }
    }

    @objc private func handleStopPortTunnel(_ sender: NSMenuItem) {
        RemoteTunnelManager.shared.closeDevTunnel(port: sender.tag)
    }

    @objc private func handleRefreshLocalPorts() {
        Task { _ = await LocalPortsMonitor.shared.refreshNow() }
    }

    @objc private func openQRPairingWindow() {
        QRPairingWindowController.shared.show()
    }

    @objc private func copyWatchBridgeAddress() {
        let ip = WatchBridgeServer.localIPAddress() ?? "127.0.0.1"
        let addr = "\(ip):\(WatchBridgeServer.shared.port)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addr, forType: .string)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Launch at Login (LaunchAgent)

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    func isLaunchAgentInstalled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        if !enabled {
            try? fm.removeItem(at: launchAgentURL)
        } else {
            guard let execPath = Bundle.main.executablePath else { return }
            let agentsDir = launchAgentURL.deletingLastPathComponent()
            try? fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)

            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false]
            ]
            let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try? data?.write(to: launchAgentURL)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLogin(!isLaunchAgentInstalled())
    }
}

private enum SingleInstanceGuard {
    private static var lockFD: Int32 = -1

    @_silgen_name("flock")
    private static func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

    /// Acquires an exclusive kernel-level `flock` before starting `NSApplication`.
    /// Exits cleanly when another `AntigravityHUD` process already holds the lock
    /// (for example when `launchd` `KeepAlive` races with manual `open`), preventing
    /// split-brain background instances from pushing stale state over CDP.
    static func acquireOrExitCleanly() {
        let fm = FileManager.default
        let appSupport = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
        try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let lockPath = appSupport.appendingPathComponent("instance.lock").path

        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }

        if bsdFlock(fd, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(fd)
            // Exit 0 (`SuccessfulExit == true`) so launchd KeepAlive does not respawn duplicates in a loop.
            Darwin.exit(0)
        }

        _ = Darwin.ftruncate(fd, 0)
        let pidText = "\(ProcessInfo.processInfo.processIdentifier)\n"
        pidText.withCString { ptr in
            _ = Darwin.write(fd, ptr, strlen(ptr))
        }
        lockFD = fd
    }
}

@main
struct AntigravityHUDMain {
    static func main() {
        SingleInstanceGuard.acquireOrExitCleanly()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
