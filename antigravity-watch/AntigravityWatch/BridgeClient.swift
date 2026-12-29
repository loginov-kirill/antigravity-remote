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
    private static let remoteURLKey = "bridgeRemoteURL"
    private static let authTokenKey = "bridgeAuthToken"
    private static let cloudFallbackURLKey = "bridgeCloudFallbackURLV1"
    private static let cloudAuthTokenKey = "bridgeCloudAuthTokenV1"
    private static let cloudFallbackModeKey = "bridgeCloudFallbackModeV1"
    private static let savedPhasesKey = "watchSavedChatPhasesV1"
    private var lastWidgetSnapshotSignature: String = ""
    static let bgRefreshTaskId = "com.solotounicorn.AntigravityWatch.refresh"
    nonisolated static let notificationStackThreadId = "antigravity-agents"
    private static let fallbackDefaultHost = ""

    @Published var hostAddress: String {
        didSet {
            UserDefaults.standard.set(hostAddress, forKey: Self.defaultHostKey)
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

    private override init() {
        let saved = UserDefaults.standard.string(forKey: Self.defaultHostKey) ?? ""
        let isValidURL = saved.hasPrefix("http://") || saved.hasPrefix("https://")
        let colonCount = saved.filter { $0 == ":" }.count
        if saved.isEmpty || (!isValidURL && (colonCount > 1 || saved.contains("%"))) {
            self.hostAddress = Self.fallbackDefaultHost
            UserDefaults.standard.set(Self.fallbackDefaultHost, forKey: Self.defaultHostKey)
        } else {
            self.hostAddress = saved
        }
        self.remoteURL = UserDefaults.standard.string(forKey: Self.remoteURLKey) ?? ""
        let savedToken = (UserDefaults.standard.string(forKey: Self.authTokenKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultWatchToken = ""
        self.authToken = savedToken.isEmpty ? defaultWatchToken : savedToken
        self.cloudFallbackURL = UserDefaults.standard.string(forKey: Self.cloudFallbackURLKey) ?? ""
        self.cloudAuthToken = UserDefaults.standard.string(forKey: Self.cloudAuthTokenKey) ?? ""
        self.cloudFallbackModeRaw = UserDefaults.standard.string(forKey: Self.cloudFallbackModeKey) ?? "auto"
        if let savedPhases = UserDefaults.standard.dictionary(forKey: Self.savedPhasesKey) as? [String: String],
           !savedPhases.isEmpty {
            self.previousPhases = savedPhases
            self.hasCompletedFirstPoll = true
        }

        super.init()
        configureNotifications()
        activateWatchConnectivity()
        syncCredentialsToWidgetStore()
    }

    private func normalizedBaseURL(from raw: String, defaultHTTPS: Bool = false) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        return defaultHTTPS ? "https://\(trimmed)" : "http://\(trimmed)"
    }

    var lanBaseURLString: String { normalizedBaseURL(from: hostAddress) }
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
        if isUsingInternet, !remoteBaseURLString.isEmpty {
            return remoteBaseURLString
        }
        if !lanBaseURLString.isEmpty {
            return lanBaseURLString
        }
        if !remoteBaseURLString.isEmpty {
            return remoteBaseURLString
        }
        return isCloudFallbackAllowed ? cloudBaseURLString : ""
    }

    private func makeRequest(url: URL, method: String = "GET", timeout: TimeInterval? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout {
            req.timeoutInterval = timeout
        }
        let cloud = cloudBaseURLString
        let isCloudURL = !cloud.isEmpty && (url.absoluteString == cloud || url.absoluteString.hasPrefix("\(cloud)/") || url.absoluteString.hasPrefix("\(cloud)?"))
        let overrideCloudTok = cloudAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let macTok = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = isCloudURL ? (overrideCloudTok.isEmpty ? macTok : overrideCloudTok) : macTok
        if !tok.isEmpty {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    // MARK: - Polling Lifecycle

    func startPolling() {
        startBonjourDiscovery()
        guard pollTask == nil else { return }

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func stopPolling() {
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

    func refreshStatus() async {
        var candidates: [(isInternet: Bool, isCloud: Bool, base: String, fastLAN: Bool)] = []
        let lan = lanBaseURLString
        let remote = remoteBaseURLString
        let cloud = cloudBaseURLString

        if cloudFallbackModeRaw == "preferCloud", !cloud.isEmpty {
            candidates.append((true, true, cloud, false))
        } else {
            if isUsingInternet {
                if !remote.isEmpty && remote != cloud { candidates.append((true, false, remote, false)) }
                if !lan.isEmpty && lan != remote { candidates.append((false, false, lan, true)) }
            } else {
                if !lan.isEmpty { candidates.append((false, false, lan, !remote.isEmpty || isCloudFallbackAllowed)) }
                if !remote.isEmpty && remote != lan && remote != cloud { candidates.append((true, false, remote, false)) }
            }
            if isCloudFallbackAllowed && !cloud.isEmpty {
                candidates.append((true, true, cloud, false))
            }
        }

        guard !candidates.isEmpty else {
            isConnected = false
            isUsingCloudFallback = false
            lastError = "No Mac address set"
            return
        }

        var lastErr = "Cannot reach Mac"

        for candidate in candidates {
            guard let url = URL(string: "\(candidate.base)/api/status") else {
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

                self.isConnected = true
                self.isUsingCloudFallback = resolvedCloud
                self.isUsingInternet = candidate.isInternet
                self.lastError = nil
                self.hostName = decoded.hostName
                if !resolvedCloud {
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
                self.pinnedChats = (decoded.pinnedChats ?? []).map { normalizeWatchItem($0) }
                self.projects = (decoded.projects ?? []).map { group in
                    let nextChats = group.chats.map { normalizeWatchItem($0) }
                    return group.replacingChats(
                        nextChats,
                        activeCount: nextChats.filter(\.isLiveActive).count,
                        totalCount: group.totalCount
                    )
                }
                self.activeCount = sanitizedActive.filter(\.isLiveActive).count
                self.waitingCount = sanitizedActive.filter(\.isWaiting).count
                self.syncSnapshotToWidgetStore(
                    hostName: decoded.hostName,
                    isConnected: true,
                    isCloudFallback: resolvedCloud,
                    activeChats: sanitizedActive,
                    recentChats: sanitizedRecent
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
        timeout: TimeInterval = 15.0
    ) async -> (data: Data, http: HTTPURLResponse, usedCloud: Bool)? {
        let cloud = cloudBaseURLString
        if (cloudFallbackModeRaw == "preferCloud" || isUsingCloudFallback),
           isCloudFallbackAllowed, !cloud.isEmpty,
           let cloudURL = URL(string: "\(cloud)\(pathAndQuery)") {
            var req = makeRequest(url: cloudURL, method: "POST", timeout: timeout)
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            if let (data, resp) = try? await session.data(for: req),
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

        for macBase in macBases {
            guard let url = URL(string: "\(macBase)\(pathAndQuery)") else { continue }
            let isLAN = (macBase == lan && macBase != remote)
            var req = makeRequest(url: url, method: "POST", timeout: isLAN ? min(timeout, 3.0) : (isCloudFallbackAllowed ? min(timeout, 6.0) : timeout))
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let activeSess = (isLAN && (macBases.count > 1 || isCloudFallbackAllowed)) ? lanSession : session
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
            if let (data, resp) = try? await session.data(for: req),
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

    func answerQuestion(
        chatId: String,
        projectId: String,
        answers: [QuestionAnswerPayload],
        action: String = "submit"
    ) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/answer") else {
            return (false, "Invalid URL")
        }

        let answersArray: [[String: Any]] = answers.map { item in
            [
                "optionIndices": item.optionIndices,
                "writeIn": item.writeIn,
                "skip": item.skip
            ]
        }
        let payload: [String: Any] = [
            "projectId": projectId,
            "action": action,
            "answers": answersArray
        ]

        var req = makeRequest(url: url, method: "POST", timeout: 12.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                WKInterfaceDevice.current().play(.success)
                await refreshStatus()
                return (true, nil)
            } else {
                WKInterfaceDevice.current().play(.failure)
                return (false, decoded?.error ?? "Failed to send answer")
            }
        } catch {
            WKInterfaceDevice.current().play(.failure)
            return (false, "Cannot reach Mac")
        }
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
            timeout: 22.0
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
            timeout: 25.0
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
            identifier: "AGENT_WAITING",
            actions: [approveAction, replyAction, skipAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let completedCategory = UNNotificationCategory(
            identifier: "AGENT_COMPLETED",
            actions: [replyAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([waitingCategory, completedCategory])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postWatchNotification(chat: WatchChatItem, isWaiting: Bool) {
        let content = UNMutableNotificationContent()
        if isWaiting {
            content.title = "🟠 Waiting for reply · \(chat.projectName)"
            content.subtitle = chat.title
            let qText = (chat.pendingQuestionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            content.body = qText.isEmpty ? "Agent is waiting for your input" : qText
            content.categoryIdentifier = "AGENT_WAITING"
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
            "type": isWaiting ? "waiting" : "completed"
        ]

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
        let targetDate = Date(timeIntervalSinceNow: 5 * 60)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: targetDate, userInfo: nil) { _ in }
    }

    // MARK: - WatchConnectivity (Receive QR config from iPhone)

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        wc.delegate = self
        wc.activate()
    }

    private func applyContextFromPhone(_ ctx: [String: Any]) {
        if let lan = ctx["hostAddress"] as? String, !lan.isEmpty {
            self.hostAddress = lan
        }
        if let remote = ctx["remoteURL"] as? String {
            self.remoteURL = remote
        }
        if let token = ctx["authToken"] as? String {
            self.authToken = token
        }
        if let cloudURL = ctx["cloudFallbackURL"] as? String {
            self.cloudFallbackURL = cloudURL
        }
        if let cloudTok = ctx["cloudAuthToken"] as? String {
            self.cloudAuthToken = cloudTok
        }
        if let mode = ctx["cloudFallbackMode"] as? String, !mode.isEmpty {
            self.cloudFallbackModeRaw = mode
        }
        syncCredentialsToWidgetStore()
        Task { await self.refreshStatus() }
    }

    // MARK: - Shared Widget Store & Watch-to-iPhone Deep Link Handoff

    func syncCredentialsToWidgetStore() {
        let mode = CloudFallbackMode(rawValue: cloudFallbackModeRaw) ?? .auto
        let creds = SharedBridgeCredentials(
            hostAddress: hostAddress,
            remoteURL: remoteURL,
            authToken: authToken,
            preferInternet: isUsingInternet,
            cloudFallbackURL: cloudFallbackURL,
            cloudAuthToken: cloudAuthToken,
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
        recentChats: [WatchChatItem]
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
                pendingQuestionText: $0.pendingQuestionText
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
                pendingQuestionText: $0.pendingQuestionText
            )
        }
        let runningCnt = summaryActive.filter(\.isWorking).count
        let waitingCnt = summaryActive.filter(\.isWaiting).count
        let completedCnt = summaryActive.filter(\.isCompleted).count
        let signature = "\(isConnected)|\(isCloudFallback)|\(runningCnt)|\(waitingCnt)|\(completedCnt)|"
            + summaryActive.prefix(8).map { "\($0.id):\($0.phase):\($0.title)" }.joined(separator: ",")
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
        let viewingSameChat = await MainActor.run {
            !chatId.isEmpty && self.currentlyViewedChatId == chatId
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
                let ans = await self.answerQuestion(
                    chatId: chatId,
                    projectId: projectId,
                    answers: [QuestionAnswerPayload(optionIndices: [0], writeIn: "", skip: false)],
                    action: "submit"
                )
                if !ans.ok {
                    _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: "Yes, continue")
                }
                completionHandler()
            }
            return
        }

        if response.actionIdentifier == "SKIP_ACTION", !chatId.isEmpty {
            Task { @MainActor in
                _ = await self.answerQuestion(chatId: chatId, projectId: projectId, answers: [], action: "skip")
                completionHandler()
            }
            return
        }

        if response.actionIdentifier == "REPLY_ACTION",
           let textResp = response as? UNTextInputNotificationResponse {
            let replyText = textResp.userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !replyText.isEmpty && !chatId.isEmpty {
                Task { @MainActor in
                    if notifType == "waiting" {
                        let ans = await self.answerQuestion(
                            chatId: chatId,
                            projectId: projectId,
                            answers: [QuestionAnswerPayload(optionIndices: [], writeIn: replyText, skip: false)],
                            action: "submit"
                        )
                        if !ans.ok {
                            _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: replyText)
                        }
                    } else {
                        _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: replyText)
                    }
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
}
