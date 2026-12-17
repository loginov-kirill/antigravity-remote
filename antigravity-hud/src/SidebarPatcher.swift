import Foundation

/// Attaches to running Antigravity Electron renderer pages via local DevTools Protocol
/// and intercepts `/main.js` in memory (via CDP `Fetch`) so each project in the left sidebar
/// shows a customizable number of conversations (e.g. 2 instead of hardcoded 6) before "See all (N)",
/// without modifying `/Applications/Antigravity.app` on disk.
@MainActor
final class AntigravitySidebarPatcher {
    static let shared = AntigravitySidebarPatcher()

    private var checkTimer: Timer?
    private var sessions: [String: CDPPageSession] = [:]

    private init() {}

    func start() {
        syncAllWindows(forceReloadIfChanged: false)

        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncAllWindows(forceReloadIfChanged: false)
            }
        }
        if let checkTimer {
            RunLoop.main.add(checkTimer, forMode: .common)
        }
    }

    func stop() {
        checkTimer?.invalidate()
        checkTimer = nil
        for session in sessions.values {
            session.close()
        }
        sessions.removeAll()
    }

    struct SidebarConfig: Sendable {
        let limit: Int
        let hideTopNav: Bool
        let compactMode: Bool
        let inlineSeeAll: Bool
        let groupAutomations: Bool
        let listCheckboxes: Bool

        var needsBundlePatch: Bool {
            // Always patch main.js so empty/newly added user projects remain visible
            // even when Antigravity's "Last 7 days" sidebar filter is enabled.
            true
        }

        var needsAnyCustomBehavior: Bool {
            true
        }
    }

    func syncChatColors(
        _ colors: [String: String],
        updatedAtMs: [String: Double]? = nil,
        clearPendingChatId: String? = nil
    ) {
        let resolvedUpdatedAt = updatedAtMs ?? AntigravityMonitor.shared.chatColorUpdatedAtMs
        let activeSessions = Array(sessions.values)
        Task {
            for session in activeSessions where session.isAlive {
                await session.pushChatColors(
                    colors,
                    updatedAtMs: resolvedUpdatedAt,
                    clearPendingChatId: clearPendingChatId
                )
            }
        }
    }

    func syncProjectMtimes(_ mtimes: [String: Int64]) {
        let activeSessions = Array(sessions.values)
        Task {
            for session in activeSessions where session.isAlive {
                await session.pushProjectMtimes(mtimes)
            }
        }
    }

    func syncAutomationProjects(_ autoProjects: [String: Bool]) {
        let activeSessions = Array(sessions.values)
        Task {
            for session in activeSessions where session.isAlive {
                await session.pushAutomationProjects(autoProjects)
            }
        }
    }

    func syncProjectDefaultModels(_ models: [String: String]) {
        let activeSessions = Array(sessions.values)
        Task {
            for session in activeSessions where session.isAlive {
                await session.pushProjectDefaultModels(models)
            }
        }
    }

    func applyLimit(_ limit: Int) {
        HUDSettings.shared.sidebarMaxConvosPerProject = limit
        syncAllWindows(forceReloadIfChanged: true)
    }

    func setHideTopNav(_ hide: Bool) {
        HUDSettings.shared.sidebarHideTopNav = hide
        syncAllWindows(forceReloadIfChanged: false)
    }

    func setCompactMode(_ compact: Bool) {
        HUDSettings.shared.sidebarCompactMode = compact
        syncAllWindows(forceReloadIfChanged: true)
    }

    func setInlineSeeAll(_ inline: Bool) {
        HUDSettings.shared.sidebarInlineSeeAll = inline
        syncAllWindows(forceReloadIfChanged: true)
    }

    func setGroupAutomations(_ enabled: Bool) {
        HUDSettings.shared.sidebarGroupAutomations = enabled
        syncAllWindows(forceReloadIfChanged: false)
    }

    func setListCheckboxes(_ enabled: Bool) {
        HUDSettings.shared.desktopListCheckboxes = enabled
        syncAllWindows(forceReloadIfChanged: false)
    }

    private func syncAllWindows(forceReloadIfChanged: Bool) {
        let config = SidebarConfig(
            limit: HUDSettings.shared.sidebarMaxConvosPerProject,
            hideTopNav: HUDSettings.shared.sidebarHideTopNav,
            compactMode: HUDSettings.shared.sidebarCompactMode,
            inlineSeeAll: HUDSettings.shared.sidebarInlineSeeAll,
            groupAutomations: HUDSettings.shared.sidebarGroupAutomations,
            listCheckboxes: HUDSettings.shared.desktopListCheckboxes
        )

        Task {
            let targets = await Self.discoverRendererTargets()
            let activeIds = Set(targets.map(\.id))

            // Clean up closed windows
            for existingId in Array(self.sessions.keys) where !activeIds.contains(existingId) {
                self.sessions[existingId]?.close()
                self.sessions.removeValue(forKey: existingId)
            }

            for target in targets {
                let currentColors = AntigravityMonitor.shared.chatColorTags
                let currentColorUpdatedAt = AntigravityMonitor.shared.chatColorUpdatedAtMs
                let currentProjectMtimes = AntigravityMonitor.shared.configuredProjectMtimesMs()
                let currentAutoProjects = AntigravityMonitor.shared.configuredAutomationProjectIds()
                let currentProjectDefaultModels = AntigravityMonitor.shared.projectDefaultModels
                if let session = self.sessions[target.id], session.isAlive {
                    await session.ensureConfigured(
                        config: config,
                        chatColors: currentColors,
                        chatColorUpdatedAtMs: currentColorUpdatedAt,
                        projectMtimes: currentProjectMtimes,
                        autoProjects: currentAutoProjects,
                        projectDefaultModels: currentProjectDefaultModels,
                        forceReload: forceReloadIfChanged
                    )
                } else {
                    self.sessions[target.id]?.close()
                    guard config.needsAnyCustomBehavior || forceReloadIfChanged else { continue }
                    let session = CDPPageSession(target: target)
                    self.sessions[target.id] = session
                    await session.connectAndConfigure(
                        config: config,
                        chatColors: currentColors,
                        chatColorUpdatedAtMs: currentColorUpdatedAt,
                        projectMtimes: currentProjectMtimes,
                        autoProjects: currentAutoProjects,
                        projectDefaultModels: currentProjectDefaultModels,
                        forceReload: forceReloadIfChanged
                    )
                }
            }
        }
    }

    // MARK: - Target Discovery

    struct RendererTarget: Sendable {
        let id: String
        let wsURL: URL
    }

    nonisolated private static func discoverRendererTargets() async -> [RendererTarget] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var ports: [Int] = []
        for file in portFiles {
            if let text = try? String(contentsOfFile: file, encoding: .utf8),
               let first = text.components(separatedBy: .newlines).first,
               let port = Int(first.trimmingCharacters(in: .whitespaces)),
               port > 0, !ports.contains(port) {
                ports.append(port)
            }
        }

        guard !ports.isEmpty else { return [] }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.6
        config.timeoutIntervalForResource = 1.2
        let urlSession = URLSession(configuration: config)
        defer { urlSession.finishTasksAndInvalidate() }

        var found: [RendererTarget] = []
        for port in ports {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await urlSession.data(from: listURL),
                  let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            for item in items {
                let type = item["type"] as? String ?? ""
                let url = item["url"] as? String ?? ""
                guard type == "page",
                      !url.hasPrefix("devtools://"),
                      !url.hasPrefix("plugin://"),
                      let id = item["id"] as? String,
                      let wsStr = item["webSocketDebuggerUrl"] as? String,
                      let wsURL = URL(string: wsStr) else {
                    continue
                }
                found.append(RendererTarget(id: id, wsURL: wsURL))
            }
        }
        return found
    }
}

// MARK: - Per-Window Persistent CDP Session

private final class CDPPageSession: @unchecked Sendable {
    let target: AntigravitySidebarPatcher.RendererTarget
    private let urlSession: URLSession
    private var wsTask: URLSessionWebSocketTask?
    private let lock = NSLock()
    private var nextCommandId: Int = 1
    private var pendingReplies: [Int: CheckedContinuation<[String: Any], Never>] = [:]
    private(set) var isAlive: Bool = false
    private var fetchEnabled: Bool = false
    private var bindingRegistered: Bool = false
    private var isConfiguring: Bool = false

    init(target: AntigravitySidebarPatcher.RendererTarget) {
        self.target = target
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        // Persistent DevTools WebSockets must stay open indefinitely across multi-hour sessions;
        // a finite resource timeout (e.g. 300s) aborts the underlying socket after 5 minutes.
        cfg.timeoutIntervalForResource = 0
        self.urlSession = URLSession(configuration: cfg)
    }

    private static let patchVersion = 11

    func connectAndConfigure(
        config: AntigravitySidebarPatcher.SidebarConfig,
        chatColors: [String: String],
        chatColorUpdatedAtMs: [String: Double],
        projectMtimes: [String: Int64],
        autoProjects: [String: Bool],
        projectDefaultModels: [String: String],
        forceReload: Bool
    ) async {
        let ws = urlSession.webSocketTask(with: target.wsURL)
        // `/main.js` is ~10 MB (~13.5 MB base64-encoded in CDP Fetch)
        ws.maximumMessageSize = 64 * 1024 * 1024
        self.wsTask = ws
        self.isAlive = true
        ws.resume()

        Task.detached { [weak self] in
            await self?.readLoop()
        }
        Task.detached { [weak self] in
            await self?.pingLoop()
        }

        await ensureConfigured(
            config: config,
            chatColors: chatColors,
            chatColorUpdatedAtMs: chatColorUpdatedAtMs,
            projectMtimes: projectMtimes,
            autoProjects: autoProjects,
            projectDefaultModels: projectDefaultModels,
            forceReload: forceReload
        )
    }

    private func applySidebarStyleJS(config: AntigravitySidebarPatcher.SidebarConfig) async {
        var cssParts: [String] = []

        if config.hideTopNav {
            cssParts.append("""
            [role="navigation"] > div:has([data-testid="new-conversation-button"]),
            [role="navigation"] > div:has([data-testid="new-conversation-button"]) + div.h-px {
              display: none !important;
            }
            .__agy_hud_topnav_btn__ {
              display: inline-flex;
              align-items: center;
              justify-content: center;
              width: 28px;
              height: 28px;
              border-radius: 8px;
              border: none;
              background: transparent;
              color: var(--secondary-foreground, rgba(175, 180, 190, 0.9));
              cursor: pointer;
              padding: 0;
              flex-shrink: 0;
              -webkit-app-region: no-drag;
              app-region: no-drag;
              transition: background-color 120ms ease, color 120ms ease;
            }
            .__agy_hud_topnav_btn__:hover,
            .__agy_hud_topnav_btn__[aria-expanded="true"] {
              background: var(--secondary, rgba(255, 255, 255, 0.10));
              color: var(--foreground, #fff);
            }
            .__agy_hud_topnav_btn__ svg {
              display: block;
              pointer-events: none;
            }
            #__agy_hud_topnav_popover__ {
              position: fixed;
              z-index: 2147483647;
              display: none;
              flex-direction: column;
              gap: 2px;
              min-width: 204px;
              padding: 5px;
              border-radius: 10px;
              background: var(--popover, rgba(24, 26, 32, 0.96));
              color: var(--popover-foreground, var(--foreground, #fff));
              border: 1px solid var(--border, rgba(255, 255, 255, 0.14));
              box-shadow: 0 10px 28px rgba(0, 0, 0, 0.42);
              backdrop-filter: blur(14px);
              -webkit-app-region: no-drag;
              app-region: no-drag;
              user-select: none;
            }
            #__agy_hud_topnav_popover__.open {
              display: flex;
            }
            .__agy_hud_topnav_item__ {
              display: flex;
              align-items: center;
              gap: 8px;
              width: 100%;
              height: 32px;
              padding: 0 9px;
              border-radius: 7px;
              border: none;
              background: transparent;
              color: var(--foreground, #fff);
              font-size: 13px;
              font-weight: 450;
              line-height: 1;
              text-align: left;
              cursor: pointer;
              white-space: nowrap;
              transition: background-color 110ms ease, color 110ms ease;
            }
            .__agy_hud_topnav_item__:hover {
              background: var(--secondary, rgba(255, 255, 255, 0.10));
            }
            .__agy_hud_topnav_item__.active {
              background: var(--secondary, rgba(255, 255, 255, 0.12));
              font-weight: 550;
            }
            .__agy_hud_topnav_item__ svg {
              width: 16px;
              height: 16px;
              flex-shrink: 0;
              opacity: 0.88;
            }
            .__agy_hud_topnav_item__:hover svg,
            .__agy_hud_topnav_item__.active svg {
              opacity: 1;
            }
            """)
        }

        if config.compactMode {
            cssParts.append("""
            [role="navigation"] > div.overflow-y-auto {
              padding-top: 4px !important;
              padding-bottom: 4px !important;
            }
            [data-testid="conversation-list-sidebar"] [data-testid="section-header"] {
              height: 19px !important;
              min-height: 19px !important;
            }
            [data-testid="conversation-list-sidebar"] div:has(> .group\\/header),
            [data-testid="conversation-list-sidebar"] div:has(> .__agy_hud_hdr_with_see_all__) {
              padding-top: 2px !important;
              padding-bottom: 0px !important;
            }
            [data-testid="conversation-list-sidebar"] [data-testid="project-header"] {
              height: 23px !important;
              min-height: 23px !important;
            }
            [data-testid="conversation-list-sidebar"] [data-testid="conversation-row-sidebar"] {
              padding-top: 2px !important;
              padding-bottom: 2px !important;
              min-height: 22px !important;
            }
            [data-testid="conversation-list-sidebar"] [data-testid="conversation-row-sidebar"] .text-sm,
            [data-testid="conversation-list-sidebar"] [data-testid="project-header"] .text-sm {
              font-size: 12.5px !important;
              line-height: 17px !important;
            }
            """)
        }

        if config.inlineSeeAll {
            cssParts.append("""
            .__agy_hud_see_all__ {
              position: absolute;
              right: 6px;
              top: 50%;
              transform: translateY(-50%);
              z-index: 5;
              font-size: 11px;
              line-height: 14px;
              padding: 1px 5px;
              border-radius: 4px;
              border: none;
              background: transparent;
              color: var(--muted-foreground, rgba(160, 160, 160, 0.85));
              cursor: pointer;
              white-space: nowrap;
              transition: background-color 120ms ease, color 120ms ease;
            }
            .__agy_hud_see_all__:hover {
              background: rgba(255, 255, 255, 0.1);
              color: var(--foreground, #fff);
            }
            .__agy_hud_hdr_with_see_all__ [data-testid="project-header"] {
              padding-right: 68px !important;
            }
            .__agy_hud_hdr_with_see_all__:hover [data-testid="project-header"] {
              padding-right: 118px !important;
            }
            .__agy_hud_hdr_with_see_all__ .group\\/header > div.absolute.right-1 {
              right: 66px !important;
            }
            """)
        }

        // Chat color tags styling (sidebar rows, history/see-all rows, toolbar button, floating picker popover)
        cssParts.append("""
        [data-testid^="conversation-row-"][data-agy-color="red"]    { --agy-c: #EF4444; }
        [data-testid^="conversation-row-"][data-agy-color="orange"] { --agy-c: #F97316; }
        [data-testid^="conversation-row-"][data-agy-color="yellow"] { --agy-c: #EAB308; }
        [data-testid^="conversation-row-"][data-agy-color="green"]  { --agy-c: #22C55E; }
        [data-testid^="conversation-row-"][data-agy-color="blue"]   { --agy-c: #3B82F6; }
        [data-testid^="conversation-row-"][data-agy-color="purple"] { --agy-c: #A855F7; }
        [data-testid^="conversation-row-"][data-agy-color="pink"]   { --agy-c: #EC4899; }
        [data-testid^="conversation-row-"][data-agy-color] {
          box-shadow: inset 3.5px 0 0 var(--agy-c) !important;
          background-image: linear-gradient(90deg, color-mix(in srgb, var(--agy-c) 22%, transparent) 0%, color-mix(in srgb, var(--agy-c) 6%, transparent) 48%, transparent 88%) !important;
        }
        [data-testid^="conversation-row-"][data-agy-color][data-agy-tight-left="1"] {
          padding-left: 24px !important;
        }
        [data-testid^="conversation-row-"][data-agy-color]::before {
          content: "";
          position: absolute;
          left: 12px;
          top: 50%;
          transform: translateY(-50%);
          width: 8px;
          height: 8px;
          border-radius: 9999px;
          background: var(--agy-c);
          box-shadow: 0 0 7px color-mix(in srgb, var(--agy-c) 75%, transparent);
          pointer-events: none;
          z-index: 2;
        }
        [data-testid^="conversation-row-"][data-agy-color][data-agy-tight-left="1"]::before {
          left: 9px;
        }
        .__agy_hud_color_btn__, .__agy_hud_header_color_btn__ {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          width: 24px;
          height: 24px;
          border-radius: 6px;
          border: none;
          background: transparent;
          color: var(--muted-foreground, rgba(160, 160, 160, 0.85));
          cursor: pointer;
          padding: 0;
          flex-shrink: 0;
          -webkit-app-region: no-drag;
          app-region: no-drag;
          transition: background-color 120ms ease, color 120ms ease;
        }
        .__agy_hud_header_color_btn__ {
          width: 28px;
          height: 28px;
        }
        .__agy_hud_color_btn__:hover, .__agy_hud_header_color_btn__:hover {
          background: var(--secondary, rgba(255, 255, 255, 0.10));
          color: var(--foreground, #fff);
        }
        .__agy_hud_color_dot__ {
          width: 11px;
          height: 11px;
          border-radius: 9999px;
          display: block;
          box-sizing: border-box;
        }
        .__agy_hud_tag_svg__ {
          display: block;
          pointer-events: none;
        }
        #__agy_hud_color_popover__ {
          position: fixed;
          z-index: 2147483647;
          display: none;
          align-items: center;
          gap: 6px;
          padding: 7px 9px;
          border-radius: 10px;
          background: rgba(24, 26, 32, 0.96);
          border: 1px solid rgba(255, 255, 255, 0.14);
          box-shadow: 0 10px 28px rgba(0, 0, 0, 0.48);
          backdrop-filter: blur(12px);
          -webkit-app-region: no-drag;
          app-region: no-drag;
        }
        #__agy_hud_color_popover__ * {
          -webkit-app-region: no-drag;
          app-region: no-drag;
        }
        #__agy_hud_color_popover__.open {
          display: flex;
        }
        .__agy_hud_swatch__ {
          width: 19px;
          height: 19px;
          border-radius: 9999px;
          border: 2px solid transparent;
          cursor: pointer;
          padding: 0;
          display: inline-flex;
          align-items: center;
          justify-content: center;
          color: #ffffff;
          font-size: 10px;
          font-weight: 700;
          line-height: 1;
          text-shadow: 0 1px 2px rgba(0, 0, 0, 0.55);
          transition: transform 110ms ease, border-color 110ms ease;
        }
        .__agy_hud_swatch__:hover {
          transform: scale(1.16);
        }
        .__agy_hud_swatch__.active {
          border-color: #ffffff;
          transform: scale(1.12);
        }
        .__agy_hud_clear_swatch__ {
          width: 20px;
          height: 20px;
          border-radius: 9999px;
          border: 1px solid rgba(255, 255, 255, 0.22);
          background: rgba(255, 255, 255, 0.06);
          color: rgba(255, 255, 255, 0.72);
          font-size: 11px;
          line-height: 1;
          cursor: pointer;
          display: inline-flex;
          align-items: center;
          justify-content: center;
          padding: 0;
          margin-left: 2px;
        }
        .__agy_hud_clear_swatch__:hover {
          background: rgba(255, 255, 255, 0.16);
          color: #ffffff;
        }
        .__agy_hud_auto_live_badge__ {
          display: inline-flex;
          align-items: center;
          gap: 4px;
          height: 16px;
          padding: 0 6px;
          border-radius: 9999px;
          font-size: 10px;
          font-weight: 600;
          line-height: 1;
          color: #38BDF8;
          background: rgba(56, 189, 248, 0.16);
          border: 1px solid rgba(56, 189, 248, 0.36);
          white-space: nowrap;
        }
        .leading-relaxed.select-text p[data-agy-tldr="1"] {
          border-left: 3px solid #22C55E;
          background: rgba(34, 197, 94, 0.09);
          border-radius: 5px 10px 10px 5px;
          padding: 7px 11px;
          margin: 2px 0 8px 0;
        }
        .leading-relaxed.select-text p[data-agy-action="1"],
        .leading-relaxed.select-text li[data-agy-action="1"]:not([data-agy-selecting="1"]) {
          border-left: 3px solid #F97316;
          background: rgba(249, 115, 22, 0.10);
          border-radius: 5px 9px 9px 5px;
          padding-top: 4px !important;
          padding-bottom: 4px !important;
          padding-right: 10px !important;
        }
        .leading-relaxed.select-text p[data-agy-action="1"] {
          padding-left: 10px !important;
        }
        """)

        if config.listCheckboxes {
            cssParts.append(###"""
            :root {
              --agy-chk-accent: #38BDF8;
              --agy-chk-accent-ink: #04131E;
            }
            ul:has(> li[data-agy-item-key]:not([data-agy-selecting="1"])) {
              padding-left: 22px !important;
            }
            ol:has(> li[data-agy-item-key]:not([data-agy-selecting="1"])) {
              padding-left: 42px !important;
            }
            li[data-agy-item-key]:not([data-agy-selecting="1"]) {
              position: relative !important;
              padding-left: 3px !important;
              margin-left: -3px !important;
              border-radius: 6px;
              transition: background-color 110ms ease;
            }
            li[data-agy-item-key]:not([data-agy-selecting="1"])::before {
              content: "";
              position: absolute;
              left: -20px;
              top: 3px;
              width: 16.5px;
              height: 16.5px;
              border-radius: 5px;
              box-sizing: border-box;
              background: color-mix(in srgb, var(--foreground, #ffffff) 6%, transparent);
              border: 1.3px solid color-mix(in srgb, var(--foreground, #ffffff) 28%, transparent);
              color: var(--agy-chk-accent-ink);
              font-size: 10px;
              font-weight: 800;
              line-height: 1;
              display: inline-flex;
              align-items: center;
              justify-content: center;
              opacity: 0;
              cursor: pointer;
              user-select: none;
              transition: opacity 110ms ease, transform 100ms ease, background-color 110ms ease, border-color 110ms ease;
              z-index: 3;
            }
            li[data-agy-item-key][data-agy-list-kind="ol"]:not([data-agy-selecting="1"])::before {
              left: -40px;
            }
            li[data-agy-item-key][data-agy-list-kind="ul"]:not([data-agy-selecting="1"]):hover:not(:has(li[data-agy-item-key]:hover)),
            li[data-agy-item-key][data-agy-list-kind="ul"][data-agy-has-selection="1"]:not([data-agy-selecting="1"]),
            li[data-agy-item-key][data-agy-list-kind="ul"][data-agy-selected="1"]:not([data-agy-selecting="1"]) {
              list-style-type: none !important;
            }
            li[data-agy-item-key]:not([data-agy-selecting="1"]):hover:not(:has(li[data-agy-item-key]:hover))::before,
            li[data-agy-item-key][data-agy-has-selection="1"]:not([data-agy-selecting="1"])::before {
              opacity: 0.92;
            }
            li[data-agy-item-key]:not([data-agy-selecting="1"]):hover:not(:has(li[data-agy-item-key]:hover))::before {
              opacity: 1;
              border-color: color-mix(in srgb, var(--agy-chk-accent) 72%, var(--foreground, #ffffff));
              background: color-mix(in srgb, var(--agy-chk-accent) 14%, transparent);
            }
            li[data-agy-item-key][data-agy-selected="1"]:not([data-agy-selecting="1"]) {
              background: linear-gradient(90deg, rgba(56, 189, 248, 0.13) 0%, rgba(56, 189, 248, 0.04) 68%, transparent 100%);
            }
            li[data-agy-item-key][data-agy-selected="1"]:not([data-agy-selecting="1"])::before {
              content: attr(data-agy-order);
              opacity: 1 !important;
              background: var(--agy-chk-accent) !important;
              border-color: var(--agy-chk-accent) !important;
              color: var(--agy-chk-accent-ink) !important;
              box-shadow: 0 1px 5px rgba(56, 189, 248, 0.35);
            }

            /* Full interactive card selection mode (matches iOS AGYInteractiveListGroupView) */
            ul:has(> li[data-agy-selecting="1"]),
            ol:has(> li[data-agy-selecting="1"]) {
              padding-left: 0 !important;
              list-style: none !important;
            }
            li[data-agy-selecting="1"] {
              position: relative !important;
              list-style: none !important;
              margin: 4.5px 0 !important;
              padding: 6.5px 10px 6.5px 35px !important;
              border-radius: 9.5px;
              background: color-mix(in srgb, var(--foreground, #ffffff) 3.5%, transparent);
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 10%, transparent);
              cursor: pointer;
              transition: background-color 110ms ease, border-color 110ms ease;
            }
            li[data-agy-selecting="1"][data-agy-list-kind="ol"] {
              padding-left: 58px !important;
            }
            li[data-agy-selecting="1"][data-agy-list-kind="ol"]::after {
              content: attr(data-agy-marker);
              position: absolute;
              left: 33px;
              top: 6.5px;
              font-size: 12.5px;
              font-weight: 600;
              color: var(--muted-foreground, rgba(160, 160, 160, 0.88));
              pointer-events: none;
              user-select: none;
            }
            li[data-agy-selecting="1"]::before {
              content: "";
              position: absolute;
              left: 9px;
              top: 7px;
              width: 18px;
              height: 18px;
              border-radius: 5.5px;
              box-sizing: border-box;
              background: color-mix(in srgb, var(--foreground, #ffffff) 6%, transparent);
              border: 1.3px solid color-mix(in srgb, var(--foreground, #ffffff) 26%, transparent);
              color: var(--agy-chk-accent-ink);
              font-size: 10.5px;
              font-weight: 800;
              line-height: 1;
              display: inline-flex;
              align-items: center;
              justify-content: center;
              user-select: none;
              transition: background-color 110ms ease, border-color 110ms ease, transform 100ms ease;
              z-index: 3;
            }
            li[data-agy-selecting="1"]:hover:not(:has(li[data-agy-selecting="1"]:hover)) {
              background: color-mix(in srgb, var(--foreground, #ffffff) 6.5%, transparent);
              border-color: color-mix(in srgb, var(--foreground, #ffffff) 20%, transparent);
            }
            li[data-agy-selecting="1"][data-agy-selected="1"] {
              background: rgba(56, 189, 248, 0.13) !important;
              border-color: rgba(56, 189, 248, 0.54) !important;
            }
            li[data-agy-selecting="1"][data-agy-selected="1"]::before {
              content: attr(data-agy-order);
              background: var(--agy-chk-accent) !important;
              border-color: var(--agy-chk-accent) !important;
              color: var(--agy-chk-accent-ink) !important;
              box-shadow: 0 1px 6px rgba(56, 189, 248, 0.35);
            }
            li[data-agy-selecting="1"][data-agy-selected="1"][data-agy-list-kind="ol"]::after {
              color: var(--agy-chk-accent);
            }
            li[data-agy-selecting="1"] > ul,
            li[data-agy-selecting="1"] > ol {
              margin-top: 6px !important;
              padding-left: 2px !important;
            }

            /* Select (N) pill button & message selection header */
            .__agy_hud_top_pill_row__ {
              display: flex;
              align-items: center;
              justify-content: flex-end;
              margin: 2px 0 4px 0;
            }
            .__agy_hud_select_pill__ {
              display: inline-flex;
              align-items: center;
              gap: 5px;
              height: 23px;
              padding: 0 9px;
              border-radius: 9999px;
              font-size: 11px;
              font-weight: 600;
              line-height: 1;
              cursor: pointer;
              user-select: none;
              white-space: nowrap;
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 14%, transparent);
              background: color-mix(in srgb, var(--foreground, #ffffff) 5%, transparent);
              color: var(--muted-foreground, rgba(165, 170, 180, 0.92));
              transition: background-color 120ms ease, color 120ms ease, border-color 120ms ease;
            }
            .__agy_hud_select_pill__:hover {
              background: color-mix(in srgb, var(--foreground, #ffffff) 10%, transparent);
              color: var(--foreground, #ffffff);
            }
            .__agy_hud_select_pill__[data-state="has-selected"] {
              background: rgba(56, 189, 248, 0.14);
              border-color: rgba(56, 189, 248, 0.45);
              color: var(--agy-chk-accent);
            }
            .__agy_hud_select_pill__[data-state="selecting"] {
              background: var(--agy-chk-accent);
              border-color: var(--agy-chk-accent);
              color: var(--agy-chk-accent-ink);
              font-weight: 700;
            }
            .__agy_hud_select_hdr__ {
              display: flex;
              align-items: center;
              gap: 8px;
              padding: 5.5px 9px;
              margin: 3px 0 7px 0;
              border-radius: 10px;
              background: color-mix(in srgb, var(--card, #181a20) 92%, transparent);
              border: 1px solid rgba(56, 189, 248, 0.34);
              user-select: none;
            }
            .__agy_hud_select_hdr_label__ {
              display: inline-flex;
              align-items: center;
              gap: 6px;
              font-size: 11.5px;
              font-weight: 500;
              color: var(--muted-foreground, rgba(175, 180, 190, 0.92));
              min-width: 0;
              overflow: hidden;
              text-overflow: ellipsis;
              white-space: nowrap;
            }
            .__agy_hud_select_hdr_label__ svg {
              color: var(--agy-chk-accent);
              flex-shrink: 0;
            }
            .__agy_hud_hdr_btn__ {
              display: inline-flex;
              align-items: center;
              justify-content: center;
              height: 22px;
              padding: 0 9px;
              border-radius: 9999px;
              font-size: 11px;
              font-weight: 600;
              cursor: pointer;
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 15%, transparent);
              background: color-mix(in srgb, var(--foreground, #ffffff) 6%, transparent);
              color: var(--foreground, #ffffff);
              transition: background-color 110ms ease, opacity 110ms ease;
            }
            .__agy_hud_hdr_btn__:hover {
              background: color-mix(in srgb, var(--foreground, #ffffff) 12%, transparent);
            }
            .__agy_hud_hdr_btn__.primary {
              background: var(--agy-chk-accent);
              border-color: var(--agy-chk-accent);
              color: var(--agy-chk-accent-ink);
              font-weight: 700;
            }
            .__agy_hud_hdr_btn__.primary:hover {
              opacity: 0.9;
            }

            /* Selected Items Tray docked right above the composer (matches iOS AGYSelectedItemsTrayView) */
            .__agy_hud_selected_tray__ {
              display: none;
              flex-direction: column;
              gap: 6px;
              padding: 7.5px 10px;
              margin-bottom: 7px;
              border-radius: 13px;
              background: var(--card, rgba(22, 24, 30, 0.96));
              border: 1px solid rgba(56, 189, 248, 0.36);
              box-shadow: 0 6px 18px rgba(0, 0, 0, 0.22);
              user-select: none;
            }
            .__agy_hud_selected_tray__.visible {
              display: flex;
            }
            .__agy_hud_tray_top__ {
              display: flex;
              align-items: center;
              gap: 6px;
            }
            .__agy_hud_tray_toggle__ {
              display: inline-flex;
              align-items: center;
              gap: 5.5px;
              padding: 2px 4px;
              border-radius: 6px;
              border: none;
              background: transparent;
              color: var(--foreground, #ffffff);
              font-size: 12px;
              font-weight: 600;
              cursor: pointer;
            }
            .__agy_hud_tray_toggle__:hover {
              background: color-mix(in srgb, var(--foreground, #ffffff) 6%, transparent);
            }
            .__agy_hud_tray_action__ {
              display: inline-flex;
              align-items: center;
              gap: 4px;
              height: 23px;
              padding: 0 8.5px;
              border-radius: 9999px;
              font-size: 11px;
              font-weight: 600;
              cursor: pointer;
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 14%, transparent);
              background: color-mix(in srgb, var(--foreground, #ffffff) 6%, transparent);
              color: var(--foreground, #ffffff);
              transition: background-color 110ms ease, border-color 110ms ease;
            }
            .__agy_hud_tray_action__:hover {
              background: color-mix(in srgb, var(--foreground, #ffffff) 12%, transparent);
            }
            .__agy_hud_tray_action__.accent {
              background: rgba(56, 189, 248, 0.16);
              border-color: rgba(56, 189, 248, 0.48);
              color: var(--agy-chk-accent);
            }
            .__agy_hud_tray_action__.accent:hover {
              background: rgba(56, 189, 248, 0.26);
            }
            .__agy_hud_tray_clear__ {
              display: inline-flex;
              align-items: center;
              justify-content: center;
              width: 23px;
              height: 23px;
              padding: 0;
              border-radius: 9999px;
              font-size: 12px;
              font-weight: 700;
              cursor: pointer;
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 14%, transparent);
              background: color-mix(in srgb, var(--foreground, #ffffff) 6%, transparent);
              color: var(--muted-foreground, rgba(165, 170, 180, 0.9));
              transition: background-color 110ms ease, color 110ms ease;
            }
            .__agy_hud_tray_clear__:hover {
              background: color-mix(in srgb, var(--foreground, #ffffff) 14%, transparent);
              color: var(--foreground, #ffffff);
            }
            .__agy_hud_tray_chips__ {
              display: flex;
              align-items: center;
              gap: 6px;
              overflow-x: auto;
              padding-bottom: 1px;
              scrollbar-width: none;
            }
            .__agy_hud_tray_chips__::-webkit-scrollbar {
              display: none;
            }
            .__agy_hud_tray_chip__ {
              display: inline-flex;
              align-items: center;
              gap: 5.5px;
              padding: 4px 7.5px;
              border-radius: 8.5px;
              background: color-mix(in srgb, var(--foreground, #ffffff) 5.5%, transparent);
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 11%, transparent);
              flex-shrink: 0;
              max-width: 260px;
            }
            .__agy_hud_tray_list__ {
              display: flex;
              flex-direction: column;
              gap: 5px;
              max-height: 152px;
              overflow-y: auto;
              padding-right: 2px;
            }
            .__agy_hud_tray_row__ {
              display: flex;
              align-items: flex-start;
              gap: 7px;
              padding: 5.5px 8px;
              border-radius: 9px;
              background: color-mix(in srgb, var(--foreground, #ffffff) 5.5%, transparent);
              border: 1px solid color-mix(in srgb, var(--foreground, #ffffff) 11%, transparent);
            }
            .__agy_hud_tray_num__ {
              display: inline-flex;
              align-items: center;
              justify-content: center;
              min-width: 17px;
              height: 17px;
              padding: 0 3px;
              border-radius: 5px;
              background: var(--agy-chk-accent);
              color: var(--agy-chk-accent-ink);
              font-size: 10.5px;
              font-weight: 800;
              line-height: 1;
              flex-shrink: 0;
            }
            .__agy_hud_tray_chip_txt__ {
              font-size: 12px;
              font-weight: 500;
              color: var(--foreground, #ffffff);
              white-space: nowrap;
              overflow: hidden;
              text-overflow: ellipsis;
              max-width: 195px;
            }
            .__agy_hud_tray_row_txt__ {
              font-size: 12.5px;
              line-height: 1.35;
              color: var(--foreground, #ffffff);
              flex: 1;
              min-width: 0;
              display: -webkit-box;
              -webkit-line-clamp: 2;
              -webkit-box-orient: vertical;
              overflow: hidden;
            }
            .__agy_hud_tray_rm__ {
              display: inline-flex;
              align-items: center;
              justify-content: center;
              width: 16px;
              height: 16px;
              padding: 0;
              border-radius: 9999px;
              border: none;
              background: color-mix(in srgb, var(--foreground, #ffffff) 10%, transparent);
              color: var(--muted-foreground, rgba(165, 170, 180, 0.9));
              font-size: 11px;
              line-height: 1;
              cursor: pointer;
              flex-shrink: 0;
            }
            .__agy_hud_tray_rm__:hover {
              background: color-mix(in srgb, var(--foreground, #ffffff) 22%, transparent);
              color: var(--foreground, #ffffff);
            }
            """###)
        }

        let combinedCSS = cssParts.joined(separator: "\n")
        let cssLiteralData = (try? JSONSerialization.data(withJSONObject: [combinedCSS])) ?? Data()
        let cssJSONArray = String(data: cssLiteralData, encoding: .utf8) ?? "[\"\"]"

        let styleJS = """
        (() => {
          try {
            const id = '__agy_hud_sidebar_style__';
            const css = (\(cssJSONArray))[0];
            let st = document.getElementById(id);
            if (css.length > 0) {
              if (!st) {
                st = document.createElement('style');
                st.id = id;
                (document.head || document.documentElement).appendChild(st);
              }
              if (st.textContent !== css) st.textContent = css;
            } else if (st) {
              st.remove();
            }
          } catch (e) {}
        })()
        """
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": styleJS,
            "returnByValue": true
        ])
    }

    func pushChatColors(
        _ colors: [String: String],
        updatedAtMs: [String: Double],
        clearPendingChatId: String? = nil
    ) async {
        guard isAlive else { return }
        let jsonData = (try? JSONSerialization.data(withJSONObject: colors)) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        let tsJsonData = (try? JSONSerialization.data(withJSONObject: updatedAtMs)) ?? Data("{}".utf8)
        let tsJsonStr = String(data: tsJsonData, encoding: .utf8) ?? "{}"
        let clearCidData = (try? JSONSerialization.data(withJSONObject: [clearPendingChatId ?? ""])) ?? Data("[\"\"]".utf8)
        let clearCidArrayStr = String(data: clearCidData, encoding: .utf8) ?? "[\"\"]"
        let js = """
        (() => {
          try {
            const next = Object.assign({}, \(jsonStr));
            const serverUpdatedAt = \(tsJsonStr);
            const clearCid = (\(clearCidArrayStr))[0] || '';
            let pending = {};
            try { pending = JSON.parse(localStorage.getItem('__agy_hud_pending_color_ops__') || '{}') || {}; } catch (e) { pending = {}; }
            let pendingChanged = false;
            if (clearCid && Object.prototype.hasOwnProperty.call(pending, clearCid)) {
              const pEntry = pending[clearCid];
              const pTs = (pEntry && typeof pEntry === 'object' && typeof pEntry.ts === 'number') ? pEntry.ts : 0;
              const sTs = Number(serverUpdatedAt[clearCid] || 0);
              if (sTs === 0 || sTs + 5 >= pTs) {
                delete pending[clearCid];
                pendingChanged = true;
              }
            }
            for (const [cid, entry] of Object.entries(pending)) {
              const val = (entry && typeof entry === 'object') ? (entry.c || '') : (typeof entry === 'string' ? entry : '');
              const ts = (entry && typeof entry === 'object' && typeof entry.ts === 'number') ? entry.ts : 0;
              const srvTs = Number(serverUpdatedAt[cid] || 0);
              if ((next[cid] || '') === val || (srvTs > 0 && srvTs >= ts)) {
                delete pending[cid];
                pendingChanged = true;
              } else if (val) {
                next[cid] = val;
              } else {
                delete next[cid];
              }
            }
            if (pendingChanged) {
              if (Object.keys(pending).length === 0) {
                try { localStorage.removeItem('__agy_hud_pending_color_ops__'); } catch (e) {}
              } else {
                try { localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify(pending)); } catch (e) {}
              }
            }
            if (typeof window.__agyHudSetColorsMap === 'function') {
              window.__agyHudSetColorsMap(next);
            } else {
              window.__AGY_HUD_CHAT_COLORS__ = next;
              try { localStorage.setItem('__agy_hud_chat_colors__', JSON.stringify(next)); } catch (e) {}
            }
            const runRefresh = () => {
              if (typeof window.__agyHudRefreshChatColors === 'function') {
                window.__agyHudRefreshChatColors();
              }
            };
            runRefresh();
            requestAnimationFrame(runRefresh);
            setTimeout(runRefresh, 60);
            setTimeout(runRefresh, 220);
          } catch (e) {}
        })()
        """
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    func pushProjectMtimes(_ mtimes: [String: Int64]) async {
        guard isAlive else { return }
        let jsonData = (try? JSONSerialization.data(withJSONObject: mtimes)) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        let js = """
        (() => {
          try {
            const incoming = \(jsonStr);
            const merged = Object.assign({}, window.__AGY_HUD_PROJECT_MTIMES__ || {}, incoming);
            window.__AGY_HUD_PROJECT_MTIMES__ = merged;
            localStorage.setItem('__agy_hud_project_mtimes__', JSON.stringify(merged));
          } catch (e) {}
        })()
        """
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    func pushAutomationProjects(_ autoProjects: [String: Bool]) async {
        guard isAlive else { return }
        let jsonData = (try? JSONSerialization.data(withJSONObject: autoProjects)) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        let js = """
        (() => {
          try {
            const incoming = \(jsonStr);
            if (typeof window.__agyHudSetAutoCfg === 'function') {
              window.__agyHudSetAutoCfg({ projects: incoming });
            } else {
              window.__AGY_HUD_AUTO_PROJECTS__ = incoming;
              localStorage.setItem('__agy_hud_auto_projects__', JSON.stringify(incoming));
            }
          } catch (e) {}
        })()
        """
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    func pushProjectDefaultModels(_ models: [String: String]) async {
        guard isAlive else { return }
        let jsonData = (try? JSONSerialization.data(withJSONObject: models)) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        let js = """
        (() => {
          try {
            const incoming = \(jsonStr);
            if (typeof window.__agyHudSetProjModelsMap === 'function') {
              window.__agyHudSetProjModelsMap(incoming);
            } else {
              window.__AGY_HUD_PROJECT_DEFAULT_MODELS__ = incoming;
              localStorage.setItem('__agy_hud_project_default_models__', JSON.stringify(incoming));
            }
          } catch (e) {}
        })()
        """
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    private func installChatColorsJS(colors: [String: String]) async {
        guard isAlive else { return }
        let jsonData = (try? JSONSerialization.data(withJSONObject: colors)) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"

        let js = """
        (() => {
          try {
            const COLOR_UI_VER = 6;
            const incomingColors = \(jsonStr);
            if (typeof window.__agyHudSetColorsMap === 'function') {
              window.__agyHudSetColorsMap(incomingColors);
            } else {
              window.__AGY_HUD_CHAT_COLORS__ = incomingColors;
              try { localStorage.setItem('__agy_hud_chat_colors__', JSON.stringify(incomingColors)); } catch (e) {}
            }
            if (window.__AGY_HUD_COLOR_UI_VER__ === COLOR_UI_VER) {
              if (typeof window.__agyHudRefreshChatColors === 'function') {
                window.__agyHudRefreshChatColors();
              }
              return;
            }
            if (typeof window.__agyHudCleanupColorUI === 'function') {
              try { window.__agyHudCleanupColorUI(); } catch (e) {}
            }
            // Remove any legacy buttons from older injections so they rebuild cleanly
            document.querySelectorAll('[data-agy-color-btn="1"], [data-agy-header-color-btn="1"]').forEach(el => el.remove());
            window.__AGY_HUD_COLOR_UI_INSTALLED__ = true;
            window.__AGY_HUD_COLOR_UI_VER__ = COLOR_UI_VER;

            const PALETTE = [
              { id: 'red', label: 'Red', hex: '#EF4444' },
              { id: 'orange', label: 'Orange', hex: '#F97316' },
              { id: 'yellow', label: 'Yellow', hex: '#EAB308' },
              { id: 'green', label: 'Green', hex: '#22C55E' },
              { id: 'blue', label: 'Blue', hex: '#3B82F6' },
              { id: 'purple', label: 'Purple', hex: '#A855F7' },
              { id: 'pink', label: 'Pink', hex: '#EC4899' }
            ];
            const HEX_BY_ID = Object.fromEntries(PALETTE.map(p => [p.id, p.hex]));
            const TAG_SVG = '<svg class="__agy_hud_tag_svg__" viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12.586 2.586A2 2 0 0 0 11.172 2H4a2 2 0 0 0-2 2v7.172a2 2 0 0 0 .586 1.414l8.704 8.704a2.426 2.426 0 0 0 3.42 0l6.58-6.58a2.426 2.426 0 0 0 0-3.42z"/><circle cx="7.5" cy="7.5" r=".75" fill="currentColor"/></svg>';

            let popoverChatId = null;
            let rafScheduled = false;
            let fallbackTimer = null;

            function getCurrentRouteChatId() {
              const m = (location.pathname || '').match(/\\/c\\/([0-9a-fA-F-]{8,})/);
              return m ? m[1] : null;
            }

            function ensurePopover() {
              let pop = document.getElementById('__agy_hud_color_popover__');
              if (!pop) {
                pop = document.createElement('div');
                pop.id = '__agy_hud_color_popover__';
                pop.setAttribute('data-no-drag', '');
                pop.setAttribute('data-agy-ui', '1');
                pop.addEventListener('click', ev => ev.stopPropagation());
                document.body.appendChild(pop);
              }
              return pop;
            }

            function closePopover() {
              popoverChatId = null;
              const pop = document.getElementById('__agy_hud_color_popover__');
              if (pop) pop.classList.remove('open');
            }

            function setColorForChat(chatId, colorId) {
              if (!chatId) return;
              const ts = Date.now();
              const normalizedColor = colorId || '';
              const map = Object.assign({}, window.__AGY_HUD_CHAT_COLORS__ || {});
              if (normalizedColor) map[chatId] = normalizedColor;
              else delete map[chatId];
              try {
                const pending = JSON.parse(localStorage.getItem('__agy_hud_pending_color_ops__') || '{}') || {};
                pending[chatId] = { c: normalizedColor, ts };
                localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify(pending));
              } catch (e) {}
              if (typeof window.__agyHudSetColorsMap === 'function') {
                window.__agyHudSetColorsMap(map);
              } else {
                window.__AGY_HUD_CHAT_COLORS__ = map;
                try { localStorage.setItem('__agy_hud_chat_colors__', JSON.stringify(map)); } catch (e) {}
              }
              closePopover();
              refreshAll();
              requestAnimationFrame(() => refreshAll());
              if (typeof window.__agyHudSetChatColor === 'function') {
                try {
                  window.__agyHudSetChatColor(JSON.stringify({ chatId, color: normalizedColor, ts }));
                } catch (e) {}
              }
              try {
                fetch('http://127.0.0.1:17389/api/chat/' + encodeURIComponent(chatId) + '/color', {
                  method: 'POST',
                  headers: { 'Content-Type': 'text/plain;charset=UTF-8' },
                  body: JSON.stringify({ color: normalizedColor, ts, source: 'desktop' })
                }).then(r => r.ok ? r.json() : null).then(d => {
                  if (d && d.ok) {
                    try {
                      const pending = JSON.parse(localStorage.getItem('__agy_hud_pending_color_ops__') || '{}') || {};
                      const cur = pending[chatId];
                      if (cur && typeof cur === 'object' && cur.ts === ts) {
                        delete pending[chatId];
                        if (Object.keys(pending).length === 0) localStorage.removeItem('__agy_hud_pending_color_ops__');
                        else localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify(pending));
                      }
                    } catch (e) {}
                  }
                }).catch(() => {});
              } catch (e) {}
            }

            function openPopover(anchorEl, chatId) {
              if (!chatId) return;
              const pop = ensurePopover();
              if (pop.classList.contains('open') && popoverChatId === chatId) {
                closePopover();
                return;
              }
              popoverChatId = chatId;
              const currentColor = (window.__AGY_HUD_CHAT_COLORS__ || {})[chatId] || '';
              pop.innerHTML = '';

              for (const item of PALETTE) {
                const isActive = currentColor === item.id;
                const sw = document.createElement('button');
                sw.type = 'button';
                sw.className = '__agy_hud_swatch__' + (isActive ? ' active' : '');
                sw.style.background = item.hex;
                sw.textContent = isActive ? '✓' : '';
                sw.title = isActive ? (item.label + ' (click to clear)') : item.label;
                sw.setAttribute('aria-label', item.label);
                sw.addEventListener('click', ev => {
                  ev.stopPropagation();
                  ev.preventDefault();
                  setColorForChat(chatId, isActive ? '' : item.id);
                });
                pop.appendChild(sw);
              }

              const clr = document.createElement('button');
              clr.type = 'button';
              clr.className = '__agy_hud_clear_swatch__';
              clr.textContent = '×';
              clr.title = 'Clear color';
              clr.setAttribute('aria-label', 'Clear color');
              clr.addEventListener('click', ev => {
                ev.stopPropagation();
                ev.preventDefault();
                setColorForChat(chatId, '');
              });
              pop.appendChild(clr);

              pop.classList.add('open');
              const rect = anchorEl.getBoundingClientRect();
              const popRect = pop.getBoundingClientRect();
              let left = rect.left + (rect.width / 2) - (popRect.width / 2);
              left = Math.max(8, Math.min(left, window.innerWidth - popRect.width - 8));
              let top = rect.bottom + 6;
              if (top + popRect.height > window.innerHeight - 8) {
                top = Math.max(8, rect.top - popRect.height - 6);
              }
              pop.style.left = Math.round(left) + 'px';
              pop.style.top = Math.round(top) + 'px';
            }

            function renderButtonIcon(btn, colorId) {
              const hex = colorId ? HEX_BY_ID[colorId] : '';
              const nextKey = hex || 'none';
              if (btn.getAttribute('data-agy-icon-state') === nextKey) return;
              btn.setAttribute('data-agy-icon-state', nextKey);
              if (hex) {
                btn.innerHTML = '';
                const dot = document.createElement('span');
                dot.className = '__agy_hud_color_dot__';
                dot.style.background = hex;
                dot.style.border = '1.5px solid rgba(255,255,255,0.5)';
                dot.style.boxShadow = '0 0 6px ' + hex + '88';
                btn.appendChild(dot);
              } else {
                btn.innerHTML = TAG_SVG;
              }
            }

            function refreshAll() {
              const map = window.__AGY_HUD_CHAT_COLORS__ || {};

              // 1. Decorate sidebar & history conversation rows
              const rows = document.querySelectorAll('[data-testid^="conversation-row-"][data-cascade-id]');
              for (const row of rows) {
                const cid = row.getAttribute('data-cascade-id');
                if (!cid) continue;
                const colorId = map[cid] || '';
                if (colorId && HEX_BY_ID[colorId]) {
                  if (row.getAttribute('data-agy-color') !== colorId) {
                    row.setAttribute('data-agy-color', colorId);
                  }
                  const isIndented = row.classList.contains('pl-[30px]');
                  if (!isIndented) {
                    if (row.getAttribute('data-agy-tight-left') !== '1') {
                      row.setAttribute('data-agy-tight-left', '1');
                    }
                  } else if (row.hasAttribute('data-agy-tight-left')) {
                    row.removeAttribute('data-agy-tight-left');
                  }
                } else {
                  if (row.hasAttribute('data-agy-color')) row.removeAttribute('data-agy-color');
                  if (row.hasAttribute('data-agy-tight-left')) row.removeAttribute('data-agy-tight-left');
                }

                const pinBtn = row.querySelector('[data-testid="conversation-pin-button"]') || row.querySelector('[data-testid="conversation-kebab"]');
                if (pinBtn && pinBtn.parentElement) {
                  let btn = pinBtn.parentElement.querySelector('[data-agy-color-btn="1"]');
                  if (!btn) {
                    btn = document.createElement('button');
                    btn.type = 'button';
                    btn.className = '__agy_hud_color_btn__';
                    btn.setAttribute('data-agy-color-btn', '1');
                    btn.setAttribute('data-agy-ui', '1');
                    btn.setAttribute('data-no-drag', '');
                    btn.setAttribute('aria-label', 'Color tag');
                    btn.title = 'Color tag';
                    btn.addEventListener('click', ev => {
                      ev.stopPropagation();
                      ev.preventDefault();
                      const currentCid = row.getAttribute('data-cascade-id');
                      openPopover(btn, currentCid);
                    });
                    pinBtn.parentElement.insertBefore(btn, pinBtn);
                  }
                  renderButtonIcon(btn, colorId);
                }
              }

              // 2. Decorate open chat top titlebar toolbar
              const toolbar = document.querySelector('[data-testid="pane-titlebar-toolbar"]');
              if (toolbar) {
                const routeCid = getCurrentRouteChatId();
                let hBtn = toolbar.querySelector('[data-agy-header-color-btn="1"]');
                if (routeCid) {
                  if (!hBtn) {
                    hBtn = document.createElement('button');
                    hBtn.type = 'button';
                    hBtn.className = '__agy_hud_header_color_btn__';
                    hBtn.setAttribute('data-agy-header-color-btn', '1');
                    hBtn.setAttribute('data-agy-ui', '1');
                    hBtn.setAttribute('data-no-drag', '');
                    hBtn.setAttribute('aria-label', 'Color tag');
                    hBtn.title = 'Color tag';
                    hBtn.addEventListener('click', ev => {
                      ev.stopPropagation();
                      ev.preventDefault();
                      openPopover(hBtn, getCurrentRouteChatId());
                    });
                    toolbar.insertBefore(hBtn, toolbar.firstChild);
                  }
                  hBtn.style.display = 'inline-flex';
                  renderButtonIcon(hBtn, map[routeCid] || '');
                } else if (hBtn) {
                  hBtn.style.display = 'none';
                }
              }
            }

            function runScheduledRefresh() {
              rafScheduled = false;
              if (fallbackTimer) {
                clearTimeout(fallbackTimer);
                fallbackTimer = null;
              }
              refreshAll();
            }

            function scheduleRefresh() {
              if (rafScheduled) return;
              rafScheduled = true;
              requestAnimationFrame(runScheduledRefresh);
              // Fallback timer ensures DOM updates still execute when Antigravity is occluded/backgrounded and Chromium throttles rAF
              fallbackTimer = setTimeout(runScheduledRefresh, 75);
            }

            const onDocClick = () => closePopover();
            const onDocKeyDown = ev => { if (ev.key === 'Escape') closePopover(); };
            const onScroll = ev => {
              if (ev.target && ev.target.closest && (ev.target.closest('[role="navigation"]') || ev.target.querySelector?.('[data-testid^="conversation-row-"]'))) {
                scheduleRefresh();
              }
            };
            const onVisibilityOrFocus = () => refreshAll();

            document.addEventListener('click', onDocClick);
            document.addEventListener('keydown', onDocKeyDown);
            document.addEventListener('scroll', onScroll, true);
            document.addEventListener('visibilitychange', onVisibilityOrFocus);
            window.addEventListener('focus', onVisibilityOrFocus);
            window.addEventListener('popstate', scheduleRefresh);

            const obs = new MutationObserver(mutations => {
              for (const m of mutations) {
                const t = m.target;
                if (t && t.closest && t.closest('[data-agy-ui="1"]')) continue;
                scheduleRefresh();
                return;
              }
            });
            obs.observe(document.body || document.documentElement, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ['data-cascade-id']
            });

            window.__agyHudRefreshChatColors = refreshAll;
            window.__agyHudCleanupColorUI = () => {
              obs.disconnect();
              if (fallbackTimer) {
                clearTimeout(fallbackTimer);
                fallbackTimer = null;
              }
              document.removeEventListener('click', onDocClick);
              document.removeEventListener('keydown', onDocKeyDown);
              document.removeEventListener('scroll', onScroll, true);
              document.removeEventListener('visibilitychange', onVisibilityOrFocus);
              window.removeEventListener('focus', onVisibilityOrFocus);
              window.removeEventListener('popstate', scheduleRefresh);
            };

            refreshAll();
          } catch (e) {}
        })()
        """
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    private func installListCheckboxesJS(enabled: Bool) async {
        guard isAlive else { return }

        if !enabled {
            let disableJS = ###"""
            (() => {
              try {
                if (typeof window.__agyHudCleanupListCheckboxes === 'function') {
                  window.__agyHudCleanupListCheckboxes();
                }
                window.__AGY_HUD_LIST_CHK_VER__ = 0;
              } catch (e) {}
            })()
            """###
            _ = await sendCommand("Runtime.evaluate", params: [
                "expression": disableJS,
                "returnByValue": true
            ])
            return
        }

        let js = ###"""
        (() => {
          try {
            const LIST_CHK_VER = 2;
            if (window.__AGY_HUD_LIST_CHK_VER__ === LIST_CHK_VER) {
              if (typeof window.__agyHudRefreshListCheckboxes === 'function') {
                window.__agyHudRefreshListCheckboxes();
              }
              return;
            }
            if (typeof window.__agyHudCleanupListCheckboxes === 'function') {
              try { window.__agyHudCleanupListCheckboxes(); } catch (e) {}
            }
            window.__AGY_HUD_LIST_CHK_VER__ = LIST_CHK_VER;

            const CHECKLIST_SVG = '<svg viewBox="0 0 24 24" width="12" height="12" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 6h11"/><path d="M9 12h11"/><path d="M9 18h11"/><path d="m3 6 1.5 1.5L7 5"/><path d="m3 12 1.5 1.5L7 11"/><circle cx="4.5" cy="18" r="1.2" fill="currentColor" stroke="none"/></svg>';
            const CHECK_SVG = '<svg viewBox="0 0 24 24" width="11.5" height="11.5" fill="none" stroke="currentColor" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"/></svg>';
            const CHECK_CIRCLE_SVG = '<svg viewBox="0 0 24 24" width="13.5" height="13.5" fill="none" stroke="#38BDF8" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9.5"/><path d="m8.2 12.3 2.5 2.5 5.3-5.4"/></svg>';
            const INSERT_SVG = '<svg viewBox="0 0 24 24" width="11.5" height="11.5" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 4v11"/><path d="m7.5 10.5 4.5 4.5 4.5-4.5"/><path d="M5 19h14"/></svg>';
            const COPY_SVG = '<svg viewBox="0 0 24 24" width="11.5" height="11.5" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>';
            const CHEV_UP_SVG = '<svg viewBox="0 0 24 24" width="11" height="11" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="m18 15-6-6-6 6"/></svg>';
            const CHEV_DOWN_SVG = '<svg viewBox="0 0 24 24" width="11" height="11" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="m6 9 6 6 6-6"/></svg>';

            // Preserve existing per-cascade selections across hot updates if present
            const stateByCascade = window.__AGY_HUD_LIST_STATE__ || (window.__AGY_HUD_LIST_STATE__ = new Map());
            const itemsByMsgId = new Map();

            let rafScheduled = false;
            let suppressClickUntil = 0;
            let autoSubmittingCascade = null;

            const scrub = {
              active: false,
              cascadeId: null,
              msgId: null,
              startKey: null,
              targetSelect: true,
              startX: 0,
              startY: 0,
              lastY: 0,
              crossed: false
            };

            function getRouteCascadeId() {
              const m = (location.pathname || '').match(/\/c\/([0-9a-fA-F-]{8,})/);
              return m ? m[1] : 'default';
            }

            function getCascadeState(cascadeId) {
              const cid = cascadeId || getRouteCascadeId();
              let st = stateByCascade.get(cid);
              if (!st) {
                st = {
                  selectedItems: [],
                  selectingMsgIds: new Set(),
                  trayExpanded: false,
                  flashLabel: ''
                };
                stateByCascade.set(cid, st);
              }
              return st;
            }

            function readFiberMeta(el) {
              if (!el) return { cascadeId: null, turnKey: null };
              const fk = Object.keys(el).find(k => k.startsWith('__reactFiber$'));
              let f = fk ? el[fk] : null;
              let cascadeId = null;
              let turnKey = null;
              for (let i = 0; i < 18 && f; i++, f = f.return) {
                const p = f.memoizedProps;
                if (p && typeof p === 'object') {
                  if (!cascadeId && typeof p.cascadeId === 'string' && p.cascadeId.length > 0) {
                    cascadeId = p.cascadeId;
                  }
                  if (turnKey === null) {
                    if (p.userStepIndex !== undefined && p.userStepIndex !== null) {
                      turnKey = 'u' + String(p.userStepIndex);
                    } else if (p.stepIndex !== undefined && p.stepIndex !== null) {
                      turnKey = 's' + String(p.stepIndex);
                    } else if (typeof p.turnId === 'string' && p.turnId.length > 0) {
                      turnKey = 't' + p.turnId;
                    }
                  }
                }
                if (turnKey === null && f.key !== null && f.key !== undefined && String(f.key) !== '') {
                  const ks = String(f.key);
                  if (/^\d+$/.test(ks) || ks.length >= 4) {
                    turnKey = 'k' + ks;
                  }
                }
                if (cascadeId && turnKey !== null) break;
              }
              return { cascadeId, turnKey };
            }

            function isInsideThinkingOrIgnored(el, rootBoundary) {
              let cur = el;
              while (cur && cur !== rootBoundary && cur !== document.body) {
                if (cur.nodeType === 1) {
                  const tag = cur.tagName;
                  if (tag === 'PRE' || tag === 'CODE' || tag === 'TABLE' || tag === 'THEAD' || tag === 'TBODY') {
                    return true;
                  }
                  if (cur.getAttribute('data-agy-ui') === '1') return true;
                  const tid = cur.getAttribute('data-testid');
                  if (tid === 'user-input-step' || tid === 'thinking-collapsible-trigger' || tid === 'worked-for-collapsible') {
                    return true;
                  }
                  if (cur.classList && cur.classList.contains('text-secondary-foreground') && cur.classList.contains('pl-2')) {
                    return true;
                  }
                  if (cur.querySelector && cur.firstElementChild) {
                    const firstBtn = cur.firstElementChild.querySelector
                      ? cur.firstElementChild.querySelector('[data-testid="thinking-collapsible-trigger"]')
                      : null;
                    if (firstBtn && !firstBtn.contains(el)) {
                      return true;
                    }
                  }
                }
                cur = cur.parentElement;
              }
              return false;
            }

            function extractOwnPlainText(li) {
              const parts = [];
              function walk(node) {
                if (!node) return;
                if (node.nodeType === 3) {
                  parts.push(node.nodeValue || '');
                  return;
                }
                if (node.nodeType !== 1) return;
                const tag = node.tagName;
                if (tag === 'UL' || tag === 'OL' || tag === 'PRE' || tag === 'SVG' || tag === 'STYLE' || tag === 'SCRIPT') {
                  return;
                }
                if (tag === 'INPUT' && node.type === 'checkbox') return;
                if (node.getAttribute('data-agy-ui') === '1') return;
                for (let c = node.firstChild; c; c = c.nextSibling) {
                  walk(c);
                }
              }
              walk(li);
              let text = parts.join('').replace(/\s+/g, ' ').trim();
              text = text.replace(/^\[[ xX]\]\s+/, '');
              return text;
            }

            function computeOrderedMarker(li) {
              const parent = li.parentElement;
              if (!parent || parent.tagName !== 'OL') return '•';
              const start = parseInt(parent.getAttribute('start') || '1', 10);
              const base = Number.isFinite(start) ? start : 1;
              let offset = 0;
              for (let sib = parent.firstElementChild; sib; sib = sib.nextElementSibling) {
                if (sib === li) break;
                if (sib.tagName === 'LI') offset += 1;
              }
              const explicitVal = li.getAttribute('value');
              if (explicitVal && /^\d+$/.test(explicitVal)) {
                return explicitVal + '.';
              }
              return String(base + offset) + '.';
            }

            function getOrderMapForCascade(st) {
              const map = new Map();
              st.selectedItems.forEach((it, i) => {
                map.set(it.key, i + 1);
              });
              return map;
            }

            function toggleItem(cascadeId, item) {
              if (!item) return;
              const st = getCascadeState(cascadeId);
              const idx = st.selectedItems.findIndex(x => x.key === item.key);
              if (idx >= 0) {
                st.selectedItems.splice(idx, 1);
                if (st.selectedItems.length === 0) {
                  st.trayExpanded = false;
                }
              } else {
                st.selectedItems.push({
                  key: item.key,
                  msgId: item.msgId,
                  cascadeId: cascadeId,
                  marker: item.marker,
                  plainText: item.plainText
                });
              }
              refreshAll();
            }

            function setItemSelected(cascadeId, item, shouldSelect) {
              if (!item) return;
              const st = getCascadeState(cascadeId);
              const idx = st.selectedItems.findIndex(x => x.key === item.key);
              if (shouldSelect) {
                if (idx < 0) {
                  st.selectedItems.push({
                    key: item.key,
                    msgId: item.msgId,
                    cascadeId: cascadeId,
                    marker: item.marker,
                    plainText: item.plainText
                  });
                }
              } else if (idx >= 0) {
                st.selectedItems.splice(idx, 1);
                if (st.selectedItems.length === 0) {
                  st.trayExpanded = false;
                }
              }
            }

            function formatSelectedItemsMarkdown(items) {
              if (!items || !items.length) return '';
              const lines = items.map((it, idx) => `${idx + 1}. ${it.plainText}`);
              return 'Selected items:\n' + lines.join('\n');
            }

            function findComposerElement(inputBox) {
              const scope = inputBox || document;
              return scope.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || scope.querySelector('[contenteditable="true"][role="combobox"]')
                || scope.querySelector('[contenteditable="true"]')
                || document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]');
            }

            function setSelectionCollapse(el, toStart) {
              el.focus();
              const sel = window.getSelection();
              if (!sel) return;
              const range = document.createRange();
              range.selectNodeContents(el);
              range.collapse(!!toStart);
              sel.removeAllRanges();
              sel.addRange(range);
            }

            function dispatchLexicalPaste(el, textToPaste) {
              const beforeLen = (el.innerText || '').length;
              try {
                const dt = new DataTransfer();
                dt.setData('text/plain', textToPaste);
                const evt = new ClipboardEvent('paste', {
                  bubbles: true,
                  cancelable: true,
                  clipboardData: dt
                });
                el.dispatchEvent(evt);
              } catch (e) {}
              const afterLen = (el.innerText || '').length;
              if (afterLen === beforeLen) {
                try {
                  document.execCommand('insertText', false, textToPaste);
                } catch (e) {}
              }
            }

            function insertItemsIntoComposer(inputBox, cascadeId, forAutoSend) {
              const st = getCascadeState(cascadeId);
              if (!st.selectedItems.length) return false;
              const el = findComposerElement(inputBox);
              if (!el) return false;

              const itemsSnapshot = st.selectedItems.slice();
              const block = formatSelectedItemsMarkdown(itemsSnapshot);
              const hasDecorators = el.querySelectorAll('[data-lexical-decorator="true"], [data-lexical-decorator]').length > 0;
              const rawText = (el.innerText || '').trim();

              st.selectedItems = [];
              st.selectingMsgIds.clear();
              st.trayExpanded = false;
              refreshAll();

              if (!hasDecorators && rawText.length === 0) {
                setSelectionCollapse(el, false);
                dispatchLexicalPaste(el, forAutoSend ? block : (block + '\n\n'));
                setSelectionCollapse(el, false);
              } else if (forAutoSend || hasDecorators || rawText.startsWith('/')) {
                setSelectionCollapse(el, false);
                dispatchLexicalPaste(el, '\n\n' + block);
                setSelectionCollapse(el, false);
              } else {
                setSelectionCollapse(el, true);
                dispatchLexicalPaste(el, block + '\n\n');
                setSelectionCollapse(el, false);
              }
              return true;
            }

            function copyItemsToClipboard(cascadeId) {
              const st = getCascadeState(cascadeId);
              if (!st.selectedItems.length) return;
              const text = st.selectedItems.map((it, idx) => `${idx + 1}. ${it.plainText}`).join('\n');
              const done = () => {
                st.flashLabel = 'Copied ✓';
                refreshAll();
                setTimeout(() => {
                  if (st.flashLabel === 'Copied ✓') {
                    st.flashLabel = '';
                    refreshAll();
                  }
                }, 1400);
              };
              if (navigator.clipboard && navigator.clipboard.writeText) {
                navigator.clipboard.writeText(text).then(done).catch(() => {
                  fallbackCopy(text);
                  done();
                });
              } else {
                fallbackCopy(text);
                done();
              }
            }

            function fallbackCopy(text) {
              const ta = document.createElement('textarea');
              ta.value = text;
              ta.style.position = 'fixed';
              ta.style.opacity = '0';
              document.body.appendChild(ta);
              ta.select();
              try { document.execCommand('copy'); } catch (e) {}
              ta.remove();
            }

            function updateSelectPillButton(btn, cascadeId, msgId, totalCount, selectedInMsg, isSelecting) {
              const stateStr = isSelecting ? 'selecting' : (selectedInMsg > 0 ? 'has-selected' : 'idle');
              const label = isSelecting
                ? 'Done'
                : (selectedInMsg > 0 ? `${selectedInMsg} selected` : `Select (${totalCount})`);
              const sig = `${stateStr}:${label}:${msgId}`;
              if (btn.getAttribute('data-agy-render-sig') === sig) return;
              btn.setAttribute('data-agy-render-sig', sig);
              btn.setAttribute('data-state', stateStr);
              btn.setAttribute('data-agy-msg-id', msgId);
              btn.setAttribute('data-agy-cascade-id', cascadeId);
              btn.title = isSelecting ? 'Finish item selection' : 'Select list items';
              btn.setAttribute('aria-label', btn.title);
              btn.innerHTML = (isSelecting ? CHECK_SVG : CHECKLIST_SVG) + `<span>${label}</span>`;
            }

            function makeSelectPillButton(cascadeId, msgId) {
              const btn = document.createElement('button');
              btn.type = 'button';
              btn.className = '__agy_hud_select_pill__';
              btn.setAttribute('data-agy-ui', '1');
              btn.setAttribute('data-no-drag', '');
              btn.addEventListener('click', ev => {
                ev.preventDefault();
                ev.stopPropagation();
                const cid = btn.getAttribute('data-agy-cascade-id') || cascadeId;
                const mid = btn.getAttribute('data-agy-msg-id') || msgId;
                const st = getCascadeState(cid);
                if (st.selectingMsgIds.has(mid)) {
                  st.selectingMsgIds.delete(mid);
                } else {
                  st.selectingMsgIds.add(mid);
                }
                refreshAll();
              });
              return btn;
            }

            function decorateOutcomeBlocks(rootEl) {
              if (!rootEl) return;
              const tldrRe = /^(?:tl;dr|tldr|итог|суть|коротко|bottom line|summary)\s*[:—–]\s*\S/i;
              const actionRe = /^(?:от тебя|что нужно от тебя|нужно от тебя|action needed|need from you|needed from you|your action|action)\s*[:—–]\s*(.+)$/i;
              const emptyActRe = /^(?:none|nothing|nothing needed|no action needed|ничего|ничего не нужно|ничего не требуется|нет)\.?$/i;

              const paras = rootEl.querySelectorAll('.leading-relaxed.select-text p');
              for (const p of paras) {
                if (isInsideThinkingOrIgnored(p, rootEl)) continue;
                const txt = (p.textContent || '').replace(/\s+/g, ' ').trim();
                if (tldrRe.test(txt)) {
                  if (p.getAttribute('data-agy-tldr') !== '1') p.setAttribute('data-agy-tldr', '1');
                  if (p.hasAttribute('data-agy-action')) p.removeAttribute('data-agy-action');
                } else {
                  if (p.hasAttribute('data-agy-tldr')) p.removeAttribute('data-agy-tldr');
                  const am = txt.match(actionRe);
                  if (am && !emptyActRe.test(am[1].trim())) {
                    if (p.getAttribute('data-agy-action') !== '1') p.setAttribute('data-agy-action', '1');
                  } else if (p.hasAttribute('data-agy-action')) {
                    p.removeAttribute('data-agy-action');
                  }
                }
              }

              const lis = rootEl.querySelectorAll('.leading-relaxed.select-text li');
              for (const li of lis) {
                if (isInsideThinkingOrIgnored(li, rootEl)) continue;
                const ownTxt = extractOwnPlainText(li);
                const am = ownTxt.match(actionRe);
                if (am && !emptyActRe.test(am[1].trim())) {
                  if (li.getAttribute('data-agy-action') !== '1') li.setAttribute('data-agy-action', '1');
                } else if (li.hasAttribute('data-agy-action')) {
                  li.removeAttribute('data-agy-action');
                }
              }
            }

            function renderMessageDecorations(containerEl, cascadeId, msgId, items, isArtifact) {
              decorateOutcomeBlocks(containerEl);
              const st = getCascadeState(cascadeId);
              const orderMap = getOrderMapForCascade(st);
              const isSelecting = st.selectingMsgIds.has(msgId);
              let selectedInMsg = 0;
              for (const it of items) {
                if (orderMap.has(it.key)) selectedInMsg += 1;
              }
              const hasAnySelectedInMsg = selectedInMsg > 0;

              for (const it of items) {
                const li = it.el;
                if (li.getAttribute('data-agy-item-key') !== it.key) li.setAttribute('data-agy-item-key', it.key);
                if (li.getAttribute('data-agy-msg-id') !== msgId) li.setAttribute('data-agy-msg-id', msgId);
                if (li.getAttribute('data-agy-cascade-id') !== cascadeId) li.setAttribute('data-agy-cascade-id', cascadeId);
                if (li.getAttribute('data-agy-list-kind') !== it.kind) li.setAttribute('data-agy-list-kind', it.kind);
                if (it.kind === 'ol' && li.getAttribute('data-agy-marker') !== it.marker) {
                  li.setAttribute('data-agy-marker', it.marker);
                }

                if (isSelecting) {
                  if (li.getAttribute('data-agy-selecting') !== '1') li.setAttribute('data-agy-selecting', '1');
                } else if (li.hasAttribute('data-agy-selecting')) {
                  li.removeAttribute('data-agy-selecting');
                }

                if (hasAnySelectedInMsg) {
                  if (li.getAttribute('data-agy-has-selection') !== '1') li.setAttribute('data-agy-has-selection', '1');
                } else if (li.hasAttribute('data-agy-has-selection')) {
                  li.removeAttribute('data-agy-has-selection');
                }

                const ord = orderMap.get(it.key);
                if (ord !== undefined) {
                  if (li.getAttribute('data-agy-selected') !== '1') li.setAttribute('data-agy-selected', '1');
                  const ordStr = String(ord);
                  if (li.getAttribute('data-agy-order') !== ordStr) li.setAttribute('data-agy-order', ordStr);
                } else {
                  if (li.hasAttribute('data-agy-selected')) li.removeAttribute('data-agy-selected');
                  if (li.hasAttribute('data-agy-order')) li.removeAttribute('data-agy-order');
                }
              }

              // Anchor point right above the first Markdown block containing list items
              const firstLi = items[0] ? items[0].el : null;
              const firstMd = firstLi ? firstLi.closest('.leading-relaxed.select-text') : null;
              const mdHost = (firstMd && firstMd.parentElement) ? firstMd.parentElement : containerEl;

              let hdr = mdHost ? mdHost.querySelector(':scope > [data-agy-select-hdr="1"]') : null;
              let topPillRow = mdHost ? mdHost.querySelector(':scope > [data-agy-top-pill="1"]') : null;

              if (isSelecting && items.length > 0 && mdHost) {
                if (topPillRow) topPillRow.remove();
                if (!hdr) {
                  hdr = document.createElement('div');
                  hdr.className = '__agy_hud_select_hdr__';
                  hdr.setAttribute('data-agy-ui', '1');
                  hdr.setAttribute('data-agy-select-hdr', '1');
                  mdHost.insertBefore(hdr, firstMd || mdHost.firstChild);
                }
                const allSelected = selectedInMsg === items.length;
                const allLabel = allSelected ? 'None' : `All (${items.length})`;
                const hdrSig = `${msgId}:${allLabel}`;
                if (hdr.getAttribute('data-agy-render-sig') !== hdrSig) {
                  hdr.setAttribute('data-agy-render-sig', hdrSig);
                  hdr.innerHTML = '';

                  const lbl = document.createElement('div');
                  lbl.className = '__agy_hud_select_hdr_label__';
                  lbl.innerHTML = CHECKLIST_SVG + '<span>Click or drag checkboxes</span>';
                  hdr.appendChild(lbl);

                  const spacer = document.createElement('div');
                  spacer.style.flex = '1';
                  hdr.appendChild(spacer);

                  const allBtn = document.createElement('button');
                  allBtn.type = 'button';
                  allBtn.className = '__agy_hud_hdr_btn__';
                  allBtn.textContent = allLabel;
                  allBtn.addEventListener('click', ev => {
                    ev.preventDefault();
                    ev.stopPropagation();
                    const curItems = itemsByMsgId.get(msgId) || [];
                    const curState = getCascadeState(cascadeId);
                    const curMap = getOrderMapForCascade(curState);
                    const curAll = curItems.length > 0 && curItems.every(x => curMap.has(x.key));
                    if (curAll) {
                      const keys = new Set(curItems.map(x => x.key));
                      curState.selectedItems = curState.selectedItems.filter(x => !keys.has(x.key));
                      if (curState.selectedItems.length === 0) curState.trayExpanded = false;
                    } else {
                      for (const x of curItems) {
                        setItemSelected(cascadeId, x, true);
                      }
                    }
                    refreshAll();
                  });
                  hdr.appendChild(allBtn);

                  const doneBtn = document.createElement('button');
                  doneBtn.type = 'button';
                  doneBtn.className = '__agy_hud_hdr_btn__ primary';
                  doneBtn.textContent = 'Done';
                  doneBtn.addEventListener('click', ev => {
                    ev.preventDefault();
                    ev.stopPropagation();
                    getCascadeState(cascadeId).selectingMsgIds.delete(msgId);
                    refreshAll();
                  });
                  hdr.appendChild(doneBtn);
                }
              } else {
                if (hdr) hdr.remove();
                const showTopPill = (items.length >= 5 || (isArtifact && items.length >= 2));
                if (showTopPill && mdHost) {
                  if (!topPillRow) {
                    topPillRow = document.createElement('div');
                    topPillRow.className = '__agy_hud_top_pill_row__';
                    topPillRow.setAttribute('data-agy-ui', '1');
                    topPillRow.setAttribute('data-agy-top-pill', '1');
                    topPillRow.appendChild(makeSelectPillButton(cascadeId, msgId));
                    mdHost.insertBefore(topPillRow, firstMd || mdHost.firstChild);
                  }
                  const btn = topPillRow.querySelector('.__agy_hud_select_pill__');
                  if (btn) updateSelectPillButton(btn, cascadeId, msgId, items.length, selectedInMsg, false);
                } else if (topPillRow) {
                  topPillRow.remove();
                }
              }

              // Bottom message toolbar pill (matches iOS footer opposite "just now" + Copy)
              if (!isArtifact) {
                const turnParent = containerEl.parentElement;
                const toolbarRow = turnParent
                  ? turnParent.querySelector('[data-testid="cascade-system-message-toolbar"] > div')
                  : null;
                if (toolbarRow) {
                  let fBtn = toolbarRow.querySelector(':scope > [data-agy-footer-pill="1"]');
                  if (items.length >= 2 || isSelecting || selectedInMsg > 0) {
                    if (!fBtn) {
                      fBtn = makeSelectPillButton(cascadeId, msgId);
                      fBtn.setAttribute('data-agy-footer-pill', '1');
                      toolbarRow.insertBefore(fBtn, toolbarRow.firstChild);
                    }
                    updateSelectPillButton(fBtn, cascadeId, msgId, items.length, selectedInMsg, isSelecting);
                  } else if (fBtn) {
                    fBtn.remove();
                  }
                }
              }
            }

            function renderTrayForInputBox(inputBox, cascadeId) {
              const innerBox = inputBox.querySelector('#antigravity\\.agentSidePanelInputBox') || inputBox.lastElementChild;
              if (!innerBox) return;

              let tray = inputBox.querySelector(':scope > [data-agy-selected-tray="1"]');
              const st = getCascadeState(cascadeId);
              const items = st.selectedItems;

              if (!items.length) {
                if (tray) {
                  tray.classList.remove('visible');
                  tray.setAttribute('data-agy-render-sig', 'empty');
                  tray.innerHTML = '';
                }
                return;
              }

              if (!tray) {
                tray = document.createElement('div');
                tray.className = '__agy_hud_selected_tray__';
                tray.setAttribute('data-agy-ui', '1');
                tray.setAttribute('data-agy-selected-tray', '1');
                tray.setAttribute('data-no-drag', '');
                inputBox.insertBefore(tray, innerBox);
              }
              tray.classList.add('visible');

              const sig = `${cascadeId}:${st.trayExpanded ? '1' : '0'}:${st.flashLabel}:` + items.map(x => x.key).join('|');
              if (tray.getAttribute('data-agy-render-sig') === sig) return;
              tray.setAttribute('data-agy-render-sig', sig);
              tray.innerHTML = '';

              const top = document.createElement('div');
              top.className = '__agy_hud_tray_top__';

              const toggleBtn = document.createElement('button');
              toggleBtn.type = 'button';
              toggleBtn.className = '__agy_hud_tray_toggle__';
              toggleBtn.innerHTML = CHECK_CIRCLE_SVG
                + `<span>${items.length} selected</span>`
                + (st.trayExpanded ? CHEV_DOWN_SVG : CHEV_UP_SVG);
              toggleBtn.addEventListener('click', ev => {
                ev.preventDefault();
                ev.stopPropagation();
                st.trayExpanded = !st.trayExpanded;
                refreshAll();
              });
              top.appendChild(toggleBtn);

              const spacer = document.createElement('div');
              spacer.style.flex = '1';
              top.appendChild(spacer);

              const insertBtn = document.createElement('button');
              insertBtn.type = 'button';
              insertBtn.className = '__agy_hud_tray_action__ accent';
              insertBtn.title = 'Insert selected items into message input';
              insertBtn.innerHTML = INSERT_SVG + '<span>Insert</span>';
              insertBtn.addEventListener('click', ev => {
                ev.preventDefault();
                ev.stopPropagation();
                insertItemsIntoComposer(inputBox, cascadeId, false);
              });
              top.appendChild(insertBtn);

              const copyBtn = document.createElement('button');
              copyBtn.type = 'button';
              copyBtn.className = '__agy_hud_tray_action__';
              copyBtn.title = 'Copy selected items';
              copyBtn.innerHTML = COPY_SVG + `<span>${st.flashLabel || 'Copy'}</span>`;
              copyBtn.addEventListener('click', ev => {
                ev.preventDefault();
                ev.stopPropagation();
                copyItemsToClipboard(cascadeId);
              });
              top.appendChild(copyBtn);

              const clearBtn = document.createElement('button');
              clearBtn.type = 'button';
              clearBtn.className = '__agy_hud_tray_clear__';
              clearBtn.title = 'Clear selected items';
              clearBtn.setAttribute('aria-label', 'Clear selected items');
              clearBtn.textContent = '×';
              clearBtn.addEventListener('click', ev => {
                ev.preventDefault();
                ev.stopPropagation();
                st.selectedItems = [];
                st.selectingMsgIds.clear();
                st.trayExpanded = false;
                refreshAll();
              });
              top.appendChild(clearBtn);

              tray.appendChild(top);

              if (st.trayExpanded) {
                const listEl = document.createElement('div');
                listEl.className = '__agy_hud_tray_list__';
                items.forEach((it, idx) => {
                  const row = document.createElement('div');
                  row.className = '__agy_hud_tray_row__';

                  const num = document.createElement('span');
                  num.className = '__agy_hud_tray_num__';
                  num.textContent = String(idx + 1);
                  row.appendChild(num);

                  const txt = document.createElement('span');
                  txt.className = '__agy_hud_tray_row_txt__';
                  txt.textContent = it.plainText;
                  row.appendChild(txt);

                  const rm = document.createElement('button');
                  rm.type = 'button';
                  rm.className = '__agy_hud_tray_rm__';
                  rm.title = 'Remove item';
                  rm.textContent = '×';
                  rm.addEventListener('click', ev => {
                    ev.preventDefault();
                    ev.stopPropagation();
                    st.selectedItems = st.selectedItems.filter(x => x.key !== it.key);
                    if (!st.selectedItems.length) st.trayExpanded = false;
                    refreshAll();
                  });
                  row.appendChild(rm);

                  listEl.appendChild(row);
                });
                tray.appendChild(listEl);
              } else {
                const chipsEl = document.createElement('div');
                chipsEl.className = '__agy_hud_tray_chips__';
                items.forEach((it, idx) => {
                  const chip = document.createElement('div');
                  chip.className = '__agy_hud_tray_chip__';

                  const num = document.createElement('span');
                  num.className = '__agy_hud_tray_num__';
                  num.textContent = String(idx + 1);
                  chip.appendChild(num);

                  const txt = document.createElement('span');
                  txt.className = '__agy_hud_tray_chip_txt__';
                  txt.textContent = it.plainText;
                  txt.title = it.plainText;
                  chip.appendChild(txt);

                  const rm = document.createElement('button');
                  rm.type = 'button';
                  rm.className = '__agy_hud_tray_rm__';
                  rm.title = 'Remove item';
                  rm.textContent = '×';
                  rm.addEventListener('click', ev => {
                    ev.preventDefault();
                    ev.stopPropagation();
                    st.selectedItems = st.selectedItems.filter(x => x.key !== it.key);
                    if (!st.selectedItems.length) st.trayExpanded = false;
                    refreshAll();
                  });
                  chip.appendChild(rm);

                  chipsEl.appendChild(chip);
                });
                tray.appendChild(chipsEl);
              }
            }

            function collectSelectableItems(rootEl, msgId, cascadeId) {
              const rawLis = rootEl.querySelectorAll('li');
              const items = [];
              let idx = 0;
              for (const li of rawLis) {
                if (!li.closest('.leading-relaxed.select-text')) continue;
                if (isInsideThinkingOrIgnored(li, rootEl)) continue;
                const plainText = extractOwnPlainText(li);
                if (!plainText) continue;
                const parentTag = li.parentElement ? li.parentElement.tagName : 'UL';
                const kind = parentTag === 'OL' ? 'ol' : 'ul';
                const marker = kind === 'ol' ? computeOrderedMarker(li) : '•';
                items.push({
                  key: `${msgId}#${idx}`,
                  msgId,
                  cascadeId,
                  kind,
                  marker,
                  plainText,
                  el: li
                });
                idx += 1;
              }
              return items;
            }

            function refreshAll() {
              itemsByMsgId.clear();
              const routeCid = getRouteCascadeId();

              // 1. Agent response articles in conversation view
              const agentArticles = document.querySelectorAll('[role="article"][aria-label="Agent response"]');
              agentArticles.forEach((article, domIdx) => {
                const meta = readFiberMeta(article);
                const cascadeId = meta.cascadeId || routeCid;
                const turnKey = meta.turnKey !== null ? meta.turnKey : ('dom' + domIdx);
                const msgId = `${cascadeId}::turn:${turnKey}`;
                const items = collectSelectableItems(article, msgId, cascadeId);
                itemsByMsgId.set(msgId, items);
                renderMessageDecorations(article, cascadeId, msgId, items, false);
              });

              // 2. Standalone Markdown views (e.g. open Artifact preview panels)
              const mdBlocks = document.querySelectorAll('.leading-relaxed.select-text');
              let artifactIdx = 0;
              for (const md of mdBlocks) {
                if (md.closest('[role="article"]')) continue;
                if (md.closest('[data-testid="user-input-step"], [role="navigation"], [data-mention-menu], [role="dialog"], [role="menu"], [role="listbox"]')) continue;
                const meta = readFiberMeta(md);
                const cascadeId = meta.cascadeId || routeCid;
                const msgId = `${cascadeId}::artifact:${artifactIdx}`;
                artifactIdx += 1;
                const items = collectSelectableItems(md, msgId, cascadeId);
                if (items.length > 0) {
                  itemsByMsgId.set(msgId, items);
                  renderMessageDecorations(md, cascadeId, msgId, items, true);
                }
              }

              // 3. Selected Items Tray above each composer input box
              const inputBoxes = document.querySelectorAll('[data-testid="agent-input-box"]');
              for (const box of inputBoxes) {
                const meta = readFiberMeta(box);
                const cascadeId = meta.cascadeId || routeCid;
                renderTrayForInputBox(box, cascadeId);
              }
            }

            function scheduleRefresh() {
              if (rafScheduled) return;
              rafScheduled = true;
              requestAnimationFrame(() => {
                rafScheduled = false;
                refreshAll();
              });
            }

            function getOwnItemBandRect(li) {
              const r = li.getBoundingClientRect();
              const nested = li.querySelector(':scope > ul, :scope > ol');
              const bottom = nested ? Math.max(r.top + 22, nested.getBoundingClientRect().top) : r.bottom;
              return { left: r.left, right: r.right, top: r.top, bottom };
            }

            function isInCheckboxGutter(li, clientX, isSelecting) {
              const r = li.getBoundingClientRect();
              if (isSelecting) {
                return clientX >= r.left - 6 && clientX <= r.left + 38;
              }
              const kind = li.getAttribute('data-agy-list-kind') || 'ul';
              const minLeft = kind === 'ol' ? (r.left - 45) : (r.left - 25);
              return clientX >= minLeft && clientX <= r.left + 4;
            }

            function resolveSelectableLi(target, clientX, clientY) {
              if (!target || !target.closest) return null;
              const direct = target.closest('li[data-agy-item-key]');
              if (direct) {
                const band = getOwnItemBandRect(direct);
                if (clientY >= band.top - 4 && clientY <= band.bottom + 4) {
                  return direct;
                }
              }
              const listScope = target.closest('ul, ol, .leading-relaxed.select-text');
              if (!listScope) return null;
              const candidates = Array.from(listScope.querySelectorAll('li[data-agy-item-key]'));
              for (let i = candidates.length - 1; i >= 0; i--) {
                const li = candidates[i];
                const band = getOwnItemBandRect(li);
                if (clientY >= band.top - 3 && clientY <= band.bottom + 3) {
                  const isSel = li.getAttribute('data-agy-selecting') === '1';
                  if (isInCheckboxGutter(li, clientX, isSel) || (isSel && clientX >= band.left && clientX <= band.right)) {
                    return li;
                  }
                }
              }
              return null;
            }

            function lookupItemFromLi(li) {
              if (!li) return null;
              const msgId = li.getAttribute('data-agy-msg-id');
              const key = li.getAttribute('data-agy-item-key');
              if (!msgId || !key) return null;
              const arr = itemsByMsgId.get(msgId);
              if (!arr) return null;
              return arr.find(x => x.key === key) || null;
            }

            function isInteractiveDescendant(target) {
              if (!target || !target.closest) return false;
              return !!target.closest('a, button, input, textarea, select, summary, [data-quotable-inline="true"], pre, [data-agy-ui="1"]');
            }

            const onMouseDown = ev => {
              if (ev.button !== 0) return;
              if (isInteractiveDescendant(ev.target)) return;
              const li = resolveSelectableLi(ev.target, ev.clientX, ev.clientY);
              if (!li) return;
              const isSelecting = li.getAttribute('data-agy-selecting') === '1';
              if (!isInCheckboxGutter(li, ev.clientX, isSelecting)) return;

              const item = lookupItemFromLi(li);
              if (!item) return;

              ev.preventDefault();
              ev.stopPropagation();

              const st = getCascadeState(item.cascadeId);
              const currentlySelected = st.selectedItems.some(x => x.key === item.key);

              scrub.active = true;
              scrub.cascadeId = item.cascadeId;
              scrub.msgId = item.msgId;
              scrub.startKey = item.key;
              scrub.targetSelect = !currentlySelected;
              scrub.startX = ev.clientX;
              scrub.startY = ev.clientY;
              scrub.lastY = ev.clientY;
              scrub.crossed = false;
            };

            const onMouseMove = ev => {
              if (!scrub.active) return;
              const dy = ev.clientY - scrub.startY;
              const items = itemsByMsgId.get(scrub.msgId) || [];
              if (!items.length) return;

              let mutated = false;
              if (!scrub.crossed && Math.abs(dy) >= 5) {
                scrub.crossed = true;
                const startItem = items.find(x => x.key === scrub.startKey);
                if (startItem) {
                  setItemSelected(scrub.cascadeId, startItem, scrub.targetSelect);
                  mutated = true;
                }
              }

              if (scrub.crossed) {
                const low = Math.min(scrub.lastY, ev.clientY);
                const high = Math.max(scrub.lastY, ev.clientY);
                const movingDown = ev.clientY >= scrub.lastY;

                const hits = items
                  .map(it => ({ it, band: getOwnItemBandRect(it.el) }))
                  .filter(({ band }) => (band.bottom - 2) >= low && (band.top + 2) <= high)
                  .sort((a, b) => movingDown ? (a.band.top - b.band.top) : (b.band.top - a.band.top));

                const st = getCascadeState(scrub.cascadeId);
                for (const { it } of hits) {
                  const cur = st.selectedItems.some(x => x.key === it.key);
                  if (cur !== scrub.targetSelect) {
                    setItemSelected(scrub.cascadeId, it, scrub.targetSelect);
                    mutated = true;
                  }
                }
                scrub.lastY = ev.clientY;

                // Gentle edge auto-scroll when scrubbing across long lists
                const viewport = items[0].el.closest('[data-testid="autoscroll-viewport"]');
                if (viewport) {
                  const vr = viewport.getBoundingClientRect();
                  if (ev.clientY > vr.bottom - 34) {
                    viewport.scrollTop += 14;
                  } else if (ev.clientY < vr.top + 34) {
                    viewport.scrollTop -= 14;
                  }
                }
              }

              if (mutated) {
                refreshAll();
              }
            };

            const onMouseUp = ev => {
              if (!scrub.active) return;
              const wasCrossed = scrub.crossed;
              const dist = Math.hypot(ev.clientX - scrub.startX, ev.clientY - scrub.startY);
              const cid = scrub.cascadeId;
              const mid = scrub.msgId;
              const startKey = scrub.startKey;

              scrub.active = false;
              scrub.crossed = false;
              suppressClickUntil = performance.now() + 90;

              if (!wasCrossed && dist < 12) {
                const items = itemsByMsgId.get(mid) || [];
                const startItem = items.find(x => x.key === startKey);
                if (startItem) {
                  toggleItem(cid, startItem);
                }
              }
            };

            const onClickCapture = ev => {
              if (performance.now() < suppressClickUntil) {
                ev.preventDefault();
                ev.stopPropagation();
                return;
              }

              // Auto-attach selected items when clicking Antigravity's native Send button
              const sendBtn = ev.target && ev.target.closest ? ev.target.closest('[data-testid="send-button"]') : null;
              if (sendBtn && !sendBtn.disabled) {
                const inputBox = sendBtn.closest('[data-testid="agent-input-box"]');
                const cid = (inputBox && readFiberMeta(inputBox).cascadeId) || getRouteCascadeId();
                const st = getCascadeState(cid);
                if (st.selectedItems.length > 0 && autoSubmittingCascade !== cid) {
                  ev.preventDefault();
                  ev.stopPropagation();
                  autoSubmittingCascade = cid;
                  insertItemsIntoComposer(inputBox, cid, true);
                  requestAnimationFrame(() => {
                    setTimeout(() => {
                      const liveBtn = (inputBox || document).querySelector('[data-testid="send-button"]:not([disabled])');
                      if (liveBtn) liveBtn.click();
                      autoSubmittingCascade = null;
                    }, 55);
                  });
                  return;
                }
              }

              if (isInteractiveDescendant(ev.target)) return;
              const selText = (window.getSelection && window.getSelection().toString() || '').trim();
              if (selText.length > 0) return;

              const li = resolveSelectableLi(ev.target, ev.clientX, ev.clientY);
              if (!li) return;

              const isSelecting = li.getAttribute('data-agy-selecting') === '1';
              const inGutter = isInCheckboxGutter(li, ev.clientX, isSelecting);
              if (!isSelecting && !inGutter && !ev.altKey) return;

              const item = lookupItemFromLi(li);
              if (!item) return;

              ev.preventDefault();
              ev.stopPropagation();
              toggleItem(item.cascadeId, item);
            };

            const onKeyDownCapture = ev => {
              if (ev.key === 'Escape') {
                const menuOpen = !!document.querySelector('[data-mention-menu]');
                if (!menuOpen) {
                  const cid = getRouteCascadeId();
                  const st = getCascadeState(cid);
                  if (st.selectingMsgIds.size > 0) {
                    st.selectingMsgIds.clear();
                    refreshAll();
                  }
                }
                return;
              }

              // Auto-attach selected items when submitting the composer with Enter
              if (ev.key === 'Enter' && !ev.shiftKey && !ev.altKey && !ev.ctrlKey && !ev.metaKey && !ev.isComposing) {
                const composer = ev.target && ev.target.closest
                  ? ev.target.closest('[contenteditable="true"][aria-label="Message input"], [contenteditable="true"][role="combobox"]')
                  : null;
                if (!composer) return;
                if (document.querySelector('[data-mention-menu]')) return;

                const inputBox = composer.closest('[data-testid="agent-input-box"]');
                const cid = (inputBox && readFiberMeta(inputBox).cascadeId) || getRouteCascadeId();
                const st = getCascadeState(cid);
                if (st.selectedItems.length > 0 && autoSubmittingCascade !== cid) {
                  const hasContent = (composer.innerText || '').trim().length > 0
                    || composer.querySelectorAll('[data-lexical-decorator="true"], [data-lexical-decorator]').length > 0;
                  if (!hasContent) return;

                  ev.preventDefault();
                  ev.stopPropagation();
                  autoSubmittingCascade = cid;
                  insertItemsIntoComposer(inputBox, cid, true);
                  requestAnimationFrame(() => {
                    setTimeout(() => {
                      const liveBtn = (inputBox || document).querySelector('[data-testid="send-button"]:not([disabled])');
                      if (liveBtn) {
                        liveBtn.click();
                      }
                      autoSubmittingCascade = null;
                    }, 55);
                  });
                }
              }
            };

            const obs = new MutationObserver(mutations => {
              let relevant = false;
              for (const m of mutations) {
                if (m.target && m.target.closest && m.target.closest('[data-agy-ui="1"]')) continue;
                for (const n of m.addedNodes) {
                  if (n.nodeType === 1 && n.getAttribute && n.getAttribute('data-agy-ui') === '1') continue;
                  relevant = true;
                  break;
                }
                if (relevant) break;
                for (const n of m.removedNodes) {
                  if (n.nodeType === 1 && n.getAttribute && n.getAttribute('data-agy-ui') === '1') continue;
                  relevant = true;
                  break;
                }
                if (relevant) break;
              }
              if (relevant) scheduleRefresh();
            });

            obs.observe(document.body || document.documentElement, {
              childList: true,
              subtree: true
            });

            document.addEventListener('mousedown', onMouseDown, true);
            window.addEventListener('mousemove', onMouseMove, true);
            window.addEventListener('mouseup', onMouseUp, true);
            document.addEventListener('click', onClickCapture, true);
            document.addEventListener('keydown', onKeyDownCapture, true);
            window.addEventListener('popstate', scheduleRefresh);

            window.__agyHudRefreshListCheckboxes = refreshAll;
            window.__agyHudCleanupListCheckboxes = () => {
              obs.disconnect();
              document.removeEventListener('mousedown', onMouseDown, true);
              window.removeEventListener('mousemove', onMouseMove, true);
              window.removeEventListener('mouseup', onMouseUp, true);
              document.removeEventListener('click', onClickCapture, true);
              document.removeEventListener('keydown', onKeyDownCapture, true);
              window.removeEventListener('popstate', scheduleRefresh);
              document.querySelectorAll('[data-agy-ui="1"]').forEach(el => el.remove());
              document.querySelectorAll('li[data-agy-item-key]').forEach(li => {
                li.removeAttribute('data-agy-item-key');
                li.removeAttribute('data-agy-msg-id');
                li.removeAttribute('data-agy-cascade-id');
                li.removeAttribute('data-agy-list-kind');
                li.removeAttribute('data-agy-marker');
                li.removeAttribute('data-agy-selecting');
                li.removeAttribute('data-agy-has-selection');
                li.removeAttribute('data-agy-selected');
                li.removeAttribute('data-agy-order');
                li.removeAttribute('data-agy-action');
              });
              document.querySelectorAll('[data-agy-tldr], [data-agy-action]').forEach(el => {
                el.removeAttribute('data-agy-tldr');
                el.removeAttribute('data-agy-action');
              });
            };

            refreshAll();
          } catch (e) {}
        })()
        """###
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    private func installTopNavMenuJS(enabled: Bool) async {
        guard isAlive else { return }

        if !enabled {
            let disableJS = ###"""
            (() => {
              try {
                if (typeof window.__agyHudCleanupTopNavMenu === 'function') {
                  window.__agyHudCleanupTopNavMenu();
                }
                window.__AGY_HUD_TOPNAV_MENU_VER__ = 0;
              } catch (e) {}
            })()
            """###
            _ = await sendCommand("Runtime.evaluate", params: [
                "expression": disableJS,
                "returnByValue": true
            ])
            return
        }

        let js = ###"""
        (() => {
          try {
            const TOPNAV_MENU_VER = 1;
            if (window.__AGY_HUD_TOPNAV_MENU_VER__ === TOPNAV_MENU_VER) {
              if (typeof window.__agyHudRefreshTopNavMenu === 'function') {
                window.__agyHudRefreshTopNavMenu();
              }
              return;
            }
            if (typeof window.__agyHudCleanupTopNavMenu === 'function') {
              try { window.__agyHudCleanupTopNavMenu(); } catch (e) {}
            }
            window.__AGY_HUD_TOPNAV_MENU_VER__ = TOPNAV_MENU_VER;

            const MENU_SVG = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="3" width="7" height="7" rx="1.5"/><rect x="3" y="14" width="7" height="7" rx="1.5"/><rect x="14" y="14" width="7" height="7" rx="1.5"/></svg>';
            let cachedItems = [];
            let rafScheduled = false;

            function getTopNavBlock() {
              const nav = document.querySelector('[role="navigation"]');
              if (!nav) return null;
              return nav.querySelector(':scope > div:has([data-testid="new-conversation-button"])');
            }

            function collectNavItems() {
              const block = getTopNavBlock();
              if (!block) return cachedItems;
              const els = Array.from(block.querySelectorAll('a, button'));
              const items = [];
              for (const el of els) {
                const label = (el.textContent || '').trim();
                if (!label) continue;
                const svg = el.querySelector('svg');
                items.push({
                  label,
                  testid: el.getAttribute('data-testid') || '',
                  href: el.getAttribute('href') || '',
                  svgHTML: svg ? svg.outerHTML : '',
                  isActive: el.getAttribute('aria-current') === 'page' ||
                    (el.getAttribute('href') && el.getAttribute('href') !== '/' && location.pathname === el.getAttribute('href'))
                });
              }
              if (items.length > 0) cachedItems = items;
              return items;
            }

            function findLiveNavElement(item) {
              const block = getTopNavBlock();
              if (!block) return null;
              if (item.testid) {
                const byId = block.querySelector(`[data-testid="${CSS.escape(item.testid)}"]`);
                if (byId) return byId;
              }
              if (item.href) {
                const byHref = block.querySelector(`a[href="${CSS.escape(item.href)}"]`);
                if (byHref) return byHref;
              }
              const all = Array.from(block.querySelectorAll('a, button'));
              return all.find(el => (el.textContent || '').trim() === item.label) || null;
            }

            function triggerNavItem(item) {
              const live = findLiveNavElement(item);
              if (live) {
                live.click();
                return;
              }
              // If the sidebar is collapsed so the nav block is temporarily unmounted, expand it briefly and retry
              const toggle = document.querySelector('[data-testid="sidebar-toggle"]');
              if (toggle) {
                toggle.click();
                setTimeout(() => {
                  const retryEl = findLiveNavElement(item);
                  if (retryEl) retryEl.click();
                }, 90);
              }
            }

            function ensurePopover() {
              let pop = document.getElementById('__agy_hud_topnav_popover__');
              if (!pop) {
                pop = document.createElement('div');
                pop.id = '__agy_hud_topnav_popover__';
                pop.setAttribute('role', 'menu');
                pop.setAttribute('data-no-drag', '');
                pop.setAttribute('data-agy-ui', '1');
                pop.addEventListener('click', ev => ev.stopPropagation());
                document.body.appendChild(pop);
              }
              return pop;
            }

            function closePopover() {
              const pop = document.getElementById('__agy_hud_topnav_popover__');
              if (pop) pop.classList.remove('open');
              const btn = document.querySelector('[data-agy-topnav-btn="1"]');
              if (btn) btn.setAttribute('aria-expanded', 'false');
            }

            function openPopover(anchorBtn) {
              const pop = ensurePopover();
              if (pop.classList.contains('open')) {
                closePopover();
                return;
              }
              const items = collectNavItems();
              if (!items.length) return;

              pop.innerHTML = '';
              for (const item of items) {
                const row = document.createElement('button');
                row.type = 'button';
                row.setAttribute('role', 'menuitem');
                row.className = '__agy_hud_topnav_item__' + (item.isActive ? ' active' : '');
                if (item.svgHTML) {
                  const iconWrap = document.createElement('span');
                  iconWrap.style.display = 'inline-flex';
                  iconWrap.style.alignItems = 'center';
                  iconWrap.style.justifyContent = 'center';
                  iconWrap.innerHTML = item.svgHTML;
                  row.appendChild(iconWrap);
                }
                const labelSpan = document.createElement('span');
                labelSpan.textContent = item.label;
                row.appendChild(labelSpan);

                row.addEventListener('click', ev => {
                  ev.stopPropagation();
                  ev.preventDefault();
                  closePopover();
                  triggerNavItem(item);
                });
                pop.appendChild(row);
              }

              pop.classList.add('open');
              anchorBtn.setAttribute('aria-expanded', 'true');

              const rect = anchorBtn.getBoundingClientRect();
              const popRect = pop.getBoundingClientRect();
              let left = rect.left;
              left = Math.max(8, Math.min(left, window.innerWidth - popRect.width - 8));
              let top = rect.bottom + 6;
              if (top + popRect.height > window.innerHeight - 8) {
                top = Math.max(8, rect.top - popRect.height - 6);
              }
              pop.style.left = Math.round(left) + 'px';
              pop.style.top = Math.round(top) + 'px';
            }

            function ensureButton() {
              collectNavItems();
              const searchBtn = document.querySelector('[data-testid="sidebar-search-button"]');
              if (!searchBtn || !searchBtn.parentElement) return;
              const container = searchBtn.parentElement;
              let btn = container.querySelector('[data-agy-topnav-btn="1"]');
              if (!btn) {
                btn = document.createElement('button');
                btn.type = 'button';
                btn.className = '__agy_hud_topnav_btn__';
                btn.setAttribute('data-agy-topnav-btn', '1');
                btn.setAttribute('data-agy-ui', '1');
                btn.setAttribute('data-no-drag', '');
                btn.setAttribute('aria-label', 'Navigation Menu');
                btn.setAttribute('aria-haspopup', 'menu');
                btn.setAttribute('aria-expanded', 'false');
                btn.title = 'Navigation Menu';
                btn.innerHTML = MENU_SVG;
                btn.addEventListener('click', ev => {
                  ev.stopPropagation();
                  ev.preventDefault();
                  openPopover(btn);
                });
                container.insertBefore(btn, searchBtn.nextSibling);
              }
            }

            function scheduleRefresh() {
              if (rafScheduled) return;
              rafScheduled = true;
              requestAnimationFrame(() => {
                rafScheduled = false;
                ensureButton();
              });
            }

            const onDocClick = () => closePopover();
            const onDocKeyDown = ev => { if (ev.key === 'Escape') closePopover(); };
            const onWindowResize = () => closePopover();

            document.addEventListener('click', onDocClick);
            document.addEventListener('keydown', onDocKeyDown);
            window.addEventListener('resize', onWindowResize);
            window.addEventListener('popstate', scheduleRefresh);

            const obs = new MutationObserver(mutations => {
              for (const m of mutations) {
                const t = m.target;
                if (t && t.closest && t.closest('[data-agy-ui="1"]')) continue;
                scheduleRefresh();
                return;
              }
            });
            obs.observe(document.body || document.documentElement, {
              childList: true,
              subtree: true
            });

            window.__agyHudRefreshTopNavMenu = ensureButton;
            window.__agyHudCleanupTopNavMenu = () => {
              obs.disconnect();
              document.removeEventListener('click', onDocClick);
              document.removeEventListener('keydown', onDocKeyDown);
              window.removeEventListener('resize', onWindowResize);
              window.removeEventListener('popstate', scheduleRefresh);
              document.querySelectorAll('[data-agy-topnav-btn="1"]').forEach(el => el.remove());
              const pop = document.getElementById('__agy_hud_topnav_popover__');
              if (pop) pop.remove();
            };

            ensureButton();
          } catch (e) {}
        })()
        """###
        _ = await sendCommand("Runtime.evaluate", params: [
            "expression": js,
            "returnByValue": true
        ])
    }

    func ensureConfigured(
        config: AntigravitySidebarPatcher.SidebarConfig,
        chatColors: [String: String],
        chatColorUpdatedAtMs: [String: Double],
        projectMtimes: [String: Int64],
        autoProjects: [String: Bool],
        projectDefaultModels: [String: String],
        forceReload: Bool
    ) async {
        guard isAlive else { return }
        let acquired: Bool = lock.withLock {
            if isConfiguring && !forceReload { return false }
            isConfiguring = true
            return true
        }
        guard acquired else { return }
        defer {
            lock.withLock { isConfiguring = false }
        }

        // Enable Fetch interception for *main.js* whenever any bundle patch is needed
        if !fetchEnabled && config.needsBundlePatch {
            let fetchParams: [String: Any] = [
                "patterns": [
                    [
                        "urlPattern": "*main.js*",
                        "resourceType": "Script",
                        "requestStage": "Response"
                    ]
                ]
            ]
            let fetchResp = await sendCommand("Fetch.enable", params: fetchParams)
            guard fetchResp["result"] != nil, isAlive else {
                close()
                return
            }
            fetchEnabled = true
        } else if fetchEnabled && !config.needsBundlePatch {
            _ = await sendCommand("Fetch.disable", params: [:])
            fetchEnabled = false
        }

        let mtimesJSONData = (try? JSONSerialization.data(withJSONObject: projectMtimes)) ?? Data("{}".utf8)
        let mtimesJSON = String(data: mtimesJSONData, encoding: .utf8) ?? "{}"
        let autoProjJSONData = (try? JSONSerialization.data(withJSONObject: autoProjects)) ?? Data("{}".utf8)
        let autoProjJSON = String(data: autoProjJSONData, encoding: .utf8) ?? "{}"
        let colorsJSONData = (try? JSONSerialization.data(withJSONObject: chatColors)) ?? Data("{}".utf8)
        let colorsJSON = String(data: colorsJSONData, encoding: .utf8) ?? "{}"
        let colorsTsJSONData = (try? JSONSerialization.data(withJSONObject: chatColorUpdatedAtMs)) ?? Data("{}".utf8)
        let colorsTsJSON = String(data: colorsTsJSONData, encoding: .utf8) ?? "{}"
        let projModelsJSONData = (try? JSONSerialization.data(withJSONObject: projectDefaultModels)) ?? Data("{}".utf8)
        let projModelsJSON = String(data: projModelsJSONData, encoding: .utf8) ?? "{}"

        // Sync desired settings to localStorage & window globals, reconcile any offline color edits, and check patch version
        let checkJS = """
        (() => {
          let pendingNormalized = {};
          try {
            localStorage.setItem('__agy_hud_max_convos__', '\(config.limit)');
            localStorage.setItem('__agy_hud_compact_sidebar__', '\(config.compactMode ? "1" : "0")');
            localStorage.setItem('__agy_hud_inline_see_all__', '\(config.inlineSeeAll ? "1" : "0")');
            localStorage.setItem('__agy_hud_group_automations__', '\(config.groupAutomations ? "1" : "0")');
            window.__AGY_HUD_MAX_CONVOS__ = \(config.limit);
            window.__AGY_HUD_COMPACT_SIDEBAR__ = \(config.compactMode ? "true" : "false");
            window.__AGY_HUD_INLINE_SEE_ALL__ = \(config.inlineSeeAll ? "true" : "false");
            const incomingAuto = \(autoProjJSON);
            if (typeof window.__agyHudSetAutoCfg === 'function') {
              window.__agyHudSetAutoCfg({ group: \(config.groupAutomations ? "true" : "false"), projects: incomingAuto });
            } else {
              window.__AGY_HUD_GROUP_AUTOMATIONS__ = \(config.groupAutomations ? "true" : "false");
              window.__AGY_HUD_AUTO_PROJECTS__ = incomingAuto;
              localStorage.setItem('__agy_hud_auto_projects__', JSON.stringify(incomingAuto));
            }
            const incomingMtimes = \(mtimesJSON);
            const mergedMtimes = Object.assign({}, window.__AGY_HUD_PROJECT_MTIMES__ || {}, incomingMtimes);
            window.__AGY_HUD_PROJECT_MTIMES__ = mergedMtimes;
            localStorage.setItem('__agy_hud_project_mtimes__', JSON.stringify(mergedMtimes));
            const incomingProjModels = \(projModelsJSON);
            if (typeof window.__agyHudSetProjModelsMap === 'function') {
              window.__agyHudSetProjModelsMap(incomingProjModels);
            } else {
              window.__AGY_HUD_PROJECT_DEFAULT_MODELS__ = incomingProjModels;
              localStorage.setItem('__agy_hud_project_default_models__', JSON.stringify(incomingProjModels));
            }
            let rawPending = {};
            try { rawPending = JSON.parse(localStorage.getItem('__agy_hud_pending_color_ops__') || '{}') || {}; } catch (e) { rawPending = {}; }
            const mergedColors = Object.assign({}, \(colorsJSON));
            const serverUpdatedAt = \(colorsTsJSON);
            const remainingPending = {};
            const nowMs = Date.now();
            for (const [cid, entry] of Object.entries(rawPending)) {
              const val = (entry && typeof entry === 'object') ? (entry.c || '') : (typeof entry === 'string' ? entry : '');
              const ts = (entry && typeof entry === 'object' && typeof entry.ts === 'number') ? entry.ts : nowMs;
              const srvTs = Number(serverUpdatedAt[cid] || 0);
              if ((mergedColors[cid] || '') === val || (srvTs > 0 && srvTs >= ts)) {
                continue;
              }
              pendingNormalized[cid] = { c: val, ts };
              remainingPending[cid] = { c: val, ts };
              if (val) mergedColors[cid] = val;
              else delete mergedColors[cid];
            }
            if (Object.keys(rawPending).length > 0) {
              if (Object.keys(remainingPending).length === 0) {
                localStorage.removeItem('__agy_hud_pending_color_ops__');
              } else {
                localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify(remainingPending));
              }
            }
            if (typeof window.__agyHudSetColorsMap === 'function') {
              window.__agyHudSetColorsMap(mergedColors);
            } else {
              window.__AGY_HUD_CHAT_COLORS__ = mergedColors;
              localStorage.setItem('__agy_hud_chat_colors__', JSON.stringify(mergedColors));
            }
          } catch (e) {}
          return {
            ver: Number(window.__AGY_HUD_SIDEBAR_PATCH_VER__ || 0),
            pending: pendingNormalized
          };
        })()
        """
        let evalResp = await sendCommand("Runtime.evaluate", params: [
            "expression": checkJS,
            "returnByValue": true
        ])

        guard let evalOuter = evalResp["result"] as? [String: Any],
              evalOuter["exceptionDetails"] == nil,
              let evalInner = evalOuter["result"] as? [String: Any],
              let valDict = evalInner["value"] as? [String: Any] else {
            // Broken/dead CDP socket or torn-down V8 context: close immediately so syncAllWindows reconnects cleanly
            close()
            return
        }

        var effectiveColors = chatColors
        var effectiveUpdatedAt = chatColorUpdatedAtMs
        let currentVer = valDict["ver"] as? Int ?? 0

        if let pendingDict = valDict["pending"] as? [String: Any], !pendingDict.isEmpty {
            var syncedAnyPending = false
            for (cid, rawEntry) in pendingDict where !cid.isEmpty {
                let clr: String
                let opTs: Double?
                if let entryDict = rawEntry as? [String: Any] {
                    clr = entryDict["c"] as? String ?? ""
                    opTs = (entryDict["ts"] as? NSNumber)?.doubleValue
                } else if let entryStr = rawEntry as? String {
                    clr = entryStr
                    opTs = nil
                } else {
                    continue
                }
                let result: (color: String?, tsMap: [String: Double]) = await MainActor.run {
                    let normalized = AntigravityMonitor.shared.setChatColor(
                        conversationId: cid,
                        color: clr.isEmpty ? nil : clr,
                        updatedAtMs: opTs,
                        syncToDesktop: false
                    )
                    return (normalized, AntigravityMonitor.shared.chatColorUpdatedAtMs)
                }
                effectiveUpdatedAt = result.tsMap
                if let normalized = result.color {
                    effectiveColors[cid] = normalized
                } else {
                    effectiveColors.removeValue(forKey: cid)
                }
                syncedAnyPending = true
            }
            if syncedAnyPending {
                await pushChatColors(effectiveColors, updatedAtMs: effectiveUpdatedAt)
            }
        }

        let needsReload: Bool
        if config.needsBundlePatch && currentVer < Self.patchVersion {
            needsReload = true
        } else if forceReload {
            needsReload = true
        } else {
            needsReload = false
        }

        if needsReload {
            _ = await sendCommand("Network.setCacheDisabled", params: ["cacheDisabled": true])
            _ = await sendCommand("Page.reload", params: ["ignoreCache": true])
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            _ = await sendCommand("Network.setCacheDisabled", params: ["cacheDisabled": false])
            bindingRegistered = false
        }

        // Register CDP Runtime bindings once per session (and re-register after reload)
        if !bindingRegistered {
            let enableResp = await sendCommand("Runtime.enable", params: [:])
            let bindResp = await sendCommand("Runtime.addBinding", params: ["name": "__agyHudSetChatColor"])
            let bindProjModelResp = await sendCommand("Runtime.addBinding", params: ["name": "__agyHudSetProjectDefaultModel"])
            if enableResp["result"] != nil && bindResp["result"] != nil && bindProjModelResp["result"] != nil {
                bindingRegistered = true
            } else {
                close()
                return
            }
        }

        // Inject or update CSS for hiding top nav, compact rows, inline "See all", chat color tags, and list checkboxes
        await applySidebarStyleJS(config: config)
        await installChatColorsJS(colors: effectiveColors)
        await installListCheckboxesJS(enabled: config.listCheckboxes)
        await installTopNavMenuJS(enabled: config.hideTopNav)
    }

    func close() {
        lock.lock()
        let wasAlive = isAlive
        isAlive = false
        let continuations = Array(pendingReplies.values)
        pendingReplies.removeAll()
        let taskToCancel = wsTask
        wsTask = nil
        lock.unlock()

        for cont in continuations {
            cont.resume(returning: [:])
        }
        taskToCancel?.cancel(with: .normalClosure, reason: nil)
        if wasAlive {
            urlSession.invalidateAndCancel()
        }
    }

    // MARK: - CDP Multiplexer & Request Interception

    private func sendCommand(
        _ method: String,
        params: [String: Any],
        timeoutSeconds: TimeInterval = 6.0
    ) async -> [String: Any] {
        guard let ws = wsTask, isAlive else { return [:] }

        let cmdId: Int = lock.withLock {
            let id = nextCommandId
            nextCommandId += 1
            return id
        }

        let payload: [String: Any] = [
            "id": cmdId,
            "method": method,
            "params": params
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return [:]
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<[String: Any], Never>) in
            lock.lock()
            if !isAlive {
                lock.unlock()
                continuation.resume(returning: [:])
                return
            }
            pendingReplies[cmdId] = continuation
            lock.unlock()

            let timeoutNs = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                self?.timeoutPending(id: cmdId)
            }

            ws.send(.string(text)) { [weak self] error in
                if error != nil {
                    self?.failPending(id: cmdId)
                    self?.close()
                }
            }
        }
    }

    private func failPending(id: Int) {
        lock.lock()
        let cont = pendingReplies.removeValue(forKey: id)
        lock.unlock()
        cont?.resume(returning: [:])
    }

    private func timeoutPending(id: Int) {
        lock.lock()
        let cont = pendingReplies.removeValue(forKey: id)
        lock.unlock()
        guard let cont else { return }
        cont.resume(returning: [:])
        close()
    }

    private func pingLoop() async {
        while isAlive {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard let ws = wsTask, isAlive else { break }
            ws.sendPing { [weak self] error in
                if error != nil {
                    self?.close()
                }
            }
        }
    }

    private func readLoop() async {
        while let ws = wsTask, isAlive {
            guard let message = try? await ws.receive() else {
                close()
                break
            }

            let msgData: Data?
            switch message {
            case .string(let str):
                msgData = str.data(using: .utf8)
            case .data(let d):
                msgData = d
            @unknown default:
                msgData = nil
            }

            guard let data = msgData,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if let id = json["id"] as? Int {
                let cont = lock.withLock { pendingReplies.removeValue(forKey: id) }
                cont?.resume(returning: json)
            } else if let method = json["method"] as? String,
                      method == "Fetch.requestPaused",
                      let params = json["params"] as? [String: Any] {
                // Handle paused response concurrently so readLoop keeps receiving command replies!
                Task.detached { [weak self] in
                    await self?.handleRequestPaused(params: params)
                }
            } else if let method = json["method"] as? String,
                      method == "Runtime.bindingCalled",
                      let params = json["params"] as? [String: Any],
                      let name = params["name"] as? String,
                      let payload = params["payload"] as? String {
                if name == "__agyHudSetChatColor" {
                    if let payloadData = payload.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
                       let chatId = obj["chatId"] as? String,
                       !chatId.isEmpty {
                        let color = obj["color"] as? String
                        let opTs = (obj["ts"] as? NSNumber)?.doubleValue
                        Task { @MainActor in
                            AntigravityMonitor.shared.setChatColor(
                                conversationId: chatId,
                                color: color,
                                updatedAtMs: opTs
                            )
                        }
                    }
                } else if name == "__agyHudSetProjectDefaultModel" {
                    if let payloadData = payload.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
                       let projectId = obj["projectId"] as? String,
                       !projectId.isEmpty {
                        let modelLabel = obj["modelLabel"] as? String
                        Task { @MainActor in
                            AntigravityMonitor.shared.setProjectDefaultModel(
                                projectId: projectId,
                                modelLabel: modelLabel
                            )
                        }
                    }
                }
            }
        }
    }

    private func handleRequestPaused(params: [String: Any]) async {
        guard let requestId = params["requestId"] as? String else { return }
        let statusCode = params["responseStatusCode"] as? Int ?? 200
        let rawHeaders = params["responseHeaders"] as? [[String: Any]] ?? []

        guard statusCode == 200 else {
            _ = await sendCommand("Fetch.continueRequest", params: ["requestId": requestId])
            return
        }

        let bodyResp = await sendCommand("Fetch.getResponseBody", params: ["requestId": requestId], timeoutSeconds: 15.0)
        guard let result = bodyResp["result"] as? [String: Any],
              let bodyStr = result["body"] as? String else {
            _ = await sendCommand("Fetch.continueRequest", params: ["requestId": requestId])
            return
        }

        let isBase64 = result["base64Encoded"] as? Bool ?? false
        let originalJS: String?
        if isBase64 {
            if let decoded = Data(base64Encoded: bodyStr) {
                originalJS = String(data: decoded, encoding: .utf8)
            } else {
                originalJS = nil
            }
        } else {
            originalJS = bodyStr
        }

        guard let js = originalJS,
              let patchedJS = Self.patchSidebarLimitInMainJS(js),
              let patchedData = patchedJS.data(using: .utf8) else {
            _ = await sendCommand("Fetch.continueRequest", params: ["requestId": requestId])
            return
        }

        let filteredHeaders = rawHeaders.filter { hdr in
            let name = (hdr["name"] as? String ?? "").lowercased()
            return name != "content-length" && name != "content-encoding"
        }

        _ = await sendCommand("Fetch.fulfillRequest", params: [
            "requestId": requestId,
            "responseCode": 200,
            "responseHeaders": filteredHeaders,
            "body": patchedData.base64EncodedString()
        ], timeoutSeconds: 15.0)
    }

    /// Fast O(N) substring patches on `/main.js` (~10 ms on 10 MB):
    /// 1. Dynamic conversation limit per project (`y=w?6:30`)
    /// 2. Inline "See all (N)" attached to project header instead of a separate 32px row
    /// 3. Compact virtualizer row heights (`estimateSize`)
    /// 4. Keep brand-new empty user projects visible even when the "Last 7 days" filter is enabled,
    ///    sort empty projects using their creation/modification mtime instead of epoch 0,
    ///    and group automated AI agent / sidecar projects into a collapsible "Automations" section.
    private static func patchSidebarLimitInMainJS(_ source: String) -> String? {
        let dynamicExpr = "(Number(window.__AGY_HUD_MAX_CONVOS__||localStorage.getItem(\"__agy_hud_max_convos__\"))||6)"
        let banner = "window.__AGY_HUD_SIDEBAR_PATCHED__=true;window.__AGY_HUD_SIDEBAR_PATCH_VER__=\(patchVersion);try{if(!window.__AGY_HUD_PROJECT_MTIMES__)window.__AGY_HUD_PROJECT_MTIMES__=JSON.parse(localStorage.getItem(\"__agy_hud_project_mtimes__\")||\"{}\")}catch(e){window.__AGY_HUD_PROJECT_MTIMES__={}};try{if(!window.__AGY_HUD_CHAT_COLORS__)window.__AGY_HUD_CHAT_COLORS__=JSON.parse(localStorage.getItem(\"__agy_hud_chat_colors__\")||\"{}\")}catch(e){window.__AGY_HUD_CHAT_COLORS__={}};window.__AGY_HUD_COLOR_LISTENERS__=window.__AGY_HUD_COLOR_LISTENERS__||new Set;window.__agyHudSubColors=function(cb){window.__AGY_HUD_COLOR_LISTENERS__.add(cb);return function(){window.__AGY_HUD_COLOR_LISTENERS__.delete(cb)}};window.__agyHudGetColors=function(){return window.__AGY_HUD_CHAT_COLORS__||(window.__AGY_HUD_CHAT_COLORS__={})};window.__agyHudSetColorsMap=function(m){var next=m&&typeof m===\"object\"?m:{},prev=window.__AGY_HUD_CHAT_COLORS__||{},pk=Object.keys(prev),nk=Object.keys(next),same=pk.length===nk.length&&nk.every(function(k){return prev[k]===next[k]});window.__AGY_HUD_CHAT_COLORS__=next;try{localStorage.setItem(\"__agy_hud_chat_colors__\",JSON.stringify(next))}catch(e){}if(!same||!window.__AGY_HUD_COLORS_READY__){window.__AGY_HUD_COLORS_READY__=true;window.__AGY_HUD_COLOR_LISTENERS__.forEach(function(fn){try{fn()}catch(e){}})}var rf=function(){if(typeof window.__agyHudRefreshChatColors===\"function\")try{window.__agyHudRefreshChatColors()}catch(e){}};rf();requestAnimationFrame(rf);setTimeout(rf,60)};try{if(!window.__AGY_HUD_AUTO_PROJECTS__)window.__AGY_HUD_AUTO_PROJECTS__=JSON.parse(localStorage.getItem(\"__agy_hud_auto_projects__\")||\"{}\")}catch(e){window.__AGY_HUD_AUTO_PROJECTS__={}};if(window.__AGY_HUD_GROUP_AUTOMATIONS__===void 0){try{window.__AGY_HUD_GROUP_AUTOMATIONS__=localStorage.getItem(\"__agy_hud_group_automations__\")!==\"0\"}catch(e){window.__AGY_HUD_GROUP_AUTOMATIONS__=!0}};window.__AGY_HUD_AUTO_LISTENERS__=window.__AGY_HUD_AUTO_LISTENERS__||new Set;window.__AGY_HUD_AUTO_SNAP__=window.__AGY_HUD_AUTO_SNAP__||JSON.stringify({g:!!window.__AGY_HUD_GROUP_AUTOMATIONS__,p:window.__AGY_HUD_AUTO_PROJECTS__||{}});window.__agyHudSubAutoCfg=function(cb){window.__AGY_HUD_AUTO_LISTENERS__.add(cb);return function(){window.__AGY_HUD_AUTO_LISTENERS__.delete(cb)}};window.__agyHudGetAutoCfg=function(){return window.__AGY_HUD_AUTO_SNAP__||\"\"};window.__agyHudSetAutoCfg=function(o){if(!o||typeof o!==\"object\")return;if(typeof o.group===\"boolean\"){window.__AGY_HUD_GROUP_AUTOMATIONS__=o.group;try{localStorage.setItem(\"__agy_hud_group_automations__\",o.group?\"1\":\"0\")}catch(e){}}if(o.projects&&typeof o.projects===\"object\"){window.__AGY_HUD_AUTO_PROJECTS__=o.projects;try{localStorage.setItem(\"__agy_hud_auto_projects__\",JSON.stringify(o.projects))}catch(e){}}var ns=JSON.stringify({g:!!window.__AGY_HUD_GROUP_AUTOMATIONS__,p:window.__AGY_HUD_AUTO_PROJECTS__||{}});if(ns===window.__AGY_HUD_AUTO_SNAP__)return;window.__AGY_HUD_AUTO_SNAP__=ns;window.__AGY_HUD_AUTO_LISTENERS__.forEach(function(fn){try{fn()}catch(e){}})};window.__agyHudIsAutoProj=function(pid,pw,items){if(!pid||pid===\"standalone\"||pid===\"outside-of-project\"||pid===\"default-cli-project\")return!1;if((window.__AGY_HUD_AUTO_PROJECTS__||{})[pid])return!0;var p=pw&&(pw.project||pw);if(p){if(typeof p.name===\"string\"&&p.name.indexOf(\"/\")!==-1)return!0;if(p.isWorkspaceOnly===void 0&&p.settings&&p.settings.artifactReviewMode===\"ARTIFACT_REVIEW_MODE_TURBO\")return!0}if(Array.isArray(items)&&items.length>0&&typeof items[0]===\"object\"){if(items.every(function(c){return c&&c.summary&&c.summary.trajectoryMetadata&&c.summary.trajectoryMetadata.sourceMetadata&&c.summary.trajectoryMetadata.sourceMetadata.payload&&c.summary.trajectoryMetadata.sourceMetadata.payload.case===\"sidecar\"}))return!0}return!1};"

        var patched = source
        var didPatch = false

        // 0. Group automated AI agent projects under a single collapsible "Automations" section in Rvb (sidebar only)
        let rvbAutoSectionTarget = "h&&(r.push({type:\"section-header\",id:\"main-section-header\",title:h.title,headerActions:h.headerActions,isCollapsed:h.isCollapsed??!1,isCollapsible:!0,collapseId:\"main-section-header\"}),n&&c===\"none\"&&!h.isCollapsed&&r.push({type:\"spacer\",id:\"spacer-main-section-header\",height:6}));(h?.isCollapsed?b.filter(v=>v.id===\"standalone\"):b).forEach(v=>{"
        let rvbAutoSectionReplacement = "var _pArr=a._projects||[],_grpAuto=l===\"sidebar\"&&c===\"project\"&&window.__AGY_HUD_GROUP_AUTOMATIONS__!==!1,_autoIds=new Set;_grpAuto&&b.forEach(v=>{if(v.id!==\"standalone\"){var _pw=_pArr.find(z=>z?.project?.id===v.id);!(v.items.length===0&&typeof v.label===\"string\"&&v.label.includes(\"/\"))&&window.__agyHudIsAutoProj(v.id,_pw,v.items)&&_autoIds.add(v.id)}});var _hasAutoSec=_autoIds.size>0,_autoCollapsed=!t(\"agy-automations-open\"),_autoHdrPushed=!1,_autoLiveCnt=0;_hasAutoSec&&b.forEach(v=>{_autoIds.has(v.id)&&v.items.forEach(C=>{var _s=C?.summary;_s&&(_s.notFullyIdle||(_s.waitingSteps?.length??0)>0)&&_autoLiveCnt++})});var _pushAutoHdr=()=>{if(!_hasAutoSec||_autoHdrPushed)return;_autoHdrPushed=!0;r.length>0&&r.push({type:\"spacer\",id:\"spacer-section-agy-automations\",height:n?14:10});var _actBadge=_autoLiveCnt>0?A.createElement(\"span\",{className:\"__agy_hud_auto_live_badge__\"},`${_autoLiveCnt} active`):void 0;r.push({type:\"section-header\",id:\"section-agy-automations\",title:`Automations (${_autoIds.size})`,headerActions:_actBadge,isCollapsed:_autoCollapsed,isCollapsible:!0,collapseId:\"agy-automations-open\"})};h&&(r.push({type:\"section-header\",id:\"main-section-header\",title:h.title,headerActions:h.headerActions,isCollapsed:h.isCollapsed??!1,isCollapsible:!0,collapseId:\"main-section-header\"}),n&&c===\"none\"&&!h.isCollapsed&&r.push({type:\"spacer\",id:\"spacer-main-section-header\",height:6}));(_hasAutoSec?b.filter(v=>v.id===\"standalone\"?!0:_autoIds.has(v.id)?!0:!h?.isCollapsed):(h?.isCollapsed?b.filter(v=>v.id===\"standalone\"):b)).forEach(v=>{if(_hasAutoSec&&v.id===\"standalone\")_pushAutoHdr();if(_autoIds.has(v.id)){_pushAutoHdr();if(_autoCollapsed)return}"
        if patched.contains(rvbAutoSectionTarget) {
            patched = patched.replacingOccurrences(of: rvbAutoSectionTarget, with: rvbAutoSectionReplacement)
            didPatch = true
        }

        // 1. Dynamic conversation limit per project:
        //    Show the configured default number of chats (e.g. 2), AND automatically include
        //    any additional active (running / waiting / background), unread completed, or color-labeled chats
        //    so none of them are hidden behind "See all".
        let smartLimitTarget = #"y=w?6:30,B=l!=="history"&&v.items.length>y,(x?v.items.slice(0,y):v.items).forEach(C=>{r.push({type:"row",id:C.cascadeId,cascadeId:C.cascadeId,isIndented:w,groupId:v.id})})"#
        let smartLimitReplacement = "y=w?\(dynamicExpr):30,(()=>{var _lv=a._localLastViewedTimes||{},_cur=a._currentCascadeId,_foc=!!a._isWindowFocused,_cm=a._chatColors||window.__AGY_HUD_CHAT_COLORS__||{},_hasColor=C=>{var _id=typeof C===\"string\"?C:C?.cascadeId;return!!(_id&&_cm[_id])},_isLiveOrUnread=C=>{var _s=C?.summary;if(!_s)return!1;if(_s.notFullyIdle||(_s.waitingSteps?.length??0)>0)return!0;return qT(_s)&&(!!_s.annotations?.markedAsUnread||(!(C.cascadeId===_cur&&_foc)&&pT(_s,_lv[C.cascadeId])))},_keep=(C,_i)=>_i<y||_isLiveOrUnread(C)||_hasColor(C),_cVis=v.items.filter(_keep),_vis=x?_cVis:v.items;B=l!==\"history\"&&_cVis.length<v.items.length;_vis.forEach(C=>{r.push({type:\"row\",id:C.cascadeId,cascadeId:C.cascadeId,isIndented:w,groupId:v.id})})})()"
        if patched.contains(smartLimitTarget) {
            patched = patched.replacingOccurrences(of: smartLimitTarget, with: smartLimitReplacement)
            didPatch = true
        } else if patched.contains("y=w?6:30") {
            patched = patched.replacingOccurrences(of: "y=w?6:30", with: "y=w?\(dynamicExpr):30")
            didPatch = true
        } else if let markerRange = patched.range(of: "?6:30") {
            let prefixEnd = markerRange.lowerBound
            let prefixStart = patched.index(prefixEnd, offsetBy: -16, limitedBy: patched.startIndex) ?? patched.startIndex
            let windowSlice = String(patched[prefixStart..<prefixEnd])
            if let eqIdx = windowSlice.lastIndex(of: "=") {
                let rhs = windowSlice[windowSlice.index(after: eqIdx)...]
                if !rhs.isEmpty && rhs.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }) {
                    patched.replaceSubrange(markerRange, with: "?\(dynamicExpr):30")
                    didPatch = true
                }
            }
        }

        // 1b. Keep non-archived color-labeled chats visible in Zvb even when scheduled/unread filters are off/on,
        //     and re-evaluate immediately when color tags change.
        let zvbFilterTarget = "M=(0,A.useMemo)(()=>a.filter(Z=>{var da=Z.summary,ea=!!da.annotations?.archived,la=da.trajectoryMetadata?.sourceMetadata?.payload?.case===\"sidecar\"&&!!da.trajectoryMetadata.sourceMetadata.payload.value.sidecarId;if(t){if(!ea)return!1}else if(ea&&\n!e.includes(\"archived\")||la&&!e.includes(\"scheduled\")||e.includes(\"unread\")&&!pT(da,r[Z.cascadeId]))return!1;return L&&!(gC(da)??\"\").toLowerCase().includes(L)?!1:!0}),[a,e,t,L,r])"
        let zvbFilterReplacement = "_agyClrM=(0,A.useSyncExternalStore)(window.__agyHudSubColors,window.__agyHudGetColors),M=(0,A.useMemo)(()=>a.filter(Z=>{var da=Z.summary,ea=!!da.annotations?.archived,la=da.trajectoryMetadata?.sourceMetadata?.payload?.case===\"sidecar\"&&!!da.trajectoryMetadata.sourceMetadata.payload.value.sidecarId,_hc=!!(Z?.cascadeId&&_agyClrM[Z.cascadeId]);if(t){if(!ea)return!1}else if(ea&&!e.includes(\"archived\")||!_hc&&(la&&!e.includes(\"scheduled\")||e.includes(\"unread\")&&!pT(da,r[Z.cascadeId])))return!1;return L&&!(gC(da)??\"\").toLowerCase().includes(L)?!1:!0}),[a,e,t,L,r,_agyClrM])"
        if patched.contains(zvbFilterTarget) {
            patched = patched.replacingOccurrences(of: zvbFilterTarget, with: zvbFilterReplacement)
            didPatch = true
        }

        // 1c. Pass live Redux localLastViewedTimes, currentCascadeId, window focus, chat color tags, and automation config into Rvb
        //     so unread completed, color-labeled chats, and the Automations section stay synchronized and update immediately.
        let rvbCallTarget = "y=(0,A.useMemo)(()=>Rvb({groups:fa,groupBy:b,collapsedSectionIds:h,collapsedSectionHeaderIds:m,\nconversationGroupSections:V,sectionHeader:k,standaloneHeaderActions:l,variant:n,onlyShowFirstFewConvos:F.onlyShowFirstFewConvos,isMobile:E,includePinnedSection:v,sortedPinnedIds:x}),[fa,b,h,m,V,k,l,n,F,E,v,x]);"
        let rvbCallReplacement = "var _agyLv=Gm(Z=>Z.conversation.localLastViewedTimes),_agyCur=Gm(gq),_agyFoc=FB(),_agyEffLv=r===Wvb?_agyLv:r,_agyClrR=(0,A.useSyncExternalStore)(window.__agyHudSubColors,window.__agyHudGetColors),_agyAutoR=(0,A.useSyncExternalStore)(window.__agyHudSubAutoCfg,window.__agyHudGetAutoCfg);y=(0,A.useMemo)(()=>Rvb({groups:fa,groupBy:b,collapsedSectionIds:h,collapsedSectionHeaderIds:m,\nconversationGroupSections:V,sectionHeader:k,standaloneHeaderActions:l,variant:n,onlyShowFirstFewConvos:F.onlyShowFirstFewConvos,isMobile:E,includePinnedSection:v,sortedPinnedIds:x,_localLastViewedTimes:_agyEffLv,_currentCascadeId:_agyCur,_isWindowFocused:_agyFoc,_chatColors:_agyClrR,_projects:J,_autoCfg:_agyAutoR}),[fa,b,h,m,V,k,l,n,F,E,v,x,_agyEffLv,_agyCur,_agyFoc,_agyClrR,J,_agyAutoR]);"
        if patched.contains(rvbCallTarget) {
            patched = patched.replacingOccurrences(of: rvbCallTarget, with: rvbCallReplacement)
            didPatch = true
        }

        // 1d. Keep color-labeled chats visible in outer sidebar filters (e.g. "Last 7 days" / scheduled toggles)
        let jwbTarget = "var jwb=(a,b,c)=>a.filter(e=>{"
        let jwbReplacement = "var jwb=(a,b,c)=>a.filter(e=>{if(e?.cascadeId&&(window.__AGY_HUD_CHAT_COLORS__||{})[e.cascadeId])return!0;"
        if patched.contains(jwbTarget) {
            patched = patched.replacingOccurrences(of: jwbTarget, with: jwbReplacement)
            didPatch = true
        }

        let kwbTarget = "function kwb(a,b,c){var e=b.flatMap(f=>f.filterConversation?[f.filterConversation]:[]);return e.length===0?a:a.filter(f=>{"
        let kwbReplacement = "function kwb(a,b,c){var e=b.flatMap(f=>f.filterConversation?[f.filterConversation]:[]),_cm=window.__AGY_HUD_CHAT_COLORS__||{};return e.length===0?a:a.filter(f=>{if(f?.cascadeId&&_cm[f.cascadeId])return!0;"
        if patched.contains(kwbTarget) {
            patched = patched.replacingOccurrences(of: kwbTarget, with: kwbReplacement)
            didPatch = true
        }

        let vwbKaTarget = "var ka=(0,A.useMemo)(()=>{if(m)return RY(E,J,S);var xa=jwb(E,ja,ua);return RY(kwb(xa,Aa,l),J,S)},[m,E,J,S,ja,ua,Aa,l])"
        let vwbKaReplacement = "var _agySideColors=(0,A.useSyncExternalStore)(window.__agyHudSubColors,window.__agyHudGetColors),_agyAutoCfg=(0,A.useSyncExternalStore)(window.__agyHudSubAutoCfg,window.__agyHudGetAutoCfg),ka=(0,A.useMemo)(()=>{if(m)return RY(E,J,S);var xa=jwb(E,ja,ua);return RY(kwb(xa,Aa,l),J,S)},[m,E,J,S,ja,ua,Aa,l,_agySideColors])"
        if patched.contains(vwbKaTarget) {
            patched = patched.replacingOccurrences(of: vwbKaTarget, with: vwbKaReplacement)
            didPatch = true
        }

        // 2a. Attach "See all (N)" / "See less" to the project header object instead of pushing a separate show-more row
        let showMoreTarget = #"B&&r.push({type:"show-more",id:`show-more-${v.id}`,label:x?`See all (${v.items.length})`:"See less",groupId:v.id,isIndented:w})"#
        let showMoreReplacement = #"B&&(()=>{var _l=x?`See all (${v.items.length})`:"See less";if((window.__AGY_HUD_INLINE_SEE_ALL__??(localStorage.getItem("__agy_hud_inline_see_all__")!=="0"))&&w){var _h=r.find(z=>z.type==="header"&&z.id===`header-${v.id}`);if(_h){_h._showMoreLabel=_l;_h._showMoreGroupId=v.id;return}}r.push({type:"show-more",id:`show-more-${v.id}`,label:_l,groupId:v.id,isIndented:w})})()"#
        if patched.contains(showMoreTarget) {
            patched = patched.replacingOccurrences(of: showMoreTarget, with: showMoreReplacement)
            didPatch = true
        }

        // 2b. Render inline "See all" button on the right side of the project header
        let headerRenderTarget = #"S.type==="header"?V??"#
        let headerRenderReplacement = #"S.type==="header"?(S._showMoreLabel&&V?A.createElement("div",{className:"relative w-full __agy_hud_hdr_with_see_all__"},V,A.createElement("button",{type:"button",className:"__agy_hud_see_all__",onClick:ev=>{ev.stopPropagation();ev.preventDefault();h?.(S._showMoreGroupId)}},S._showMoreLabel)):V)??"#
        if patched.contains(headerRenderTarget) {
            patched = patched.replacingOccurrences(of: headerRenderTarget, with: headerRenderReplacement)
            didPatch = true
        }

        // 3. Compact virtualizer row heights (sidebar only, keeps history view untouched)
        let estimateTarget = "estimateSize:R=>\n{var S=a[R];R=C-1;return S?S.type===\"section-header\"?24:S.type===\"spacer\"?S.height:S.type===\"header\"?36+R:S.type===\"show-more\"||S.type===\"empty-placeholder\"?32:S.type===\"row\"?(S=e?.setting===\"on\",b===\"history\"?(S?53:37)+R:(S?49:33)+R):33:40}"
        let estimateReplacement = "estimateSize:R=>\n{var S=a[R];R=C-1;var _cm=(window.__AGY_HUD_COMPACT_SIDEBAR__??(localStorage.getItem(\"__agy_hud_compact_sidebar__\")!==\"0\"))&&b!==\"history\";return S?S.type===\"section-header\"?(_cm?19:24):S.type===\"spacer\"?(_cm?Math.min(S.height,4):S.height):S.type===\"header\"?(_cm?25:36+R):S.type===\"show-more\"||S.type===\"empty-placeholder\"?(_cm?22:32):S.type===\"row\"?(S=e?.setting===\"on\",b===\"history\"?(S?53:37)+R:(_cm?(S?36:23):(S?49:33)+R)):(_cm?23:33):40}"
        if patched.contains(estimateTarget) {
            patched = patched.replacingOccurrences(of: estimateTarget, with: estimateReplacement)
            didPatch = true
        }

        // 4a. Keep all non-archived user projects visible even when "Last 7 days" filter is enabled
        //     (both empty newly-created projects and older projects whose latest chat is >7 days old),
        //     while hiding 0-chat UI plugin placeholders.
        let raFilterTarget = "var va=new Set(ka.map(Fa=>Fa.summary.trajectoryMetadata?.projectId).filter(Fa=>!!Fa));return la.filter(Fa=>{var Ia={project:u.find(Ja=>Ja.project.id===Fa),hasVisibleConversations:va.has(Fa),activeWorkspaceUri:l};return xa.every(Ja=>\nJa(Ia))})},[Aa,la,ka,u,l])"
        let raFilterReplacement = "var va=new Set(ka.map(Fa=>Fa.summary.trajectoryMetadata?.projectId).filter(Fa=>!!Fa));return la.filter(Fa=>{var _pr=u.find(Ja=>Ja.project.id===Fa);if(!va.has(Fa)&&_pr?.project?.name?.includes(\"/\"))return!1;var _keepUserProj=Fa!==\"default-cli-project\"&&!window.__agyHudIsAutoProj(Fa,_pr)&&!(_pr?.project?.archived)&&((_pr?.project?.projectResources?.resources?.length??0)>0||!(_pr?.project?.settings?.artifactReviewMode)),Ia={project:_pr,hasVisibleConversations:va.has(Fa)||_keepUserProj,activeWorkspaceUri:l};return xa.every(Ja=>\nJa(Ia))})},[Aa,la,ka,u,l,_agyAutoCfg])"
        if patched.contains(raFilterTarget) {
            patched = patched.replacingOccurrences(of: raFilterTarget, with: raFilterReplacement)
            didPatch = true
        }

        // 4b. Order regular user projects before automated sidecar projects in `owb` and exclude empty UI plugin placeholders
        let owbProjTarget = "if(b===\"project\")h=c.map(k=>{var l=f.find(n=>n.uri===k),m=e.filter(n=>n.summary.trajectoryMetadata?.projectId===k).map(n=>n.cascadeId);return{id:k,label:l?.label||g.find(n=>n.project.id===k)?.project.name||\"Unknown Project\",items:m}});"
        let owbProjReplacement = "if(b===\"project\"){h=c.map(k=>{var l=f.find(n=>n.uri===k),m=e.filter(n=>n.summary.trajectoryMetadata?.projectId===k).map(n=>n.cascadeId);return{id:k,label:l?.label||g.find(n=>n.project.id===k)?.project.name||\"Unknown Project\",items:m}}).filter(n=>!(n.items.length===0&&typeof n.label===\"string\"&&n.label.includes(\"/\")));if(window.__AGY_HUD_GROUP_AUTOMATIONS__!==!1){var _uP=[],_aP=[];h.forEach(n=>{(window.__agyHudIsAutoProj(n.id,g.find(q=>q.project.id===n.id))?_aP:_uP).push(n)});h=[..._uP,..._aP]}}"
        if patched.contains(owbProjTarget) {
            patched = patched.replacingOccurrences(of: owbProjTarget, with: owbProjReplacement)
            didPatch = true
        }

        let vwbOwbMemoTarget = "k=(0,A.useMemo)(()=>owb({groupBy:K,visibleProjectSectionIds:ra,scopedSummaries:ha,sidebarSections:e.sidebarSections,projects:u,sortBy:J,hasActiveFilters:Aa.length>0}),[K,ra,ha,e.sidebarSections,u,J,Aa]);"
        let vwbOwbMemoReplacement = "k=(0,A.useMemo)(()=>owb({groupBy:K,visibleProjectSectionIds:ra,scopedSummaries:ha,sidebarSections:e.sidebarSections,projects:u,sortBy:J,hasActiveFilters:Aa.length>0}),[K,ra,ha,e.sidebarSections,u,J,Aa,_agyAutoCfg]);"
        if patched.contains(vwbOwbMemoTarget) {
            patched = patched.replacingOccurrences(of: vwbOwbMemoTarget, with: vwbOwbMemoReplacement)
            didPatch = true
        }

        // 4c. Do not strip empty project groups approved by `ra` when custom filters are active
        let owbReturnTarget = "return a?\nh.filter(k=>k.items.length>0):h};var pwb="
        let owbReturnReplacement = "return a&&b!==\"project\"?\nh.filter(k=>k.items.length>0):h};var pwb="
        if patched.contains(owbReturnTarget) {
            patched = patched.replacingOccurrences(of: owbReturnTarget, with: owbReturnReplacement)
            didPatch = true
        }

        // 4d. Sort empty projects by creation/modification timestamp instead of 0 when sorting by last_updated / last_user_prompt
        let vySortTarget = "if(c===\"last_updated\"||c===\"last_user_prompt\")if(l=g.get(h)??0,m=g.get(k)??0,l!==m)return m-l;"
        let vySortReplacement = "if(c===\"last_updated\"||c===\"last_user_prompt\"){var _mt=window.__AGY_HUD_PROJECT_MTIMES__||{};if(l=g.get(h)||_mt[h]||0,m=g.get(k)||_mt[k]||0,l!==m)return m-l;}"
        if patched.contains(vySortTarget) {
            patched = patched.replacingOccurrences(of: vySortTarget, with: vySortReplacement)
            didPatch = true
        }

        // 4e. Immediately stamp newly created project mtime so it appears at the top of the sidebar right away
        let lastCreatedTarget = "f.storageService?.store(\"lastCreatedProjectId\",u)"
        let lastCreatedReplacement = "(window.__AGY_HUD_PROJECT_MTIMES__=Object.assign({},window.__AGY_HUD_PROJECT_MTIMES__,{[u]:Date.now()}),(()=>{try{localStorage.setItem(\"__agy_hud_project_mtimes__\",JSON.stringify(window.__AGY_HUD_PROJECT_MTIMES__))}catch(e){}})(),f.storageService?.store(\"lastCreatedProjectId\",u))"
        if patched.contains(lastCreatedTarget) {
            patched = patched.replacingOccurrences(of: lastCreatedTarget, with: lastCreatedReplacement)
            didPatch = true
        }

        let projModelBanner = """
        try{if(!window.__AGY_HUD_PROJECT_DEFAULT_MODELS__)window.__AGY_HUD_PROJECT_DEFAULT_MODELS__=JSON.parse(localStorage.getItem("__agy_hud_project_default_models__")||"{}")}catch(e){window.__AGY_HUD_PROJECT_DEFAULT_MODELS__={}};window.__AGY_HUD_PROJ_MODEL_LISTENERS__=window.__AGY_HUD_PROJ_MODEL_LISTENERS__||new Set;window.__agyHudSubProjModels=function(cb){window.__AGY_HUD_PROJ_MODEL_LISTENERS__.add(cb);return function(){window.__AGY_HUD_PROJ_MODEL_LISTENERS__.delete(cb)}};window.__agyHudGetProjModels=function(){return window.__AGY_HUD_PROJECT_DEFAULT_MODELS__||(window.__AGY_HUD_PROJECT_DEFAULT_MODELS__={})};window.__agyHudSetProjModelsMap=function(m){var next=m&&typeof m==="object"?m:{},prev=window.__AGY_HUD_PROJECT_DEFAULT_MODELS__||{},pk=Object.keys(prev),nk=Object.keys(next),same=pk.length===nk.length&&nk.every(function(k){return prev[k]===next[k]});window.__AGY_HUD_PROJECT_DEFAULT_MODELS__=next;try{localStorage.setItem("__agy_hud_project_default_models__",JSON.stringify(next))}catch(e){}if(!same||!window.__AGY_HUD_PROJ_MODELS_READY__){window.__AGY_HUD_PROJ_MODELS_READY__=true;window.__AGY_HUD_PROJ_MODEL_LISTENERS__.forEach(function(fn){try{fn()}catch(e){}})}};window.__agyHudRecordProjModel=function(pid,lbl,onlyIfUnset){if(!pid||!lbl||typeof lbl!=="string")return;var clean=lbl.trim();if(!clean)return;var prev=window.__AGY_HUD_PROJECT_DEFAULT_MODELS__||{};if(onlyIfUnset&&prev[pid])return;if(prev[pid]===clean)return;var next=Object.assign({},prev);next[pid]=clean;window.__agyHudSetProjModelsMap(next);if(typeof window.__agyHudSetProjectDefaultModel==="function"){try{window.__agyHudSetProjectDefaultModel(JSON.stringify({projectId:pid,modelLabel:clean}))}catch(e){}}};
        """

        // 5a. Auto-remember the last-used model + effort per project and restore it when opening a new chat in that project
        //     IMPORTANT: Both `lW()` and `sT()` are React hooks — call both unconditionally at the top level of `d4b`
        //     (`_agyLw=lW(),_agySt=sT(),_agyPid=_agyLw||_agySt`) and NEVER inside `useCallback`/`useEffect` or short-circuited via `lW()||sT()`.
        let d4bSeedFromChatTarget = "r=(0,A.useCallback)(R=>{f(R.label,b,!1)},[f,b]);"
        let d4bSeedFromChatReplacement = "_agyLw=lW(),_agySt=sT(),_agyPid=_agyLw||_agySt,r=(0,A.useCallback)(R=>{f(R.label,b,!1);_agyPid&&R?.label&&window.__agyHudRecordProjModel&&window.__agyHudRecordProjModel(_agyPid,R.label,!0)},[f,b,_agyPid]);"
        let d4bApplyTarget = "var t=VX(b);(0,A.useEffect)(()=>{b!==void 0&&!l&&t&&k(b,t.value,t.label)},[b,l,t,k]);"
        let d4bApplyReplacement = "var t=VX(b),_agyPm=(0,A.useSyncExternalStore)(window.__agyHudSubProjModels,window.__agyHudGetProjModels),_agyPmRef=(0,A.useRef)(null);(0,A.useEffect)(()=>{b!==void 0&&!l&&t&&(k(b,t.value,t.label),_agyPid&&t.label&&window.__agyHudRecordProjModel&&window.__agyHudRecordProjModel(_agyPid,t.label,!0))},[b,l,t,k,_agyPid]);(0,A.useEffect)(()=>{if(b!==void 0){_agyPmRef.current=null;return}if(l||!_agyPid)return;var _dl=_agyPm[_agyPid];if(!_dl){_agyPmRef.current=_agyPid+\":\";return}var _ak=_agyPid+\":\"+_dl;if(_agyPmRef.current===_ak)return;_agyPmRef.current=_ak;((Array.isArray(n)&&n.some(R=>R?.label===_dl))||(Array.isArray(g)&&g.some(R=>R?.label===_dl)))&&f(_dl,void 0,!1)},[b,l,_agyPid,_agyPm,n,g,f]);"
        let d4bRecordManualTarget = "v=(0,A.useCallback)((R,\nS)=>{e(Lf.MODEL_CHANGED,\"model_selector_button\",{extra:{name:R.label,...(S&&{context_window:S})}});f(R.label,b,!0,S);u()?.focus()},[f,b,u,e])"
        let d4bRecordManualReplacement = "v=(0,A.useCallback)((R,\nS)=>{e(Lf.MODEL_CHANGED,\"model_selector_button\",{extra:{name:R.label,...(S&&{context_window:S})}});f(R.label,b,!0,S);if(_agyPid&&R?.label){_agyPmRef.current=_agyPid+\":\"+R.label;window.__agyHudRecordProjModel&&window.__agyHudRecordProjModel(_agyPid,R.label,!1)}u()?.focus()},[f,b,u,e,_agyPid])"
        if patched.contains(d4bSeedFromChatTarget) && patched.contains(d4bApplyTarget) && patched.contains(d4bRecordManualTarget) {
            patched = patched.replacingOccurrences(of: d4bSeedFromChatTarget, with: d4bSeedFromChatReplacement)
            patched = patched.replacingOccurrences(of: d4bApplyTarget, with: d4bApplyReplacement)
            patched = patched.replacingOccurrences(of: d4bRecordManualTarget, with: d4bRecordManualReplacement)
            didPatch = true
        }

        return didPatch ? (banner + projModelBanner + patched) : nil
    }
}
