import CryptoKit
import Foundation
import Network
import WatchKit
import UserNotifications
import WatchConnectivity
import WidgetKit

@MainActor
final class BridgeClient: NSObject, ObservableObject {
    static let shared = BridgeClient()

    private static let defaultHostKey = "bridgeHostAddress"
    private static let tailscaleAddressKey = "bridgeTailscaleAddressV1"
    private static let remoteURLKey = "bridgeRemoteURL"
    private static let authTokenKey = "bridgeAuthToken"
    private static let rendezvousGistIdKey = "bridgeRendezvousGistIdV1"
    private static let cloudFallbackURLKey = "bridgeCloudFallbackURLV1"
    private static let cloudAuthTokenKey = "bridgeCloudAuthTokenV1"
    private static let cloudFallbackModeKey = "bridgeCloudFallbackModeV1"
    private static let savedPhasesKey = "watchSavedChatPhasesV1"
    private var lastWidgetSnapshotSignature: String = ""
    private var lastSyncedToPhoneSignature: String = ""
    private var suppressPhoneEchoForSignature: String = ""
    private var foregroundPollTick: Int = 0
    private var bgWristDropTask: Task<Void, Never>?
    static let bgRefreshTaskId = "com.solotounicorn.AntigravityWatch.refresh"
    nonisolated static let notificationStackThreadId = "antigravity-agents"
    private static let fallbackDefaultHost = ""

    @Published var hostAddress: String {
        didSet {
            UserDefaults.standard.set(hostAddress, forKey: Self.defaultHostKey)
        }
    }

    @Published var tailscaleAddress: String {
        didSet {
            UserDefaults.standard.set(tailscaleAddress, forKey: Self.tailscaleAddressKey)
        }
    }

    @Published var remoteURL: String {
        didSet {
            UserDefaults.standard.set(remoteURL, forKey: Self.remoteURLKey)
        }
    }

    @Published var authToken: String {
        didSet {
            UserDefaults.standard.set(authToken, forKey: Self.authTokenKey)
        }
    }

    @Published var rendezvousGistId: String {
        didSet {
            UserDefaults.standard.set(rendezvousGistId, forKey: Self.rendezvousGistIdKey)
        }
    }

    @Published var cloudFallbackURL: String {
        didSet {
            UserDefaults.standard.set(cloudFallbackURL, forKey: Self.cloudFallbackURLKey)
        }
    }

    @Published var cloudAuthToken: String {
        didSet {
            UserDefaults.standard.set(cloudAuthToken, forKey: Self.cloudAuthTokenKey)
        }
    }

    @Published var cloudFallbackModeRaw: String {
        didSet {
            UserDefaults.standard.set(cloudFallbackModeRaw, forKey: Self.cloudFallbackModeKey)
        }
    }

    /// `true` when no Mac has ever been stored here, either typed in or mirrored from the iPhone.
    /// Reading it must not write: every credential setter persists to UserDefaults and the widget store.
    var isUnpaired: Bool {
        let stored = [hostAddress, tailscaleAddress, remoteURL, cloudFallbackURL, authToken]
        return stored.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @Published var isUsingInternet = false
    @Published var isUsingCloudFallback = false
    @Published var isConnected = false
    @Published var hostName = "Mac"
    @Published var activeChats: [WatchChatItem] = []
    @Published var recentChats: [WatchChatItem] = []
    @Published var pinnedChats: [WatchChatItem] = []
    @Published var projects: [WatchProjectGroup] = []
    @Published var activeCount = 0
    @Published var waitingCount = 0
    @Published var lastError: String?
    @Published var discoveredMacs: [DiscoveredMac] = []
    @Published var pendingDeepLinkChatId: String?
    @Published var deepLinkNavigationRevision: Int = 0
    @Published private(set) var deepLinkedChatsById: [String: WatchChatItem] = [:]
    var currentlyViewedChatId: String?

    private var pollTask: Task<Void, Never>?
    private var browser: NWBrowser?
    private var previousPhases: [String: String] = [:]
    private var locallySeenCompletedAt: [String: Date] = [:]
    private var hasCompletedFirstPoll = false

    private let lanSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 4.5
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 7.0
        cfg.timeoutIntervalForResource = 15.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private let uploadSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 35.0
        cfg.timeoutIntervalForResource = 90.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private override init() {
        let kc = SharedBridgeStore.loadCredentials()
        let saved = UserDefaults.standard.string(forKey: Self.defaultHostKey) ?? ""
        let resolvedHost = saved.isEmpty ? kc.hostAddress : saved
        let isValidURL = resolvedHost.hasPrefix("http://") || resolvedHost.hasPrefix("https://")
        let colonCount = resolvedHost.filter { $0 == ":" }.count
        if resolvedHost.isEmpty || (!isValidURL && (colonCount > 1 || resolvedHost.contains("%"))) {
            self.hostAddress = Self.fallbackDefaultHost
            UserDefaults.standard.set(Self.fallbackDefaultHost, forKey: Self.defaultHostKey)
        } else {
            self.hostAddress = resolvedHost
        }
        let udTailscale = (UserDefaults.standard.string(forKey: Self.tailscaleAddressKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.tailscaleAddress = udTailscale.isEmpty ? kc.tailscaleAddress : udTailscale
        let udRemote = UserDefaults.standard.string(forKey: Self.remoteURLKey) ?? ""
        self.remoteURL = udRemote.isEmpty ? kc.remoteURL : udRemote
        let savedToken = (UserDefaults.standard.string(forKey: Self.authTokenKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kcToken = kc.authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authToken = !savedToken.isEmpty ? savedToken : kcToken
        let udGist = (UserDefaults.standard.string(forKey: Self.rendezvousGistIdKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.rendezvousGistId = udGist.isEmpty ? kc.rendezvousGistId : udGist
        let udCloud = UserDefaults.standard.string(forKey: Self.cloudFallbackURLKey) ?? ""
        self.cloudFallbackURL = udCloud.isEmpty ? kc.cloudFallbackURL : udCloud
        let udCloudTok = UserDefaults.standard.string(forKey: Self.cloudAuthTokenKey) ?? ""
        self.cloudAuthToken = udCloudTok.isEmpty ? kc.cloudAuthToken : udCloudTok
        self.cloudFallbackModeRaw = UserDefaults.standard.string(forKey: Self.cloudFallbackModeKey) ?? kc.cloudFallbackMode.rawValue
        if let savedPhases = UserDefaults.standard.dictionary(forKey: Self.savedPhasesKey) as? [String: String],
           !savedPhases.isEmpty {
            self.previousPhases = savedPhases
            self.hasCompletedFirstPoll = true
        }

        super.init()
        if let cachedSnap = SharedBridgeStore.loadSnapshot() {
            self.hostName = cachedSnap.hostName
            self.activeCount = cachedSnap.effectiveRunningCount + cachedSnap.effectiveWaitingCount
            self.waitingCount = cachedSnap.effectiveWaitingCount
        }
        configureNotifications()
        activateWatchConnectivity()
        syncCredentialsToWidgetStore()
    }

    private func normalizedBaseURL(from raw: String, defaultHTTPS: Bool = false) -> String {
        SharedBridgeCredentials.normalizedBaseURL(from: raw, defaultHTTPS: defaultHTTPS)
    }

    var lanBaseURLString: String { normalizedBaseURL(from: hostAddress) }
    var tailscaleBaseURLString: String { normalizedBaseURL(from: tailscaleAddress) }
    var remoteBaseURLString: String { normalizedBaseURL(from: remoteURL) }
    var cloudBaseURLString: String { normalizedBaseURL(from: cloudFallbackURL, defaultHTTPS: true) }

    var isCloudFallbackAllowed: Bool {
        cloudFallbackModeRaw != "macOnly" && !cloudBaseURLString.isEmpty
    }

    var baseURLString: String {
        if cloudFallbackModeRaw == "preferCloud", !cloudBaseURLString.isEmpty {
            return cloudBaseURLString
        }
        if isUsingCloudFallback, isCloudFallbackAllowed {
            return cloudBaseURLString
        }
        if !tailscaleBaseURLString.isEmpty && SharedBridgeCredentials.localDeviceHasActiveTailscaleTunnel() {
            return tailscaleBaseURLString
        }
        if isUsingInternet, !remoteBaseURLString.isEmpty {
            return remoteBaseURLString
        }
        if !lanBaseURLString.isEmpty {
            return lanBaseURLString
        }
        if !remoteBaseURLString.isEmpty {
            return remoteBaseURLString
        }
        if !tailscaleBaseURLString.isEmpty {
            return tailscaleBaseURLString
        }
        return isCloudFallbackAllowed ? cloudBaseURLString : ""
    }

    private static func isEncryptedOrLoopbackOrMeshURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "https" { return true }
        let host = url.host?.lowercased() ?? ""
        if host == "127.0.0.1" || host == "localhost" || host == "::1" { return true }
        return SharedBridgeCredentials.isTailscaleMeshEndpoint(url.absoluteString)
    }

    private func makeRequest(url: URL, method: String = "GET", timeout: TimeInterval? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
        if let timeout {
            req.timeoutInterval = timeout
        }
        let cloud = cloudBaseURLString
        let isCloudURL = !cloud.isEmpty && (url.absoluteString == cloud || url.absoluteString.hasPrefix("\(cloud)/") || url.absoluteString.hasPrefix("\(cloud)?"))
        let overrideCloudTok = cloudAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let macTok = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = isCloudURL ? (overrideCloudTok.isEmpty ? macTok : overrideCloudTok) : macTok
        if !tok.isEmpty {
            if Self.isEncryptedOrLoopbackOrMeshURL(url) {
                req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            } else {
                let tsStr = String(Int64(Date().timeIntervalSince1970))
                let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
                let rawPath = url.path.isEmpty ? "/" : url.path
                let canonicalPath = rawPath.removingPercentEncoding ?? rawPath
                let msg = "agy-v1:\(method.uppercased()):\(canonicalPath):\(tsStr):\(nonce)"
                let mac = HMAC<SHA256>.authenticationCode(
                    for: Data(msg.utf8),
                    using: SymmetricKey(data: Data(tok.utf8))
                )
                let sigHex = mac.map { String(format: "%02x", $0) }.joined()
                req.setValue(tsStr, forHTTPHeaderField: "X-Bridge-Ts")
                req.setValue(String(nonce), forHTTPHeaderField: "X-Bridge-Nonce")
                req.setValue(sigHex, forHTTPHeaderField: "X-Bridge-Sig")
            }
        }
        return req
    }

    // MARK: - Polling Lifecycle

    func handleBecomeActive() {
        bgWristDropTask?.cancel()
        bgWristDropTask = nil
        startPolling()
    }

    func handleEnterBackground() {
        scheduleNextBackgroundRefresh()
        bgWristDropTask?.cancel()
        // Keep polling briefly (~12s) after wrist drop when agents are active so quick completions update complication & haptic
        if activeCount > 0 || waitingCount > 0 {
            bgWristDropTask = Task { [weak self] in
                for _ in 0..<4 {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if Task.isCancelled { break }
                    await self?.refreshStatus(lite: true)
                }
                await MainActor.run {
                    self?.stopPolling()
                    self?.scheduleNextBackgroundRefresh()
                }
            }
        } else {
            stopPolling()
        }
    }

    func startPolling() {
        startBonjourDiscovery()
        guard pollTask == nil else { return }

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let useLite = (self.foregroundPollTick % 5 != 0) && !self.projects.isEmpty
                self.foregroundPollTick &+= 1
                await self.refreshStatus(lite: useLite)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func stopPolling() {
        bgWristDropTask?.cancel()
        bgWristDropTask = nil
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Bonjour Discovery

    func startBonjourDiscovery() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_antigravity-hud._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self else { return }
                var found: [DiscoveredMac] = []
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint {
                        let cleanHost = name
                            .replacingOccurrences(of: " ", with: "-")
                            .replacingOccurrences(of: "’", with: "")
                            .replacingOccurrences(of: "'", with: "")
                        let candidate = "\(cleanHost).local:17389"
                        found.append(DiscoveredMac(id: name, name: name, endpoint: candidate))
                    }
                }
                self.discoveredMacs = found
                if !self.isConnected, let first = found.first {
                    self.resolveAndSwitchIfReachable(result: results.first, fallbackHost: first.endpoint)
                }
            }
        }

        browser.start(queue: DispatchQueue(label: "com.solotounicorn.AntigravityWatch.Bonjour"))
        self.browser = browser
    }

    private func resolveAndSwitchIfReachable(result: NWBrowser.Result?, fallbackHost: String) {
        guard let result else { return }
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let conn = NWConnection(to: result.endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remote = conn.currentPath?.remoteEndpoint,
                   case .hostPort(let host, let port) = remote,
                   case .ipv4(let ipv4) = host {
                    let addr = "\(ipv4):\(port.rawValue)"
                    Task { @MainActor in
                        guard let self, !self.isConnected else { return }
                        if let testURL = URL(string: "http://\(addr)/api/ping"),
                           let (_, resp) = try? await self.lanSession.data(for: self.makeRequest(url: testURL)),
                           (resp as? HTTPURLResponse)?.statusCode == 200 {
                            self.hostAddress = addr
                            self.isUsingInternet = false
                            await self.refreshStatus()
                        }
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .utility))
    }

    // MARK: - API Calls (Smart LAN + Internet Failover)

    func refreshStatus(lite: Bool = false) async {
        var candidates: [(isInternet: Bool, isCloud: Bool, base: String, fastLAN: Bool)] = []
        let mesh = tailscaleBaseURLString
        let lan = lanBaseURLString
        let remote = remoteBaseURLString
        let cloud = cloudBaseURLString

        if cloudFallbackModeRaw == "preferCloud", !cloud.isEmpty {
            candidates.append((true, true, cloud, false))
        } else {
            let hasLocalMesh = SharedBridgeCredentials.localDeviceHasActiveTailscaleTunnel()
            if !mesh.isEmpty && hasLocalMesh {
                candidates.append((false, false, mesh, true))
            }
            if isUsingInternet {
                if !remote.isEmpty && remote != cloud && !candidates.contains(where: { $0.base == remote }) {
                    candidates.append((true, false, remote, false))
                }
                if !lan.isEmpty && lan != remote && !candidates.contains(where: { $0.base == lan }) {
                    candidates.append((false, false, lan, true))
                }
            } else {
                if !lan.isEmpty && !candidates.contains(where: { $0.base == lan }) {
                    candidates.append((false, false, lan, !remote.isEmpty || isCloudFallbackAllowed))
                }
                if !remote.isEmpty && remote != lan && remote != cloud && !candidates.contains(where: { $0.base == remote }) {
                    candidates.append((true, false, remote, false))
                }
            }
            if !mesh.isEmpty && !candidates.contains(where: { $0.base == mesh }) {
                candidates.append((false, false, mesh, true))
            }
            if isCloudFallbackAllowed && !cloud.isEmpty {
                candidates.append((true, true, cloud, false))
            }
        }

        if candidates.isEmpty, authToken.trimmingCharacters(in: .whitespacesAndNewlines).count >= 16 {
            if let beacon = await SharedRendezvousResolver.shared.resolveLatestEndpoint(
                authToken: authToken,
                gistId: rendezvousGistId,
                force: false
            ) {
                if let meshFromBeacon = beacon.mesh {
                    let cleanMesh = normalizedBaseURL(from: meshFromBeacon)
                    if !cleanMesh.isEmpty { self.tailscaleAddress = cleanMesh }
                }
                if !beacon.isCloudBeacon {
                    let cleanRemote = normalizedBaseURL(from: beacon.url, defaultHTTPS: true)
                    if !cleanRemote.isEmpty { self.remoteURL = cleanRemote }
                }
                if let cloudFromBeacon = beacon.cloud {
                    let cleanCloud = normalizedBaseURL(from: cloudFromBeacon, defaultHTTPS: true)
                    if !cleanCloud.isEmpty { self.cloudFallbackURL = cleanCloud }
                }
                syncCredentialsToWidgetStore()
                if !tailscaleBaseURLString.isEmpty {
                    candidates.append((false, false, tailscaleBaseURLString, true))
                }
                if !remoteBaseURLString.isEmpty {
                    candidates.append((true, false, remoteBaseURLString, false))
                }
                if isCloudFallbackAllowed && !cloudBaseURLString.isEmpty {
                    candidates.append((true, true, cloudBaseURLString, false))
                }
            }
        }

        guard !candidates.isEmpty else {
            isConnected = false
            isUsingCloudFallback = false
            lastError = "No Mac paired yet"
            return
        }

        var lastErr = "Cannot reach Mac"
        let statusPath = lite ? "/api/status?lite=1" : "/api/status"

        for candidate in candidates {
            guard let url = URL(string: "\(candidate.base)\(statusPath)") else {
                lastErr = "Invalid address"
                continue
            }
            let activeSession = candidate.fastLAN ? lanSession : session
            do {
                let (data, response) = try await activeSession.data(for: makeRequest(url: url))
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 401 {
                    lastErr = "Scan a new QR on iPhone"
                    continue
                }
                guard http.statusCode == 200 else {
                    lastErr = "Server error"
                    continue
                }

                let decoded = try JSONDecoder().decode(WatchStatusResponse.self, from: data)
                let resolvedCloud = candidate.isCloud || decoded.reportsCloudRuntime
                let now = Date()
                let liveActiveIds = Set(decoded.chats.filter(\.isLiveActive).map(\.id))
                locallySeenCompletedAt = locallySeenCompletedAt.filter { id, ts in
                    !liveActiveIds.contains(id) && now.timeIntervalSince(ts) < 30.0
                }
                if let viewedId = currentlyViewedChatId,
                   decoded.chats.contains(where: { $0.id == viewedId && $0.isCompleted }) {
                    locallySeenCompletedAt[viewedId] = now
                }
                let suppressedIds = Set(locallySeenCompletedAt.keys)
                let serverColors: [String: String]? = decoded.chatColors.map { rawMap in
                    var cleaned: [String: String] = [:]
                    for (cid, raw) in rawMap {
                        if let valid = ChatColorTag.from(raw)?.rawValue {
                            cleaned[cid] = valid
                        }
                    }
                    return cleaned
                }
                func normalizeWatchItem(_ item: WatchChatItem) -> WatchChatItem {
                    var next = (item.isCompleted && suppressedIds.contains(item.id))
                        ? Self.makeIdleCopy(of: item)
                        : item
                    if let serverColors {
                        let target = serverColors[next.id]
                        if next.resolvedColorTag?.rawValue != target {
                            next = next.withColorTag(target)
                        }
                    }
                    return next
                }
                var demoted: [WatchChatItem] = []
                let sanitizedActive = decoded.chats.compactMap { item -> WatchChatItem? in
                    if item.isCompleted && suppressedIds.contains(item.id) {
                        demoted.append(normalizeWatchItem(item))
                        return nil
                    }
                    return normalizeWatchItem(item)
                }
                var sanitizedRecent = decoded.recentChats.map { normalizeWatchItem($0) }
                let recentIds = Set(sanitizedRecent.map(\.id))
                for d in demoted where !recentIds.contains(d.id) {
                    sanitizedRecent.insert(d, at: 0)
                }
                if lite && self.recentChats.count > sanitizedRecent.count {
                    let headIds = Set(sanitizedRecent.map(\.id))
                    for oldItem in self.recentChats where !headIds.contains(oldItem.id) {
                        sanitizedRecent.append(oldItem)
                        if sanitizedRecent.count >= 20 { break }
                    }
                }

                self.isConnected = true
                self.isUsingCloudFallback = resolvedCloud
                self.isUsingInternet = candidate.isInternet
                self.lastError = nil
                self.hostName = decoded.hostName
                if !resolvedCloud {
                    if let rawMesh = decoded.tailscaleURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawMesh.isEmpty {
                        let cleanMesh = normalizedBaseURL(from: rawMesh)
                        if !cleanMesh.isEmpty && self.tailscaleAddress != cleanMesh {
                            self.tailscaleAddress = cleanMesh
                        }
                    }
                    if let rawTunnel = decoded.tunnelURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                       rawTunnel.hasPrefix("https://") {
                        var cleanTunnel = rawTunnel
                        while cleanTunnel.hasSuffix("/") { cleanTunnel.removeLast() }
                        if !cleanTunnel.isEmpty && cleanTunnel != cloud && self.remoteURL != cleanTunnel {
                            self.remoteURL = cleanTunnel
                        }
                    }
                    if let advertisedCloud = decoded.cloudFallbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !advertisedCloud.isEmpty {
                        let cleanCloud = normalizedBaseURL(from: advertisedCloud, defaultHTTPS: true)
                        if !cleanCloud.isEmpty && self.cloudBaseURLString != cleanCloud {
                            self.cloudFallbackURL = cleanCloud
                        }
                    }
                }
                self.activeChats = sanitizedActive
                self.recentChats = sanitizedRecent
                if let decodedPinned = decoded.pinnedChats {
                    self.pinnedChats = decodedPinned.map { normalizeWatchItem($0) }
                }
                if let decodedProjects = decoded.projects {
                    self.projects = decodedProjects.map { group in
                        let nextChats = group.chats.map { normalizeWatchItem($0) }
                        return group.replacingChats(
                            nextChats,
                            activeCount: nextChats.filter(\.isLiveActive).count,
                            totalCount: group.totalCount
                        )
                    }
                }
                self.activeCount = sanitizedActive.filter(\.isLiveActive).count
                self.waitingCount = sanitizedActive.filter(\.isWaiting).count
                self.syncSnapshotToWidgetStore(
                    hostName: decoded.hostName,
                    isConnected: true,
                    isCloudFallback: resolvedCloud,
                    activeChats: sanitizedActive,
                    recentChats: sanitizedRecent,
                    notifyPhoneIfChanged: true
                )

                // Haptic + Watch notification when a running agent finishes or asks a question
                if hasCompletedFirstPoll {
                    for chat in sanitizedActive {
                        let prev = previousPhases[chat.id]
                        if prev != chat.phase {
                            if chat.phase == "waitingForUser" {
                                WKInterfaceDevice.current().play(.notification)
                                postWatchNotification(chat: chat, isWaiting: true)
                            } else if chat.phase == "completed" && (prev == "running" || prev == "waitingForUser") && chat.id != currentlyViewedChatId {
                                WKInterfaceDevice.current().play(.success)
                                postWatchNotification(chat: chat, isWaiting: false)
                            }
                        }
                    }
                    let activeIds = Set(sanitizedActive.map(\.id))
                    for (prevId, prevPhase) in previousPhases where (prevPhase == "running" || prevPhase == "waitingForUser") && !activeIds.contains(prevId) && prevId != currentlyViewedChatId {
                        if let doneChat = sanitizedRecent.first(where: { $0.id == prevId }) {
                            WKInterfaceDevice.current().play(.success)
                            postWatchNotification(chat: doneChat, isWaiting: false)
                        }
                    }
                }

                var nextPhases: [String: String] = [:]
                for chat in sanitizedActive {
                    nextPhases[chat.id] = chat.phase
                }
                previousPhases = nextPhases
                UserDefaults.standard.set(nextPhases, forKey: Self.savedPhasesKey)
                hasCompletedFirstPoll = true
                return
            } catch {
                lastErr = "Cannot reach Mac"
            }
        }

        self.isConnected = false
        self.lastError = lastErr
    }

    private static func makeIdleCopy(of chat: WatchChatItem) -> WatchChatItem {
        WatchChatItem(
            id: chat.id,
            title: chat.title,
            projectName: chat.projectName,
            projectId: chat.projectId,
            stepCount: chat.stepCount,
            activeSubagents: 0,
            currentAction: "Idle",
            actionIcon: "bubble.left",
            phase: "idle",
            startedAt: chat.startedAt,
            lastModifiedAt: chat.lastModifiedAt,
            pendingQuestionText: nil,
            summaryText: chat.summaryText ?? chat.displaySummary,
            actionNeededText: chat.actionNeededText,
            isPinned: chat.isPinned,
            colorTag: chat.colorTag,
            isDone: chat.isDone
        )
    }

    func markCompletedAsSeenLocally(chatId: String) {
        guard !chatId.isEmpty else { return }
        locallySeenCompletedAt[chatId] = Date()
        if let idx = activeChats.firstIndex(where: { $0.id == chatId && $0.isCompleted }) {
            let removed = activeChats.remove(at: idx)
            let idle = Self.makeIdleCopy(of: removed)
            if !recentChats.contains(where: { $0.id == chatId }) {
                recentChats.insert(idle, at: 0)
            }
        }
        pinnedChats = pinnedChats.map { ($0.id == chatId && $0.isCompleted) ? Self.makeIdleCopy(of: $0) : $0 }
        projects = projects.map { group in
            let nextChats = group.chats.map { ($0.id == chatId && $0.isCompleted) ? Self.makeIdleCopy(of: $0) : $0 }
            return group.replacingChats(
                nextChats,
                activeCount: nextChats.filter(\.isLiveActive).count,
                totalCount: group.totalCount
            )
        }
        previousPhases.removeValue(forKey: chatId)
        activeCount = activeChats.filter(\.isLiveActive).count
        waitingCount = activeChats.filter(\.isWaiting).count
        syncSnapshotToWidgetStore(
            hostName: hostName,
            isConnected: isConnected,
            isCloudFallback: isUsingCloudFallback,
            activeChats: activeChats,
            recentChats: recentChats,
            notifyPhoneIfChanged: true
        )

        if let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/read") {
            let req = makeRequest(url: url, method: "POST")
            let activeSession = session
            Task.detached(priority: .utility) {
                _ = try? await activeSession.data(for: req)
            }
        }
    }

    func fetchMessages(chatId: String, limit: Int = 8) async -> [WatchMessage] {
        (await fetchChatStream(chatId: chatId, limit: limit))?.messages ?? []
    }

    func fetchChatStream(chatId: String, limit: Int = 8) async -> MessagesResponse? {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/messages?limit=\(limit)") else {
            return nil
        }
        do {
            let (data, response) = try await session.data(for: makeRequest(url: url))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            let decoded = try JSONDecoder().decode(MessagesResponse.self, from: data)
            if let serverChat = decoded.chat, deepLinkedChatsById[chatId] != serverChat {
                deepLinkedChatsById[chatId] = serverChat
            }
            return decoded
        } catch {
            return nil
        }
    }

    private func performWatchWriteWithFailover(
        pathAndQuery: String,
        contentType: String,
        body: Data?,
        timeout: TimeInterval = 15.0,
        isUpload: Bool = false
    ) async -> (data: Data, http: HTTPURLResponse, usedCloud: Bool)? {
        let cloud = cloudBaseURLString
        if (cloudFallbackModeRaw == "preferCloud" || isUsingCloudFallback),
           isCloudFallbackAllowed, !cloud.isEmpty,
           let cloudURL = URL(string: "\(cloud)\(pathAndQuery)") {
            var req = makeRequest(url: cloudURL, method: "POST", timeout: timeout)
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let targetSess = isUpload ? uploadSession : session
            if let (data, resp) = try? await targetSess.data(for: req),
               let http = resp as? HTTPURLResponse {
                return (data, http, true)
            }
            return nil
        }

        var macBases: [String] = []
        let primary = baseURLString
        if !primary.isEmpty && primary != cloud { macBases.append(primary) }
        let remote = remoteBaseURLString
        if !remote.isEmpty && remote != cloud && !macBases.contains(remote) { macBases.append(remote) }
        let lan = lanBaseURLString
        if !lan.isEmpty && !macBases.contains(lan) { macBases.append(lan) }

        let hasOtherFallback = (macBases.count > 1 || isCloudFallbackAllowed)
        for macBase in macBases {
            guard let url = URL(string: "\(macBase)\(pathAndQuery)") else { continue }
            let isLAN = (macBase == lan && macBase != remote)
            let perAttemptTimeout: TimeInterval = isUpload
                ? ((isLAN && hasOtherFallback && macBase != primary) ? min(timeout, 6.0) : (isLAN ? min(timeout, 22.0) : timeout))
                : (isLAN ? min(timeout, 3.0) : (isCloudFallbackAllowed ? min(timeout, 6.0) : timeout))
            var req = makeRequest(url: url, method: "POST", timeout: perAttemptTimeout)
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let activeSess = isUpload
                ? uploadSession
                : ((isLAN && hasOtherFallback) ? lanSession : session)
            if let (data, resp) = try? await activeSess.data(for: req),
               let http = resp as? HTTPURLResponse {
                if http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504 || http.statusCode == 530 {
                    continue
                }
                return (data, http, false)
            }
        }

        if isCloudFallbackAllowed, !cloud.isEmpty,
           let cloudURL = URL(string: "\(cloud)\(pathAndQuery)") {
            var req = makeRequest(url: cloudURL, method: "POST", timeout: timeout)
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let targetSess = isUpload ? uploadSession : session
            if let (data, resp) = try? await targetSess.data(for: req),
               let http = resp as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    self.isUsingCloudFallback = true
                    self.isUsingInternet = true
                    self.isConnected = true
                }
                return (data, http, true)
            }
        }
        return nil
    }

    func sendMessage(chatId: String, projectId: String, text: String, forceSend: Bool? = nil) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty message") }

        var payload: [String: Any] = [
            "text": trimmed,
            "projectId": projectId
        ]
        if let forceSend {
            payload["forceSend"] = forceSend
        }
        let bodyData = try? JSONSerialization.data(withJSONObject: payload)

        guard let res = await performWatchWriteWithFailover(
            pathAndQuery: "/api/chat/\(chatId)/send",
            contentType: "application/json; charset=utf-8",
            body: bodyData,
            timeout: 15.0
        ) else {
            WKInterfaceDevice.current().play(.failure)
            return (false, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        if res.http.statusCode == 200, decoded?.ok == true {
            WKInterfaceDevice.current().play(.success)
            await refreshStatus()
            return (true, nil)
        } else {
            WKInterfaceDevice.current().play(.failure)
            return (false, decoded?.error ?? "Failed to send")
        }
    }

    func sendQueuedMessageNow(chatId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty message") }
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/send-queued") else {
            return (false, "Invalid URL")
        }

        var req = makeRequest(url: url, method: "POST", timeout: 10.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "projectId": projectId,
            "text": trimmed
        ])

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                WKInterfaceDevice.current().play(.success)
                await refreshStatus()
                return (true, nil)
            } else {
                WKInterfaceDevice.current().play(.failure)
                return (false, decoded?.error ?? "Failed to force-send")
            }
        } catch {
            WKInterfaceDevice.current().play(.failure)
            return (false, "Cannot reach Mac")
        }
    }

    /// Sends one answer, once, naming the question it belongs to. `shownOnCloud` says which computer
    /// showed the question, for answers that start from a notification instead of an open chat.
    func answerQuestion(
        chatId: String,
        projectId: String,
        answers: [QuestionAnswerPayload],
        action: String = "submit",
        questionId: String?,
        shownOnCloud: Bool? = nil
    ) async -> QuestionApproval.Outcome {
        let outcome = await deliverAnswer(
            chatId: chatId,
            projectId: projectId,
            answers: answers,
            action: action,
            questionId: questionId,
            shownOnCloud: shownOnCloud
        )
        WKInterfaceDevice.current().play(outcome.isAccepted ? .success : .failure)
        if outcome != .unreachable {
            await refreshStatus()
        }
        return outcome
    }

    private func deliverAnswer(
        chatId: String,
        projectId: String,
        answers: [QuestionAnswerPayload],
        action: String,
        questionId: String?,
        shownOnCloud: Bool?
    ) async -> QuestionApproval.Outcome {
        // The chat on screen came from this runtime, so the answer may only go back to it.
        let toCloud = cloudFallbackModeRaw == "preferCloud" || isUsingCloudFallback
        if let shownOnCloud, shownOnCloud != toCloud { return .otherRuntime }
        guard let base = await reachableBaseForAnswer(toCloud: toCloud),
              let url = URL(string: "\(base)/api/chat/\(chatId)/answer") else {
            return .unreachable
        }

        let answersArray: [[String: Any]] = answers.map { item in
            [
                "optionIndices": item.optionIndices,
                "writeIn": item.writeIn,
                "skip": item.skip
            ]
        }
        var payload: [String: Any] = [
            "projectId": projectId,
            "action": action,
            "answers": answersArray
        ]
        if let questionId = QuestionApproval.cleanId(questionId) {
            payload["questionId"] = questionId
        }

        var req = makeRequest(url: url, method: "POST", timeout: 12.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            return QuestionApproval.outcome(
                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                ok: decoded?.ok == true,
                code: decoded?.code,
                error: decoded?.error
            )
        } catch {
            return QuestionApproval.outcome(forTransportError: error)
        }
    }

    /// A read that is safe to repeat finds the address that works right now. The answer itself must not
    /// be retried on a second address, the first one may already have delivered it.
    private func reachableBaseForAnswer(toCloud: Bool) async -> String? {
        let cloud = cloudBaseURLString
        var bases: [String] = []
        for base in toCloud ? [cloud] : [baseURLString, remoteBaseURLString, lanBaseURLString] {
            if !base.isEmpty, !bases.contains(base), toCloud || base != cloud { bases.append(base) }
        }
        for base in bases {
            guard let url = URL(string: "\(base)/api/ping") else { continue }
            let req = makeRequest(url: url, timeout: 5.0)
            if let (_, response) = try? await session.data(for: req),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                return base
            }
        }
        return nil
    }

    func openOnMac(chatId: String, projectId: String) async {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/open") else { return }
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["projectId": projectId])
        _ = try? await session.data(for: req)
        WKInterfaceDevice.current().play(.click)
    }

    func stopChat(chatId: String, projectId: String) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/stop") else {
            return (false, "Invalid URL")
        }
        var req = makeRequest(url: url, method: "POST", timeout: 10.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["projectId": projectId])

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                WKInterfaceDevice.current().play(.stop)
                await refreshStatus()
                return (true, nil)
            } else {
                WKInterfaceDevice.current().play(.failure)
                return (false, decoded?.error ?? "Failed to stop")
            }
        } catch {
            WKInterfaceDevice.current().play(.failure)
            return (false, "Cannot reach Mac")
        }
    }

    func retryChat(chatId: String, projectId: String) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/retry") else {
            return (false, "Invalid URL")
        }
        var req = makeRequest(url: url, method: "POST", timeout: 12.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["projectId": projectId])

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                WKInterfaceDevice.current().play(.click)
                await refreshStatus()
                return (true, nil)
            } else {
                WKInterfaceDevice.current().play(.failure)
                return (false, decoded?.error ?? "Failed to retry")
            }
        } catch {
            WKInterfaceDevice.current().play(.failure)
            return (false, "Cannot reach Mac")
        }
    }

    func sendVoice(chatId: String, projectId: String, audioData: Data, lang: String = "en-US") async -> (ok: Bool, text: String?, error: String?) {
        var comps = URLComponents()
        comps.path = "/api/chat/\(chatId)/voice"
        comps.queryItems = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "lang", value: lang)
        ]
        guard let pathAndQuery = comps.string else {
            return (false, nil, "Invalid URL")
        }

        guard let res = await performWatchWriteWithFailover(
            pathAndQuery: pathAndQuery,
            contentType: "audio/mp4",
            body: audioData,
            timeout: 30.0,
            isUpload: true
        ) else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        if res.http.statusCode == 200, decoded?.ok == true {
            WKInterfaceDevice.current().play(.success)
            await refreshStatus()
            return (true, decoded?.text, nil)
        } else {
            WKInterfaceDevice.current().play(.failure)
            return (false, decoded?.text, decoded?.error ?? "Transcription error")
        }
    }

    func createChat(projectId: String, text: String, engine: AgentEngine? = nil) async -> (ok: Bool, chatId: String?, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, nil, "Empty message") }
        var payload: [String: Any] = [
            "text": trimmed,
            "projectId": projectId
        ]
        if let engine {
            payload["engine"] = engine.rawValue
        }
        let bodyData = try? JSONSerialization.data(withJSONObject: payload)

        guard let res = await performWatchWriteWithFailover(
            pathAndQuery: "/api/chat/new",
            contentType: "application/json; charset=utf-8",
            body: bodyData,
            timeout: 16.0
        ) else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        if res.http.statusCode == 200, decoded?.ok == true {
            WKInterfaceDevice.current().play(.success)
            await refreshStatus()
            let cid = (decoded?.chatId?.isEmpty == false) ? decoded?.chatId : nil
            return (true, cid, nil)
        } else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, decoded?.error ?? "Failed to create chat")
        }
    }

    func createChatWithVoice(projectId: String, audioData: Data, lang: String = "en-US", engine: AgentEngine? = nil) async -> (ok: Bool, chatId: String?, text: String?, error: String?) {
        var comps = URLComponents()
        comps.path = "/api/chat/new/voice"
        var qItems: [URLQueryItem] = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "lang", value: lang)
        ]
        if let engine {
            qItems.append(URLQueryItem(name: "engine", value: engine.rawValue))
        }
        comps.queryItems = qItems
        guard let pathAndQuery = comps.string else {
            return (false, nil, nil, "Invalid URL")
        }

        guard let res = await performWatchWriteWithFailover(
            pathAndQuery: pathAndQuery,
            contentType: "audio/mp4",
            body: audioData,
            timeout: 35.0,
            isUpload: true
        ) else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        if res.http.statusCode == 200, decoded?.ok == true {
            WKInterfaceDevice.current().play(.success)
            await refreshStatus()
            let cid = (decoded?.chatId?.isEmpty == false) ? decoded?.chatId : nil
            return (true, cid, decoded?.text, nil)
        } else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, decoded?.text, decoded?.error ?? "Failed to create chat")
        }
    }

    func handoffChat(chatId: String, projectId: String, targetEngine: AgentEngine) async -> (ok: Bool, chatId: String?, error: String?) {
        let encoded = chatId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatId
        let bodyData = try? JSONSerialization.data(withJSONObject: [
            "projectId": projectId,
            "targetEngine": targetEngine.rawValue
        ])
        guard let res = await performWatchWriteWithFailover(
            pathAndQuery: "/api/chat/\(encoded)/handoff",
            contentType: "application/json",
            body: bodyData,
            timeout: 22.0
        ) else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        if res.http.statusCode == 200, decoded?.ok == true {
            WKInterfaceDevice.current().play(.success)
            await refreshStatus()
            let newCid = (decoded?.chatId?.isEmpty == false) ? decoded?.chatId : nil
            return (true, newCid, nil)
        } else {
            WKInterfaceDevice.current().play(.failure)
            return (false, nil, decoded?.error ?? "Failed to hand off chat")
        }
    }

    func routeToChat(chatId: String) {
        let clean = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        pendingDeepLinkChatId = clean
        deepLinkNavigationRevision &+= 1
    }

    // MARK: - Watch Notifications & Background Refresh

    private func configureNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let approveAction = UNNotificationAction(
            identifier: "APPROVE_ACTION",
            title: "Approve / Yes",
            options: []
        )
        let skipAction = UNNotificationAction(
            identifier: "SKIP_ACTION",
            title: "Skip",
            options: []
        )
        let replyAction = UNTextInputNotificationAction(
            identifier: "REPLY_ACTION",
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply to agent..."
        )
        let openAction = UNNotificationAction(
            identifier: "OPEN_ACTION",
            title: "Open",
            options: [.foreground]
        )

        let waitingCategory = UNNotificationCategory(
            identifier: QuestionApproval.approvableCategory,
            actions: [approveAction, replyAction, skipAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let choiceCategory = UNNotificationCategory(
            identifier: QuestionApproval.choiceCategory,
            actions: [replyAction, skipAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let replyOnlyCategory = UNNotificationCategory(
            identifier: QuestionApproval.replyOnlyCategory,
            actions: [replyAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let completedCategory = UNNotificationCategory(
            identifier: "AGENT_COMPLETED",
            actions: [replyAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([waitingCategory, choiceCategory, replyOnlyCategory, completedCategory])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postWatchNotification(chat: WatchChatItem, isWaiting: Bool) {
        let content = UNMutableNotificationContent()
        if isWaiting {
            content.title = "🟠 Waiting for reply · \(chat.projectName)"
            content.subtitle = chat.title
            let qText = (chat.pendingQuestionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            content.body = qText.isEmpty ? "Agent is waiting for your input" : qText
            content.categoryIdentifier = chat.shownQuestion.notificationCategory
        } else {
            content.title = "✅ Done · \(chat.projectName)"
            content.subtitle = chat.title
            content.body = "Agent finished the task"
            content.categoryIdentifier = "AGENT_COMPLETED"
        }
        content.sound = .default
        content.threadIdentifier = Self.notificationStackThreadId
        content.targetContentIdentifier = chat.id
        content.userInfo = [
            "chatId": chat.id,
            "projectId": chat.projectId,
            "projectName": chat.projectName,
            "title": chat.title,
            "phase": isWaiting ? "waitingForUser" : "idle",
            "errorText": chat.errorText ?? "",
            "type": isWaiting ? "waiting" : "completed"
        ]
        if isWaiting {
            content.userInfo.merge(chat.shownQuestion.userInfo) { _, new in new }
            content.userInfo["shownOnCloud"] = isUsingCloudFallback
        }

        let center = UNUserNotificationCenter.current()
        let oppositeReqId = "agy-watch-\(isWaiting ? "done" : "wait")-\(chat.id)"
        center.removeDeliveredNotifications(withIdentifiers: [oppositeReqId])
        center.removePendingNotificationRequests(withIdentifiers: [oppositeReqId])

        let reqId = "agy-watch-\(isWaiting ? "wait" : "done")-\(chat.id)"
        let request = UNNotificationRequest(identifier: reqId, content: content, trigger: nil)
        center.add(request)
    }

    func resolveChat(byId chatId: String) -> WatchChatItem? {
        activeChats.first(where: { $0.id == chatId })
            ?? pinnedChats.first(where: { $0.id == chatId })
            ?? recentChats.first(where: { $0.id == chatId })
            ?? projects.flatMap(\.chats).first(where: { $0.id == chatId })
            ?? deepLinkedChatsById[chatId]
    }

    func fallbackChatStub(for chatId: String) -> WatchChatItem {
        resolveChat(byId: chatId) ?? WatchChatItem(
            id: chatId,
            title: "Chat",
            projectName: "Antigravity",
            projectId: "",
            stepCount: 0,
            activeSubagents: 0,
            currentAction: "",
            actionIcon: "bubble.left",
            phase: "idle",
            startedAt: "",
            lastModifiedAt: "",
            pendingQuestionText: nil
        )
    }

    func routeToChat(chatId: String, hint: WatchChatItem? = nil) {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }
        if let hint {
            deepLinkedChatsById[cleanId] = hint
        }
        pendingDeepLinkChatId = cleanId
        deepLinkNavigationRevision &+= 1
    }

    func scheduleNextBackgroundRefresh() {
        let interval: TimeInterval = (activeCount > 0 || waitingCount > 0) ? 90 : (4 * 60)
        let targetDate = Date(timeIntervalSinceNow: interval)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: targetDate, userInfo: nil) { _ in }
    }

    // MARK: - WatchConnectivity (Receive QR config & Live Widget Snapshots from iPhone)

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        wc.delegate = self
        wc.activate()
    }

    private func applyContextFromPhone(_ ctx: [String: Any]) {
        var credsChanged = false
        if let lan = ctx["hostAddress"] as? String, !lan.isEmpty, self.hostAddress != lan {
            self.hostAddress = lan
            credsChanged = true
        }
        if let mesh = ctx["tailscaleAddress"] as? String, !mesh.isEmpty, self.tailscaleAddress != mesh {
            self.tailscaleAddress = mesh
            credsChanged = true
        }
        if let remote = ctx["remoteURL"] as? String, !remote.isEmpty, self.remoteURL != remote {
            self.remoteURL = remote
            credsChanged = true
        }
        if let token = ctx["authToken"] as? String, !token.isEmpty, self.authToken != token {
            self.authToken = token
            credsChanged = true
        }
        if let gist = ctx["rendezvousGistId"] as? String, !gist.isEmpty, self.rendezvousGistId != gist {
            self.rendezvousGistId = gist
            credsChanged = true
        }
        if let cloudURL = ctx["cloudFallbackURL"] as? String, !cloudURL.isEmpty, self.cloudFallbackURL != cloudURL {
            self.cloudFallbackURL = cloudURL
            credsChanged = true
        }
        if let cloudTok = ctx["cloudAuthToken"] as? String, self.cloudAuthToken != cloudTok {
            self.cloudAuthToken = cloudTok
            credsChanged = true
        }
        if let mode = ctx["cloudFallbackMode"] as? String, !mode.isEmpty, self.cloudFallbackModeRaw != mode {
            self.cloudFallbackModeRaw = mode
            credsChanged = true
        }
        if credsChanged {
            syncCredentialsToWidgetStore()
        }

        if let snapshotJSON = ctx["widgetSnapshotJSON"] as? String {
            applyPhoneWidgetSnapshotJSON(snapshotJSON)
        } else if credsChanged {
            Task { await self.refreshStatus(lite: true) }
        }
    }

    private func applyPhoneWidgetSnapshotJSON(_ jsonString: String) {
        guard let parsed = SharedBridgeStore.decodeWatchSyncJSONString(jsonString),
              parsed.source == "iphone" else {
            return
        }
        let existing = SharedBridgeStore.loadSnapshot()
        let isFresher = existing.map { parsed.snapshot.updatedAt >= $0.updatedAt.addingTimeInterval(-1.0) } ?? true
        guard isFresher else { return }

        var merged = parsed.snapshot
        if merged.projects.isEmpty, let prevProjs = existing?.projects, !prevProjs.isEmpty {
            merged.projects = prevProjs
        }
        if merged.modelQuotas.isEmpty, let prevQuotas = existing?.modelQuotas, !prevQuotas.isEmpty {
            merged.modelQuotas = prevQuotas
        }
        if merged.accountTier == nil {
            merged.accountTier = existing?.accountTier
        }

        let countsSig = SharedBridgeStore.statusCountsSignature(for: merged)
        self.suppressPhoneEchoForSignature = countsSig
        self.lastSyncedToPhoneSignature = countsSig

        SharedBridgeStore.saveSnapshot(merged)
        self.hostName = merged.hostName
        self.isConnected = merged.isConnected
        self.isUsingCloudFallback = merged.isCloudFallback
        self.activeCount = merged.effectiveRunningCount + merged.effectiveWaitingCount
        self.waitingCount = merged.effectiveWaitingCount

        if pollTask == nil {
            let nowIso = ISO8601DateFormatter().string(from: merged.updatedAt)
            self.activeChats = merged.activeChats.map {
                WatchChatItem(
                    id: $0.id,
                    title: $0.title,
                    projectName: $0.projectName,
                    projectId: $0.projectId,
                    stepCount: $0.stepCount,
                    activeSubagents: $0.activeSubagents,
                    currentAction: $0.currentAction,
                    actionIcon: "bubble.left",
                    phase: $0.phase,
                    startedAt: "",
                    lastModifiedAt: nowIso,
                    pendingQuestionText: $0.pendingQuestionText
                )
            }
        }

        let widgetSig = "\(merged.isConnected)|\(merged.isCloudFallback)|\(merged.effectiveRunningCount)|\(merged.effectiveWaitingCount)|\(merged.effectiveCompletedCount)|"
            + merged.activeChats.prefix(8).map { "\($0.id):\($0.phase):\($0.title):\($0.approveQuestionId ?? "")" }.joined(separator: ",")
        if widgetSig != lastWidgetSnapshotSignature {
            lastWidgetSnapshotSignature = widgetSig
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    // MARK: - Shared Widget Store & Watch-to-iPhone Deep Link Handoff

    func syncCredentialsToWidgetStore() {
        let existing = SharedBridgeStore.loadCredentials()
        let mode = CloudFallbackMode(rawValue: cloudFallbackModeRaw) ?? existing.cloudFallbackMode
        let creds = SharedBridgeCredentials(
            hostAddress: hostAddress.isEmpty ? existing.hostAddress : hostAddress,
            tailscaleAddress: tailscaleAddress.isEmpty ? existing.tailscaleAddress : tailscaleAddress,
            remoteURL: remoteURL.isEmpty ? existing.remoteURL : remoteURL,
            authToken: authToken.isEmpty ? existing.authToken : authToken,
            hostName: hostName.isEmpty ? existing.hostName : hostName,
            preferInternet: isUsingInternet,
            rendezvousGistId: rendezvousGistId.isEmpty ? existing.rendezvousGistId : rendezvousGistId,
            cloudFallbackURL: cloudFallbackURL.isEmpty ? existing.cloudFallbackURL : cloudFallbackURL,
            cloudAuthToken: cloudAuthToken.isEmpty ? existing.cloudAuthToken : cloudAuthToken,
            cloudFallbackMode: mode
        )
        guard creds.isConfigured else { return }
        SharedBridgeStore.saveCredentials(creds)
    }

    private func syncSnapshotToWidgetStore(
        hostName: String,
        isConnected: Bool,
        isCloudFallback: Bool,
        activeChats: [WatchChatItem],
        recentChats: [WatchChatItem],
        notifyPhoneIfChanged: Bool = false
    ) {
        let summaryActive = activeChats.map {
            SharedChatSummary(
                id: $0.id,
                title: $0.title,
                projectName: $0.projectName,
                projectId: $0.projectId,
                phase: $0.phase,
                currentAction: $0.currentAction,
                stepCount: $0.stepCount,
                activeSubagents: $0.activeSubagents,
                pendingQuestionText: $0.pendingQuestionText,
                question: $0.shownQuestion
            )
        }
        let summaryRecent = recentChats.prefix(6).map {
            SharedChatSummary(
                id: $0.id,
                title: $0.title,
                projectName: $0.projectName,
                projectId: $0.projectId,
                phase: $0.phase,
                currentAction: $0.currentAction,
                stepCount: $0.stepCount,
                activeSubagents: $0.activeSubagents,
                pendingQuestionText: $0.pendingQuestionText,
                question: $0.shownQuestion
            )
        }
        let runningCnt = summaryActive.filter(\.isWorking).count
        let waitingCnt = summaryActive.filter(\.isWaiting).count
        let completedCnt = summaryActive.filter(\.isCompleted).count
        let signature = "\(isConnected)|\(isCloudFallback)|\(runningCnt)|\(waitingCnt)|\(completedCnt)|"
            + summaryActive.prefix(8).map { "\($0.id):\($0.phase):\($0.title):\($0.approveQuestionId ?? "")" }.joined(separator: ",")
        let existing = SharedBridgeStore.loadSnapshot()
        let snapshot = SharedWidgetSnapshot(
            hostName: hostName.isEmpty ? "Mac" : hostName,
            isConnected: isConnected,
            isCloudFallback: isCloudFallback,
            activeCount: runningCnt + waitingCnt,
            runningCount: runningCnt,
            waitingCount: waitingCnt,
            completedCount: completedCnt,
            activeChats: summaryActive,
            recentChats: Array(summaryRecent),
            projects: existing?.projects ?? [],
            modelQuotas: existing?.modelQuotas ?? [],
            accountTier: existing?.accountTier,
            updatedAt: Date()
        )
        SharedBridgeStore.saveSnapshot(snapshot)
        syncCredentialsToWidgetStore()
        if signature != lastWidgetSnapshotSignature {
            lastWidgetSnapshotSignature = signature
            WidgetCenter.shared.reloadAllTimelines()
        }
        if notifyPhoneIfChanged {
            pushSyncedSnapshotToPhoneIfNeeded(snapshot)
        }
    }

    /// Wakes the paired iPhone app in the background via WatchConnectivity whenever Watch fetches newer status counts,
    /// keeping the mirrored iPhone Live Activity on Apple Watch Smart Stack in sync even while iPhone is screen-locked.
    private func pushSyncedSnapshotToPhoneIfNeeded(_ snapshot: SharedWidgetSnapshot) {
        let countsSig = SharedBridgeStore.statusCountsSignature(for: snapshot)
        if countsSig == suppressPhoneEchoForSignature {
            suppressPhoneEchoForSignature = ""
            lastSyncedToPhoneSignature = countsSig
            return
        }
        guard countsSig != lastSyncedToPhoneSignature else { return }
        lastSyncedToPhoneSignature = countsSig

        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        guard wc.activationState == .activated else { return }
        guard let encoded = SharedBridgeStore.encodeWatchSyncJSONString(snapshot: snapshot, source: "watch") else {
            return
        }
        let payload: [String: Any] = [
            "watchSyncedSnapshotJSON": encoded,
            "ts": snapshot.updatedAt.timeIntervalSince1970
        ]
        try? wc.updateApplicationContext(payload)
        if wc.isReachable {
            wc.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        }
    }

    func handleWidgetURL(_ url: URL) {
        guard url.scheme?.lowercased() == "antigravity-watch" else { return }
        let host = (url.host ?? "").lowercased()

        if host == "status" {
            let rawCat = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let cat = StatusCounterCategory.from(rawCat)
            if let snap = SharedBridgeStore.loadSnapshot(),
               let cycled = SharedBridgeStore.cycleNextChat(in: snap, category: cat)
                   ?? SharedBridgeStore.resolveFocusedChat(in: snap).map({ ($0.chat, $0.index, $0.total) }) {
                pendingDeepLinkChatId = cycled.chat.id
                deepLinkNavigationRevision &+= 1
                let badge = cycled.total > 1 ? "\(cycled.index)/\(cycled.total)" : ""
                openChatOnPhone(
                    chatId: cycled.chat.id,
                    projectId: cycled.chat.projectId,
                    title: cycled.chat.title,
                    badge: badge
                )
                WidgetCenter.shared.reloadAllTimelines()
            }
            return
        }

        guard host == "chat" else { return }
        let chatId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !chatId.isEmpty else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let projectId = comps?.queryItems?.first(where: { $0.name == "project" })?.value ?? ""
        let title = comps?.queryItems?.first(where: { $0.name == "title" })?.value ?? ""
        let shouldOpenPhone = (comps?.queryItems?.first(where: { $0.name == "openPhone" })?.value ?? "1") != "0"

        pendingDeepLinkChatId = chatId
        deepLinkNavigationRevision &+= 1
        if shouldOpenPhone {
            openChatOnPhone(chatId: chatId, projectId: projectId, title: title)
        }
    }

    func openChatOnPhone(chatId: String, projectId: String = "", title: String = "", badge: String = "") {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }

        Task.detached(priority: .userInitiated) {
            _ = await SharedBridgeAPI.requestOpenChatOnPhone(
                chatId: cleanId,
                projectId: projectId,
                title: title,
                badge: badge
            )
        }

        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        guard wc.activationState == .activated else { return }
        var payload: [String: Any] = [
            "openChatOnPhone": cleanId,
            "ts": Date().timeIntervalSince1970
        ]
        if !projectId.isEmpty { payload["projectId"] = projectId }
        if !title.isEmpty { payload["title"] = title }
        if !badge.isEmpty { payload["badge"] = badge }
        if wc.isReachable {
            wc.sendMessage(payload, replyHandler: nil) { _ in
                wc.transferUserInfo(payload)
            }
        } else {
            wc.transferUserInfo(payload)
        }
    }
}

extension BridgeClient: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let received = session.receivedApplicationContext
        if !received.isEmpty {
            Task { @MainActor in
                self.applyContextFromPhone(received)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.applyContextFromPhone(applicationContext)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            self.applyContextFromPhone(message)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        Task { @MainActor in
            self.applyContextFromPhone(userInfo)
        }
    }
}

extension BridgeClient: UNUserNotificationCenterDelegate {
    nonisolated private static func extractChatId(from notification: UNNotification) -> String {
        let request = notification.request
        let content = request.content
        let info = content.userInfo
        if let raw = (info["chatId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        if let target = content.targetContentIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            return target
        }
        let threadId = content.threadIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !threadId.isEmpty && threadId != Self.notificationStackThreadId {
            return threadId
        }
        let reqId = request.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["agy-watch-wait-", "agy-watch-done-", "agy-wait-", "agy-done-"] where reqId.hasPrefix(prefix) {
            let rest = String(reqId.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return rest }
        }
        return ""
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let chatId = Self.extractChatId(from: notification)
        let isAnswerNotice = (notification.request.content.userInfo["type"] as? String) == "answer-failed"
        let viewingSameChat = await MainActor.run {
            !isAnswerNotice && !chatId.isEmpty && self.currentlyViewedChatId == chatId
        }
        if viewingSameChat {
            return []
        }
        return [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let info = content.userInfo
        let chatId = Self.extractChatId(from: response.notification)
        let projectId = info["projectId"] as? String ?? ""
        let notifType = info["type"] as? String ?? ""

        if response.actionIdentifier == "APPROVE_ACTION", !chatId.isEmpty {
            Task { @MainActor in
                await self.performNotificationApprove(chatId: chatId, projectId: projectId, content: content)
                completionHandler()
            }
            return
        }

        if response.actionIdentifier == "SKIP_ACTION", !chatId.isEmpty {
            Task { @MainActor in
                await self.performNotificationSkip(chatId: chatId, projectId: projectId, content: content)
                completionHandler()
            }
            return
        }

        if response.actionIdentifier == "REPLY_ACTION",
           let textResp = response as? UNTextInputNotificationResponse {
            let replyText = textResp.userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !replyText.isEmpty && !chatId.isEmpty {
                Task { @MainActor in
                    await self.performNotificationReply(chatId: chatId, projectId: projectId, content: content, replyText: replyText)
                    completionHandler()
                }
                return
            }
            completionHandler()
            return
        }

        if !chatId.isEmpty {
            let hintTitle = (info["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (content.subtitle.isEmpty ? "Chat" : content.subtitle)
            let hintProject = (info["projectName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Antigravity"
            let hintPhase = (info["phase"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (notifType == "waiting" ? "waitingForUser" : "idle")
            let hintItem = WatchChatItem(
                id: chatId,
                title: hintTitle,
                projectName: hintProject,
                projectId: projectId,
                stepCount: 0,
                activeSubagents: 0,
                currentAction: "",
                actionIcon: "bubble.left",
                phase: hintPhase,
                startedAt: "",
                lastModifiedAt: "",
                pendingQuestionText: nil
            )
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.routeToChat(chatId: chatId, hint: hintItem)
                }
                completionHandler()
            } else {
                Task { @MainActor in
                    self.routeToChat(chatId: chatId, hint: hintItem)
                    completionHandler()
                }
            }
            return
        }
        completionHandler()
    }

    @MainActor
    private func performNotificationApprove(chatId: String, projectId: String, content: UNNotificationContent) async {
        let shown = QuestionApproval.ShownQuestion(userInfo: content.userInfo)
        guard case .submit(let questionId, let optionIndex) = shown.approveDecision else {
            reportUnansweredQuestion(chatId: chatId, content: content, message: QuestionApproval.openChatMessage)
            return
        }
        let outcome = await self.answerQuestion(
            chatId: chatId,
            projectId: projectId,
            answers: [QuestionAnswerPayload(optionIndices: [optionIndex], writeIn: "", skip: false)],
            questionId: questionId,
            shownOnCloud: content.userInfo["shownOnCloud"] as? Bool
        )
        if let message = QuestionApproval.message(for: outcome, action: .approve) {
            reportUnansweredQuestion(chatId: chatId, content: content, message: message)
        }
    }

    @MainActor
    private func performNotificationSkip(chatId: String, projectId: String, content: UNNotificationContent) async {
        guard let questionId = QuestionApproval.ShownQuestion(userInfo: content.userInfo).questionId else {
            reportUnansweredQuestion(chatId: chatId, content: content, message: QuestionApproval.openChatMessage)
            return
        }
        let outcome = await self.answerQuestion(
            chatId: chatId,
            projectId: projectId,
            answers: [],
            action: "skip",
            questionId: questionId,
            shownOnCloud: content.userInfo["shownOnCloud"] as? Bool
        )
        if let message = QuestionApproval.message(for: outcome, action: .skip) {
            reportUnansweredQuestion(chatId: chatId, content: content, message: message)
        }
    }

    @MainActor
    private func performNotificationReply(chatId: String, projectId: String, content: UNNotificationContent, replyText: String) async {
        let info = content.userInfo
        let questionId = QuestionApproval.ShownQuestion(userInfo: info).questionId
        let hasError = (info["errorText"] as? String)?.isEmpty == false
        guard (info["type"] as? String) == "waiting", questionId != nil || !hasError else {
            _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: replyText)
            return
        }
        let outcome = await self.answerQuestion(
            chatId: chatId,
            projectId: projectId,
            answers: [QuestionAnswerPayload(optionIndices: [], writeIn: replyText, skip: false)],
            questionId: questionId,
            shownOnCloud: content.userInfo["shownOnCloud"] as? Bool
        )
        if questionId == nil, case .failed = outcome {
            // An older bridge without ids, where the chat waits with no dialog to fill in.
            _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: replyText)
            return
        }
        if let message = QuestionApproval.message(for: outcome, action: .answer) {
            // The typed text comes back in the notice, so nothing the person wrote is lost.
            reportUnansweredQuestion(chatId: chatId, content: content, message: "\(message)\nYour reply: \(replyText)")
        }
    }

    /// Says what happened and leads to the chat: right away when the app is open, on tap otherwise.
    @MainActor
    private func reportUnansweredQuestion(chatId: String, content source: UNNotificationContent, message: String) {
        let content = UNMutableNotificationContent()
        content.title = (source.userInfo["projectName"] as? String) ?? "Antigravity"
        content.subtitle = source.subtitle
        content.body = message
        content.sound = .default
        content.threadIdentifier = Self.notificationStackThreadId
        content.targetContentIdentifier = chatId
        content.userInfo = [
            "chatId": chatId,
            "projectId": (source.userInfo["projectId"] as? String) ?? "",
            "projectName": (source.userInfo["projectName"] as? String) ?? "",
            "title": (source.userInfo["title"] as? String) ?? "",
            "type": "answer-failed"
        ]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "agy-watch-answer-\(chatId)", content: content, trigger: nil)
        )
        routeToChat(chatId: chatId)
    }
}
