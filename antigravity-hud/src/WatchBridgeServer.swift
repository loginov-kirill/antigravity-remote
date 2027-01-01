import Foundation
import CryptoKit
import Network
import Speech
import Darwin
import ImageIO
import zlib

/// Lightweight local HTTP + Bonjour bridge embedded inside AntigravityHUD
/// so Apple Watch / iPhone can monitor active agents in real time and dictate follow-up messages.
final class WatchBridgeServer {
    static let shared = WatchBridgeServer()
    static let defaultPort: UInt16 = 17389
    /// How many ports after `defaultPort` to try when the default is already taken. A stale HUD,
    /// a leftover supervised session or any unrelated process on 17389 used to leave this bridge
    /// dead, and a dead bridge takes the phone, the Watch and the widgets with it. Bonjour
    /// advertises whichever port the listener really binds, so a fallback stays discoverable.
    static let portFallbackCount = 4

    private static let cachedHostName: String = {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }()

    /// Name this Mac advertises over Bonjour. Exposed so the Connect iPhone window can show the
    /// exact string a phone looking for this Mac will see.
    static var bonjourServiceName: String { cachedHostName }

    @MainActor
    private static let sharedISOFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private let queue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.WatchBridge", qos: .userInitiated)
    private var listener: NWListener?
    private var sseClients: [UUID: NWConnection] = [:]
    private let sseCountLock = NSLock()
    private var _sseClientCount: Int = 0
    private var _lastRemoteClientActivityEpoch: TimeInterval = 0
    private var _cachedTunnelURL: String = ""
    private var _cachedCloudFallbackURL: String = ""

    private struct CachedStatusBytes {
        let data: Data
        let etag: String
        let builtAtEpoch: TimeInterval
    }
    private let statusSnapshotLock = NSLock()
    private var _cachedStatusBytes: CachedStatusBytes? = nil
    private var _cachedLiteStatusBytes: CachedStatusBytes? = nil
    @MainActor private var inFlightFullStatusTask: Task<HTTPResponse, Never>? = nil
    @MainActor private var inFlightLiteStatusTask: Task<HTTPResponse, Never>? = nil

    @MainActor private var statusSeq: Int64 = 0
    @MainActor private var phoneOpenSeq: Int64 = 0
    @MainActor private var latestPhoneOpenPayload: [String: Any]? = nil
    @MainActor private var latestPhoneOpenAtMs: Int64 = 0
    @MainActor private var sendLedger = IdempotencyLedger<HTTPResponse>()
    @MainActor private var stagedClaudeNewChatUploads: [String] = []
    @MainActor private var stagedClaudeChatUploads: [String: [String]] = [:]
    @MainActor private var sseBroadcastWorkItem: DispatchWorkItem?
    @MainActor private var lastSSEBroadcastUptime: TimeInterval = 0
    /// Frozen row slot per active chat, so two chats in the same phase never trade places on the
    /// phone while a finger is already on its way down. Only a phase change may move a row.
    @MainActor private var activeRowSlots: [String: (slot: Int, seenAt: Date)] = [:]
    @MainActor private var nextActiveRowSlot: Int = 0
    private var sseHeartbeatTimer: DispatchSourceTimer?
    private(set) var isRunning = false
    private(set) var port: UInt16 = defaultPort
    private var isStopRequested = false

    private var hasSSEClients: Bool {
        sseCountLock.lock()
        defer { sseCountLock.unlock() }
        return _sseClientCount > 0
    }

    private func updateSSEClientCount(_ count: Int) {
        sseCountLock.lock()
        _sseClientCount = count
        if count > 0 {
            _lastRemoteClientActivityEpoch = Date().timeIntervalSince1970
        }
        sseCountLock.unlock()
    }

    func recordRemoteClientActivity() {
        sseCountLock.lock()
        _lastRemoteClientActivityEpoch = Date().timeIntervalSince1970
        sseCountLock.unlock()
    }

    func hasRecentRemoteClientActivity(within seconds: TimeInterval = 1200) -> Bool {
        sseCountLock.lock()
        let count = _sseClientCount
        let lastAt = _lastRemoteClientActivityEpoch
        sseCountLock.unlock()
        if count > 0 { return true }
        guard lastAt > 0 else { return false }
        return (Date().timeIntervalSince1970 - lastAt) < seconds
    }

    func updateCachedEndpoints(tunnelURL: String, cloudFallbackURL: String) {
        sseCountLock.lock()
        _cachedTunnelURL = tunnelURL
        _cachedCloudFallbackURL = cloudFallbackURL
        sseCountLock.unlock()
        invalidateCachedStatusBytes()
    }

    private func readCachedEndpoints() -> (tunnelURL: String, cloudFallbackURL: String) {
        sseCountLock.lock()
        defer { sseCountLock.unlock() }
        return (_cachedTunnelURL, _cachedCloudFallbackURL)
    }

    private func loadFreshStatusSnapshot(lite: Bool = false, maxAge: TimeInterval = 3.0) -> CachedStatusBytes? {
        statusSnapshotLock.lock()
        defer { statusSnapshotLock.unlock() }
        let candidate = lite ? _cachedLiteStatusBytes : _cachedStatusBytes
        guard let snap = candidate,
              (Date().timeIntervalSince1970 - snap.builtAtEpoch) <= maxAge else {
            return nil
        }
        return snap
    }

    private func storeStatusSnapshot(data: Data, lite: Bool = false) -> CachedStatusBytes {
        let snap = CachedStatusBytes(
            data: data,
            etag: Self.computeETag(for: data),
            builtAtEpoch: Date().timeIntervalSince1970
        )
        statusSnapshotLock.lock()
        if lite {
            _cachedLiteStatusBytes = snap
        } else {
            _cachedStatusBytes = snap
        }
        statusSnapshotLock.unlock()
        return snap
    }

    func invalidateCachedStatusBytes() {
        statusSnapshotLock.lock()
        _cachedStatusBytes = nil
        _cachedLiteStatusBytes = nil
        statusSnapshotLock.unlock()
    }

    private init() {}

    func start(port: UInt16 = defaultPort) {
        guard listener == nil else { return }
        isStopRequested = false
        startListener(on: port, remainingFallbacks: Self.portFallbackCount)
    }

    /// `NWListener` reports "address already in use" asynchronously through its state handler and
    /// not from the initializer, so moving to the next port can only be decided from there.
    private func startListener(on candidatePort: UInt16, remainingFallbacks: Int) {
        self.port = candidatePort

        guard let nwPort = NWEndpoint.Port(rawValue: candidatePort) else {
            self.isRunning = false
            return
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true

            let listener = try NWListener(using: params, on: nwPort)
            listener.service = NWListener.Service(name: Self.bonjourServiceName, type: "_antigravity-hud._tcp")

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    // cloudflared may already have been pointed at the default port while this
                    // bind was still landing on a fallback one.
                    Task { @MainActor in
                        RemoteTunnelManager.shared.handleBridgePortChange(to: candidatePort)
                    }
                case .waiting(let error):
                    if Self.isPortUnavailable(error) {
                        self.moveToNextPort(after: candidatePort, remainingFallbacks: remainingFallbacks)
                    }
                case .failed(let error):
                    self.isRunning = false
                    if Self.isPortUnavailable(error) {
                        self.moveToNextPort(after: candidatePort, remainingFallbacks: remainingFallbacks)
                    }
                case .cancelled:
                    self.isRunning = false
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }

            listener.start(queue: queue)
            self.listener = listener
            startSSEHeartbeat()
        } catch {
            self.isRunning = false
            guard remainingFallbacks > 0, candidatePort < UInt16.max else { return }
            startListener(on: candidatePort + 1, remainingFallbacks: remainingFallbacks - 1)
        }
    }

    private func moveToNextPort(after candidatePort: UInt16, remainingFallbacks: Int) {
        guard !isStopRequested, remainingFallbacks > 0, candidatePort < UInt16.max else { return }
        isRunning = false
        if let dead = listener {
            // Clear the handler first: cancelling would otherwise call back in as `.cancelled`.
            dead.stateUpdateHandler = nil
            dead.cancel()
            listener = nil
        }
        startListener(on: candidatePort + 1, remainingFallbacks: remainingFallbacks - 1)
    }

    private static func isPortUnavailable(_ error: NWError) -> Bool {
        if case .posix(let code) = error {
            return code == .EADDRINUSE || code == .EADDRNOTAVAIL
        }
        return false
    }

    func stop() {
        isStopRequested = true
        sseHeartbeatTimer?.cancel()
        sseHeartbeatTimer = nil
        queue.async { [weak self] in
            guard let self else { return }
            for conn in self.sseClients.values {
                conn.cancel()
            }
            self.sseClients.removeAll()
            self.updateSSEClientCount(0)
        }
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    // MARK: - Server-Sent Events (SSE) Live Stream

    private func startSSEHeartbeat() {
        sseHeartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, !self.sseClients.isEmpty else { return }
            let ping = Data(": keepalive\n\n".utf8)
            for (id, conn) in self.sseClients {
                conn.send(content: ping, completion: .contentProcessed { [weak self] err in
                    if err != nil {
                        self?.removeSSEClient(id)
                    }
                })
            }
        }
        timer.resume()
        sseHeartbeatTimer = timer
    }

    private func removeSSEClient(_ id: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            if let conn = self.sseClients.removeValue(forKey: id) {
                conn.cancel()
                self.updateSSEClientCount(self.sseClients.count)
            }
        }
    }

    @MainActor
    func broadcastStatusUpdate() {
        invalidateCachedStatusBytes()
        guard hasSSEClients else {
            sseBroadcastWorkItem?.cancel()
            sseBroadcastWorkItem = nil
            return
        }
        guard sseBroadcastWorkItem == nil else { return }

        let nowUp = ProcessInfo.processInfo.systemUptime
        let sinceLast = nowUp - lastSSEBroadcastUptime
        let delay: TimeInterval = sinceLast >= 0.095 ? 0.012 : max(0.015, 0.095 - sinceLast)

        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sseBroadcastWorkItem = nil
                guard self.hasSSEClients else { return }
                self.lastSSEBroadcastUptime = ProcessInfo.processInfo.systemUptime
                let payload = self.buildStatusPayload()

                self.queue.async { [weak self] in
                    guard let self, !self.sseClients.isEmpty else { return }
                    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
                          let jsonStr = String(data: data, encoding: .utf8) else { return }
                    _ = self.storeStatusSnapshot(data: data)
                    let frame = Data("event: status\ndata: \(jsonStr)\n\n".utf8)
                    for (id, conn) in self.sseClients {
                        conn.send(content: frame, completion: .contentProcessed { [weak self] err in
                            if err != nil {
                                self?.removeSSEClient(id)
                            }
                        })
                    }
                }
            }
        }
        sseBroadcastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func handleSSEConnection(on connection: NWConnection) {
        let clientId = UUID()
        let headers = """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream; charset=utf-8\r
        Cache-Control: no-cache\r
        Connection: keep-alive\r
        Access-Control-Allow-Origin: *\r
        X-Accel-Buffering: no\r
        \r\n
        """

        Task { @MainActor in
            let initialData: Data
            if let cached = self.loadFreshStatusSnapshot(maxAge: 2.5) {
                initialData = cached.data
            } else {
                let initialPayload = self.buildStatusPayload()
                let built = (try? JSONSerialization.data(withJSONObject: initialPayload, options: [])) ?? Data("{}".utf8)
                initialData = self.storeStatusSnapshot(data: built).data
            }
            let initialStr = String(data: initialData, encoding: .utf8) ?? "{}"
            var firstChunk = Data(headers.utf8)
            firstChunk.append(Data("retry: 2000\nevent: status\ndata: \(initialStr)\n\n".utf8))

            self.queue.async { [weak self] in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.sseClients[clientId] = connection
                self.updateSSEClientCount(self.sseClients.count)
                connection.stateUpdateHandler = { [weak self] state in
                    if case .failed = state { self?.removeSSEClient(clientId) }
                    if case .cancelled = state { self?.removeSSEClient(clientId) }
                }
                connection.send(content: firstChunk, completion: .contentProcessed { [weak self] err in
                    if err != nil {
                        self?.removeSSEClient(clientId)
                    }
                })
            }
        }
    }

    private static func activePhaseRank(_ phase: ChatPhase) -> Int {
        switch phase {
        case .waitingForUser: return 0
        case .completed:      return 1
        case .running:        return 2
        case .backgroundTask: return 3
        }
    }

    /// Orders the Active list by phase, then by the slot each chat was given when it first went
    /// active. A running chat bumps its `lastModifiedAt` on every tool step, so sorting on that
    /// made same-phase rows swap places several times a second and the list became untappable.
    /// Slots survive a short absence, so a chat that blinks out of Active and back keeps its row.
    @MainActor
    private func stableActiveOrder(_ items: [ChatActivity]) -> [ChatActivity] {
        let now = Date()
        // Newcomers enter newest-first, so a fresh HUD launch still reads chronologically.
        let newestFirst = items.sorted { lhs, rhs in
            if lhs.lastModifiedAt != rhs.lastModifiedAt { return lhs.lastModifiedAt > rhs.lastModifiedAt }
            return lhs.id < rhs.id
        }
        for item in newestFirst where activeRowSlots[item.id] == nil {
            activeRowSlots[item.id] = (slot: nextActiveRowSlot, seenAt: now)
            nextActiveRowSlot += 1
        }
        let liveIds = Set(items.map(\.id))
        for id in liveIds { activeRowSlots[id]?.seenAt = now }
        activeRowSlots = activeRowSlots.filter { now.timeIntervalSince($0.value.seenAt) < 1800 }

        return items.sorted { lhs, rhs in
            let lRank = Self.activePhaseRank(lhs.phase)
            let rRank = Self.activePhaseRank(rhs.phase)
            if lRank != rRank { return lRank < rRank }
            let lSlot = activeRowSlots[lhs.id]?.slot ?? Int.max
            let rSlot = activeRowSlots[rhs.id]?.slot ?? Int.max
            if lSlot != rSlot { return lSlot < rSlot }
            return lhs.id < rhs.id
        }
    }

    private static func extractCloudRawChatId(_ chatId: String) -> String? {
        guard chatId.hasPrefix("cloud:") else { return nil }
        let raw = String(chatId.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    @MainActor
    private func combinedFleetCounts() -> (running: Int, waiting: Int, completed: Int, active: Int) {
        let monitor = AntigravityMonitor.shared
        let claude = ClaudeCodeMonitor.shared
        let cloud = CloudFleetMonitor.shared
        let includeCloud = HUDSettings.shared.showCloudAgentsInHUD && cloud.isConfigured && HUDSettings.shared.hudFleetScope != .mac

        let running = monitor.runningCount + claude.runningCount + (includeCloud ? cloud.runningCount : 0)
        let waiting = monitor.waitingCount + claude.waitingCount + (includeCloud ? cloud.waitingCount : 0)
        let completed = monitor.completedCount + claude.completedCount + (includeCloud ? cloud.completedCount : 0)
        return (running, waiting, completed, running + waiting)
    }

    @MainActor
    private func coalescedStatusResponse(isLite: Bool) async -> HTTPResponse {
        if let snap = loadFreshStatusSnapshot(lite: isLite, maxAge: 3.0) {
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                body: snap.data,
                contentType: "application/json; charset=utf-8",
                etag: snap.etag
            )
        }
        if isLite {
            if let inflight = inFlightLiteStatusTask {
                return await inflight.value
            }
            let task = Task { @MainActor [weak self] () -> HTTPResponse in
                guard let self else {
                    return HTTPResponse(statusCode: 503, statusText: "Service Unavailable", body: Data("{}".utf8), contentType: "application/json; charset=utf-8")
                }
                defer { self.inFlightLiteStatusTask = nil }
                let payload = self.buildStatusPayload(lite: true, advanceSeq: false)
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
                let snap = self.storeStatusSnapshot(data: data, lite: true)
                return HTTPResponse(
                    statusCode: 200,
                    statusText: "OK",
                    body: snap.data,
                    contentType: "application/json; charset=utf-8",
                    etag: snap.etag
                )
            }
            inFlightLiteStatusTask = task
            return await task.value
        } else {
            if let inflight = inFlightFullStatusTask {
                return await inflight.value
            }
            let task = Task { @MainActor [weak self] () -> HTTPResponse in
                guard let self else {
                    return HTTPResponse(statusCode: 503, statusText: "Service Unavailable", body: Data("{}".utf8), contentType: "application/json; charset=utf-8")
                }
                defer { self.inFlightFullStatusTask = nil }
                let payload = self.buildStatusPayload(lite: false, advanceSeq: true)
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
                let snap = self.storeStatusSnapshot(data: data, lite: false)
                return HTTPResponse(
                    statusCode: 200,
                    statusText: "OK",
                    body: snap.data,
                    contentType: "application/json; charset=utf-8",
                    etag: snap.etag
                )
            }
            inFlightFullStatusTask = task
            return await task.value
        }
    }

    @MainActor
    private func buildStatusPayload(lite: Bool = false, advanceSeq: Bool = true) -> [String: Any] {
        let monitor = AntigravityMonitor.shared
        let claude = ClaudeCodeMonitor.shared
        let cloud = CloudFleetMonitor.shared
        let settings = HUDSettings.shared
        let iso = Self.sharedISOFormatter
        let pinnedIds = monitor.effectivePinnedIds()

        var combinedItems: [ChatActivity] = monitor.items + claude.items
        let includeCloud = settings.showCloudAgentsInHUD && cloud.isConfigured && settings.hudFleetScope != .mac
        if includeCloud && !cloud.activeItems.isEmpty {
            let localRawIds = Set(combinedItems.map(\.backendConversationId))
            for cItem in cloud.activeItems where !localRawIds.contains(cItem.backendConversationId) {
                combinedItems.append(cItem)
            }
        }

        let mergedActiveItems = stableActiveOrder(combinedItems)

        let runningCount = mergedActiveItems.filter { $0.phase == .running || $0.phase == .backgroundTask }.count
        let waitingCount = mergedActiveItems.filter { $0.phase == .waitingForUser }.count
        let completedCount = mergedActiveItems.filter { $0.phase.isCompleted }.count
        let activeCount = runningCount + waitingCount

        let activeChats = mergedActiveItems.map { serializeChat($0, isRecentIdle: false, iso: iso, pinnedIds: pinnedIds) }
        let recentIdleItems = lite
            ? monitor.fetchRecentIdleChats(limit: 4)
            : monitor.fetchRecentIdleChats(limit: 24, minPerEngine: 12, maxAdaptiveLimit: 60)
        let recentIdle = recentIdleItems.map {
            serializeChat($0, isRecentIdle: true, iso: iso, pinnedIds: pinnedIds)
        }

        let ccCatalog = ClaudeCodeRuntime.shared.cachedCatalogSnapshot().models
        let claudeModelLabel = ClaudeCodeRuntime.formatCurrentModelLabel(
            modelSlug: settings.claudeSelectedModel,
            effort: settings.claudeSelectedEffort,
            catalog: ccCatalog
        )

        if advanceSeq {
            statusSeq &+= 1
        }

        if lite {
            var litePayload: [String: Any] = [
                "ok": true,
                "lite": true,
                "seq": statusSeq,
                "hostName": Self.cachedHostName,
                "timestamp": iso.string(from: Date()),
                "activeCount": activeCount,
                "runningCount": runningCount,
                "waitingCount": waitingCount,
                "completedCount": completedCount,
                "localPortsCount": LocalPortsMonitor.shared.devPorts.count,
                "activeDevTunnelsCount": RemoteTunnelManager.shared.devTunnelMap.count,
                "tunnelURL": RemoteTunnelManager.shared.state.publicURL ?? "",
                "tailscaleURL": Self.tailscaleEndpointURL(port: port) ?? "",
                "runtimeRole": "mac",
                "runtimeMode": "mac-hud",
                "isCloudRuntime": false,
                "cloudFallbackURL": RemoteTunnelManager.shared.normalizedCloudFallbackURL() ?? "",
                "unavailableMacTools": [String](),
                "claudeCodeAvailable": claude.isAvailable,
                "defaultEngine": settings.agentProvider.rawValue,
                "claudeCurrentModel": claudeModelLabel,
                "claudePermissionMode": settings.claudePermissionMode,
                "chats": activeChats,
                "recentChats": recentIdle,
                "walkTalkActive": WalkAndTalkEngine.shared.isSessionActive,
                "walkTalkSeq": WalkAndTalkEngine.shared.latestEventSeq
            ]
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            if let req = latestPhoneOpenPayload, (nowMs - latestPhoneOpenAtMs) < 30_000 {
                litePayload["phoneOpenRequest"] = req
            }
            return litePayload
        }

        let todayIdle = monitor.fetchTodayIdleChats().map { serializeChat($0, isRecentIdle: true, iso: iso, pinnedIds: pinnedIds) }
        let pinnedChats = monitor.fetchPinnedChats().map { serializeChat($0.chat, isRecentIdle: $0.isIdle, iso: iso, pinnedIds: pinnedIds) }
        let labeledChats = monitor.fetchLabeledChats().map { serializeChat($0.chat, isRecentIdle: $0.isIdle, iso: iso, pinnedIds: pinnedIds) }
        let recentCounts = monitor.countRecentIdleChatsCounts()
        let recentChatsTotal = recentCounts.total
        let archivedChatsTotal = monitor.countArchivedChats()
        let projectsPayload = monitor.fetchProjectsWithChats(maxPerProject: 12).map { group -> [String: Any] in
            [
                "id": group.id,
                "name": group.name,
                "projectId": group.projectId,
                "isAutomation": group.isAutomation,
                "activeCount": group.activeCount,
                "totalCount": group.totalCount,
                "chats": group.chats.map { serializeChat($0.chat, isRecentIdle: $0.isIdle, iso: iso, pinnedIds: pinnedIds) }
            ]
        }

        var payload: [String: Any] = [
            "ok": true,
            "seq": statusSeq,
            "hostName": Self.cachedHostName,
            "timestamp": iso.string(from: Date()),
            "activeCount": activeCount,
            "runningCount": runningCount,
            "waitingCount": waitingCount,
            "completedCount": completedCount,
            "localPortsCount": LocalPortsMonitor.shared.devPorts.count,
            "activeDevTunnelsCount": RemoteTunnelManager.shared.devTunnelMap.count,
            "tunnelURL": RemoteTunnelManager.shared.state.publicURL ?? "",
            "tailscaleURL": Self.tailscaleEndpointURL(port: port) ?? "",
            "runtimeRole": "mac",
            "runtimeMode": "mac-hud",
            "isCloudRuntime": false,
            "cloudFallbackURL": RemoteTunnelManager.shared.normalizedCloudFallbackURL() ?? "",
            "unavailableMacTools": [String](),
            "claudeCodeAvailable": claude.isAvailable,
            "defaultEngine": settings.agentProvider.rawValue,
            "claudeCurrentModel": claudeModelLabel,
            "claudePermissionMode": settings.claudePermissionMode,
            "clients": AntigravityProfiles.shared.snapshotPayload(
                frontmostProfileId: AntigravityProfiles.frontmostProfileId()
            ),
            "chats": activeChats,
            "recentChats": recentIdle,
            "todayChats": todayIdle,
            "pinnedChats": pinnedChats,
            "labeledChats": labeledChats,
            "recentChatsTotal": recentChatsTotal,
            "antigravityRecentChatsTotal": recentCounts.antigravity,
            "claudeRecentChatsTotal": recentCounts.claudeCode,
            "archivedChatsTotal": archivedChatsTotal,
            "projects": projectsPayload,
            "chatColors": monitor.chatColorTags,
            "chatDone": monitor.chatDoneStates,
            "walkTalkActive": WalkAndTalkEngine.shared.isSessionActive,
            "walkTalkSeq": WalkAndTalkEngine.shared.latestEventSeq,
            // Local crash visibility summary. Full list stays behind GET /api/crashes.
            "recentCrashes": CrashReportMonitor.statusSummaryPayload(limit: 5)
        ]
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if let req = latestPhoneOpenPayload, (nowMs - latestPhoneOpenAtMs) < 30_000 {
            payload["phoneOpenRequest"] = req
        }
        return payload
    }

    // MARK: - Local & Tailscale Mesh IP Discovery

    static func isTailscaleIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
    }

    static func tailscaleIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("utun") || name.hasPrefix("tailscale") else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let saLen = socklen_t(interface.ifa_addr.pointee.sa_len)
            if getnameinfo(interface.ifa_addr, saLen, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if isTailscaleIPv4(ip) {
                    return ip
                }
            }
        }
        return nil
    }

    static func tailscaleEndpointURL(port: UInt16 = shared.port) -> String? {
        guard let tsIP = tailscaleIPAddress() else { return nil }
        return "http://\(tsIP):\(port)"
    }

    static func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            guard addrFamily == UInt8(AF_INET) else { continue }

            let name = String(cString: interface.ifa_name)
            guard name != "lo0" else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let saLen = socklen_t(interface.ifa_addr.pointee.sa_len)
            if getnameinfo(interface.ifa_addr, saLen, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if name == "en0" {
                    address = ip
                    break
                } else if name == "en1" && address == nil {
                    address = ip
                } else if fallback == nil && !ip.hasPrefix("169.254.") && !isTailscaleIPv4(ip) {
                    fallback = ip
                }
            }
        }
        return address ?? fallback
    }

    /// True once the iOS app has registered a Live Activity push token against this Mac. It is
    /// the only durable record the HUD keeps that a real app build reached the bridge, so the
    /// Connect iPhone window uses it to decide which payload the QR should carry by default.
    static func hasPairedIOSApp() -> Bool {
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD/live_activity_tokens.json")
        guard let data = try? Data(contentsOf: fileURL),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return !parsed.isEmpty
    }

    static func persistLiveActivityPushToken(token: String, bundleId: String, environment: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("live_activity_tokens.json")
        var map: [String: [String: Any]] = [:]
        if let existing = try? Data(contentsOf: fileURL),
           let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: [String: Any]] {
            map = parsed
        }
        map[token] = [
            "token": token,
            "bundleId": bundleId,
            "env": environment,
            "updatedAt": ISO8601DateFormatter().string(from: Date())
        ]
        if let out = try? JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted]) {
            try? out.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    // MARK: - Connection & HTTP Parsing

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        if !buffer.isEmpty, let parsed = Self.parseHTTPRequest(from: buffer) {
            dispatchParsedRequest(parsed, rawBuffer: buffer, on: connection)
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            if let parsed = Self.parseHTTPRequest(from: accumulated) {
                self.dispatchParsedRequest(parsed, rawBuffer: accumulated, on: connection)
                return
            }

            if isComplete || error != nil || accumulated.count > 33_554_432 {
                connection.cancel()
                return
            }

            self.receiveHTTPRequest(on: connection, buffer: accumulated)
        }
    }

    private func dispatchParsedRequest(_ parsedRequest: HTTPRequest, rawBuffer: Data, on connection: NWConnection) {
        var tagged = parsedRequest
        tagged.peerIsLoopback = Self.isLoopbackPeer(connection)
        let parsed = tagged

        if parsed.method == "GET" && parsed.path == "/api/stream" {
            if Self.isAuthorized(parsed) {
                if Self.isExternalRequest(parsed) {
                    self.recordRemoteClientActivity()
                }
                self.handleSSEConnection(on: connection)
            } else {
                self.sendHTTPResponse(
                    .json(["ok": false, "error": "Unauthorized"], statusCode: 401, statusText: "Unauthorized"),
                    for: parsed,
                    on: connection,
                    keepAlive: false,
                    remainingBuffer: Data()
                )
            }
            return
        }

        let remaining: Data
        if parsed.consumedByteCount < rawBuffer.count {
            remaining = Data(rawBuffer[parsed.consumedByteCount...])
        } else {
            remaining = Data()
        }
        let wantsClose = parsed.headers["connection"]?.lowercased().contains("close") == true
        let keepAlive = !wantsClose

        // Fast off-MainActor CORS preflight so high-concurrency agent bursts never stall preflights
        if parsed.method == "OPTIONS" {
            self.sendHTTPResponse(
                HTTPResponse(statusCode: 204, statusText: "No Content", body: Data(), contentType: "text/plain"),
                for: parsed,
                on: connection,
                keepAlive: keepAlive,
                remainingBuffer: remaining
            )
            return
        }

        let isPublicShell = parsed.method == "GET" && (parsed.path == "/" || parsed.path == "/index.html")
        if !isPublicShell && !Self.isAuthorized(parsed) {
            self.sendHTTPResponse(
                .json([
                    "ok": false,
                    "error": "Authorization required (scan the QR code on your Mac)"
                ], statusCode: 401, statusText: "Unauthorized"),
                for: parsed,
                on: connection,
                keepAlive: false,
                remainingBuffer: Data()
            )
            return
        }

        if !isPublicShell && Self.isExternalRequest(parsed) {
            self.recordRemoteClientActivity()
        }

        // Lock-free <1ms health probe directly on WatchBridge queue (zero @MainActor contention)
        if parsed.method == "GET" && (parsed.path == "/api/health" || parsed.path == "/health") {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            self.sendHTTPResponse(
                .json([
                    "ok": true,
                    "service": "antigravity-hud",
                    "port": Int(self.port),
                    "pid": Int(ProcessInfo.processInfo.processIdentifier),
                    "hostName": Self.cachedHostName,
                    "sseClients": self.sseClients.count,
                    "timestampMs": nowMs
                ]),
                for: parsed,
                on: connection,
                keepAlive: keepAlive,
                remainingBuffer: remaining
            )
            return
        }

        // Lock-free <1ms /api/ping directly on WatchBridge queue so tunnel watchdogs & iPhone wake checks never block on @MainActor
        if parsed.method == "GET" && parsed.path == "/api/ping" {
            let endpoints = self.readCachedEndpoints()
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.sendHTTPResponse(
                .json([
                    "ok": true,
                    "hostName": Self.cachedHostName,
                    "tunnelURL": endpoints.tunnelURL,
                    "tailscaleURL": Self.tailscaleEndpointURL(port: self.port) ?? "",
                    "mode": "mac-hud",
                    "runtimeRole": "mac",
                    "isCloudRuntime": false,
                    "cloudFallbackURL": endpoints.cloudFallbackURL,
                    "timestamp": iso.string(from: Date())
                ]),
                for: parsed,
                on: connection,
                keepAlive: keepAlive,
                remainingBuffer: remaining
            )
            return
        }

        // Fast-path cached /api/status (and ?lite=1) + ETag (304 Not Modified in <0.5ms off-@MainActor!)
        if parsed.method == "GET" && parsed.path == "/api/status" {
            let isLite = (parsed.query["lite"] == "1" || parsed.query["lite"] == "true")
            if let snap = self.loadFreshStatusSnapshot(lite: isLite, maxAge: 3.0) {
                self.sendHTTPResponse(
                    HTTPResponse(
                        statusCode: 200,
                        statusText: "OK",
                        body: snap.data,
                        contentType: "application/json; charset=utf-8",
                        etag: snap.etag
                    ),
                    for: parsed,
                    on: connection,
                    keepAlive: keepAlive,
                    remainingBuffer: remaining
                )
                return
            }
        }

        Task { [weak self] in
            guard let self else { return }
            let response = await self.routeOnce(parsed)
            self.queue.async { [weak self] in
                self?.sendHTTPResponse(
                    response,
                    for: parsed,
                    on: connection,
                    keepAlive: keepAlive,
                    remainingBuffer: remaining
                )
            }
        }
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
        let consumedByteCount: Int
        /// Set from the socket's real peer address (never from headers) right after parsing.
        var peerIsLoopback: Bool = false
    }

    private struct HTTPResponse {
        let statusCode: Int
        let statusText: String
        let body: Data
        let contentType: String
        let etag: String?
        let cacheControl: String?
        let contentDisposition: String?

        init(
            statusCode: Int,
            statusText: String,
            body: Data,
            contentType: String,
            etag: String? = nil,
            cacheControl: String? = nil,
            contentDisposition: String? = nil
        ) {
            self.statusCode = statusCode
            self.statusText = statusText
            self.body = body
            self.contentType = contentType
            self.etag = etag
            self.cacheControl = cacheControl
            self.contentDisposition = contentDisposition
        }

        static func json(
            _ object: Any,
            statusCode: Int = 200,
            statusText: String = "OK",
            enableETag: Bool = false
        ) -> HTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
            let tag = enableETag ? WatchBridgeServer.computeETag(for: data) : nil
            return HTTPResponse(
                statusCode: statusCode,
                statusText: statusText,
                body: data,
                contentType: "application/json; charset=utf-8",
                etag: tag
            )
        }
    }

    private static func computeETag(for data: Data) -> String {
        var hash: UInt64 = 14695981039346656037
        data.withUnsafeBytes { raw in
            for byte in raw {
                hash ^= UInt64(byte)
                hash = hash &* 1099511628211
            }
        }
        return String(format: "\"%016llx-%x\"", hash, data.count)
    }

    private static func gzipCompress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return nil }
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_BEST_SPEED,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        let bound = Int(deflateBound(&stream, uLong(input.count)))
        var output = Data(count: max(bound, 64))
        var compressedLength: Int = 0

        let status: Int32 = input.withUnsafeBytes { inPtr in
            guard let inBase = inPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(input.count)

            return output.withUnsafeMutableBytes { outPtr in
                guard let outBase = outPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
                    return Z_BUF_ERROR
                }
                stream.next_out = outBase
                stream.avail_out = uInt(outPtr.count)
                let res = deflate(&stream, Z_FINISH)
                compressedLength = Int(stream.total_out)
                return res
            }
        }

        guard status == Z_STREAM_END, compressedLength > 0, compressedLength < input.count else {
            return nil
        }
        output.count = compressedLength
        return output
    }

    private static func parseHTTPRequest(from data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEndRange = data.range(of: separator) else { return nil }

        let headerData = data[..<headerEndRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEndRange.upperBound
        let availableBodyCount = data.count - bodyStart
        if availableBodyCount < contentLength {
            return nil // Wait for remaining body bytes
        }

        let bodyEnd = bodyStart + contentLength
        let body = contentLength > 0 ? data[bodyStart..<bodyEnd] : Data()

        let urlComponents = URLComponents(string: "http://localhost" + rawTarget)
        let path: String
        var query: [String: String] = [:]
        if let urlComponents {
            path = urlComponents.path
            for item in urlComponents.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
        } else if let qIdx = rawTarget.firstIndex(of: "?") {
            let rawPathPart = String(rawTarget[..<qIdx])
            path = rawPathPart.removingPercentEncoding ?? rawPathPart
            let rawQuery = String(rawTarget[rawTarget.index(after: qIdx)...])
            for pair in rawQuery.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let vRaw = kv.count > 1 ? String(kv[1]) : ""
                query[k] = vRaw.removingPercentEncoding ?? vRaw
            }
        } else {
            path = rawTarget.removingPercentEncoding ?? rawTarget
        }

        return HTTPRequest(
            method: method,
            path: path,
            query: query,
            headers: headers,
            body: Data(body),
            consumedByteCount: bodyEnd
        )
    }

    private func sendHTTPResponse(
        _ response: HTTPResponse,
        for req: HTTPRequest?,
        on connection: NWConnection,
        keepAlive: Bool,
        remainingBuffer: Data
    ) {
        let connectionHeader = keepAlive ? "keep-alive\r\nKeep-Alive: timeout=30, max=100" : "close"

        // Fast 304 Not Modified when client ETag matches (0-byte body, ~100 bytes total!)
        if response.statusCode == 200,
           let etag = response.etag,
           let ifNoneMatch = req?.headers["if-none-match"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           ifNoneMatch == etag || ifNoneMatch == "W/\(etag)" {
            let header = """
            HTTP/1.1 304 Not Modified\r
            ETag: \(etag)\r
            Access-Control-Allow-Origin: *\r
            Access-Control-Allow-Private-Network: true\r
            Access-Control-Allow-Methods: GET, POST, OPTIONS\r
            Access-Control-Allow-Headers: Content-Type, Authorization, X-Bridge-Token, X-Bridge-Ts, X-Bridge-Nonce, X-Bridge-Sig, If-None-Match\r
            Connection: \(connectionHeader)\r
            \r\n
            """
            let payload = Data(header.utf8)
            connection.send(content: payload, completion: .contentProcessed { [weak self] err in
                if err != nil || !keepAlive {
                    connection.cancel()
                } else {
                    self?.receiveHTTPRequest(on: connection, buffer: remainingBuffer)
                }
            })
            return
        }

        var bodyToSend = response.body
        var extraHeaders = ""
        if let etag = response.etag {
            extraHeaders += "ETag: \(etag)\r\n"
        }
        if let cc = response.cacheControl {
            extraHeaders += "Cache-Control: \(cc)\r\n"
        }
        if let cd = response.contentDisposition {
            extraHeaders += "Content-Disposition: \(cd)\r\n"
        }

        let acceptsGzip = req?.headers["accept-encoding"]?.lowercased().contains("gzip") == true
        let isCompressible = response.contentType.hasPrefix("application/json")
            || response.contentType.hasPrefix("text/")
        if acceptsGzip && isCompressible && bodyToSend.count >= 512,
           let compressed = Self.gzipCompress(bodyToSend) {
            bodyToSend = compressed
            extraHeaders += "Content-Encoding: gzip\r\nVary: Accept-Encoding\r\n"
        }

        let header = """
        HTTP/1.1 \(response.statusCode) \(response.statusText)\r
        Content-Type: \(response.contentType)\r
        Content-Length: \(bodyToSend.count)\r
        \(extraHeaders)Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Private-Network: true\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        Access-Control-Allow-Headers: Content-Type, Authorization, X-Bridge-Token, X-Bridge-Ts, X-Bridge-Nonce, X-Bridge-Sig, If-None-Match\r
        Connection: \(connectionHeader)\r
        \r\n
        """
        var payload = Data(header.utf8)
        payload.append(bodyToSend)

        connection.send(content: payload, completion: .contentProcessed { [weak self] err in
            if err != nil || !keepAlive {
                connection.cancel()
            } else {
                self?.receiveHTTPRequest(on: connection, buffer: remainingBuffer)
            }
        })
    }

    // MARK: - External Tunnel Auth

    /// True only when the TCP peer is this Mac (127.0.0.0/8, ::1 or IPv4-mapped loopback).
    /// The Host header is client-controlled, so it is never used for this decision.
    private static func isLoopbackPeer(_ connection: NWConnection) -> Bool {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let addr):
            return addr.isLoopback
        case .ipv6(let addr):
            if addr.isLoopback { return true }
            if let mapped = addr.asIPv4 { return mapped.isLoopback }
            return false
        default:
            return false
        }
    }

    private static func isExternalRequest(_ req: HTTPRequest) -> Bool {
        // Tunnel traffic (cloudflared) arrives on loopback but carries forwarding headers.
        if req.headers["cf-connecting-ip"] != nil || req.headers["cf-ray"] != nil || req.headers["x-forwarded-for"] != nil {
            return true
        }
        // Everything that is not from this Mac (LAN, Tailscale, tunnel) must present the token.
        return !req.peerIsLoopback
    }

    /// Stricter than `!isExternalRequest`: a reverse proxy on this Mac that adds no forwarding
    /// headers still passes on the public host name.
    private static func isBrowserOnThisMac(_ req: HTTPRequest) -> Bool {
        guard !isExternalRequest(req),
              let host = URLComponents(string: "http://" + (req.headers["host"] ?? ""))?.host else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host.lowercased())
    }

    private static func reachablePodURL() async -> String? {
        guard let url = URL(string: PairingPage.localPodURL) else { return nil }
        var probe = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.6)
        probe.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: probe),
              response is HTTPURLResponse else { return nil }
        return PairingPage.localPodURL
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private static func isAuthorized(_ req: HTTPRequest) -> Bool {
        // Only requests from this Mac itself stay tokenless
        if !isExternalRequest(req) {
            return true
        }
        let expected = RemoteTunnelManager.currentAuthToken()
        guard !expected.isEmpty else { return false }

        if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            let token = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            if constantTimeEquals(token, expected) { return true }
        }
        if let headerToken = req.headers["x-bridge-token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           constantTimeEquals(headerToken, expected) {
            return true
        }
        // HMAC-SHA256 signed authentication (`X-Bridge-Ts` + `X-Bridge-Nonce` + `X-Bridge-Sig`) so plaintext Wi-Fi LAN
        // never transmits the raw master token in cleartext on public/shared Wi-Fi networks.
        if let tsStr = req.headers["x-bridge-ts"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let tsSec = Double(tsStr),
           abs(Date().timeIntervalSince1970 - tsSec) <= 300.0,
           let sigHex = req.headers["x-bridge-sig"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           sigHex.count == 64 {
            let nonce = req.headers["x-bridge-nonce"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let expectedHex = BridgeRequestSignature.hex(
                method: req.method,
                path: req.path,
                timestamp: tsStr,
                nonce: nonce,
                token: expected
            )
            if constantTimeEquals(sigHex, expectedHex) {
                return true
            }
        }
        return false
    }

    /// Safely normalizes a query parameter already decoded once by `URLComponents.queryItems` without collapsing
    /// literal `%` signs (e.g. `"100% ready"` or `"100%_crop.png"`) into `nil`.
    private static func cleanQueryParam(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.hasPrefix("%2F") || raw.hasPrefix("%2f") {
            return raw.removingPercentEncoding ?? raw
        }
        return raw
    }

    // MARK: - Repeated Sends

    /// Runs a request, or answers a repeat of it with the first result. The phone repeats a send over
    /// the tunnel when the local network does not answer in time, see `IdempotencyLedger`.
    @MainActor
    private func routeOnce(_ req: HTTPRequest) async -> HTTPResponse {
        guard let scope = IdempotencyLedger<HTTPResponse>.scope(
            method: req.method,
            path: req.path,
            key: req.headers["idempotency-key"]
        ) else {
            return await routeRequest(req)
        }
        let earlier: HTTPResponse? = await withCheckedContinuation { continuation in
            switch sendLedger.admit(id: scope.id, action: scope.action, waiter: { continuation.resume(returning: $0) }) {
            case .run: continuation.resume(returning: nil)
            case .replay(let response): continuation.resume(returning: response)
            case .joined: break
            }
        }
        if let earlier { return earlier }

        let response = await routeRequest(req)
        let settled = IdempotencyLedger<HTTPResponse>.isSettled(status: response.statusCode, body: response.body)
        for resume in sendLedger.finish(id: scope.id, response: response, succeeded: settled) {
            resume(response)
        }
        return response
    }

    private static func chromeWindowsResponse(path: String) async -> HTTPResponse {
        let rest = path.dropFirst("/api/chrome/windows".count).split(separator: "/")
        do {
            if rest.isEmpty {
                let windows = try await ChromeCapture.windows()
                return .json([
                    "ok": true,
                    "windows": windows.map { window -> [String: Any] in
                        [
                            "id": Int(window.id),
                            "title": window.title,
                            "isAgent": window.isAgent,
                            "thumbnail": window.thumbnail?.base64EncodedString() ?? ""
                        ]
                    }
                ])
            }
            guard rest.count == 2, rest[1] == "image", let id = UInt32(rest[0]) else {
                return .json(["ok": false, "error": "Unknown Chrome window"], statusCode: 400, statusText: "Bad Request")
            }
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                body: try await ChromeCapture.image(windowId: id),
                contentType: "image/jpeg",
                cacheControl: "no-store"
            )
        } catch let failure as ChromeCapture.Failure {
            // 409 and not 5xx: the phone reads a 5xx as a sleeping Mac and tries another route.
            return .json(["ok": false, "error": failure.message], statusCode: 409, statusText: "Conflict")
        } catch {
            return .json(["ok": false, "error": error.localizedDescription], statusCode: 409, statusText: "Conflict")
        }
    }

    private static func pageEditResponse(body: Data) async -> HTTPResponse {
        guard body.count <= PageEditCore.maxBodyBytes,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .json(["ok": false, "error": "Invalid page edit"], statusCode: 400, statusText: "Bad Request")
        }
        switch await PageEditAgent.run(body: obj) {
        case .done(let result):
            return .json(result.json)
        case .failed(let reason):
            // 409 and not 5xx: the iPad reads a 5xx as a sleeping Mac and tries another route.
            return .json(["ok": false, "error": reason], statusCode: 409, statusText: "Conflict")
        }
    }

    // MARK: - API Router

    @MainActor
    private func routeRequest(_ req: HTTPRequest) async -> HTTPResponse {
        if req.method == "OPTIONS" {
            return HTTPResponse(statusCode: 204, statusText: "No Content", body: Data(), contentType: "text/plain")
        }

        // The pairing page is public, so it holds nothing a stranger may not see (see `PairingPage`)
        if req.method == "GET" && (req.path == "/" || req.path == "/index.html") {
            let visitor: PairingPage.Visitor = Self.isBrowserOnThisMac(req)
                ? .thisMac(podURL: await Self.reachablePodURL())
                : .remote
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                body: Data(PairingPage.html(for: visitor).utf8),
                contentType: "text/html; charset=utf-8",
                cacheControl: "no-store"
            )
        }

        // Single-use 60s ticket download for the Apple-signed Action Button `.shortcut` file.
        // Safari opens this URL without custom headers after the paired iPhone requests a ticket.
        if req.method == "GET" && req.path == "/api/shortcuts/SnapSiteToAgent.shortcut" {
            let ticket = (req.query["ticket"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ticket.isEmpty, let shortcutData = consumeSiteSnapShortcutTicket(ticket) else {
                return .json([
                    "ok": false,
                    "error": "Shortcut download link expired. Tap Install Shortcut again in the app."
                ], statusCode: 401, statusText: "Unauthorized")
            }
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                body: shortcutData,
                contentType: "application/x-shortcut",
                cacheControl: "no-store",
                contentDisposition: "attachment; filename=\"Snap Site to Agent.shortcut\""
            )
        }

        if !Self.isAuthorized(req) {
            return .json([
                "ok": false,
                "error": "Authorization required (scan the QR code on your Mac)"
            ], statusCode: 401, statusText: "Unauthorized")
        }

        let monitor = AntigravityMonitor.shared
        let iso = Self.sharedISOFormatter

        // GET /api/ping
        if req.method == "GET" && req.path == "/api/ping" {
            let (tunnelURL, cloudURL, bridgePort) = await MainActor.run {
                (
                    RemoteTunnelManager.shared.state.publicURL ?? "",
                    RemoteTunnelManager.shared.normalizedCloudFallbackURL() ?? "",
                    self.port
                )
            }
            return .json([
                "ok": true,
                "hostName": Self.cachedHostName,
                "tunnelURL": tunnelURL,
                "tailscaleURL": Self.tailscaleEndpointURL(port: bridgePort) ?? "",
                "mode": "mac-hud",
                "runtimeRole": "mac",
                "isCloudRuntime": false,
                "cloudFallbackURL": cloudURL,
                "timestamp": iso.string(from: Date())
            ])
        }

        // GET /api/pairing-link: the full deep link for the pairing page. Loopback requests need no
        // token and CORS is open, so answering them would hand the token to any local web page.
        if req.method == "GET" && req.path == "/api/pairing-link" && Self.isExternalRequest(req) {
            return .json(["ok": true, "link": RemoteTunnelManager.shared.pairingURI])
        }

        // GET /api/chrome/windows and /api/chrome/windows/{id}/image: pictures of Chrome for the iPad.
        // Closed to this Mac for the same reason as the pairing link: a local web page could read them.
        if req.method == "GET" && req.path.hasPrefix("/api/chrome/windows") && Self.isExternalRequest(req) {
            return await Self.chromeWindowsResponse(path: req.path)
        }

        // POST /api/ui-edit: one quick design edit for the page open in Safari on the iPad.
        // Closed to this Mac as well: any local web page could otherwise spend tokens here.
        if req.method == "POST" && req.path == "/api/ui-edit" && Self.isExternalRequest(req) {
            return await Self.pageEditResponse(body: req.body)
        }

        // POST /api/live-activity/token (Register iOS ActivityKit APNs push-to-update token)
        if req.method == "POST" && req.path == "/api/live-activity/token" {
            guard let bodyObj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
                  let rawToken = (bodyObj["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  rawToken.count >= 32 else {
                return .json(["ok": false, "error": "Missing valid Live Activity token"], statusCode: 400, statusText: "Bad Request")
            }
            let bundleId = (bodyObj["bundleId"] as? String) ?? "com.solotounicorn.AntigravityRemote"
            let env = (bodyObj["env"] as? String) ?? "production"
            Self.persistLiveActivityPushToken(token: rawToken, bundleId: bundleId, environment: env)
            return .json(["ok": true, "registered": true])
        }

        // POST /api/dev-tunnel — Spin up (or reuse) an HTTPS tunnel for a local Mac dev port (e.g. localhost:8092)
        if req.method == "POST" && req.path == "/api/dev-tunnel" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let port = (obj["port"] as? Int) ?? (obj["port"] as? String).flatMap(Int.init) else {
                return .json(["ok": false, "error": "Missing or invalid port"], statusCode: 400, statusText: "Bad Request")
            }
            let res = await RemoteTunnelManager.shared.openDevTunnel(port: port)
            if res.ok, let url = res.url {
                return .json([
                    "ok": true,
                    "port": port,
                    "url": url
                ])
            } else {
                return .json([
                    "ok": false,
                    "port": port,
                    "error": res.error ?? "Failed to open tunnel for localhost:\(port)"
                ], statusCode: 502, statusText: "Bad Gateway")
            }
        }

        // GET /api/dev-tunnels — List currently active localhost preview tunnels
        if req.method == "GET" && req.path == "/api/dev-tunnels" {
            let tunnels = await MainActor.run { RemoteTunnelManager.shared.activeDevTunnels() }
            return .json([
                "ok": true,
                "tunnels": tunnels
            ])
        }

        // POST /api/dev-tunnel/stop — Stop an active localhost preview tunnel
        if req.method == "POST" && req.path == "/api/dev-tunnel/stop" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let port = (obj["port"] as? Int) ?? (obj["port"] as? String).flatMap(Int.init) else {
                return .json(["ok": false, "error": "Missing or invalid port"], statusCode: 400, statusText: "Bad Request")
            }
            RemoteTunnelManager.shared.closeDevTunnel(port: port)
            return .json([
                "ok": true,
                "port": port
            ])
        }

        // GET /api/local-ports?all=0 — List open listening local TCP ports on Mac with active tunnel info
        if req.method == "GET" && req.path == "/api/local-ports" {
            let includeSystem = req.query["all"] == "1" || req.query["all"] == "true"
            _ = await LocalPortsMonitor.shared.refreshNow()
            let list = includeSystem ? LocalPortsMonitor.shared.allPorts : LocalPortsMonitor.shared.devPorts
            return .json([
                "ok": true,
                "ports": list.map { $0.toJSONDictionary() },
                "devCount": LocalPortsMonitor.shared.devPorts.count,
                "totalCount": LocalPortsMonitor.shared.allPorts.count,
                "activeTunnelCount": RemoteTunnelManager.shared.devTunnelMap.count,
                "timestamp": iso.string(from: Date())
            ])
        }

        // GET /api/shortcuts/list — Flat JSON dictionary for Apple Shortcuts (Watch & iPhone)
        if req.method == "GET" && req.path == "/api/shortcuts/list" {
            var dict: [String: String] = [:]
            let allChats: [(ChatActivity, Bool)] =
                monitor.items.map { ($0, false) } +
                monitor.fetchRecentIdleChats(limit: 5).map { ($0, true) }

            for (idx, pair) in allChats.prefix(12).enumerated() {
                let (chat, isIdle) = pair
                let icon: String
                if isIdle {
                    icon = "⚪"
                } else {
                    switch chat.phase {
                    case .waitingForUser: icon = "🟠"
                    case .running:        icon = "🔵"
                    case .backgroundTask: icon = "🟣"
                    case .completed:      icon = "🟢"
                    }
                }
                let shortTitle = chat.title.count > 34 ? String(chat.title.prefix(34)) + "…" : chat.title
                var label = "\(icon) [\(chat.projectName)] \(shortTitle)"
                if dict[label] != nil {
                    label += " (\(idx + 1))"
                }
                dict[label] = "\(chat.id)|\(chat.projectId)"
            }
            if dict.isEmpty {
                dict["💤 No available chats"] = ""
            }
            return .json(dict)
        }

        // POST /api/shortcuts/send — Simplified endpoint for Apple Shortcuts
        if req.method == "POST" && req.path == "/api/shortcuts/send" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let target = obj["target"] as? String,
                  let text = obj["text"] as? String else {
                return .json(["ok": false, "message": "Invalid request format"], statusCode: 400, statusText: "Bad Request")
            }
            let parts = target.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let chatId = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let projectId = parts.count > 1 ? parts[1] : ""
            guard !chatId.isEmpty else {
                return .json(["ok": false, "message": "No chat selected"], statusCode: 400, statusText: "Bad Request")
            }
            let res: ChatSendResult
            if ClaudeCodeMonitor.isClaudeChatId(chatId) {
                res = await ClaudeCodeMonitor.shared.sendMessageToConversation(chatId: chatId, projectId: projectId, text: text)
            } else {
                res = ChatSendResult(await monitor.sendMessageToConversation(conversationId: chatId, projectId: projectId, text: text))
            }
            if res.ok {
                return .json(["ok": true, "message": ClaudeCodeMonitor.isClaudeChatId(chatId) ? "Sent to Claude Code" : "Sent to Antigravity"])
            } else {
                return Self.failedSend(res, fallback: "unknown", extra: ["message": "Error: \(res.error ?? "unknown")"])
            }
        }

        // POST /api/shortcuts/site-snap-ticket — Signs the Action Button `.shortcut` on Mac and issues a single-use 60s ticket
        if req.method == "POST" && req.path == "/api/shortcuts/site-snap-ticket" {
            let signed = await Self.buildSignedSiteSnapShortcut()
            guard let data = signed.data, !data.isEmpty else {
                return .json([
                    "ok": false,
                    "error": signed.error ?? "Could not sign shortcut on Mac"
                ], statusCode: 500, statusText: "Internal Server Error")
            }
            let ticket = issueSiteSnapShortcutTicket(data: data)
            return .json([
                "ok": true,
                "ticket": ticket,
                "path": "/api/shortcuts/SnapSiteToAgent.shortcut?ticket=\(ticket)"
            ])
        }

        // GET /api/status (supports ?lite=1 for <3 KB Watch & Widget timeline fetches, single-flight coalesced)
        if req.method == "GET" && req.path == "/api/status" {
            let isLite = (req.query["lite"] == "1" || req.query["lite"] == "true")
            return await coalescedStatusResponse(isLite: isLite)
        }

        // GET /api/search?q=&limit=40&engine=all|antigravity|claude_code&source=all|live|vault
        // Full-text chat search across the live Antigravity store, the pruned-history vault archive
        // and every Claude Code transcript. See `handleChatSearch` for the implementation.
        if req.method == "GET" && req.path == "/api/search" {
            return await handleChatSearch(req)
        }

        // Local crash visibility routes.
        // GET /api/crashes?limit=20 returns reports, dirty HUD exits and device breadcrumbs.
        // POST /api/crashes/device takes one breadcrumb the iPhone or Watch found on relaunch.
        // POST /api/crashes/ack marks everything currently known as seen.
        if req.method == "GET" && req.path == "/api/crashes" {
            let limit = max(1, min(Int(req.query["limit"] ?? "20") ?? 20, 40))
            let items = CrashReportMonitor.recentSnapshot(limit: limit)
            return .json([
                "ok": true,
                "count": items.count,
                "unacknowledged": CrashReportMonitor.unacknowledgedSnapshotCount(),
                "limit": limit,
                "crashes": items.map { $0.toJSONDictionary() }
            ])
        }
        if req.method == "POST" && req.path == "/api/crashes/device" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
                return .json(["ok": false, "error": "Invalid request format"], statusCode: 400, statusText: "Bad Request")
            }
            let record = CrashReportMonitor.recordDeviceBreadcrumb(
                device: (obj["device"] as? String) ?? "iphone",
                shortVersion: (obj["version"] as? String) ?? "",
                buildVersion: (obj["build"] as? String) ?? "",
                reason: (obj["reason"] as? String) ?? "",
                detail: (obj["detail"] as? String) ?? "",
                appState: (obj["appState"] as? String) ?? "",
                occurredAtMs: (obj["occurredAtMs"] as? Int64) ?? Int64((obj["occurredAtMs"] as? Int) ?? 0)
            )
            return .json(["ok": true, "id": record.id])
        }
        if req.method == "POST" && req.path == "/api/crashes/ack" {
            CrashReportMonitor.acknowledgeAllFromBridge()
            return .json(["ok": true])
        }

        // POST /api/phone/open-chat — Apple Watch widget status-counter relay to iPhone over SSE
        if req.method == "POST" && req.path == "/api/phone/open-chat" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let rawChatId = obj["chatId"] as? String else {
                return .json(["ok": false, "error": "Missing chatId"], statusCode: 400, statusText: "Bad Request")
            }
            let chatId = rawChatId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !chatId.isEmpty else {
                return .json(["ok": false, "error": "Empty chatId"], statusCode: 400, statusText: "Bad Request")
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            phoneOpenSeq &+= 1
            let openReq: [String: Any] = [
                "seq": phoneOpenSeq,
                "chatId": chatId,
                "projectId": (obj["projectId"] as? String) ?? "",
                "title": (obj["title"] as? String) ?? "",
                "category": (obj["category"] as? String) ?? "",
                "badge": (obj["badge"] as? String) ?? "",
                "tsMs": nowMs
            ]
            latestPhoneOpenPayload = openReq
            latestPhoneOpenAtMs = nowMs
            broadcastStatusUpdate()
            return .json(["ok": true, "seq": phoneOpenSeq])
        }

        // GET /api/chat-colors — Map of chatId -> colorTag
        if req.method == "GET" && req.path == "/api/chat-colors" {
            return .json([
                "ok": true,
                "colors": monitor.chatColorTags,
                "updatedAtMs": monitor.chatColorUpdatedAtMs
            ])
        }

        // GET /api/chat-done — Map of chatId -> done Bool (Today triage state)
        if req.method == "GET" && req.path == "/api/chat-done" {
            return .json([
                "ok": true,
                "done": monitor.chatDoneStates,
                "updatedAtMs": monitor.chatDoneUpdatedAtMs
            ])
        }

        // GET /api/recent-chats?offset=0&limit=40&q=...&engine=antigravity|claude_code
        if req.method == "GET" && req.path == "/api/recent-chats" {
            let offset = max(0, Int(req.query["offset"] ?? "0") ?? 0)
            let limit = max(1, min(Int(req.query["limit"] ?? "40") ?? 40, 200))
            let query = req.query["q"]?.removingPercentEncoding
            // Lesson #52: the engine scope has to reach the SQLite scan, so it is parsed once in
            // `AGYDerive.parseEngineFilter` and an unknown value means "both engines", never none.
            let engineFilter: HUDAgentProvider? = {
                switch AGYDerive.parseEngineFilter(req.query["engine"]) {
                case .antigravity: return .antigravity
                case .claudeCode: return .claudeCode
                case nil: return nil
                }
            }()
            let page = monitor.fetchRecentIdleChatsPage(offset: offset, limit: limit, query: query, engine: engineFilter)
            let pinnedIds = monitor.effectivePinnedIds()
            return .json([
                "ok": true,
                "chats": page.chats.map { serializeChat($0, isRecentIdle: true, iso: iso, pinnedIds: pinnedIds) },
                "total": page.total,
                "offset": offset,
                "limit": limit,
                "hasMore": page.hasMore
            ])
        }

        // GET /api/archived-chats?offset=0&limit=40&q=...&engine=antigravity|claude_code
        if req.method == "GET" && req.path == "/api/archived-chats" {
            let offset = max(0, Int(req.query["offset"] ?? "0") ?? 0)
            let limit = max(1, min(Int(req.query["limit"] ?? "40") ?? 40, 200))
            let query = req.query["q"]?.removingPercentEncoding
            // Lesson #52: the engine scope has to reach the SQLite scan, so it is parsed once in
            // `AGYDerive.parseEngineFilter` and an unknown value means "both engines", never none.
            let engineFilter: HUDAgentProvider? = {
                switch AGYDerive.parseEngineFilter(req.query["engine"]) {
                case .antigravity: return .antigravity
                case .claudeCode: return .claudeCode
                case nil: return nil
                }
            }()
            let page = monitor.fetchArchivedChatsPage(offset: offset, limit: limit, query: query, engine: engineFilter)
            let pinnedIds = monitor.effectivePinnedIds()
            return .json([
                "ok": true,
                "chats": page.chats.map { serializeChat($0, isRecentIdle: true, iso: iso, pinnedIds: pinnedIds) },
                "total": page.total,
                "offset": offset,
                "limit": limit,
                "hasMore": page.hasMore
            ])
        }

        // GET /api/commands?projectId=...&engine=... — Built-in slash commands, installed skills, and workflows
        if req.method == "GET" && req.path == "/api/commands" {
            let projectId = req.query["projectId"]?.removingPercentEncoding
            let engine = (req.query["engine"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if engine == "claude_code" || engine == "claude" {
                let ccCommands = ClaudeCodeMonitor.shared.fetchSlashCommands(projectId: projectId)
                return .json([
                    "ok": true,
                    "engine": "claude_code",
                    "commands": ccCommands
                ])
            }
            let commands = monitor.fetchSlashCommands(projectId: projectId)
            let claudeCommands = ClaudeCodeMonitor.shared.fetchSlashCommands(projectId: projectId)
            return .json([
                "ok": true,
                "engine": "antigravity",
                "commands": commands,
                "claudeCommands": claudeCommands
            ])
        }

        // GET /api/models?engine=... — Current selected model + list of available models (Antigravity + Claude Code)
        if req.method == "GET" && req.path == "/api/models" {
            let forceRefresh = (req.query["refresh"] ?? "0") == "1"
            let engine = (req.query["engine"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if engine == "claude_code" || engine == "claude" {
                let ccRes = await ClaudeCodeMonitor.shared.fetchAvailableModels(forceRefresh: forceRefresh)
                return .json([
                    "ok": ccRes.ok,
                    "engine": "claude_code",
                    "currentModel": ccRes.currentModel,
                    "permissionMode": ccRes.permissionMode,
                    "models": ccRes.models
                ])
            }
            async let agyTask = monitor.fetchAvailableModels(forceRefresh: forceRefresh)
            async let ccTask = ClaudeCodeMonitor.shared.fetchAvailableModels(forceRefresh: forceRefresh)
            let res = await agyTask
            let ccRes = await ccTask
            if res.ok || ClaudeCodeMonitor.shared.isAvailable {
                return .json([
                    "ok": true,
                    "currentModel": res.currentModel,
                    "models": res.models,
                    "claudeAvailable": ClaudeCodeMonitor.shared.isAvailable,
                    "claudeCurrentModel": ccRes.currentModel,
                    "claudePermissionMode": ccRes.permissionMode,
                    "claudeModels": ccRes.models
                ])
            } else {
                return .json([
                    "ok": false,
                    "currentModel": res.currentModel,
                    "models": res.models,
                    "error": res.error ?? "Failed to fetch models list"
                ], statusCode: 500, statusText: "Internal Server Error")
            }
        }

        // GET /api/account — Antigravity account profile, plan/credits, and per-model quotas
        if req.method == "GET" && req.path == "/api/account" {
            let forceRefresh = (req.query["refresh"] ?? "0") == "1"
            let payload = await monitor.fetchAccountStatus(forceRefresh: forceRefresh)
            let ok = (payload["ok"] as? Bool) == true
            if ok {
                return .json(payload)
            } else {
                return .json(payload, statusCode: 503, statusText: "Service Unavailable")
            }
        }

        // GET /api/clients — Antigravity Desktop client profiles (one per signed-in account)
        if req.method == "GET" && req.path == "/api/clients" {
            let clients = AntigravityProfiles.shared.snapshotPayload(
                frontmostProfileId: AntigravityProfiles.frontmostProfileId()
            )
            return .json([
                "ok": true,
                "clients": clients,
                "runningCount": clients.filter { ($0["isRunning"] as? Bool) == true }.count
            ])
        }

        // POST /api/clients/launch {"id":"2"} — Wake a client that is not running (or focus it)
        if req.method == "POST" && req.path == "/api/clients/launch" {
            let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
            let rawId = (obj["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawId.isEmpty else {
                return .json(["ok": false, "error": "Missing client id"], statusCode: 400, statusText: "Bad Request")
            }
            let activate = (obj["activate"] as? Bool) ?? true
            let ok = AntigravityProfiles.launch(profileId: rawId, activate: activate)
            guard ok else {
                return .json(["ok": false, "error": "Unknown client \(rawId)"], statusCode: 404, statusText: "Not Found")
            }
            return .json(["ok": true, "id": rawId])
        }

        // GET /api/analytics?days=7&refresh=0 — Usage analytics across chats, projects, messages, tokens & streaks
        if req.method == "GET" && req.path == "/api/analytics" {
            let days = Int(req.query["days"] ?? "7") ?? 7
            let forceRefresh = (req.query["refresh"] ?? "0") == "1"
            let payload = await AnalyticsEngine.shared.buildAnalyticsPayload(days: days, forceRefresh: forceRefresh)
            return .json(payload)
        }

        // GET /api/analytics/export?days=30&format=csv|json — Export persisted MacBook analytics
        if req.method == "GET" && req.path == "/api/analytics/export" {
            let days = Int(req.query["days"] ?? "30") ?? 30
            let format = (req.query["format"] ?? "json").lowercased()
            if format == "csv" {
                let csv = await AnalyticsEngine.shared.exportDailyCSV(days: days)
                return HTTPResponse(
                    statusCode: 200,
                    statusText: "OK",
                    body: Data(csv.utf8),
                    contentType: "text/csv; charset=utf-8"
                )
            } else {
                let payload = await AnalyticsEngine.shared.buildAnalyticsPayload(days: days, forceRefresh: true)
                return .json(payload)
            }
        }

        // POST /api/engine/select — Switch default launch engine ("antigravity" | "claude_code")
        if req.method == "POST" && req.path == "/api/engine/select" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let rawEngine = (obj["engine"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return .json(["ok": false, "error": "Expected JSON {engine}"], statusCode: 400, statusText: "Bad Request")
            }
            let target: HUDAgentProvider = (rawEngine == "claude_code" || rawEngine == "claude") ? .claudeCode : .antigravity
            HUDSettings.shared.agentProvider = target
            broadcastStatusUpdate()
            return .json([
                "ok": true,
                "defaultEngine": target.rawValue
            ])
        }

        // POST /api/model/select — Switch the active model (Antigravity or Claude Code)
        if req.method == "POST" && req.path == "/api/model/select" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let model = obj["model"] as? String,
                  !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .json(["ok": false, "error": "Expected JSON {model}"], statusCode: 400, statusText: "Bad Request")
            }
            let engine = ((obj["engine"] as? String) ?? req.query["engine"] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let permissionMode = obj["permissionMode"] as? String
            if engine == "claude_code" || engine == "claude" {
                let res = await ClaudeCodeMonitor.shared.selectModel(model, permissionMode: permissionMode)
                broadcastStatusUpdate()
                return .json([
                    "ok": res.ok,
                    "engine": "claude_code",
                    "currentModel": res.currentModel ?? model,
                    "permissionMode": HUDSettings.shared.claudePermissionMode
                ])
            }
            let res = await monitor.selectModel(model)
            if res.ok {
                return .json([
                    "ok": true,
                    "engine": "antigravity",
                    "currentModel": res.currentModel ?? model
                ])
            } else {
                return .json([
                    "ok": false,
                    "engine": "antigravity",
                    "currentModel": res.currentModel ?? "",
                    "error": res.error ?? "Failed to switch model"
                ], statusCode: 500, statusText: "Internal Server Error")
            }
        }

        // GET / POST /api/voice/summon — Trigger Siri-style on-demand voice listener (0% idle mic)
        if (req.method == "GET" || req.method == "POST") && req.path == "/api/voice/summon" {
            let direct = (req.query["direct"] ?? "0") == "1"
            VoiceWakeManager.shared.summonManually(fromExternalTrigger: !direct)
            return .json(["ok": true, "message": "Summoned voice assistant"])
        }

        if req.method == "GET" && req.path == "/api/voice/status" {
            let vm = VoiceWakeManager.shared
            return .json([
                "ok": true,
                "isVisible": vm.phase.isOverlayVisible,
                "elapsedSeconds": vm.recordingElapsedSeconds,
                "isParakeet": vm.isParakeetSessionActive,
                "audioLevel": Double(vm.audioLevel)
            ])
        }

        if (req.method == "GET" || req.method == "POST") && req.path == "/api/voice/cancel" {
            VoiceWakeManager.shared.cancelSession(playSound: false, showCancelledBadge: false)
            return .json(["ok": true])
        }

        if req.method == "GET" && req.path == "/api/voice/spokenly-dictionary.json" {
            let data = VoiceVocabularyManager.shared.exportSpokenlyJSONData(writeICloud: true) ?? Data("[]".utf8)
            return HTTPResponse(statusCode: 200, statusText: "OK", body: data, contentType: "application/json; charset=utf-8")
        }

        if req.method == "GET" && req.path == "/api/voice/history" {
            let lim = max(1, min(200, Int(req.query["limit"] ?? "50") ?? 50))
            let entries = DictationHistoryArchiver.shared.listRecentEntries(limit: lim)
            return .json([
                "ok": true,
                "historyDir": DictationHistoryArchiver.shared.historyRootURL.path,
                "count": entries.count,
                "entries": entries
            ])
        }

        // MARK: Walk-and-Talk Dispatcher Endpoints (Live AirPods Multi-Idea Voice Channel)

        // GET /api/walk-talk/state?after=0 — Poll / sync Walk-and-Talk session tasks, local model status & queued ear-briefs
        if req.method == "GET" && req.path == "/api/walk-talk/state" {
            let afterSeq = Int64(req.query["after"] ?? "0") ?? 0
            let inlineAudio = (req.query["inlineAudio"] ?? "0") == "1"
            let payload = await WalkAndTalkEngine.shared.buildStatePayload(
                afterSeq: afterSeq,
                includeInlineAudioOnLatest: inlineAudio
            )
            return .json(payload)
        }

        // POST /api/walk-talk/start — Activate Walk-and-Talk live channel, pre-warm local MLX STT/TTS & Ollama
        if req.method == "POST" && req.path == "/api/walk-talk/start" {
            let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
            let lang = (obj["lang"] as? String) ?? req.query["lang"] ?? "auto"
            let announce = (obj["announce"] as? Bool) ?? ((req.query["announce"] ?? "1") != "0")
            let payload = await WalkAndTalkEngine.shared.startSession(
                preferredLanguage: lang,
                announceGreeting: announce
            )
            return .json(payload)
        }

        // POST /api/walk-talk/stop — End Walk-and-Talk live channel
        if req.method == "POST" && req.path == "/api/walk-talk/stop" {
            return .json(WalkAndTalkEngine.shared.stopSession(keepIfMacLocalLive: true))
        }

        // POST /api/walk-talk/turn?lang=auto — Submit recorded AirPods utterance (.m4a/.wav) or JSON {text} for multi-idea fan-out
        if req.method == "POST" && req.path == "/api/walk-talk/turn" {
            let lang = req.query["lang"] ?? "auto"
            let contentType = (req.headers["content-type"] ?? "").lowercased()

            if contentType.contains("application/json"),
               let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let text = obj["text"] as? String {
                let textLang = (obj["lang"] as? String) ?? lang
                let res = await WalkAndTalkEngine.shared.processTextTurn(text: text, languageHint: textLang)
                let ok = (res["ok"] as? Bool) == true
                return .json(res, statusCode: ok ? 200 : 422, statusText: ok ? "OK" : "Unprocessable Entity")
            }

            guard !req.body.isEmpty else {
                return .json(["ok": false, "error": "Empty audio payload"], statusCode: 400, statusText: "Bad Request")
            }

            let ext = contentType.contains("wav") ? "wav" : "m4a"
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("agy_walktalk_\(UUID().uuidString).\(ext)")
            do {
                try req.body.write(to: tempURL)
            } catch {
                return .json(["ok": false, "error": "Failed to write temporary audio"], statusCode: 500, statusText: "Internal Server Error")
            }
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let res = await WalkAndTalkEngine.shared.processVoiceTurn(audioURL: tempURL, languageHint: lang)
            let ok = (res["ok"] as? Bool) == true
            return .json(res, statusCode: ok ? 200 : 422, statusText: ok ? "OK" : "Unprocessable Entity")
        }

        // GET /api/walk-talk/audio/{eventId} — Stream pre-synthesized local neural TTS audio for ear-briefs
        if req.method == "GET" && req.path.hasPrefix("/api/walk-talk/audio/") {
            let eventId = String(req.path.dropFirst("/api/walk-talk/audio/".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !eventId.isEmpty,
                  let audio = WalkAndTalkEngine.shared.audioForEvent(id: eventId) else {
                return .json(["ok": false, "error": "Audio event not found"], statusCode: 404, statusText: "Not Found")
            }
            return HTTPResponse(
                statusCode: 200,
                statusText: "OK",
                body: audio.data,
                contentType: audio.mimeType,
                cacheControl: "private, max-age=600"
            )
        }

        // POST /api/voice/new-chat — Create a new Antigravity chat from Siri / Shortcut text with voice project routing
        if req.method == "POST" && req.path == "/api/voice/new-chat" {
            let text: String
            if let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let t = obj["text"] as? String {
                text = t
            } else {
                text = String(data: req.body, encoding: .utf8) ?? ""
            }
            let res = await VoiceWakeManager.shared.dispatchExternalVoiceText(text)
            if res.ok {
                return .json([
                    "ok": true,
                    "project": res.projectName,
                    "text": res.prompt
                ])
            } else {
                return .json([
                    "ok": false,
                    "error": res.error ?? "Failed to dispatch voice chat"
                ], statusCode: 422, statusText: "Unprocessable Entity")
            }
        }

        // POST /api/chat/new — Create a new conversation inside a specific project (Antigravity or Claude Code)
        if req.method == "POST" && req.path == "/api/chat/new" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let text = obj["text"] as? String else {
                return .json(["ok": false, "error": "Invalid JSON body, expected {text, projectId}"], statusCode: 400, statusText: "Bad Request")
            }
            let projectId = obj["projectId"] as? String ?? ""
            let model = obj["model"] as? String
            let rawEngine = ((obj["engine"] as? String) ?? req.query["engine"] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let permissionMode = obj["permissionMode"] as? String
            let useClaude = (rawEngine == "claude_code" || rawEngine == "claude")
                || (rawEngine.isEmpty && HUDSettings.shared.agentProvider == .claudeCode)

            let res: (ok: Bool, chatId: String?, error: String?)
            if useClaude {
                res = await ClaudeCodeMonitor.shared.createChatInProject(
                    projectId: projectId,
                    text: text,
                    model: model,
                    permissionMode: permissionMode
                )
            } else {
                res = await monitor.createChatInProject(projectId: projectId, text: text, model: model)
            }
            if res.ok {
                return .json([
                    "ok": true,
                    "chatId": res.chatId ?? "",
                    "engine": useClaude ? "claude_code" : "antigravity",
                    "text": text
                ])
            } else {
                return .json(["ok": false, "error": res.error ?? "Failed to create chat"], statusCode: 500, statusText: "Internal Server Error")
            }
        }

        // POST /api/chat/new/voice — Transcribe .m4a voice from Apple Watch / iPhone and start a new chat in a project
        if req.method == "POST" && req.path == "/api/chat/new/voice" {
            guard !req.body.isEmpty else {
                return .json(["ok": false, "error": "Empty audio file"], statusCode: 400, statusText: "Bad Request")
            }
            let projectId = req.query["projectId"] ?? ""
            let lang = req.query["lang"] ?? "en-US"
            let rawEngine = (req.query["engine"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let useClaude = (rawEngine == "claude_code" || rawEngine == "claude")
                || (rawEngine.isEmpty && HUDSettings.shared.agentProvider == .claudeCode)

            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("agy_new_voice_\(UUID().uuidString).m4a")
            do {
                try req.body.write(to: tempURL)
            } catch {
                return .json(["ok": false, "error": "Failed to save audio"], statusCode: 500, statusText: "Internal Server Error")
            }
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let transcription = await Self.transcribeAudioFile(url: tempURL, localeId: lang)
            guard let text = transcription.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return .json(["ok": false, "error": transcription.error ?? "Speech not recognized"], statusCode: 422, statusText: "Unprocessable Entity")
            }

            let res: (ok: Bool, chatId: String?, error: String?)
            if useClaude {
                res = await ClaudeCodeMonitor.shared.createChatInProject(projectId: projectId, text: text)
            } else {
                res = await monitor.createChatInProject(projectId: projectId, text: text)
            }
            if res.ok {
                return .json([
                    "ok": true,
                    "chatId": res.chatId ?? "",
                    "engine": useClaude ? "claude_code" : "antigravity",
                    "text": text
                ])
            } else {
                return .json([
                    "ok": false,
                    "text": text,
                    "error": res.error ?? "Failed to create chat"
                ], statusCode: 500, statusText: "Internal Server Error")
            }
        }

        // POST /api/chat/new/upload — Upload a file/image from iPhone and attach it into a brand-new chat
        if req.method == "POST" && req.path == "/api/chat/new/upload" {
            guard !req.body.isEmpty else {
                return .json(["ok": false, "error": "Empty file"], statusCode: 400, statusText: "Bad Request")
            }
            let rawName = Self.cleanQueryParam(req.query["filename"]) ?? "attachment.bin"
            let safeName = (rawName as NSString).lastPathComponent
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "..", with: "_")
            let finalName = safeName.isEmpty ? "attachment.bin" : safeName
            let projectId = req.query["projectId"] ?? ""
            let caption = Self.cleanQueryParam(req.query["caption"]) ?? ""
            let autoSend = (req.query["autoSend"] ?? "1") != "0"
            let resetNewChat = (req.query["reset"] ?? "1") != "0"
            let model = Self.cleanQueryParam(req.query["model"])
            let rawEngine = (req.query["engine"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let useClaude = (rawEngine == "claude_code" || rawEngine == "claude")
                || (rawEngine.isEmpty && HUDSettings.shared.agentProvider == .claudeCode)

            let uploadsDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/AntigravityHUD/uploads", isDirectory: true)
            try? FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: uploadsDir.path)

            let destURL = uploadsDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(finalName)")
            do {
                try req.body.write(to: destURL)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
            } catch {
                return .json(["ok": false, "error": "Failed to save file on Mac"], statusCode: 500, statusText: "Internal Server Error")
            }

            if useClaude {
                if resetNewChat {
                    stagedClaudeNewChatUploads.removeAll()
                }
                stagedClaudeNewChatUploads.append(destURL.path)
                if !autoSend {
                    return .json(["ok": true, "engine": "claude_code", "staged": true, "filename": finalName])
                }
                let allPaths = stagedClaudeNewChatUploads
                stagedClaudeNewChatUploads.removeAll()
                let res = await ClaudeCodeMonitor.shared.createChatInProject(
                    projectId: projectId,
                    text: caption.isEmpty ? "Inspect the attached file." : caption,
                    model: model,
                    attachmentPaths: allPaths
                )
                if res.ok {
                    return .json(["ok": true, "chatId": res.chatId ?? "", "engine": "claude_code", "filename": finalName])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to attach file in Claude Code"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            let res = await monitor.attachFileToNewChat(
                projectId: projectId,
                filePath: destURL.path,
                caption: caption,
                autoSend: autoSend,
                resetNewChat: resetNewChat,
                model: model
            )
            if res.ok {
                return .json(["ok": true, "chatId": res.chatId ?? "", "engine": "antigravity", "filename": finalName])
            } else {
                return .json(["ok": false, "error": res.error ?? "Failed to attach file"], statusCode: 500, statusText: "Internal Server Error")
            }
        }

        // POST /api/chats/read-all — Mark all completed conversations as read across Antigravity, Claude Code & Cloud 24/7
        if req.method == "POST" && req.path == "/api/chats/read-all" {
            let didChangeAgy = monitor.clearAllCompleted()
            let ccCleared = ClaudeCodeMonitor.shared.clearAllCompleted()
            let cloudCleared = (HUDSettings.shared.showCloudAgentsInHUD && CloudFleetMonitor.shared.isConfigured)
                ? CloudFleetMonitor.shared.clearAllCompleted()
                : false
            if !didChangeAgy && ccCleared == 0 && !cloudCleared {
                broadcastStatusUpdate()
            }
            let counts = combinedFleetCounts()
            return .json([
                "ok": true,
                "activeCount": counts.active,
                "runningCount": counts.running,
                "waitingCount": counts.waiting,
                "completedCount": counts.completed
            ])
        }

        // Routes under /api/chat/{id}/...
        let segments = req.path.split(separator: "/").map(String.init)
        if segments.count == 4 && segments[0] == "api" && segments[1] == "chat" {
            let chatId = segments[2].removingPercentEncoding ?? segments[2]
            let action = segments[3]
            let isClaudeChat = ClaudeCodeMonitor.isClaudeChatId(chatId)

            // Proxy Cloud 24/7 conversations surfaced in HUD (`cloud:<rawId>`) seamlessly for Watch & iPhone
            if let rawCloudId = Self.extractCloudRawChatId(chatId) {
                let cloud = CloudFleetMonitor.shared
                let cloudChat = cloud.activeItems.first(where: { $0.backendConversationId == rawCloudId })
                    ?? cloud.recentItems.first(where: { $0.backendConversationId == rawCloudId })

                if req.method == "GET" && action == "messages" {
                    let limit = max(1, min(Int(req.query["limit"] ?? "10") ?? 10, 24))
                    let shouldMarkRead = req.query["prefetch"] != "1"
                    if shouldMarkRead, let activeItem = cloud.activeItems.first(where: { $0.backendConversationId == rawCloudId && $0.phase.isCompleted }) {
                        cloud.dismissCloudChat(activeItem)
                    }
                    let thread = await cloud.fetchConversationThread(rawChatId: rawCloudId, limit: limit, markRead: shouldMarkRead)
                    let msgList: [[String: Any]] = thread.messages.map { m in
                        var row: [String: Any] = [
                            "role": m.role,
                            "text": m.text,
                            "timestamp": m.timestamp
                        ]
                        row.merge(m.turn.bridgeFields()) { _, new in new }
                        return row
                    }
                    var pendingQs: [[String: Any]] = []
                    if let cItem = cloudChat, cItem.phase == .waitingForUser,
                       let qText = cItem.pendingQuestionText, !qText.isEmpty {
                        pendingQs = AGYDerive.attachQuestionId(cItem.pendingQuestionId, to: [[
                            "index": 0,
                            "question": qText,
                            "isMultiSelect": false,
                            "options": cItem.pendingQuestionOptions
                        ]])
                    }
                    var payload: [String: Any] = [
                        "ok": true,
                        "chatId": chatId,
                        "engine": rawCloudId.hasPrefix("cc:") ? "claude_code" : "antigravity",
                        "messages": msgList,
                        "liveThinking": thread.liveThinking,
                        "liveTools": [String](),
                        "queuedMessages": [[String: Any]](),
                        "pendingQuestions": pendingQs
                    ]
                    if let cItem = cloudChat {
                        payload["chat"] = serializeChat(
                            cItem,
                            isRecentIdle: !cloud.activeItems.contains(where: { $0.backendConversationId == rawCloudId }),
                            iso: iso,
                            pinnedIds: monitor.effectivePinnedIds()
                        )
                    }
                    if let err = thread.agentError, !err.isEmpty {
                        payload["agentError"] = ["title": "Agent terminated due to error", "message": err]
                    }
                    return .json(payload, enableETag: true)
                }

                if req.method == "POST" && action == "read" {
                    if let activeItem = cloud.activeItems.first(where: { $0.backendConversationId == rawCloudId }) {
                        cloud.dismissCloudChat(activeItem)
                    }
                    broadcastStatusUpdate()
                    let counts = combinedFleetCounts()
                    return .json([
                        "ok": true,
                        "chatId": chatId,
                        "activeCount": counts.active,
                        "runningCount": counts.running,
                        "waitingCount": counts.waiting,
                        "completedCount": counts.completed
                    ])
                }

                if req.method == "POST" && action == "answer" {
                    let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                    let projectId = (obj["projectId"] as? String) ?? cloudChat?.projectId ?? ""
                    let answers = (obj["answers"] as? [[String: Any]]) ?? [[
                        "optionIndices": (obj["optionIndex"] as? Int).map { [$0] } ?? [],
                        "writeIn": (obj["writeIn"] as? String) ?? "",
                        "skip": false
                    ]]
                    let res = await cloud.forwardAnswer(
                        rawChatId: rawCloudId,
                        projectId: projectId,
                        answers: answers,
                        action: (obj["action"] as? String) ?? "submit",
                        questionId: obj["questionId"] as? String
                    )
                    return Self.answerResponse(res, chatId: chatId)
                }

                if req.method == "POST" && (action == "send" || action == "send-queued") {
                    guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                          let text = obj["text"] as? String else {
                        return .json(["ok": false, "error": "Invalid JSON body, expected {text}"], statusCode: 400, statusText: "Bad Request")
                    }
                    let projectId = (obj["projectId"] as? String) ?? cloudChat?.projectId ?? ""
                    let forceSend = (obj["forceSend"] as? Bool) ?? (action == "send-queued" ? true : nil)
                    let res = await cloud.sendMessage(rawChatId: rawCloudId, projectId: projectId, text: text, forceSend: forceSend)
                    return res.ok
                        ? .json(["ok": true, "chatId": chatId])
                        : .json(["ok": false, "error": res.error ?? "Failed to send message to Cloud"], statusCode: 500, statusText: "Internal Server Error")
                }

                if req.method == "POST" && action == "stop" {
                    let res = await cloud.stopConversation(rawChatId: rawCloudId)
                    return res.ok
                        ? .json(["ok": true, "chatId": chatId])
                        : .json(["ok": false, "error": res.error ?? "Failed to stop Cloud generation"], statusCode: 500, statusText: "Internal Server Error")
                }

                if req.method == "POST" && action == "retry" {
                    let projectId = ((try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["projectId"] as? String) ?? cloudChat?.projectId ?? ""
                    let res = await cloud.retryConversation(rawChatId: rawCloudId, projectId: projectId)
                    return res.ok
                        ? .json(["ok": true, "chatId": chatId])
                        : .json(["ok": false, "error": res.error ?? "Failed to retry Cloud conversation"], statusCode: 500, statusText: "Internal Server Error")
                }

                if req.method == "POST" && action == "color" {
                    let requestedColor = ((try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["color"] as? String)
                    cloud.setChatColor(rawChatId: rawCloudId, color: requestedColor)
                    return .json(["ok": true, "chatId": chatId, "color": ChatColorTag.normalized(requestedColor) ?? ""])
                }

                if req.method == "POST" && action == "open" {
                    cloud.openCloudWebDashboard()
                    return .json(["ok": true, "chatId": chatId])
                }
            }

            // POST /api/chat/{id}/handoff — 1-Tap Fallback Handoff ("Continue in Claude Code" / "Continue in Antigravity")
            if req.method == "POST" && action == "handoff" {
                let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let projectId = (obj["projectId"] as? String) ?? req.query["projectId"] ?? ""
                let targetEngine = (obj["targetEngine"] as? String) ?? req.query["targetEngine"]
                let prompt = (obj["text"] as? String) ?? (obj["prompt"] as? String)
                let model = obj["model"] as? String
                let res = await monitor.handoffConversation(
                    sourceChatId: chatId,
                    projectId: projectId,
                    targetEngine: targetEngine,
                    extraInstruction: prompt,
                    model: model
                )
                if res.ok {
                    return .json([
                        "ok": true,
                        "chatId": res.chatId ?? "",
                        "engine": res.engine
                    ])
                } else {
                    return .json([
                        "ok": false,
                        "engine": res.engine,
                        "error": res.error ?? "Failed to hand off conversation"
                    ], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // GET /api/chat/{id}/messages
            if req.method == "GET" && action == "messages" {
                if req.query["prefetch"] != "1" {
                    if isClaudeChat {
                        _ = ClaudeCodeMonitor.shared.markCompletedAsSeen(chatId)
                    } else {
                        monitor.markCompletedAsSeen(chatId)
                        monitor.syncConversationReadStateToAntigravity(chatId)
                    }
                }
                let resolvedEntry = monitor.fetchChatById(chatId)
                let appDataDir = monitor.items.first(where: { $0.id == chatId })?.appDataDir ?? resolvedEntry?.chat.appDataDir
                let limit = Int(req.query["limit"] ?? "10") ?? 10
                let stream = monitor.readChatStreamState(conversationId: chatId, appDataDir: appDataDir, limit: max(1, min(limit, 60)))
                var payload: [String: Any] = [
                    "ok": true,
                    "chatId": chatId,
                    "engine": isClaudeChat ? "claude_code" : "antigravity",
                    "messages": stream.messages,
                    "liveThinking": stream.liveThinking,
                    "liveTools": stream.liveTools,
                    "queuedMessages": stream.queuedMessages,
                    "pendingQuestions": stream.pendingQuestions
                ]
                if let resolvedEntry {
                    let iso = ISO8601DateFormatter()
                    iso.formatOptions = [.withInternetDateTime]
                    payload["chat"] = serializeChat(
                        resolvedEntry.chat,
                        isRecentIdle: resolvedEntry.isIdle,
                        iso: iso,
                        pinnedIds: monitor.effectivePinnedIds()
                    )
                }
                if let agentError = stream.agentError {
                    payload["agentError"] = agentError
                }
                return .json(payload, enableETag: true)
            }

            // POST /api/chat/{id}/read — Mark conversation as read in HUD and Desktop
            if req.method == "POST" && action == "read" {
                let didChange: Bool
                if isClaudeChat {
                    didChange = ClaudeCodeMonitor.shared.markCompletedAsSeen(chatId)
                } else {
                    didChange = monitor.markCompletedAsSeen(chatId)
                    monitor.syncConversationReadStateToAntigravity(chatId, force: true)
                }
                if !didChange {
                    broadcastStatusUpdate()
                }
                let counts = combinedFleetCounts()
                return .json([
                    "ok": true,
                    "chatId": chatId,
                    "activeCount": counts.active,
                    "runningCount": counts.running,
                    "waitingCount": counts.waiting,
                    "completedCount": counts.completed
                ])
            }

            // GET /api/chat/{id}/media?path=...&maxWidth=900
            if req.method == "GET" && action == "media" {
                guard let rawPath = Self.cleanQueryParam(req.query["path"]), !rawPath.isEmpty else {
                    return .json(["ok": false, "error": "Missing path parameter"], statusCode: 400, statusText: "Bad Request")
                }
                guard let resolved = monitor.resolveAllowedMediaFile(conversationId: chatId, requestedPath: rawPath) else {
                    return .json(["ok": false, "error": "Media file not found or forbidden"], statusCode: 404, statusText: "Not Found")
                }

                let maxWidth = Int(req.query["maxWidth"] ?? "0") ?? 0
                if maxWidth > 0,
                   resolved.mimeType.hasPrefix("image/"),
                   resolved.mimeType != "image/gif",
                   resolved.mimeType != "image/svg+xml",
                   let thumbData = Self.makeJPEGThumbnail(from: resolved.url, maxPixelSize: max(120, min(maxWidth, 2400))) {
                    return HTTPResponse(
                        statusCode: 200,
                        statusText: "OK",
                        body: thumbData,
                        contentType: "image/jpeg",
                        etag: Self.computeETag(for: thumbData),
                        cacheControl: "private, max-age=3600"
                    )
                }

                guard let fileData = try? Data(contentsOf: resolved.url) else {
                    return .json(["ok": false, "error": "Failed to read media file"], statusCode: 500, statusText: "Internal Server Error")
                }
                return HTTPResponse(
                    statusCode: 200,
                    statusText: "OK",
                    body: fileData,
                    contentType: resolved.mimeType,
                    etag: Self.computeETag(for: fileData),
                    cacheControl: "private, max-age=3600"
                )
            }

            // POST /api/chat/{id}/answer — Submit answer(s) to an active ask_question / ask_permission prompt
            if req.method == "POST" && action == "answer" {
                guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
                    return .json(["ok": false, "error": "Invalid JSON body"], statusCode: 400, statusText: "Bad Request")
                }
                let projectId = obj["projectId"] as? String ?? ""
                let answerAction = obj["action"] as? String ?? "submit"
                var items: [AntigravityMonitor.QuestionAnswerItem] = []

                if let rawAnswers = obj["answers"] as? [[String: Any]] {
                    for raw in rawAnswers {
                        let indices = raw["optionIndices"] as? [Int] ?? []
                        let writeIn = raw["writeIn"] as? String ?? ""
                        let skip = raw["skip"] as? Bool ?? false
                        items.append(.init(optionIndices: indices, writeIn: writeIn, skip: skip))
                    }
                } else if let idx = obj["optionIndex"] as? Int {
                    items.append(.init(optionIndices: [idx], writeIn: "", skip: false))
                } else if let writeIn = obj["writeIn"] as? String, !writeIn.isEmpty {
                    items.append(.init(optionIndices: [], writeIn: writeIn, skip: false))
                }

                let questionId = AGYDerive.normalizedQuestionId(obj["questionId"] as? String)
                let hasAnswer = items.contains { $0.skip || !$0.optionIndices.isEmpty || !$0.writeIn.isEmpty }
                if questionId != nil && answerAction == "submit" && !hasAnswer {
                    // An empty submit used to fall through to option 0, which is an approval.
                    return .json(["ok": false, "error": "No answer selected"], statusCode: 400, statusText: "Bad Request")
                }

                let res: AGYDerive.QuestionAnswerResult
                if isClaudeChat {
                    res = await ClaudeCodeMonitor.shared.answerPendingQuestion(
                        chatId: chatId,
                        answers: items,
                        action: answerAction,
                        questionId: questionId
                    )
                } else {
                    res = await monitor.answerPendingQuestion(
                        conversationId: chatId,
                        projectId: projectId,
                        answers: items,
                        action: answerAction,
                        questionId: questionId
                    )
                }
                return Self.answerResponse(res, chatId: chatId)
            }

            // POST /api/chat/{id}/send
            if req.method == "POST" && action == "send" {
                guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                      let text = obj["text"] as? String else {
                    return .json(["ok": false, "error": "Invalid JSON body, expected {text}"], statusCode: 400, statusText: "Bad Request")
                }
                let projectId = obj["projectId"] as? String ?? ""
                let model = obj["model"] as? String
                let forceSend = (obj["forceSend"] as? Bool) ?? ((obj["forceSend"] as? Int).map { $0 != 0 })
                let res: ChatSendResult
                if isClaudeChat {
                    res = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                        chatId: chatId,
                        projectId: projectId,
                        text: text,
                        model: model,
                        forceSend: forceSend
                    )
                } else {
                    res = ChatSendResult(await monitor.sendMessageToConversation(
                        conversationId: chatId,
                        projectId: projectId,
                        text: text,
                        model: model,
                        forceSend: forceSend
                    ))
                }
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return Self.failedSend(res, fallback: "Failed to send message")
                }
            }

            // POST /api/chat/{id}/voice — Transcribe recorded .m4a audio from Apple Watch and send into chat
            if req.method == "POST" && action == "voice" {
                guard !req.body.isEmpty else {
                    return .json(["ok": false, "error": "Empty audio file"], statusCode: 400, statusText: "Bad Request")
                }
                let projectId = req.query["projectId"] ?? ""
                let lang = req.query["lang"] ?? "en-US"
                let transcribeOnly = (req.query["transcribeOnly"] ?? "0") == "1"
                let forceSend = (req.query["forceSend"] ?? "0") == "1"
                let commandPrefix = (req.query["command"] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("agy_voice_\(UUID().uuidString).m4a")
                do {
                    try req.body.write(to: tempURL)
                } catch {
                    return .json(["ok": false, "error": "Failed to save audio"], statusCode: 500, statusText: "Internal Server Error")
                }
                defer { try? FileManager.default.removeItem(at: tempURL) }

                let transcription = await Self.transcribeAudioFile(url: tempURL, localeId: lang)
                guard let text = transcription.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    return .json(["ok": false, "error": transcription.error ?? "Speech not recognized"], statusCode: 422, statusText: "Unprocessable Entity")
                }

                if transcribeOnly {
                    return .json(["ok": true, "chatId": chatId, "text": text, "transcribedOnly": true])
                }

                if let rawCloudId = Self.extractCloudRawChatId(chatId) {
                    let cloud = CloudFleetMonitor.shared
                    let cloudChat = cloud.activeItems.first(where: { $0.backendConversationId == rawCloudId })
                        ?? cloud.recentItems.first(where: { $0.backendConversationId == rawCloudId })
                    let resolvedProjectId = projectId.isEmpty ? (cloudChat?.projectId ?? "") : projectId
                    if cloudChat?.phase == .waitingForUser {
                        let ansRes = await cloud.answerPendingQuestion(
                            rawChatId: rawCloudId,
                            projectId: resolvedProjectId,
                            optionIndices: [],
                            writeIn: text
                        )
                        if ansRes.ok {
                            return .json(["ok": true, "chatId": chatId, "text": text])
                        }
                    }
                    let finalCloudPrompt = commandPrefix.isEmpty ? text : "/\(commandPrefix) \(text)"
                    let cloudRes = await cloud.sendMessage(
                        rawChatId: rawCloudId,
                        projectId: resolvedProjectId,
                        text: finalCloudPrompt,
                        forceSend: forceSend ? true : nil
                    )
                    return cloudRes.ok
                        ? .json(["ok": true, "chatId": chatId, "text": finalCloudPrompt])
                        : .json(["ok": false, "text": finalCloudPrompt, "error": cloudRes.error ?? "Failed to send message to Cloud"], statusCode: 500, statusText: "Internal Server Error")
                }

                let isWaiting = isClaudeChat
                    ? (ClaudeCodeMonitor.shared.items.first(where: { $0.id == chatId })?.phase == .waitingForUser)
                    : (monitor.items.first(where: { $0.id == chatId })?.phase == .waitingForUser)
                if isWaiting {
                    let ansRes: AGYDerive.QuestionAnswerResult
                    if isClaudeChat {
                        ansRes = await ClaudeCodeMonitor.shared.answerPendingQuestion(
                            chatId: chatId,
                            answers: [.init(optionIndices: [], writeIn: text, skip: false)],
                            action: "submit"
                        )
                    } else {
                        ansRes = await monitor.answerPendingQuestion(
                            conversationId: chatId,
                            projectId: projectId,
                            answers: [.init(optionIndices: [], writeIn: text, skip: false)],
                            action: "submit"
                        )
                    }
                    if ansRes.ok {
                        return .json(["ok": true, "chatId": chatId, "text": text])
                    }
                    if !ansRes.allowsMessageInstead {
                        return Self.failedSend(
                            ChatSendResult(ok: false, error: ansRes.error, mayHaveArrived: ansRes.mayHaveArrived),
                            fallback: "Failed to send answer",
                            extra: ["text": text]
                        )
                    }
                }

                let finalPrompt = commandPrefix.isEmpty ? text : "/\(commandPrefix) \(text)"
                let res: ChatSendResult
                if isClaudeChat {
                    res = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                        chatId: chatId,
                        projectId: projectId,
                        text: finalPrompt,
                        forceSend: forceSend ? true : nil
                    )
                } else {
                    res = ChatSendResult(await monitor.sendMessageToConversation(
                        conversationId: chatId,
                        projectId: projectId,
                        text: finalPrompt,
                        forceSend: forceSend ? true : nil
                    ))
                }
                if res.ok {
                    return .json(["ok": true, "chatId": chatId, "text": finalPrompt])
                } else {
                    return Self.failedSend(res, fallback: "Failed to send message", extra: ["text": finalPrompt])
                }
            }

            // POST /api/chat/{id}/upload — Upload a file/image from iPhone and attach it into chat
            if req.method == "POST" && action == "upload" {
                guard !req.body.isEmpty else {
                    return .json(["ok": false, "error": "Empty file"], statusCode: 400, statusText: "Bad Request")
                }
                let rawName = Self.cleanQueryParam(req.query["filename"]) ?? "attachment.bin"
                let safeName = (rawName as NSString).lastPathComponent
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "..", with: "_")
                let finalName = safeName.isEmpty ? "attachment.bin" : safeName
                let projectId = req.query["projectId"] ?? ""
                let caption = Self.cleanQueryParam(req.query["caption"]) ?? ""
                let autoSend = (req.query["autoSend"] ?? "1") != "0"
                let forceSend = (req.query["forceSend"] ?? "0") == "1"
                let model = Self.cleanQueryParam(req.query["model"])

                let uploadsDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Caches/AntigravityHUD/uploads", isDirectory: true)
                try? FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: uploadsDir.path)

                let destURL = uploadsDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(finalName)")
                do {
                    try req.body.write(to: destURL)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
                } catch {
                    return .json(["ok": false, "error": "Failed to save file on Mac"], statusCode: 500, statusText: "Internal Server Error")
                }

                if isClaudeChat {
                    stagedClaudeChatUploads[chatId, default: []].append(destURL.path)
                    if !autoSend {
                        return .json(["ok": true, "chatId": chatId, "staged": true, "filename": finalName])
                    }
                    let allPaths = stagedClaudeChatUploads.removeValue(forKey: chatId) ?? [destURL.path]
                    let res = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                        chatId: chatId,
                        projectId: projectId,
                        text: caption.isEmpty ? "Inspect the attached file." : caption,
                        model: model,
                        forceSend: forceSend ? true : nil,
                        attachmentPaths: allPaths
                    )
                    if res.ok {
                        return .json(["ok": true, "chatId": chatId, "filename": finalName])
                    } else {
                        return Self.failedSend(res, fallback: "Failed to attach file in Claude Code")
                    }
                }

                let res = await monitor.attachFileToConversation(
                    conversationId: chatId,
                    projectId: projectId,
                    filePath: destURL.path,
                    caption: caption,
                    autoSend: autoSend,
                    model: model,
                    forceSend: forceSend ? true : nil
                )
                if res.ok {
                    return .json(["ok": true, "chatId": chatId, "filename": finalName])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to attach file"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/pin — Set or toggle pin on conversation
            if req.method == "POST" && action == "pin" {
                let requestedPinned = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["pinned"] as? Bool
                if isClaudeChat {
                    let applied = ClaudeCodeMonitor.shared.setChatPinned(chatId: chatId, pinned: requestedPinned)
                    return .json(["ok": true, "chatId": chatId, "pinned": applied])
                }
                let res = await monitor.setChatPinned(conversationId: chatId, pinned: requestedPinned)
                if res.ok {
                    return .json(["ok": true, "chatId": chatId, "pinned": res.pinned])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to pin chat"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/unpin — Unpin conversation
            if req.method == "POST" && action == "unpin" {
                if isClaudeChat {
                    _ = ClaudeCodeMonitor.shared.setChatPinned(chatId: chatId, pinned: false)
                    return .json(["ok": true, "chatId": chatId, "pinned": false])
                }
                let res = await monitor.setChatPinned(conversationId: chatId, pinned: false)
                if res.ok {
                    return .json(["ok": true, "chatId": chatId, "pinned": false])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to unpin chat"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/color — Set or clear color tag on conversation
            if req.method == "POST" && action == "color" {
                let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let requestedColor = obj["color"] as? String
                let rawTs = (obj["ts"] as? NSNumber)?.doubleValue
                let applied = monitor.setChatColor(
                    conversationId: chatId,
                    color: requestedColor,
                    updatedAtMs: rawTs
                )
                return .json([
                    "ok": true,
                    "chatId": chatId,
                    "color": applied ?? ""
                ])
            }

            // POST /api/chat/{id}/done — Mark or unmark conversation as Done (Today triage)
            if req.method == "POST" && action == "done" {
                let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let requestedDone = (obj["done"] as? Bool) ?? true
                let rawTs = (obj["ts"] as? NSNumber)?.doubleValue
                let applied = monitor.setChatDone(
                    conversationId: chatId,
                    done: requestedDone,
                    updatedAtMs: rawTs
                )
                return .json([
                    "ok": true,
                    "chatId": chatId,
                    "done": applied
                ])
            }

            // POST /api/chat/{id}/archive — Archive conversation
            if req.method == "POST" && action == "archive" {
                let res = isClaudeChat
                    ? ClaudeCodeMonitor.shared.performChatAction(chatId: chatId, action: "archive")
                    : await monitor.performChatAction(conversationId: chatId, action: "archive")
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to archive chat"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/unarchive — Restore archived conversation
            if req.method == "POST" && action == "unarchive" {
                let res = isClaudeChat
                    ? ClaudeCodeMonitor.shared.performChatAction(chatId: chatId, action: "unarchive")
                    : await monitor.performChatAction(conversationId: chatId, action: "unarchive")
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to unarchive chat"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/delete — Delete conversation
            if req.method == "POST" && action == "delete" {
                let res = isClaudeChat
                    ? ClaudeCodeMonitor.shared.performChatAction(chatId: chatId, action: "delete")
                    : await monitor.performChatAction(conversationId: chatId, action: "delete")
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to delete chat"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/stop — Stop active generation
            if req.method == "POST" && action == "stop" {
                let projectId = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["projectId"] as? String ?? ""
                let res = isClaudeChat
                    ? await ClaudeCodeMonitor.shared.stopConversation(chatId: chatId)
                    : await monitor.stopConversation(conversationId: chatId, projectId: projectId)
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to stop generation"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/retry — Resume conversation that terminated due to an error
            if req.method == "POST" && action == "retry" {
                let projectId = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["projectId"] as? String ?? ""
                let res = isClaudeChat
                    ? await ClaudeCodeMonitor.shared.sendMessageToConversation(chatId: chatId, projectId: projectId, text: "Continue from where the last step stopped.")
                    : ChatSendResult(await monitor.retryConversation(conversationId: chatId, projectId: projectId))
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return Self.failedSend(res, fallback: "Failed to retry conversation")
                }
            }

            // POST /api/chat/{id}/cancel-queued — Remove a queued message from queue
            if req.method == "POST" && action == "cancel-queued" {
                let json = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let projectId = json["projectId"] as? String ?? ""
                let text = json["text"] as? String ?? ""
                let res = isClaudeChat
                    ? await ClaudeCodeMonitor.shared.cancelQueuedMessage(chatId: chatId, text: text)
                    : await monitor.cancelQueuedMessage(conversationId: chatId, projectId: projectId, text: text)
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to remove queued message"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // POST /api/chat/{id}/send-queued — Force-send a queued message immediately
            if req.method == "POST" && action == "send-queued" {
                let json = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let projectId = json["projectId"] as? String ?? ""
                let text = json["text"] as? String ?? ""
                let res = isClaudeChat
                    ? await ClaudeCodeMonitor.shared.sendQueuedMessageNow(chatId: chatId, text: text)
                    : await monitor.sendQueuedMessageNow(conversationId: chatId, projectId: projectId, text: text)
                if res.ok {
                    return .json(["ok": true, "chatId": chatId])
                } else {
                    return .json(["ok": false, "error": res.error ?? "Failed to force-send queued message"], statusCode: 500, statusText: "Internal Server Error")
                }
            }

            // GET /api/chat/{id}/artifacts — List markdown/text artifacts generated in this chat
            if req.method == "GET" && action == "artifacts" {
                let artifacts = monitor.listArtifacts(conversationId: chatId)
                return .json([
                    "ok": true,
                    "chatId": chatId,
                    "artifacts": artifacts
                ])
            }

            // GET /api/chat/{id}/artifact?name=... — Read a specific artifact file
            if req.method == "GET" && action == "artifact" {
                guard let name = req.query["name"]?.removingPercentEncoding, !name.isEmpty else {
                    return .json(["ok": false, "error": "Missing name parameter"], statusCode: 400, statusText: "Bad Request")
                }
                guard let content = monitor.readArtifact(conversationId: chatId, name: name) else {
                    return .json(["ok": false, "error": "Artifact not found"], statusCode: 404, statusText: "Not Found")
                }
                return .json([
                    "ok": true,
                    "chatId": chatId,
                    "name": name,
                    "content": content
                ])
            }

            // GET /api/chat/{id}/diff?projectId=... — Git status & unified diff for the chat's workspace
            if req.method == "GET" && action == "diff" {
                let projectId = req.query["projectId"]?.removingPercentEncoding ?? ""
                let diffPayload = await monitor.fetchGitDiff(conversationId: chatId, projectId: projectId)
                return .json(diffPayload)
            }

            // POST /api/chat/{id}/open
            if req.method == "POST" && action == "open" {
                if isClaudeChat {
                    if let found = ClaudeCodeMonitor.shared.fetchChatById(chatId) {
                        ClaudeCodeMonitor.shared.activateConversation(found.chat)
                    } else {
                        var stub = ChatActivity(
                            id: chatId,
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
                        stub.runtimeSource = .claudeCode
                        ClaudeCodeMonitor.shared.activateConversation(stub)
                    }
                    return .json(["ok": true, "chatId": chatId])
                }
                if let chat = monitor.items.first(where: { $0.id == chatId }) {
                    monitor.activateConversation(chat)
                } else {
                    let projectId = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["projectId"] as? String ?? ""
                    let stub = ChatActivity(
                        id: chatId,
                        title: "",
                        projectName: "",
                        projectId: projectId,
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
                    monitor.activateConversation(stub)
                }
                return .json(["ok": true, "chatId": chatId])
            }
        }

        return .json(["ok": false, "error": "Not found"], statusCode: 404, statusText: "Not Found")
    }

    // MARK: - Full-Text Chat Search

    /// `GET /api/search`. Authorization already happened in `dispatchParsedRequest`, so an
    /// unauthenticated caller never reaches this far and gets the same `401` as every other route.
    ///
    /// All SQLite and transcript scanning happens inside `Task.detached`, never on `@MainActor`:
    /// 2,400+ conversations and 2 GB of Claude Code JSONL would otherwise stall the HUD for
    /// seconds (LESSONS_LEARNED sections 34 and 49). The main actor only builds the two tiny
    /// context snapshots, resolves project labels for the final page, and serializes JSON.
    @MainActor
    private func handleChatSearch(_ req: HTTPRequest) async -> HTTPResponse {
        let startedAt = ProcessInfo.processInfo.systemUptime
        // `URLComponents.queryItems` already percent-decoded this. Decoding twice drops any
        // literal `%` the person typed (LESSONS_LEARNED section 46).
        let rawQuery = req.query["q"] ?? ""
        let limit = max(1, min(Int(req.query["limit"] ?? "40") ?? 40, 100))
        let engineFilter = ChatSearchEngineFilter.parse(req.query["engine"] ?? "")
        let sourceFilter = ChatSearchSourceFilter.parse(req.query["source"] ?? "")
        let request = ChatSearchRequest(
            rawQuery: rawQuery,
            limit: limit,
            engine: engineFilter,
            source: sourceFilter
        )

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        guard !request.isEmpty else {
            return .json([
                "ok": true,
                "query": request.rawQuery,
                "tookMs": 0,
                "truncated": false,
                "results": [] as [[String: Any]]
            ])
        }

        let cacheKey = request.cacheKey
        let outcome: ChatSearchOutcome
        if let cached = await ChatSearchIndex.shared.cachedOutcome(for: cacheKey) {
            outcome = cached
        } else {
            let antigravityContext = AntigravityMonitor.shared.chatSearchContext()
            let claudeRunner = ClaudeCodeMonitor.shared.chatSearchRunner()
            let searchRequest = request
            outcome = await Task.detached(priority: .userInitiated) { () -> ChatSearchOutcome in
                let now = Date()
                var hits: [ChatSearchHit] = []
                var truncated = false
                if searchRequest.engine.includesAntigravity {
                    let result = AntigravityMonitor.searchChats(
                        request: searchRequest,
                        context: antigravityContext,
                        now: now
                    )
                    hits.append(contentsOf: result.hits)
                    truncated = truncated || result.truncated
                }
                if searchRequest.engine.includesClaudeCode {
                    let result = claudeRunner(searchRequest, now)
                    hits.append(contentsOf: result.hits)
                    truncated = truncated || result.truncated
                }
                return ChatSearchEngine.finalize(hits, request: searchRequest, scanTruncated: truncated)
            }.value
            await ChatSearchIndex.shared.store(outcome, for: cacheKey)
        }

        let resolved = AntigravityMonitor.shared.resolveChatSearchProjects(outcome.hits)
        var results: [[String: Any]] = []
        results.reserveCapacity(resolved.count)
        for hit in resolved {
            results.append([
                "chatId": hit.chatId,
                "engine": hit.engine,
                "title": hit.title,
                "projectId": hit.projectId,
                "projectName": hit.projectName,
                "updatedAt": iso.string(from: hit.updatedAt),
                "source": hit.source,
                "matchedIn": hit.matchedIn,
                "snippet": hit.snippet,
                "score": hit.score,
                "openable": hit.openable
            ])
        }
        let tookMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0).rounded())
        return .json([
            "ok": true,
            "query": request.rawQuery,
            "tookMs": tookMs,
            "truncated": outcome.truncated,
            "results": results
        ])
    }

    /// The status stays 500 also when the message may have arrived: the phone shows the text of a 500,
    /// while on a 504 it would try the next route with the same message.
    private static func failedSend(_ res: ChatSendResult, fallback: String, extra: [String: Any] = [:]) -> HTTPResponse {
        var body = extra
        body["ok"] = false
        body["error"] = res.error ?? fallback
        if res.mayHaveArrived { body[IdempotencyLedger<HTTPResponse>.mayHaveArrivedField] = true }
        return .json(body, statusCode: 500, statusText: "Internal Server Error")
    }

    /// 409 with a `code` means the bridge refused before touching the agent.
    private static func answerResponse(_ res: AGYDerive.QuestionAnswerResult, chatId: String) -> HTTPResponse {
        if res.ok {
            return .json(["ok": true, "chatId": chatId])
        }
        let error = res.error ?? "Failed to send answer"
        if let code = res.code {
            return .json(["ok": false, "error": error, "code": code], statusCode: 409, statusText: "Conflict")
        }
        return failedSend(ChatSendResult(ok: false, error: error, mayHaveArrived: res.mayHaveArrived), fallback: error)
    }

    @MainActor
    private func serializeChat(_ chat: ChatActivity, isRecentIdle: Bool, iso: ISO8601DateFormatter, pinnedIds: Set<String> = []) -> [String: Any] {
        let phaseStr: String
        if isRecentIdle {
            phaseStr = "idle"
        } else {
            switch chat.phase {
            case .running:        phaseStr = "running"
            case .waitingForUser: phaseStr = "waitingForUser"
            case .backgroundTask: phaseStr = "backgroundTask"
            case .completed:      phaseStr = "completed"
            }
        }

        let resolvedColor = chat.colorTag ?? AntigravityMonitor.shared.colorTag(for: chat.id) ?? ""
        let resolvedDone = chat.isDone || AntigravityMonitor.shared.isChatDone(for: chat.id)
        let isClaude = chat.isClaudeCode || ClaudeCodeMonitor.isClaudeChatId(chat.id)
        // A crashed agent also waits for the person, and nothing there can be approved.
        let hasQuestion = !isRecentIdle && chat.phase == .waitingForUser && !chat.hasError

        return [
            "id": chat.id,
            "engine": isClaude ? "claude_code" : "antigravity",
            "title": chat.title,
            "projectName": chat.projectName,
            "projectId": chat.projectId,
            "stepCount": chat.stepCount,
            "activeSubagents": chat.activeSubagents,
            "currentAction": chat.currentAction,
            "actionIcon": chat.actionIcon,
            "phase": phaseStr,
            "startedAt": chat.startedAt.map { iso.string(from: $0) } ?? "",
            "lastModifiedAt": iso.string(from: chat.lastModifiedAt),
            "pendingQuestionText": chat.pendingQuestionText ?? "",
            "questionId": hasQuestion ? (chat.pendingQuestionId ?? "") : "",
            "pendingQuestionOptions": hasQuestion ? chat.pendingQuestionOptions : [String](),
            "pendingQuestionSingleChoice": hasQuestion && chat.pendingQuestionSingleChoice,
            "errorText": chat.errorText ?? "",
            "summaryText": chat.summaryText ?? "",
            "actionNeededText": chat.actionNeededText ?? "",
            "isPinned": chat.isPinned || pinnedIds.contains(chat.id),
            "colorTag": resolvedColor,
            "isDone": resolvedDone,
            "isAutomation": chat.isAutomation || (isClaude && ClaudeCodeMonitor.shared.isAutomationChat(chat.id))
        ]
    }

    // MARK: - Image Thumbnail Helper

    private static func makeJPEGThumbnail(from url: URL, maxPixelSize: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    // MARK: - Voice Transcription (Local Whisper CLI with Apple Speech fallback)

    private static func transcribeWithWhisperCLI(url: URL, localeId: String) async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/whisper",
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper",
            "/usr/local/bin/whisper"
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }

        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy_whisper_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        return await Task.detached(priority: .userInitiated) { () -> String? in
            defer { try? FileManager.default.removeItem(at: outDir) }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            var env = ProcessInfo.processInfo.environment
            let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin"
            env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env

            let langCode = localeId.lowercased().hasPrefix("en") ? "en" : "ru"
            if bin.hasSuffix("whisper-cli") {
                // whisper.cpp CLI requires a model file; skip if no standard model is present
                let modelCandidates = [
                    "\(home)/.cache/whisper/ggml-base.bin",
                    "\(home)/.cache/whisper/ggml-small.bin",
                    "/opt/homebrew/share/whisper-cpp/ggml-base.bin"
                ]
                guard let modelPath = modelCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
                    return nil
                }
                proc.arguments = ["-m", modelPath, "-l", langCode, "-nt", "-f", url.path]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else { return nil }
                    let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (text?.isEmpty == false) ? text : nil
                } catch {
                    return nil
                }
            } else {
                // OpenAI whisper Python CLI (e.g. ~/.local/bin/whisper)
                proc.arguments = [
                    url.path,
                    "--model", "base",
                    "--language", langCode,
                    "--output_format", "txt",
                    "--output_dir", outDir.path,
                    "--fp16", "False"
                ]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else { return nil }
                    let stem = url.deletingPathExtension().lastPathComponent
                    let txtURL = outDir.appendingPathComponent("\(stem).txt")
                    let text = try? String(contentsOf: txtURL, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return (text?.isEmpty == false) ? text : nil
                } catch {
                    return nil
                }
            }
        }.value
    }

    private static func transcribeAudioFile(url: URL, localeId: String) async -> (text: String?, error: String?) {
        let enginePref = await MainActor.run { HUDSettings.shared.voiceEngine }
        if enginePref == "parakeet_ultra", ParakeetUltraEngine.isAvailableOnDisk() {
            if let out = try? await ParakeetUltraEngine.shared.transcribeAudioFile(url: url),
               !out.text.isEmpty {
                let corrected = await MainActor.run { VoiceVocabularyManager.shared.apply(to: out.text) }
                _ = DictationHistoryArchiver.shared.archiveAudioFile(
                    sourceURL: url,
                    source: "iphone_watch_remote",
                    engine: "parakeet_ultra",
                    elapsedMs: out.elapsedMs,
                    targetApp: "AntigravityRemote",
                    targetBundleId: "com.solotounicorn.AntigravityRemote",
                    rawTranscript: out.text,
                    correctedTranscript: corrected
                )
                return (corrected, nil)
            }
        }
        let preferWhisper = await MainActor.run { HUDSettings.shared.useWhisperTranscription }
        if preferWhisper {
            let langHint = localeId.lowercased().hasPrefix("ru") ? "ru" : "auto"
            let mlxRes = await LocalVoiceDaemonManager.shared.transcribe(audioURL: url, languageHint: langHint)
            if let text = mlxRes.text, !text.isEmpty {
                let corrected = await MainActor.run { VoiceVocabularyManager.shared.apply(to: text) }
                _ = DictationHistoryArchiver.shared.archiveAudioFile(
                    sourceURL: url,
                    source: "iphone_watch_remote",
                    engine: mlxRes.model,
                    elapsedMs: mlxRes.elapsedMs,
                    targetApp: "AntigravityRemote",
                    targetBundleId: "com.solotounicorn.AntigravityRemote",
                    rawTranscript: text,
                    correctedTranscript: corrected
                )
                return (corrected, nil)
            }
        }
        let fallback = await transcribeAudioFileShared(url: url, localeId: localeId)
        if let raw = fallback.text, !raw.isEmpty {
            let corrected = await MainActor.run { VoiceVocabularyManager.shared.apply(to: raw) }
            _ = DictationHistoryArchiver.shared.archiveAudioFile(
                sourceURL: url,
                source: "iphone_watch_remote",
                engine: "apple_speech",
                elapsedMs: 0,
                targetApp: "AntigravityRemote",
                targetBundleId: "com.solotounicorn.AntigravityRemote",
                rawTranscript: raw,
                correctedTranscript: corrected
            )
            return (corrected, nil)
        }
        return fallback
    }

    static func transcribeAudioFileShared(url: URL, localeId: String) async -> (text: String?, error: String?) {
        let preferWhisper = await MainActor.run { HUDSettings.shared.useWhisperTranscription }
        if preferWhisper, let whisperText = await transcribeWithWhisperCLI(url: url, localeId: localeId) {
            return (whisperText, nil)
        }

        let authStatus = await requestSpeechAuthorizationIfNeeded()
        guard authStatus == .authorized else {
            return (nil, "Allow Speech Recognition for \(ProductName.notchApp) in System Settings")
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
            ?? SFSpeechRecognizer()

        guard let recognizer, recognizer.isAvailable else {
            return (nil, "Speech Recognition is temporarily unavailable on Mac")
        }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.addsPunctuation = true

        return await withCheckedContinuation { continuation in
            var resumed = false
            var task: SFSpeechRecognitionTask?
            task = recognizer.recognitionTask(with: request) { result, error in
                if resumed { return }
                if let result, result.isFinal {
                    resumed = true
                    task?.cancel()
                    continuation.resume(returning: (result.bestTranscription.formattedString, nil))
                } else if let error {
                    resumed = true
                    task?.cancel()
                    continuation.resume(returning: (nil, error.localizedDescription))
                }
            }
        }
    }

    private static func requestSpeechAuthorizationIfNeeded() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    // MARK: - Signed Action Button Shortcut Ticket & Builder

    private static var siteSnapTickets: [String: (data: Data, expiresAt: Date)] = [:]

    @MainActor
    private func issueSiteSnapShortcutTicket(data: Data) -> String {
        let now = Date()
        Self.siteSnapTickets = Self.siteSnapTickets.filter { $0.value.expiresAt > now }
        var randomBytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        let ticket = randomBytes.map { String(format: "%02x", $0) }.joined()
        Self.siteSnapTickets[ticket] = (data, now.addingTimeInterval(60))
        return ticket
    }

    @MainActor
    private func consumeSiteSnapShortcutTicket(_ ticket: String) -> Data? {
        let now = Date()
        Self.siteSnapTickets = Self.siteSnapTickets.filter { $0.value.expiresAt > now }
        guard let entry = Self.siteSnapTickets.removeValue(forKey: ticket), entry.expiresAt > now else {
            return nil
        }
        return entry.data
    }

    private static func resolveDynamicTeamIdentifier() -> String {
        var selfCode: SecCode?
        if SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode {
                var infoRef: CFDictionary?
                if SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
                   let info = infoRef as? [String: Any],
                   let team = (info[kSecCodeInfoTeamIdentifier as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !team.isEmpty {
                    return team
                }
            }
        }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidateConfigs = [
            home.appendingPathComponent(".config/agy/phone.env"),
            URL(fileURLWithPath: Bundle.main.bundlePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("antigravity-watch/LocalSigning.xcconfig")
        ]
        for file in candidateConfigs {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("#"), !line.hasPrefix("//"),
                      (line.contains("DEVELOPMENT_TEAM") || line.contains("TEAM_ID")),
                      let eq = line.firstIndex(of: "=") else { continue }
                let value = line[line.index(after: eq)...]
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
                if value.count == 10, value.allSatisfy({ $0.isLetter || $0.isNumber }) {
                    return value
                }
            }
        }
        return ""
    }

    private static func buildSignedSiteSnapShortcut() async -> (data: Data?, error: String?) {
        let teamId = resolveDynamicTeamIdentifier()
        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let appSupport = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
            try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)

            let cacheName = teamId.isEmpty ? "SnapSiteToAgent_generic.shortcut" : "SnapSiteToAgent_\(teamId).shortcut"
            let signedURL = appSupport.appendingPathComponent(cacheName)
            if let cached = try? Data(contentsOf: signedURL), cached.count > 1024 {
                return (cached, nil)
            }

            let unsignedURL = appSupport.appendingPathComponent("SnapSiteToAgent_unsigned_\(UUID().uuidString).shortcut")
            defer { try? fm.removeItem(at: unsignedURL) }

            let shotUUID = "33333333-3333-4333-8333-333333333301"
            var descriptor: [String: Any] = [
                "AppIntentIdentifier": "MarkUpScreenshotIntent",
                "BundleIdentifier": "com.solotounicorn.AntigravityRemote",
                "Name": ProductName.display
            ]
            if !teamId.isEmpty {
                descriptor["TeamIdentifier"] = teamId
            }

            let workflow: [String: Any] = [
                "WFWorkflowClientVersion": "2605.0.5",
                "WFWorkflowMinimumClientVersion": 900,
                "WFWorkflowMinimumClientVersionString": "900",
                "WFWorkflowIcon": [
                    "WFWorkflowIconStartColor": 4271458815,
                    "WFWorkflowIconGlyphNumber": 59722
                ],
                "WFWorkflowImportQuestions": [],
                "WFWorkflowInputContentItemClasses": ["WFURLContentItem", "WFSafariWebPageContentItem"],
                "WFWorkflowOutputContentItemClasses": [],
                "WFWorkflowTypes": ["ActionExtension", "ReceivesOnScreenContent"],
                "WFWorkflowActions": [
                    [
                        "WFWorkflowActionIdentifier": "is.workflow.actions.takescreenshot",
                        "WFWorkflowActionParameters": [
                            "UUID": shotUUID
                        ]
                    ],
                    [
                        "WFWorkflowActionIdentifier": "com.solotounicorn.AntigravityRemote.MarkUpScreenshotIntent",
                        "WFWorkflowActionParameters": [
                            "AppIntentDescriptor": descriptor,
                            "screenshot": [
                                "Value": [
                                    "OutputName": "Screenshot",
                                    "OutputUUID": shotUUID,
                                    "Type": "ActionOutput"
                                ],
                                "WFSerializationType": "WFTextTokenAttachment"
                            ],
                            "pageURL": [
                                "Value": [
                                    "Type": "ExtensionInput"
                                ],
                                "WFSerializationType": "WFTextTokenAttachment"
                            ],
                            "recordsVoice": true
                        ]
                    ]
                ]
            ]

            guard let plistData = try? PropertyListSerialization.data(fromPropertyList: workflow, format: .binary, options: 0),
                  (try? plistData.write(to: unsignedURL)) != nil else {
                return (nil, "Failed to write Shortcut template")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            proc.arguments = ["sign", "--mode", "anyone", "--input", unsignedURL.path, "--output", signedURL.path]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()

            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0,
                      let signedData = try? Data(contentsOf: signedURL),
                      !signedData.isEmpty else {
                    return (nil, "macOS shortcuts sign exited with status \(proc.terminationStatus)")
                }
                return (signedData, nil)
            } catch {
                return (nil, "Failed to sign Shortcut: \(error.localizedDescription)")
            }
        }.value
    }
}
