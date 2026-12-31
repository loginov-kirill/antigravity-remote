import AppKit
import Combine
import Foundation

struct CloudThreadMessage: Identifiable, Equatable {
    let id: String
    let role: String
    let text: String
    let timestamp: String
    var turn = AGYAssistantTurn()
}

/// Connects to the user's 24/7 Cloud Antigravity Bridge (`RemoteTunnelManager.shared.normalizedCloudFallbackURL()`)
/// over live Server-Sent Events (`/api/events`) + HTTP REST so the macOS HUD displays and controls
/// both local MacBook agents and 24/7 Cloud server agents from one unified cockpit.
@MainActor
final class CloudFleetMonitor: ObservableObject {
    static let shared = CloudFleetMonitor()

    enum ConnectionState: Equatable {
        case unconfigured
        case paused
        case connecting
        case connected(hostName: String)
        case offline(String)

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        var shortStatusText: String {
            switch self {
            case .unconfigured:
                return "Not configured"
            case .paused:
                return "Paused"
            case .connecting:
                return "Connecting..."
            case .connected(let host):
                return host.isEmpty ? "Cloud 24/7" : host
            case .offline:
                return "Offline"
            }
        }
    }

    @Published private(set) var connectionState: ConnectionState = .unconfigured
    @Published private(set) var activeItems: [ChatActivity] = []
    @Published private(set) var recentItems: [ChatActivity] = []
    @Published private(set) var cloudProjects: [(id: String, name: String, isAutomation: Bool)] = []
    @Published private(set) var runningCount: Int = 0
    @Published private(set) var waitingCount: Int = 0
    @Published private(set) var completedCount: Int = 0
    @Published private(set) var lastSyncedAt: Date? = nil

    private var cancellables = Set<AnyCancellable>()
    private var sseTask: Task<Void, Never>?
    private var sseSession: URLSession?
    private var fallbackPollTask: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var isStarted = false
    private var isSystemSleeping = false
    private var hasCompletedInitialSync = false
    private var notifiedWaitingStampById: [String: Date] = [:]
    private var notifiedCompletedStampById: [String: Date] = [:]
    private var locallyDismissedStampById: [String: Date] = [:]
    private var lastAppliedEndpointSignature: String = ""

    private init() {}

    var isConfigured: Bool {
        RemoteTunnelManager.shared.normalizedCloudFallbackURL() != nil
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        RemoteTunnelManager.shared.$cloudFallbackURL
            .dropFirst()
            .debounce(for: .milliseconds(350), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcileConnectionLifecycle(forceReconnect: true)
            }
            .store(in: &cancellables)

        RemoteTunnelManager.shared.$authToken
            .dropFirst()
            .debounce(for: .milliseconds(350), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcileConnectionLifecycle(forceReconnect: true)
            }
            .store(in: &cancellables)

        HUDSettings.shared.$showCloudAgentsInHUD
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcileConnectionLifecycle(forceReconnect: false)
            }
            .store(in: &cancellables)

        let wsCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemSleeping = true
                self?.teardownNetworkTasks()
            }
        }
        wakeObserver = wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSystemSleeping = false
                self.reconcileConnectionLifecycle(forceReconnect: true)
            }
        }

        reconcileConnectionLifecycle(forceReconnect: true)
    }

    func stop() {
        isStarted = false
        teardownNetworkTasks()
        cancellables.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = sleepObserver {
            wsCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            wsCenter.removeObserver(obs)
            wakeObserver = nil
        }
    }

    private func teardownNetworkTasks() {
        sseTask?.cancel()
        sseTask = nil
        sseSession?.invalidateAndCancel()
        sseSession = nil
        fallbackPollTask?.cancel()
        fallbackPollTask = nil
    }

    private func currentEndpointCredentials() -> (baseURL: String, token: String)? {
        guard let base = RemoteTunnelManager.shared.normalizedCloudFallbackURL() else {
            return nil
        }
        let token = RemoteTunnelManager.shared.authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        return (base, token)
    }

    private func reconcileConnectionLifecycle(forceReconnect: Bool) {
        guard isStarted, !isSystemSleeping else { return }

        guard let creds = currentEndpointCredentials() else {
            teardownNetworkTasks()
            lastAppliedEndpointSignature = ""
            clearPublishedState(newState: .unconfigured)
            return
        }

        guard HUDSettings.shared.showCloudAgentsInHUD else {
            teardownNetworkTasks()
            lastAppliedEndpointSignature = ""
            clearPublishedState(newState: .paused)
            return
        }

        let sig = "\(creds.baseURL)|\(creds.token.prefix(8))"
        if !forceReconnect && sig == lastAppliedEndpointSignature && sseTask != nil {
            return
        }
        lastAppliedEndpointSignature = sig
        hasCompletedInitialSync = false
        teardownNetworkTasks()
        connectionState = .connecting

        startSSELoop(baseURL: creds.baseURL, token: creds.token)
        startWatchdogPollLoop(baseURL: creds.baseURL, token: creds.token)
    }

    private func clearPublishedState(newState: ConnectionState) {
        let hadAny = !activeItems.isEmpty || runningCount != 0 || waitingCount != 0 || completedCount != 0
        connectionState = newState
        if !activeItems.isEmpty { activeItems = [] }
        if !recentItems.isEmpty { recentItems = [] }
        if !cloudProjects.isEmpty { cloudProjects = [] }
        if runningCount != 0 { runningCount = 0 }
        if waitingCount != 0 { waitingCount = 0 }
        if completedCount != 0 { completedCount = 0 }
        if hadAny {
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    // MARK: - On-Demand Refresh & Live SSE Stream

    func refreshNow() async {
        guard HUDSettings.shared.showCloudAgentsInHUD,
              let creds = currentEndpointCredentials() else {
            return
        }
        await fetchAndApplyStatusSnapshot(baseURL: creds.baseURL, token: creds.token)
    }

    private func startSSELoop(baseURL: String, token: String) {
        sseTask = Task { [weak self] in
            var attempt = 0
            // Organic non-round retry intervals (6.3s, 17.4s, 38.7s, 67.2s)
            let backoffs: [Double] = [6.3, 17.4, 38.7, 67.2]

            while !Task.isCancelled {
                guard let self else { return }
                // Prime immediately via fast gzipped HTTP /api/status
                await self.fetchAndApplyStatusSnapshot(baseURL: baseURL, token: token)
                if Task.isCancelled { break }

                guard let eventsURL = URL(string: "\(baseURL)/api/events") else { break }
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = 75
                // Never impose a resource lifetime cap on persistent streaming sockets (Lesson #19)
                cfg.timeoutIntervalForResource = 0
                cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let session = URLSession(configuration: cfg)
                self.sseSession = session

                var req = URLRequest(url: eventsURL)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                do {
                    let (bytes, response) = try await session.bytes(for: req)
                    if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                        attempt = 0
                        for try await line in bytes.lines {
                            if Task.isCancelled { break }
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard trimmed.hasPrefix("data:") else { continue }
                            let jsonPart = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            guard !jsonPart.isEmpty,
                                  let data = jsonPart.data(using: .utf8),
                                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  (obj["ok"] as? Bool) == true else {
                                continue
                            }
                            self.applyStatusDictionary(obj)
                        }
                    } else {
                        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                        self.connectionState = .offline("HTTP \(code)")
                    }
                } catch {
                    if !Task.isCancelled {
                        if !self.connectionState.isConnected {
                            self.connectionState = .offline("Unreachable")
                        }
                    }
                }

                session.invalidateAndCancel()
                if self.sseSession === session {
                    self.sseSession = nil
                }

                if Task.isCancelled { break }
                let delay = backoffs[min(attempt, backoffs.count - 1)]
                attempt += 1
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func startWatchdogPollLoop(baseURL: String, token: String) {
        fallbackPollTask = Task { [weak self] in
            while !Task.isCancelled {
                // Organic non-round safety poll every 43.7s if SSE hasn't delivered a recent update
                try? await Task.sleep(nanoseconds: 43_700_000_000)
                if Task.isCancelled { break }
                guard let self else { return }
                let staleness = self.lastSyncedAt.map { Date().timeIntervalSince($0) } ?? 999
                if staleness >= 38.0 {
                    await self.fetchAndApplyStatusSnapshot(baseURL: baseURL, token: token)
                }
            }
        }
    }

    private func fetchAndApplyStatusSnapshot(baseURL: String, token: String) async {
        guard let url = URL(string: "\(baseURL)/api/status") else { return }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 7.5
        cfg.timeoutIntervalForResource = 10.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if !connectionState.isConnected {
                    connectionState = .offline(code > 0 ? "HTTP \(code)" : "Invalid payload")
                }
                return
            }
            applyStatusDictionary(obj)
        } catch {
            if !connectionState.isConnected {
                connectionState = .offline("Unreachable")
            }
        }
    }

    // MARK: - Payload Parsing & Priority Sorting

    private func applyStatusDictionary(_ obj: [String: Any]) {
        let hostName = ((obj["hostName"] as? String) ?? "Cloud 24/7").trimmingCharacters(in: .whitespacesAndNewlines)
        connectionState = .connected(hostName: hostName.isEmpty ? "Cloud 24/7" : hostName)
        lastSyncedAt = Date()

        let rawActive = (obj["chats"] as? [[String: Any]]) ?? []
        let rawRecent = (obj["recentChats"] as? [[String: Any]]) ?? []
        let rawProjects = (obj["projects"] as? [[String: Any]]) ?? []

        // Avoid duplicating any chat that is simultaneously live on local Mac
        let localMacIds = Set(AntigravityMonitor.shared.items.map(\.backendConversationId))

        var parsedActive: [ChatActivity] = []
        for dict in rawActive {
            guard let item = Self.parseCloudChat(dict, forceCompletedIfIdle: false) else { continue }
            let rawId = item.backendConversationId
            if localMacIds.contains(rawId) { continue }
            if let dismissedAt = locallyDismissedStampById[rawId],
               item.lastModifiedAt <= dismissedAt.addingTimeInterval(1.0) {
                continue
            }
            parsedActive.append(item)
        }

        // Priority order per Lesson #11: waitingForUser -> completed -> running -> backgroundTask
        parsedActive.sort { lhs, rhs in
            let lRank = Self.phasePriorityRank(lhs.phase)
            let rRank = Self.phasePriorityRank(rhs.phase)
            if lRank != rRank { return lRank < rRank }
            if lhs.lastModifiedAt != rhs.lastModifiedAt {
                return lhs.lastModifiedAt > rhs.lastModifiedAt
            }
            return lhs.id < rhs.id
        }

        var parsedRecent: [ChatActivity] = []
        let activeRawIds = Set(parsedActive.map(\.backendConversationId))
        for dict in rawRecent.prefix(8) {
            guard let item = Self.parseCloudChat(dict, forceCompletedIfIdle: true) else { continue }
            if activeRawIds.contains(item.backendConversationId) { continue }
            parsedRecent.append(item)
        }

        var projList: [(id: String, name: String, isAutomation: Bool)] = []
        for p in rawProjects {
            let pid = ((p["projectId"] as? String) ?? (p["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = ((p["name"] as? String) ?? pid).trimmingCharacters(in: .whitespacesAndNewlines)
            let isAuto = (p["isAutomation"] as? Bool) ?? false
            guard !pid.isEmpty, !name.isEmpty else { continue }
            projList.append((id: pid, name: name, isAutomation: isAuto))
        }

        // Fire optional sound alerts for genuinely new Cloud transitions after initial sync
        if hasCompletedInitialSync {
            for item in parsedActive {
                let rawId = item.backendConversationId
                switch item.phase {
                case .waitingForUser:
                    let prev = notifiedWaitingStampById[rawId] ?? .distantPast
                    if item.lastModifiedAt > prev.addingTimeInterval(1.0) {
                        notifiedWaitingStampById[rawId] = item.lastModifiedAt
                        if HUDSettings.shared.playWaitingSound {
                            HUDSettings.playSound(named: HUDSettings.shared.waitingSoundName)
                        }
                    }
                case .completed:
                    let prev = notifiedCompletedStampById[rawId] ?? .distantPast
                    if item.lastModifiedAt > prev.addingTimeInterval(1.0) {
                        notifiedCompletedStampById[rawId] = item.lastModifiedAt
                        if HUDSettings.shared.playCompletionSound {
                            HUDSettings.playSound(named: HUDSettings.shared.completionSoundName)
                        }
                    }
                case .running, .backgroundTask:
                    break
                }
            }
        } else {
            for item in parsedActive {
                let rawId = item.backendConversationId
                if item.phase == .waitingForUser {
                    notifiedWaitingStampById[rawId] = item.lastModifiedAt
                } else if item.phase.isCompleted {
                    notifiedCompletedStampById[rawId] = item.lastModifiedAt
                }
            }
            hasCompletedInitialSync = true
        }

        let nextWaiting = parsedActive.filter { $0.phase == .waitingForUser }.count
        let nextCompleted = parsedActive.filter { $0.phase.isCompleted }.count
        let nextRunning = parsedActive.filter { $0.phase == .running || $0.phase == .backgroundTask }.count

        var didChangeFleet = false
        if activeItems != parsedActive { activeItems = parsedActive; didChangeFleet = true }
        if recentItems != parsedRecent { recentItems = parsedRecent }
        cloudProjects = projList
        if runningCount != nextRunning { runningCount = nextRunning; didChangeFleet = true }
        if waitingCount != nextWaiting { waitingCount = nextWaiting; didChangeFleet = true }
        if completedCount != nextCompleted { completedCount = nextCompleted; didChangeFleet = true }
        if didChangeFleet {
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    private static func phasePriorityRank(_ phase: ChatPhase) -> Int {
        switch phase {
        case .waitingForUser: return 0
        case .completed:      return 1
        case .running:        return 2
        case .backgroundTask: return 3
        }
    }

    private static func parseISO(_ raw: String?) -> Date? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }

    private static func parseCloudChat(_ dict: [String: Any], forceCompletedIfIdle: Bool) -> ChatActivity? {
        let rawId = ((dict["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawId.isEmpty else { return nil }

        let title = ((dict["title"] as? String) ?? "Cloud Conversation").trimmingCharacters(in: .whitespacesAndNewlines)
        let projectName = ((dict["projectName"] as? String) ?? "Global").trimmingCharacters(in: .whitespacesAndNewlines)
        let projectId = ((dict["projectId"] as? String) ?? "global").trimmingCharacters(in: .whitespacesAndNewlines)
        let stepCount = (dict["stepCount"] as? NSNumber)?.intValue ?? 1
        let activeSubagents = (dict["activeSubagents"] as? NSNumber)?.intValue ?? 0
        let modDate = parseISO(dict["lastModifiedAt"] as? String) ?? Date()
        let startedDate = parseISO(dict["startedAt"] as? String) ?? modDate

        let rawPhase = ((dict["phase"] as? String) ?? "idle").trimmingCharacters(in: .whitespacesAndNewlines)
        let phase: ChatPhase
        switch rawPhase {
        case "waitingForUser":
            phase = .waitingForUser
        case "running":
            phase = .running
        case "backgroundTask":
            if !HUDSettings.shared.showBackgroundTasks { return nil }
            phase = .backgroundTask
        case "completed":
            phase = .completed(finishedAt: modDate)
        default:
            guard forceCompletedIfIdle else { return nil }
            phase = .completed(finishedAt: modDate)
        }

        let rawSummary = ((dict["summaryText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAction = ((dict["actionNeededText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let curActionRaw = ((dict["currentAction"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAction: String = {
            if !curActionRaw.isEmpty { return curActionRaw }
            if !rawAction.isEmpty { return "Action needed" }
            if !rawSummary.isEmpty { return "TL;DR ready" }
            return rawPhase == "idle" ? "Recent on Cloud" : "Response ready"
        }()

        let iconRaw = ((dict["actionIcon"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedIcon = iconRaw.isEmpty ? (phase.isCompleted ? "checkmark.circle.fill" : "icloud.fill") : iconRaw

        let pendingQ = ((dict["pendingQuestionText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingOpts = (dict["pendingQuestionOptions"] as? [String]) ?? []
        let pendingId = AGYDerive.normalizedQuestionId(dict["questionId"] as? String)
        let errText = ((dict["errorText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let colorTag = ChatColorTag.normalized(dict["colorTag"] as? String)
        let isPinned = (dict["isPinned"] as? Bool) ?? false
        let isDone = (dict["isDone"] as? Bool) ?? false

        return ChatActivity(
            id: "cloud:\(rawId)",
            title: title.isEmpty ? "Cloud Conversation" : title,
            projectName: projectName.isEmpty ? "Global" : projectName,
            projectId: projectId,
            workspacePath: nil,
            stepCount: stepCount,
            activeSubagents: activeSubagents,
            currentAction: resolvedAction,
            actionIcon: resolvedIcon,
            phase: phase,
            startedAt: startedDate,
            lastModifiedAt: modDate,
            appDataDir: "",
            pendingQuestionText: pendingQ.isEmpty ? nil : pendingQ,
            pendingQuestionOptions: pendingOpts,
            pendingQuestionId: pendingId,
            pendingQuestionSingleChoice: (dict["pendingQuestionSingleChoice"] as? Bool) ?? false,
            errorText: errText.isEmpty ? nil : errText,
            summaryText: rawSummary.isEmpty ? nil : rawSummary,
            actionNeededText: rawAction.isEmpty ? nil : rawAction,
            isPinned: isPinned,
            colorTag: colorTag,
            isDone: isDone,
            runtimeSource: .cloud,
            remoteConversationId: rawId
        )
    }

    // MARK: - Cloud Remote Actions

    func dismissCloudChat(_ chat: ChatActivity) {
        let rawId = chat.backendConversationId
        locallyDismissedStampById[rawId] = max(chat.lastModifiedAt, Date())
        activeItems.removeAll { $0.backendConversationId == rawId }
        recomputeCountsFromActiveItems()
        Task {
            _ = await postJSON(path: "/api/chat/\(Self.encodePathSegment(rawId))/read", body: [:])
        }
    }

    @discardableResult
    func clearAllCompleted() -> Bool {
        let completedIds = activeItems.filter { $0.phase.isCompleted }.map(\.backendConversationId)
        guard !completedIds.isEmpty else { return false }
        let now = Date()
        for cid in completedIds {
            locallyDismissedStampById[cid] = now
        }
        activeItems.removeAll { $0.phase.isCompleted }
        recomputeCountsFromActiveItems()
        Task {
            _ = await postJSON(path: "/api/chats/read-all", body: [:])
            await refreshNow()
        }
        return true
    }

    func fetchConversationThread(
        rawChatId: String,
        limit: Int = 8,
        markRead: Bool = false
    ) async -> (messages: [CloudThreadMessage], liveThinking: String, agentError: String?) {
        guard let creds = currentEndpointCredentials() else {
            return ([], "", "Cloud 24/7 endpoint is not configured")
        }
        let encoded = Self.encodePathSegment(rawChatId)
        let prefetchFlag = markRead ? "0" : "1"
        guard let url = URL(string: "\(creds.baseURL)/api/chat/\(encoded)/messages?limit=\(limit)&prefetch=\(prefetchFlag)") else {
            return ([], "", "Invalid Cloud URL")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 10.0
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true else {
                return ([], "", "Failed to load Cloud conversation")
            }
            let rawMsgs = (obj["messages"] as? [[String: Any]]) ?? []
            var parsed: [CloudThreadMessage] = []
            for (idx, m) in rawMsgs.enumerated() {
                let role = ((m["role"] as? String) ?? "assistant").trimmingCharacters(in: .whitespacesAndNewlines)
                let text = ((m["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let ts = ((m["timestamp"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                parsed.append(CloudThreadMessage(
                    id: "\(idx)-\(role)-\(ts)",
                    role: role,
                    text: text,
                    timestamp: ts,
                    turn: AGYAssistantTurn(bridgeMessage: m)
                ))
            }
            let liveThinking = ((obj["liveThinking"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var errMsg: String? = nil
            if let errDict = obj["agentError"] as? [String: Any] {
                errMsg = (errDict["message"] as? String) ?? (errDict["title"] as? String)
            }
            return (parsed, liveThinking, errMsg)
        } catch {
            return ([], "", error.localizedDescription)
        }
    }

    func sendMessage(
        rawChatId: String,
        projectId: String,
        text: String,
        forceSend: Bool? = nil
    ) async -> (ok: Bool, error: String?) {
        var payload: [String: Any] = [
            "text": text,
            "projectId": projectId
        ]
        if let forceSend {
            payload["forceSend"] = forceSend
        }
        let res = await postJSON(path: "/api/chat/\(Self.encodePathSegment(rawChatId))/send", body: payload)
        if res.ok {
            locallyDismissedStampById.removeValue(forKey: rawChatId)
            Task { await refreshNow() }
        }
        return res
    }

    func answerPendingQuestion(
        rawChatId: String,
        projectId: String,
        optionIndices: [Int],
        writeIn: String,
        action: String = "submit",
        questionId: String? = nil
    ) async -> AGYDerive.QuestionAnswerResult {
        let isSkip = action == "skip"
        let answerItem: [String: Any] = [
            "optionIndices": isSkip ? [] : optionIndices,
            "writeIn": isSkip ? "" : writeIn,
            "skip": isSkip
        ]
        return await forwardAnswer(
            rawChatId: rawChatId,
            projectId: projectId,
            answers: [answerItem],
            action: action,
            questionId: questionId
        )
    }

    /// Passes the answers through untouched, so a skip stays a skip and the cloud bridge checks the id.
    func forwardAnswer(
        rawChatId: String,
        projectId: String,
        answers: [[String: Any]],
        action: String,
        questionId: String?
    ) async -> AGYDerive.QuestionAnswerResult {
        var payload: [String: Any] = [
            "projectId": projectId,
            "action": action,
            "answers": answers
        ]
        if let questionId = AGYDerive.normalizedQuestionId(questionId) {
            payload["questionId"] = questionId
        }
        let res = await postJSONWithCode(path: "/api/chat/\(Self.encodePathSegment(rawChatId))/answer", body: payload)
        if res.ok {
            locallyDismissedStampById.removeValue(forKey: rawChatId)
            Task { await refreshNow() }
        }
        return res
    }

    func stopConversation(rawChatId: String) async -> (ok: Bool, error: String?) {
        let res = await postJSON(path: "/api/chat/\(Self.encodePathSegment(rawChatId))/stop", body: [:])
        Task { await refreshNow() }
        return res
    }

    func retryConversation(rawChatId: String, projectId: String) async -> (ok: Bool, error: String?) {
        let res = await postJSON(path: "/api/chat/\(Self.encodePathSegment(rawChatId))/retry", body: ["projectId": projectId])
        if res.ok {
            locallyDismissedStampById.removeValue(forKey: rawChatId)
        }
        Task { await refreshNow() }
        return res
    }

    func setChatColor(rawChatId: String, color: String?) {
        let normalized = ChatColorTag.normalized(color)
        for idx in activeItems.indices where activeItems[idx].backendConversationId == rawChatId {
            activeItems[idx].colorTag = normalized
        }
        for idx in recentItems.indices where recentItems[idx].backendConversationId == rawChatId {
            recentItems[idx].colorTag = normalized
        }
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        var body: [String: Any] = ["ts": tsMs]
        body["color"] = normalized ?? ""
        Task {
            _ = await postJSON(path: "/api/chat/\(Self.encodePathSegment(rawChatId))/color", body: body)
        }
    }

    func createNewConversation(projectId: String, text: String) async -> (ok: Bool, chatId: String?, error: String?) {
        guard let creds = currentEndpointCredentials(),
              let url = URL(string: "\(creds.baseURL)/api/chat/new") else {
            return (false, nil, "Cloud 24/7 endpoint is not configured")
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 14.0
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "projectId": projectId,
            "text": text
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, resp) = try await session.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode), (obj["ok"] as? Bool) == true {
                let cid = obj["chatId"] as? String
                Task { await refreshNow() }
                return (true, cid, nil)
            }
            let err = (obj["error"] as? String) ?? "Cloud bridge failed to start task"
            return (false, nil, err)
        } catch {
            return (false, nil, error.localizedDescription)
        }
    }

    func openCloudWebDashboard() {
        guard let creds = currentEndpointCredentials(),
              var comps = URLComponents(string: "\(creds.baseURL)/") else {
            return
        }
        comps.queryItems = [URLQueryItem(name: "token", value: creds.token)]
        if let url = comps.url {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Internal Helpers

    private func recomputeCountsFromActiveItems() {
        waitingCount = activeItems.filter { $0.phase == .waitingForUser }.count
        completedCount = activeItems.filter { $0.phase.isCompleted }.count
        runningCount = activeItems.filter { $0.phase == .running || $0.phase == .backgroundTask }.count
        WatchBridgeServer.shared.broadcastStatusUpdate()
    }

    private static func encodePathSegment(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func postJSON(path: String, body: [String: Any]) async -> (ok: Bool, error: String?) {
        let res = await postJSONWithCode(path: path, body: body)
        return (res.ok, res.error)
    }

    private func postJSONWithCode(path: String, body: [String: Any]) async -> AGYDerive.QuestionAnswerResult {
        guard let creds = currentEndpointCredentials(),
              let url = URL(string: "\(creds.baseURL)\(path)") else {
            return .init(ok: false, error: "Cloud 24/7 endpoint is not configured")
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 12.0
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, resp) = try await session.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode), (obj["ok"] as? Bool) == true {
                return .init(ok: true, error: nil)
            }
            let err = (obj["error"] as? String) ?? "Cloud request failed"
            return .init(ok: false, error: err, code: obj["code"] as? String)
        } catch {
            return .init(ok: false, error: error.localizedDescription)
        }
    }
}
