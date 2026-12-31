import Foundation

/// Draws the seven colour labels in running Antigravity windows over the local DevTools Protocol
/// and keeps them in sync with the HUD, which relays them to the phone, the Watch and Pod.
/// That is all it does to Antigravity's window. See `DesktopLabelScript`.
@MainActor
final class AntigravitySidebarPatcher {
    static let shared = AntigravitySidebarPatcher()

    private var checkTimer: Timer?
    private var sessions: [String: CDPPageSession] = [:]

    private init() {}

    func start() {
        syncAllWindows()

        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncAllWindows()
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

    private func syncAllWindows() {
        Task {
            let targets = await Self.discoverRendererTargets()
            let activeIds = Set(targets.map(\.id))

            // Clean up closed windows
            for existingId in Array(self.sessions.keys) where !activeIds.contains(existingId) {
                self.sessions[existingId]?.close()
                self.sessions.removeValue(forKey: existingId)
            }

            for target in targets {
                let colors = AntigravityMonitor.shared.chatColorTags
                let updatedAtMs = AntigravityMonitor.shared.chatColorUpdatedAtMs
                if let session = self.sessions[target.id], session.isAlive {
                    await session.ensureConfigured(chatColors: colors, chatColorUpdatedAtMs: updatedAtMs)
                } else {
                    self.sessions[target.id]?.close()
                    let session = CDPPageSession(target: target)
                    self.sessions[target.id] = session
                    await session.connectAndConfigure(chatColors: colors, chatColorUpdatedAtMs: updatedAtMs)
                }
            }
        }
    }

    // MARK: - Target Discovery

    struct RendererTarget: Sendable {
        let id: String
        let wsURL: URL
    }

    /// Every renderer window of every client profile, so labels land in every account.
    nonisolated private static func discoverRendererTargets() async -> [RendererTarget] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.6
        config.timeoutIntervalForResource = 1.2
        let urlSession = URLSession(configuration: config)
        defer { urlSession.finishTasksAndInvalidate() }

        return await AntigravityProfiles.windows(session: urlSession)
            .filter { !$0.targetId.isEmpty }
            .map { RendererTarget(id: $0.targetId, wsURL: $0.wsURL) }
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
    private var bindingRegistered: Bool = false
    private var isConfiguring: Bool = false
    private var legacyPatchesRemoved: Bool = false

    init(target: AntigravitySidebarPatcher.RendererTarget) {
        self.target = target
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        // Persistent DevTools WebSockets must stay open indefinitely across multi-hour sessions;
        // a finite resource timeout (e.g. 300s) aborts the underlying socket after 5 minutes.
        cfg.timeoutIntervalForResource = 0
        self.urlSession = URLSession(configuration: cfg)
    }

    func connectAndConfigure(
        chatColors: [String: String],
        chatColorUpdatedAtMs: [String: Double]
    ) async {
        let ws = urlSession.webSocketTask(with: target.wsURL)
        // `Runtime.enable` replays console history, which can exceed the 1 MB default
        ws.maximumMessageSize = 16 * 1024 * 1024
        self.wsTask = ws
        self.isAlive = true
        ws.resume()

        Task.detached { [weak self] in
            await self?.readLoop()
        }
        Task.detached { [weak self] in
            await self?.pingLoop()
        }

        await ensureConfigured(chatColors: chatColors, chatColorUpdatedAtMs: chatColorUpdatedAtMs)
    }

    func pushChatColors(
        _ colors: [String: String],
        updatedAtMs: [String: Double],
        clearPendingChatId: String? = nil
    ) async {
        guard isAlive else { return }
        _ = await evaluate(DesktopLabelScript.reconcile(
            colors: colors,
            updatedAtMs: updatedAtMs,
            clearPendingChatId: clearPendingChatId
        ))
    }

    func ensureConfigured(
        chatColors: [String: String],
        chatColorUpdatedAtMs: [String: Double]
    ) async {
        guard isAlive else { return }
        let acquired: Bool = lock.withLock {
            if isConfiguring { return false }
            isConfiguring = true
            return true
        }
        guard acquired else { return }
        defer {
            lock.withLock { isConfiguring = false }
        }

        if !legacyPatchesRemoved {
            guard let state = await evaluate(DesktopLabelScript.removeLegacyPatches) as? String else {
                close()
                return
            }
            if state == "reload" {
                // A plain reload could reuse the rewritten bundle from the renderer's memory cache.
                _ = await sendCommand("Page.reload", params: ["ignoreCache": true])
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                bindingRegistered = false
            }
            legacyPatchesRemoved = state == "clean"
        }

        // Reconcile label edits made while the HUD was offline
        guard let state = await evaluate(DesktopLabelScript.reconcile(
            colors: chatColors,
            updatedAtMs: chatColorUpdatedAtMs
        )) as? [String: Any] else {
            // Broken/dead CDP socket or torn-down V8 context: close immediately so syncAllWindows reconnects cleanly
            close()
            return
        }

        var effectiveColors = chatColors
        var effectiveUpdatedAt = chatColorUpdatedAtMs
        if let pendingDict = state["pending"] as? [String: Any], !pendingDict.isEmpty {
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

        // Register the CDP binding once per session
        if !bindingRegistered {
            let enableResp = await sendCommand("Runtime.enable", params: [:])
            let bindResp = await sendCommand("Runtime.addBinding", params: ["name": "__agyHudSetChatColor"])
            guard enableResp["result"] != nil, bindResp["result"] != nil else {
                close()
                return
            }
            bindingRegistered = true
        }

        _ = await evaluate(DesktopLabelScript.installStyle)
        _ = await evaluate(DesktopLabelScript.install(bridgePort: WatchBridgeServer.shared.port))
    }

    /// Value the script returned, or nil when it threw or the socket is gone.
    private func evaluate(_ script: String) async -> Any? {
        let resp = await sendCommand("Runtime.evaluate", params: [
            "expression": script,
            "returnByValue": true
        ])
        guard let outer = resp["result"] as? [String: Any],
              outer["exceptionDetails"] == nil,
              let inner = outer["result"] as? [String: Any] else { return nil }
        return inner["value"]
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

    // MARK: - CDP Multiplexer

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
                }
            }
        }
    }
}
