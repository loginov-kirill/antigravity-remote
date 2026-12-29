import Foundation
import AppKit
import SQLite3
import IOKit.pwr_mgt
import IOKit.ps

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@MainActor
final class AntigravityMonitor: ObservableObject {
    static let shared = AntigravityMonitor()

    enum QuickStatusCategory: Hashable {
        case running
        case waiting
        case completed
    }

    @Published private(set) var items: [ChatActivity] = []
    @Published private(set) var activeCount: Int = 0
    @Published private(set) var runningCount: Int = 0
    @Published private(set) var waitingCount: Int = 0
    @Published private(set) var completedCount: Int = 0
    private var lastQuickCycledChatIdByCategory: [QuickStatusCategory: String] = [:]
    @Published private(set) var chatColorTags: [String: String] = [:]
    private(set) var chatColorUpdatedAtMs: [String: Double] = [:]
    @Published private(set) var chatDoneStates: [String: Bool] = [:]
    private(set) var chatDoneUpdatedAtMs: [String: Double] = [:]
    @Published private(set) var projectDefaultModels: [String: String] = [:]

    private static let chatColorTagsDefaultsKey = "chatColorTagsV1"
    private static let chatColorUpdatedAtMsDefaultsKey = "chatColorUpdatedAtMsV1"
    private static let chatDoneStatesDefaultsKey = "chatDoneStatesV1"
    private static let chatDoneUpdatedAtMsDefaultsKey = "chatDoneUpdatedAtMsV1"
    private static let projectDefaultModelsDefaultsKey = "projectDefaultModelsV1"
    private static let readConfirmedModTimesDefaultsKey = "readConfirmedModTimesV1"
    private static let queuedMessagesDefaultsKey = "queuedMessagesByChatV1"
    private static let readConfirmedRetentionSeconds: TimeInterval = 30 * 3600

    var onItemsChanged: (() -> Void)?

    private var pollTimer: Timer?
    private var fileWatchers: [DispatchSourceFileSystemObject] = []
    private var watchedFileDescriptors: [Int32] = []

    private var activeSnapshot: [String: ChatActivity] = [:]
    private var completedHold: [String: ChatActivity] = [:]
    private var errorHold: [String: ChatActivity] = [:]
    private var dismissedErrorModTimes: [String: Date] = [:]
    private var locallyRetriedAt: [String: Date] = [:]
    private var recentlyReadAt: [String: Date] = [:]
    private var readConfirmedModTime: [String: Date] = [:]
    private var pendingDesktopReadSyncIds: Set<String> = []
    private var lastPendingDesktopSyncAttemptAt: Date = .distantPast
    private var annotationReadCache: [String: (mtime: Date, lastUserViewTime: Date?, markedAsUnread: Bool?, isArchived: Bool)] = [:]
    private var pendingIdleSince: [String: Date] = [:]
    private var dismissedStepCounts: [String: Int] = [:]
    private var alertedWaitingStepByChat: [String: Int] = [:]
    private var lastDesktopReadSyncAt: [String: Date] = [:]
    private var queuedMessagesByChat: [String: [(text: String, timestamp: String)]] = [:]
    private var cachedModels: [[String: Any]] = []
    private var cachedModelsAt: Date = .distantPast
    private var cachedAccountStatus: [String: Any]?
    private var cachedAccountStatusAt: Date = .distantPast
    private var cachedRecentIdleChats: [ChatActivity] = []
    private var cachedRecentIdleCount: Int?
    private var cachedAllIdleChatsForPaging: [ChatActivity]?
    private var cachedProjectsByKey: [String: [ProjectGroup]] = [:]
    private var cachedArchivedCount: Int?
    private var localArchiveOverrides: [String: (archived: Bool, at: Date)] = [:]
    private var localRestoredAt: [String: Date] = [:]
    private var locallyDeletedIds: [String: Date] = [:]
    private var localPinOverrides: [String: (pinned: Bool, at: Date)] = [:]
    private var annotationPinCache: [String: (mtime: Date, isPinned: Bool, isArchived: Bool, restoredAt: Date?)] = [:]
    private var cachedPinnedOrder: [String] = []
    private var cachedPinnedOrderMTime: Date?
    private var cachedPinnedChats: [(chat: ChatActivity, isIdle: Bool)] = []
    private var cachedLabeledChats: [(chat: ChatActivity, isIdle: Bool)] = []
    private var lastKnownPinnedSignature: [String] = []
    private var lastKnownRestoredSignature: [String: Int64] = [:]
    private var cachedConfiguredProjectsById: [String: ConfiguredProject] = [:]
    private var cachedConfiguredProjectsList: [ConfiguredProject] = []
    private var lastConfiguredProjectsScanUptime: TimeInterval = 0
    private var cachedConfiguredProjectFileCache: [String: (mtimeMs: Int64, project: ConfiguredProject)] = [:]
    private var cachedSidecarConfigMTimeMs: Int64 = -1
    private var cachedSidecarProjectIds: Set<String> = []
    private var cachedSidecarNames: Set<String> = []
    private var lastSidecarNamesScanUptime: TimeInterval = 0
    private var workspacePathMatchCache: [String: (projectId: String, projectName: String, isAutomation: Bool)] = [:]
    private var lastKnownProjectsSignature: [String] = []

    private struct CachedOutcomeSummary {
        let modTimeSec: Int64
        let stepCount: Int
        let summary: String?
        let actionNeeded: String?
    }
    private var outcomeSummaryCache: [String: CachedOutcomeSummary] = [:]

    private struct CachedTerminalError {
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let value: (title: String, message: String, stepIndex: Int?, timestamp: String)?
    }
    private var terminalErrorCache: [String: CachedTerminalError] = [:]

    private struct RawLaunchedTask {
        let taskId: String
        let summary: String
        let icon: String
        let isDaemon: Bool
        let startedAt: Date?
        let maxExpectedAge: TimeInterval
    }

    private struct CachedTranscriptTail {
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let base: TranscriptInspection
        let launchedTasks: [RawLaunchedTask]
        let finishedTaskIds: Set<String>
    }
    private var transcriptTailCache: [String: CachedTranscriptTail] = [:]
    private var transcriptStepDateCache: [String: Date] = [:]
    private static let transcriptISOFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let transcriptISOPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private var cachedAnnotationMeta: (pinnedIds: Set<String>, restoredAt: [String: Date])?
    private var lastAnnotationMetaScanUptime: TimeInterval = 0
    private var cachedArchivedRawByDB: [String: (uptime: TimeInterval, ids: Set<String>)] = [:]
    private var lastRecentIdleFetchUptime: TimeInterval = 0
    private var lastRecentIdleFetchLimit: Int = 0
    private var cachedTodayIdleChats: [ChatActivity] = []
    private var lastTodayIdleFetchUptime: TimeInterval = 0
    private var lastRecentIdleCountUptime: TimeInterval = 0
    private var lastArchivedCountUptime: TimeInterval = 0
    private var lastPinnedChatsFetchUptime: TimeInterval = 0
    private var lastLabeledChatsFetchUptime: TimeInterval = 0
    private var cachedProjectsUptimeByKey: [String: TimeInterval] = [:]
    private var lastCachedActiveIdSet: Set<String> = []
    private var lastUnreadAnnotationsSyncUptime: TimeInterval = 0

    private var isFirstPoll = true
    private var debounceWorkItem: DispatchWorkItem?
    private var sleepAssertionID: IOPMAssertionID = 0
    private var isHoldingSleepAssertion = false

    private let projectsConfigDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.gemini/config/projects"
    }()

    private let geminiConfigFile: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.gemini/config/config.json"
    }()

    private let sidecarsConfigDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.gemini/config/sidecars"
    }()

    private let sidecarDataDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.gemini/antigravity/sidecar_data"
    }()

    private let candidateDataDirs: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/.gemini/antigravity",
            "\(home)/.gemini/antigravity-ide"
        ]
    }()

    private init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.chatColorTagsDefaultsKey) as? [String: String] {
            var cleaned: [String: String] = [:]
            for (chatId, rawColor) in saved {
                if let valid = ChatColorTag.normalized(rawColor) {
                    cleaned[chatId] = valid
                }
            }
            self.chatColorTags = cleaned
        }
        if let savedColorTs = UserDefaults.standard.dictionary(forKey: Self.chatColorUpdatedAtMsDefaultsKey) as? [String: Double] {
            var cleanedTs: [String: Double] = [:]
            for (chatId, ts) in savedColorTs where !chatId.isEmpty && ts > 0 {
                cleanedTs[chatId] = ts
            }
            self.chatColorUpdatedAtMs = cleanedTs
        }
        if let savedDone = UserDefaults.standard.dictionary(forKey: Self.chatDoneStatesDefaultsKey) as? [String: Bool] {
            var cleanedDone: [String: Bool] = [:]
            for (chatId, flag) in savedDone where !chatId.isEmpty && flag {
                cleanedDone[chatId] = true
            }
            self.chatDoneStates = cleanedDone
        }
        if let savedDoneTs = UserDefaults.standard.dictionary(forKey: Self.chatDoneUpdatedAtMsDefaultsKey) as? [String: Double] {
            var cleanedDoneTs: [String: Double] = [:]
            for (chatId, ts) in savedDoneTs where !chatId.isEmpty && ts > 0 {
                cleanedDoneTs[chatId] = ts
            }
            self.chatDoneUpdatedAtMs = cleanedDoneTs
        }
        if let savedProjModels = UserDefaults.standard.dictionary(forKey: Self.projectDefaultModelsDefaultsKey) as? [String: String] {
            var cleanedModels: [String: String] = [:]
            for (projId, label) in savedProjModels {
                let p = projId.trimmingCharacters(in: .whitespacesAndNewlines)
                let m = label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !p.isEmpty && !m.isEmpty {
                    cleanedModels[p] = m
                }
            }
            self.projectDefaultModels = cleanedModels
        }
        if let savedReads = UserDefaults.standard.dictionary(forKey: Self.readConfirmedModTimesDefaultsKey) as? [String: Double] {
            let now = Date()
            var restored: [String: Date] = [:]
            for (chatId, epoch) in savedReads where !chatId.isEmpty {
                let d = Date(timeIntervalSince1970: epoch)
                if now.timeIntervalSince(d) < Self.readConfirmedRetentionSeconds {
                    restored[chatId] = d
                }
            }
            self.readConfirmedModTime = restored
        }
        if let savedQueued = UserDefaults.standard.dictionary(forKey: Self.queuedMessagesDefaultsKey) as? [String: [[String: String]]] {
            var restoredQueued: [String: [(text: String, timestamp: String)]] = [:]
            for (chatId, arr) in savedQueued where !chatId.isEmpty {
                let items = arr.compactMap { entry -> (text: String, timestamp: String)? in
                    guard let txt = entry["text"], !txt.isEmpty else { return nil }
                    return (text: txt, timestamp: entry["timestamp"] ?? "")
                }
                if !items.isEmpty {
                    restoredQueued[chatId] = items
                }
            }
            self.queuedMessagesByChat = restoredQueued
        }
    }

    private func persistQueuedMessages() {
        var serialized: [String: [[String: String]]] = [:]
        for (chatId, list) in queuedMessagesByChat where !chatId.isEmpty && !list.isEmpty {
            serialized[chatId] = list.map { ["text": $0.text, "timestamp": $0.timestamp] }
        }
        UserDefaults.standard.set(serialized, forKey: Self.queuedMessagesDefaultsKey)
    }

    private func persistReadConfirmedModTimes() {
        let now = Date()
        var dict: [String: Double] = [:]
        dict.reserveCapacity(readConfirmedModTime.count)
        for (id, date) in readConfirmedModTime where now.timeIntervalSince(date) < Self.readConfirmedRetentionSeconds {
            dict[id] = date.timeIntervalSince1970
        }
        UserDefaults.standard.set(dict, forKey: Self.readConfirmedModTimesDefaultsKey)
    }

    // MARK: - Chat Color Tags

    func colorTag(for conversationId: String) -> String? {
        chatColorTags[conversationId]
    }

    @discardableResult
    func setChatColor(
        conversationId: String,
        color: String?,
        updatedAtMs: Double? = nil,
        syncToDesktop: Bool = true
    ) -> String? {
        guard !conversationId.isEmpty else { return nil }
        let normalized = ChatColorTag.normalized(color)
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let effectiveTs = (updatedAtMs ?? nowMs) > 0 ? (updatedAtMs ?? nowMs) : nowMs
        let existingTs = chatColorUpdatedAtMs[conversationId] ?? 0

        // Ignore out-of-order stale pending operations when a strictly newer write already landed
        if updatedAtMs != nil && existingTs > effectiveTs + 1.0 {
            if syncToDesktop {
                AntigravitySidebarPatcher.shared.syncChatColors(
                    chatColorTags,
                    updatedAtMs: chatColorUpdatedAtMs,
                    clearPendingChatId: conversationId
                )
            }
            return chatColorTags[conversationId]
        }

        let nextTs = max(effectiveTs, existingTs)
        if chatColorUpdatedAtMs[conversationId] != nextTs {
            chatColorUpdatedAtMs[conversationId] = nextTs
            UserDefaults.standard.set(chatColorUpdatedAtMs, forKey: Self.chatColorUpdatedAtMsDefaultsKey)
        }

        let current = chatColorTags[conversationId]
        if current == normalized {
            // Always re-push to Desktop and clear any pending offline op for this chat
            // in case a renderer reconnected or had a stale pending entry.
            if syncToDesktop {
                AntigravitySidebarPatcher.shared.syncChatColors(
                    chatColorTags,
                    updatedAtMs: chatColorUpdatedAtMs,
                    clearPendingChatId: conversationId
                )
            }
            return normalized
        }

        if let normalized {
            chatColorTags[conversationId] = normalized
        } else {
            chatColorTags.removeValue(forKey: conversationId)
        }
        UserDefaults.standard.set(chatColorTags, forKey: Self.chatColorTagsDefaultsKey)
        self.cachedProjectsByKey = [:]
        self.cachedProjectsUptimeByKey.removeAll()
        self.cachedLabeledChats = []
        self.lastLabeledChatsFetchUptime = 0
        self.lastTodayIdleFetchUptime = 0
        self.lastRecentIdleFetchUptime = 0

        if var snap = activeSnapshot[conversationId] {
            snap.colorTag = normalized
            activeSnapshot[conversationId] = snap
        }
        if var hold = completedHold[conversationId] {
            hold.colorTag = normalized
            completedHold[conversationId] = hold
        }
        if var errHold = errorHold[conversationId] {
            errHold.colorTag = normalized
            errorHold[conversationId] = errHold
        }
        self.items = self.items.map { item in
            guard item.id == conversationId else { return item }
            var updated = item
            updated.colorTag = normalized
            return updated
        }
        if ClaudeCodeMonitor.isClaudeChatId(conversationId) {
            ClaudeCodeMonitor.shared.applyExternalColorOrDoneChange(chatId: conversationId)
        }

        WatchBridgeServer.shared.broadcastStatusUpdate()
        if syncToDesktop {
            AntigravitySidebarPatcher.shared.syncChatColors(
                chatColorTags,
                updatedAtMs: chatColorUpdatedAtMs,
                clearPendingChatId: conversationId
            )
        }
        return normalized
    }

    // MARK: - Chat Done Triage State (Today Tab & In-Chat Completion)

    func isChatDone(for conversationId: String) -> Bool {
        chatDoneStates[conversationId] == true
    }

    @discardableResult
    func setChatDone(
        conversationId: String,
        done: Bool,
        updatedAtMs: Double? = nil
    ) -> Bool {
        guard !conversationId.isEmpty else { return false }
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let effectiveTs = (updatedAtMs ?? nowMs) > 0 ? (updatedAtMs ?? nowMs) : nowMs
        let existingTs = chatDoneUpdatedAtMs[conversationId] ?? 0

        if updatedAtMs != nil && existingTs > effectiveTs + 1.0 {
            return chatDoneStates[conversationId] == true
        }

        let nextTs = max(effectiveTs, existingTs)
        if chatDoneUpdatedAtMs[conversationId] != nextTs {
            chatDoneUpdatedAtMs[conversationId] = nextTs
            UserDefaults.standard.set(chatDoneUpdatedAtMs, forKey: Self.chatDoneUpdatedAtMsDefaultsKey)
        }

        let current = (chatDoneStates[conversationId] == true)
        if current == done {
            return done
        }

        if done {
            chatDoneStates[conversationId] = true
        } else {
            chatDoneStates.removeValue(forKey: conversationId)
        }
        UserDefaults.standard.set(chatDoneStates, forKey: Self.chatDoneStatesDefaultsKey)
        self.cachedProjectsByKey = [:]
        self.cachedProjectsUptimeByKey.removeAll()
        self.lastLabeledChatsFetchUptime = 0
        self.lastTodayIdleFetchUptime = 0
        self.lastRecentIdleFetchUptime = 0

        if var snap = activeSnapshot[conversationId] {
            snap.isDone = done
            activeSnapshot[conversationId] = snap
        }
        if var hold = completedHold[conversationId] {
            hold.isDone = done
            completedHold[conversationId] = hold
        }
        if var errHold = errorHold[conversationId] {
            errHold.isDone = done
            errorHold[conversationId] = errHold
        }
        self.items = self.items.map { item in
            guard item.id == conversationId else { return item }
            var updated = item
            updated.isDone = done
            return updated
        }
        if ClaudeCodeMonitor.isClaudeChatId(conversationId) {
            ClaudeCodeMonitor.shared.applyExternalColorOrDoneChange(chatId: conversationId)
        }

        WatchBridgeServer.shared.broadcastStatusUpdate()
        return done
    }

    /// Sets or clears the default model (including effort, e.g. "Gemini 4 Neon (High)")
    /// automatically selected when opening a new chat in the given project.
    @discardableResult
    func setProjectDefaultModel(
        projectId: String,
        modelLabel: String?,
        syncToDesktop: Bool = true
    ) -> String? {
        let pid = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty else { return nil }
        let trimmed = modelLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil

        if projectDefaultModels[pid] != normalized {
            if let normalized {
                projectDefaultModels[pid] = normalized
            } else {
                projectDefaultModels.removeValue(forKey: pid)
            }
            UserDefaults.standard.set(projectDefaultModels, forKey: Self.projectDefaultModelsDefaultsKey)
        }

        if syncToDesktop {
            AntigravitySidebarPatcher.shared.syncProjectDefaultModels(projectDefaultModels)
        }
        return normalized
    }

    func start() {
        setupFileWatchers()
        refresh()

        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        if let pollTimer {
            RunLoop.main.add(pollTimer, forMode: .common)
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        for watcher in fileWatchers {
            watcher.cancel()
        }
        fileWatchers.removeAll()
        watchedFileDescriptors.removeAll()
        releaseSleepAssertion()
    }

    // MARK: - Prevent Mac Sleep While Active or Remote Access Enabled

    private var lastActiveWorkAt: Date = Date()
    private static let batteryIdleGraceWithCloudSeconds: TimeInterval = 10 * 60
    private static let batteryIdleGraceStandaloneSeconds: TimeInterval = 20 * 60

    nonisolated static func isRunningOnBatteryPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sourceTypeCF = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else {
            return false
        }
        return (sourceTypeCF as String) == (kIOPSBatteryPowerValue as String)
    }

    nonisolated static func currentBatteryPercentage() -> Int? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for src in list {
            if let desc = IOPSGetPowerSourceDescription(snapshot, src)?.takeUnretainedValue() as? [String: Any],
               let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0 {
                return Int((Double(cur) / Double(maxCap) * 100.0).rounded())
            }
        }
        return nil
    }

    func updateSleepAssertion() {
        let now = Date()
        let keepForAgents = HUDSettings.shared.preventSleepWhileActive && activeCount > 0
        let keepForWalkTalk = WalkAndTalkEngine.shared.isSessionActive
        let onBattery = Self.isRunningOnBatteryPower()
        let batteryPct = Self.currentBatteryPercentage() ?? 100
        let hasActiveMobileSession = WatchBridgeServer.shared.hasRecentRemoteClientActivity(within: 20 * 60)
            && (!onBattery || batteryPct >= 15)
        if keepForAgents || keepForWalkTalk || hasActiveMobileSession {
            lastActiveWorkAt = now
        }

        let remoteDesired = HUDSettings.shared.keepAwakeForRemoteAccess && RemoteTunnelManager.shared.isTunnelEnabled
        let keepForRemote: Bool
        if !remoteDesired {
            keepForRemote = false
        } else if !onBattery {
            // AC Power: keep CPU & network reachable for iPhone/Watch while allowing display sleep.
            keepForRemote = true
        } else if hasActiveMobileSession {
            // Battery Power with active iPhone/Watch connection (SSE stream or recent mobile request) and >=15% charge:
            // never put MacBook to sleep mid-session while the user is actively reading/composing on mobile.
            keepForRemote = true
        } else {
            // Battery Power (idle): hand off idle sessions to 24/7 Cloud Server after a short grace window
            // so the MacBook sleeps cleanly in a backpack instead of draining battery for hours.
            let hasCloudFallback = RemoteTunnelManager.shared.normalizedCloudFallbackURL() != nil
            let graceWindow = hasCloudFallback
                ? Self.batteryIdleGraceWithCloudSeconds
                : Self.batteryIdleGraceStandaloneSeconds
            keepForRemote = now.timeIntervalSince(lastActiveWorkAt) < graceWindow
        }

        let shouldHold = keepForRemote || keepForAgents || keepForWalkTalk
        if shouldHold && !isHoldingSleepAssertion {
            var id: IOPMAssertionID = 0
            let reasonText: String
            if keepForWalkTalk {
                reasonText = "Antigravity Walk-and-Talk Dispatcher session active"
            } else if keepForAgents {
                reasonText = "Antigravity agents are actively running"
            } else {
                reasonText = onBattery
                    ? "Antigravity Remote battery grace window active"
                    : "Antigravity Remote Access active on AC power"
            }
            let reason = reasonText as CFString
            let res = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &id
            )
            if res == kIOReturnSuccess {
                sleepAssertionID = id
                isHoldingSleepAssertion = true
            }
        } else if !shouldHold && isHoldingSleepAssertion {
            releaseSleepAssertion()
        }
    }

    private func releaseSleepAssertion() {
        guard isHoldingSleepAssertion else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
        isHoldingSleepAssertion = false
    }

    // MARK: - Instant External Push (ntfy.sh / Webhook)

    private func sendExternalPushNotification(
        title: String,
        body: String,
        chatId: String,
        isWaiting: Bool,
        projectName: String? = nil,
        chatTitle: String? = nil,
        projectId: String? = nil
    ) {
        let rawTopic = HUDSettings.shared.pushNtfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTopic.isEmpty else { return }

        let deepLinkURL: String = {
            var comps = URLComponents()
            comps.scheme = "antigravity-remote"
            comps.host = "chat"
            comps.path = "/\(chatId)"
            var items: [URLQueryItem] = [
                URLQueryItem(name: "phase", value: isWaiting ? "waitingForUser" : "idle")
            ]
            if let projectName, !projectName.isEmpty {
                items.append(URLQueryItem(name: "project", value: projectName))
            }
            if let chatTitle, !chatTitle.isEmpty {
                items.append(URLQueryItem(name: "title", value: chatTitle))
            }
            if let projectId, !projectId.isEmpty {
                items.append(URLQueryItem(name: "projectId", value: projectId))
            }
            comps.queryItems = items
            return comps.url?.absoluteString ?? "antigravity-remote://chat/\(chatId)"
        }()
        var req: URLRequest

        if rawTopic.hasPrefix("http://") || rawTopic.hasPrefix("https://") {
            guard let url = URL(string: rawTopic) else { return }
            req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 8
            if url.host?.lowercased().contains("ntfy") == true,
               let topicSegment = url.pathComponents.last,
               !topicSegment.isEmpty,
               topicSegment != "/",
               var rootComps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                rootComps.path = ""
                if let rootURL = rootComps.url {
                    var jsonReq = URLRequest(url: rootURL)
                    jsonReq.httpMethod = "POST"
                    jsonReq.timeoutInterval = 8
                    jsonReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                    let payload: [String: Any] = [
                        "topic": topicSegment,
                        "title": title,
                        "message": body,
                        "priority": isWaiting ? 4 : 3,
                        "tags": isWaiting ? ["warning", "robot"] : ["white_check_mark", "robot"],
                        "click": deepLinkURL,
                        "actions": [
                            [
                                "action": "view",
                                "label": "Open Chat",
                                "url": deepLinkURL,
                                "clear": true
                            ]
                        ]
                    ]
                    jsonReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                    req = jsonReq
                }
            }
            if req.httpBody == nil {
                req.httpBody = body.data(using: .utf8)
                req.setValue(title, forHTTPHeaderField: "Title")
                req.setValue(isWaiting ? "high" : "default", forHTTPHeaderField: "Priority")
                req.setValue(isWaiting ? "warning,robot" : "white_check_mark,robot", forHTTPHeaderField: "Tags")
                req.setValue(deepLinkURL, forHTTPHeaderField: "Click")
            }
        } else {
            guard let url = URL(string: "https://ntfy.sh") else { return }
            req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 8
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "topic": rawTopic,
                "title": title,
                "message": body,
                "priority": isWaiting ? 4 : 3,
                "tags": isWaiting ? ["warning", "robot"] : ["white_check_mark", "robot"],
                "click": deepLinkURL,
                "actions": [
                    [
                        "action": "view",
                        "label": "Open Chat",
                        "url": deepLinkURL,
                        "clear": true
                    ]
                ]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        }

        Task.detached(priority: .utility) {
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    // MARK: - Artifacts, Git Diff & Multi-Engine Workspace Mapping

    func invalidateConfiguredProjectsCache() {
        lastConfiguredProjectsScanUptime = 0
        lastSidecarNamesScanUptime = 0
        workspacePathMatchCache.removeAll(keepingCapacity: true)
    }

    func matchProjectForWorkspacePath(_ cwd: String) -> (projectId: String, projectName: String, isAutomation: Bool) {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed.isEmpty || trimmed == home {
            return ("outside-of-project", "Global", false)
        }
        if trimmed.contains("/Claude/scratch-workspaces/") {
            return ("path:scratch", "Scratch", false)
        }
        // Refresh project list if TTL expired (which clears workspacePathMatchCache on any change)
        _ = loadConfiguredProjects()
        if let memo = workspacePathMatchCache[trimmed] {
            return memo
        }

        let cleanCwd = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let configured = cachedConfiguredProjectsList.filter { !$0.isArchived }

        // Exact or deepest ancestor workspace match against Antigravity configured projects
        var bestMatch: (proj: ConfiguredProject, depth: Int)? = nil
        for proj in configured {
            guard let wp = proj.workspacePath, !wp.isEmpty else { continue }
            let cleanWp = URL(fileURLWithPath: wp).standardizedFileURL.path
            if cleanCwd == cleanWp || cleanCwd.hasPrefix(cleanWp + "/") {
                let depth = cleanWp.count
                if bestMatch == nil || depth > bestMatch!.depth {
                    bestMatch = (proj, depth)
                }
            }
        }
        if let matched = bestMatch?.proj {
            let result = (matched.id, matched.name, matched.isAutomation)
            workspacePathMatchCache[trimmed] = result
            return result
        }

        // Check `~/Projects/<folder>` convention so non-configured repos group cleanly by repo root
        let projectsRoot = "\(home)/Projects/"
        if cleanCwd.hasPrefix(projectsRoot) {
            let rel = String(cleanCwd.dropFirst(projectsRoot.count))
            let topFolder = rel.split(separator: "/").first.map(String.init) ?? rel
            if !topFolder.isEmpty {
                if let byName = configured.first(where: { $0.name.caseInsensitiveCompare(topFolder) == .orderedSame }) {
                    let result = (byName.id, byName.name, byName.isAutomation)
                    workspacePathMatchCache[trimmed] = result
                    return result
                }
                let repoPath = "\(home)/Projects/\(topFolder)"
                let isAuto = cleanCwd.contains("claude-sidecars") || cleanCwd.contains("/sidecars/")
                let result = ("path:\(repoPath)", topFolder, isAuto)
                workspacePathMatchCache[trimmed] = result
                return result
            }
        }

        let lastName = (cleanCwd as NSString).lastPathComponent
        let isAuto = cleanCwd.contains("claude-sidecars") || cleanCwd.contains("scheduled-tasks")
        let result = ("path:\(cleanCwd)", lastName.isEmpty ? "Global" : lastName, isAuto)
        workspacePathMatchCache[trimmed] = result
        return result
    }

    func resolveWorkspaceDirectory(forProjectId projectId: String) -> String {
        let trimmed = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed.isEmpty || trimmed == "outside-of-project" || trimmed == "Global" {
            return home
        }
        if trimmed.hasPrefix("path:") {
            let rawPath = String(trimmed.dropFirst(5))
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: rawPath, isDirectory: &isDir), isDir.boolValue {
                return rawPath
            }
        }
        if let wp = resolveWorkspacePath(conversationId: "", projectId: trimmed), !wp.isEmpty {
            return wp
        }
        let candidateRepo = "\(home)/Projects/\(trimmed)"
        var isRepoDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidateRepo, isDirectory: &isRepoDir), isRepoDir.boolValue {
            return candidateRepo
        }
        var isDirectDir: ObjCBool = false
        if trimmed.hasPrefix("/"), FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDirectDir), isDirectDir.boolValue {
            return trimmed
        }
        return home
    }

    func resolveWorkspacePath(conversationId: String, projectId: String) -> String? {
        if ClaudeCodeMonitor.isClaudeChatId(conversationId),
           let ccWp = ClaudeCodeMonitor.shared.workspacePath(for: conversationId),
           !ccWp.isEmpty {
            return ccWp
        }
        if projectId.hasPrefix("path:") {
            let rawPath = String(projectId.dropFirst(5))
            if !rawPath.isEmpty && rawPath.hasPrefix("/") {
                return rawPath
            }
        }
        if let active = items.first(where: { $0.id == conversationId }), let wp = active.workspacePath, !wp.isEmpty {
            return wp
        }
        if !projectId.isEmpty, let activeProj = items.first(where: { $0.projectId == projectId }), let wp = activeProj.workspacePath, !wp.isEmpty {
            return wp
        }
        if let pinnedMatch = fetchPinnedChats().first(where: { $0.chat.id == conversationId }),
           let wp = pinnedMatch.chat.workspacePath, !wp.isEmpty {
            return wp
        }
        if !projectId.isEmpty,
           let configured = configuredProject(for: projectId),
           let wp = configured.workspacePath, !wp.isEmpty {
            return wp
        }
        let groups = fetchProjectsWithChats(maxPerProject: 4)
        for group in groups {
            if let chat = group.chats.first(where: { $0.chat.id == conversationId }), let wp = chat.chat.workspacePath, !wp.isEmpty {
                return wp
            }
            if !projectId.isEmpty && (group.projectId == projectId || group.name == projectId) {
                if let wp = group.workspacePath, !wp.isEmpty {
                    return wp
                }
                if let wp = group.chats.compactMap({ $0.chat.workspacePath }).first(where: { !$0.isEmpty }) {
                    return wp
                }
            }
        }
        return nil
    }

    func listArtifacts(conversationId: String) -> [[String: Any]] {
        let fm = FileManager.default
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var results: [[String: Any]] = []
        var seen = Set<String>()

        for dataDir in candidateDataDirs {
            let brainDir = URL(fileURLWithPath: "\(dataDir)/brain/\(conversationId)", isDirectory: true)
            guard fm.fileExists(atPath: brainDir.path),
                  let entries = try? fm.contentsOfDirectory(
                    at: brainDir,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }

            for url in entries {
                let ext = url.pathExtension.lowercased()
                guard ext == "md" || ext == "txt" || ext == "json" else { continue }
                let name = url.lastPathComponent
                guard !seen.contains(name) else { continue }
                seen.insert(name)

                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let modDate = vals?.contentModificationDate ?? Date.distantPast
                let size = vals?.fileSize ?? 0
                results.append([
                    "name": name,
                    "size": size,
                    "modifiedAt": iso.string(from: modDate)
                ])
            }
        }

        if ClaudeCodeMonitor.isClaudeChatId(conversationId) {
            var ccDirs: [URL] = []
            if let wp = ClaudeCodeMonitor.shared.workspacePath(for: conversationId), !wp.isEmpty {
                let claudeMd = URL(fileURLWithPath: "\(wp)/CLAUDE.md")
                if fm.fileExists(atPath: claudeMd.path),
                   let vals = try? claudeMd.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
                    seen.insert("CLAUDE.md")
                    results.append([
                        "name": "CLAUDE.md",
                        "size": vals.fileSize ?? 0,
                        "modifiedAt": iso.string(from: vals.contentModificationDate ?? Date.distantPast)
                    ])
                }
                ccDirs.append(URL(fileURLWithPath: "\(wp)/.claude", isDirectory: true))
            }
            let plansDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/plans", isDirectory: true)
            ccDirs.append(plansDir)
            for dir in ccDirs where fm.fileExists(atPath: dir.path) {
                if let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for url in entries.prefix(20) {
                        let ext = url.pathExtension.lowercased()
                        guard ext == "md" || ext == "txt" else { continue }
                        let name = url.lastPathComponent
                        guard !seen.contains(name) else { continue }
                        seen.insert(name)
                        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                        results.append([
                            "name": name,
                            "size": vals?.fileSize ?? 0,
                            "modifiedAt": iso.string(from: vals?.contentModificationDate ?? Date.distantPast)
                        ])
                    }
                }
            }
        }

        return results.sorted {
            let a = ($0["modifiedAt"] as? String) ?? ""
            let b = ($1["modifiedAt"] as? String) ?? ""
            return a > b
        }
    }

    func readArtifact(conversationId: String, name: String) -> String? {
        let safeName = (name as NSString).lastPathComponent
        guard !safeName.isEmpty, !safeName.hasPrefix(".") else { return nil }
        let fm = FileManager.default
        for dataDir in candidateDataDirs {
            let path = "\(dataDir)/brain/\(conversationId)/\(safeName)"
            if fm.fileExists(atPath: path), let text = try? String(contentsOfFile: path, encoding: .utf8) {
                return text
            }
        }
        if ClaudeCodeMonitor.isClaudeChatId(conversationId) {
            if let wp = ClaudeCodeMonitor.shared.workspacePath(for: conversationId), !wp.isEmpty {
                for candidate in ["\(wp)/\(safeName)", "\(wp)/.claude/\(safeName)"] where safeName == "CLAUDE.md" || candidate.contains("/.claude/") {
                    if fm.fileExists(atPath: candidate), let text = try? String(contentsOfFile: candidate, encoding: .utf8) {
                        return text
                    }
                }
            }
            let planPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/plans/\(safeName)").path
            if fm.fileExists(atPath: planPath), let text = try? String(contentsOfFile: planPath, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    func fetchGitDiff(conversationId: String, projectId: String) async -> [String: Any] {
        guard let workspacePath = resolveWorkspacePath(conversationId: conversationId, projectId: projectId) else {
            return ["ok": false, "error": "Project workspace folder not found"]
        }

        return await Task.detached(priority: .userInitiated) {
            func runGit(_ args: [String]) -> (code: Int32, out: String) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                proc.arguments = ["-C", workspacePath] + args
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    let str = String(data: data, encoding: .utf8) ?? ""
                    return (proc.terminationStatus, str)
                } catch {
                    return (-1, "")
                }
            }

            let branchRes = runGit(["rev-parse", "--abbrev-ref", "HEAD"])
            guard branchRes.code == 0 else {
                return ["ok": false, "error": "Project is not a Git repository", "workspacePath": workspacePath]
            }
            let branch = branchRes.out.trimmingCharacters(in: .whitespacesAndNewlines)

            let statusRes = runGit(["status", "--short"])
            let files: [[String: String]] = statusRes.out
                .split(separator: "\n")
                .map(String.init)
                .compactMap { line in
                    guard line.count >= 4 else { return nil }
                    let status = String(line.prefix(2)).trimmingCharacters(in: .whitespaces)
                    let file = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    return ["status": status.isEmpty ? "M" : status, "path": file]
                }

            let statRes = runGit(["diff", "--stat"])
            let unstagedDiff = runGit(["diff", "--no-color", "-U3"]).out
            let stagedDiff = runGit(["diff", "--cached", "--no-color", "-U3"]).out
            var combined = ""
            if !stagedDiff.isEmpty {
                combined += "# Staged\n" + stagedDiff
            }
            if !unstagedDiff.isEmpty {
                if !combined.isEmpty { combined += "\n" }
                combined += unstagedDiff
            }
            if combined.count > 120_000 {
                combined = String(combined.prefix(120_000)) + "\n\n... (diff truncated)"
            }

            return [
                "ok": true,
                "branch": branch,
                "workspacePath": workspacePath,
                "files": files,
                "stat": statRes.out.trimmingCharacters(in: .whitespacesAndNewlines),
                "diff": combined
            ]
        }.value
    }

    @discardableResult
    func clearAllCompleted() -> Bool {
        guard !completedHold.isEmpty else { return false }
        let now = Date()
        let ids = Array(completedHold.keys)
        for (id, chat) in completedHold {
            recentlyReadAt[id] = now
            readConfirmedModTime[id] = max(chat.lastModifiedAt, now)
        }
        persistReadConfirmedModTimes()
        completedHold.removeAll()
        rebuildPublishedList()
        syncConversationsReadStateToAntigravity(ids, force: true)
        return true
    }

    func dismissChat(_ id: String) {
        pendingIdleSince.removeValue(forKey: id)
        if let done = completedHold.removeValue(forKey: id) {
            let now = Date()
            recentlyReadAt[id] = now
            readConfirmedModTime[id] = max(done.lastModifiedAt, now)
            persistReadConfirmedModTimes()
            rebuildPublishedList()
            syncConversationReadStateToAntigravity(id, force: true)
            return
        }
        if let errChat = errorHold.removeValue(forKey: id) {
            dismissedErrorModTimes[id] = max(errChat.lastModifiedAt, Date())
            rebuildPublishedList()
            return
        }
        if let active = activeSnapshot[id] {
            dismissedStepCounts[id] = active.stepCount
            rebuildPublishedList()
        }
    }

    @discardableResult
    func markCompletedAsSeen(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        let now = Date()
        let knownModTime = completedHold[id]?.lastModifiedAt ?? activeSnapshot[id]?.lastModifiedAt ?? now
        recentlyReadAt[id] = now
        if let prev = readConfirmedModTime[id] {
            readConfirmedModTime[id] = max(prev, max(knownModTime, now))
        } else {
            readConfirmedModTime[id] = max(knownModTime, now)
        }
        persistReadConfirmedModTimes()
        guard completedHold.removeValue(forKey: id) != nil else { return false }
        rebuildPublishedList()
        return true
    }

    /// Parses read/unread and archive metadata from an Antigravity `.pbtxt` annotation file
    /// outside quoted string literals (so chat titles never cause false positives).
    private static func parseAnnotationReadState(from text: String) -> (lastUserViewTime: Date?, markedAsUnread: Bool?, isArchived: Bool) {
        var stripped = ""
        stripped.reserveCapacity(text.count)
        var inQuotes = false
        var escaped = false
        for ch in text {
            if inQuotes {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inQuotes = false
                }
            } else {
                if ch == "\"" {
                    inQuotes = true
                    stripped.append(" ")
                } else {
                    stripped.append(ch)
                }
            }
        }

        func hasBoolField(_ key: String, expected: String) -> Bool {
            var searchStart = stripped.startIndex
            while let range = stripped.range(of: key, range: searchStart..<stripped.endIndex) {
                let validStart: Bool = {
                    guard range.lowerBound > stripped.startIndex else { return true }
                    let prev = stripped[stripped.index(before: range.lowerBound)]
                    return prev.isWhitespace || prev == "{" || prev == "}" || prev == ";"
                }()
                if validStart {
                    var idx = range.upperBound
                    while idx < stripped.endIndex && (stripped[idx] == " " || stripped[idx] == "\t") {
                        idx = stripped.index(after: idx)
                    }
                    if idx < stripped.endIndex && stripped[idx] == ":" {
                        idx = stripped.index(after: idx)
                        while idx < stripped.endIndex && (stripped[idx] == " " || stripped[idx] == "\t") {
                            idx = stripped.index(after: idx)
                        }
                        if stripped[idx...].hasPrefix(expected) {
                            let afterVal = stripped.index(idx, offsetBy: expected.count, limitedBy: stripped.endIndex) ?? stripped.endIndex
                            if afterVal == stripped.endIndex || (!stripped[afterVal].isLetter && !stripped[afterVal].isNumber && stripped[afterVal] != "_") {
                                return true
                            }
                        }
                    }
                }
                searchStart = range.upperBound
            }
            return false
        }

        func extractInt64(_ fieldName: String, in slice: Substring) -> Int64? {
            var searchStart = slice.startIndex
            while let range = slice.range(of: fieldName, range: searchStart..<slice.endIndex) {
                let validStart: Bool = {
                    guard range.lowerBound > slice.startIndex else { return true }
                    let prev = slice[slice.index(before: range.lowerBound)]
                    return prev.isWhitespace || prev == "{" || prev == "}" || prev == ";"
                }()
                if validStart {
                    var idx = range.upperBound
                    while idx < slice.endIndex && (slice[idx] == " " || slice[idx] == "\t") {
                        idx = slice.index(after: idx)
                    }
                    if idx < slice.endIndex && slice[idx] == ":" {
                        idx = slice.index(after: idx)
                        while idx < slice.endIndex && (slice[idx] == " " || slice[idx] == "\t") {
                            idx = slice.index(after: idx)
                        }
                        let numStart = idx
                        while idx < slice.endIndex && slice[idx].isASCII && slice[idx].isNumber {
                            idx = slice.index(after: idx)
                        }
                        if idx > numStart, let val = Int64(slice[numStart..<idx]) {
                            return val
                        }
                    }
                }
                searchStart = range.upperBound
            }
            return nil
        }

        var viewTime: Date? = nil
        var searchStart = stripped.startIndex
        while let range = stripped.range(of: "last_user_view_time", range: searchStart..<stripped.endIndex) {
            let validStart: Bool = {
                guard range.lowerBound > stripped.startIndex else { return true }
                let prev = stripped[stripped.index(before: range.lowerBound)]
                return prev.isWhitespace || prev == "{" || prev == "}" || prev == ";"
            }()
            if validStart,
               let openBrace = stripped[range.upperBound...].firstIndex(of: "{"),
               let closeBrace = stripped[openBrace...].firstIndex(of: "}") {
                let block = stripped[openBrace...closeBrace]
                if let secs = extractInt64("seconds", in: block), secs > 0 {
                    let nanos = extractInt64("nanos", in: block) ?? 0
                    viewTime = Date(timeIntervalSince1970: TimeInterval(secs) + TimeInterval(nanos) / 1_000_000_000.0)
                    break
                }
            }
            searchStart = range.upperBound
        }

        let markedUnread: Bool?
        if hasBoolField("marked_as_unread", expected: "true") {
            markedUnread = true
        } else if hasBoolField("marked_as_unread", expected: "false") {
            markedUnread = false
        } else {
            markedUnread = nil
        }

        let isArchived = hasBoolField("archived", expected: "true")
        return (viewTime, markedUnread, isArchived)
    }

    private func readAnnotationReadState(conversationId: String, dataDir: String) -> (lastUserViewTime: Date?, markedAsUnread: Bool?, isArchived: Bool) {
        let fm = FileManager.default
        let dirs = dataDir.isEmpty ? candidateDataDirs : [dataDir]
        for dir in dirs {
            let path = "\(dir)/annotations/\(conversationId).pbtxt"
            guard fm.fileExists(atPath: path) else { continue }
            let url = URL(fileURLWithPath: path)
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if let cached = annotationReadCache[path], cached.mtime == mtime {
                return (cached.lastUserViewTime, cached.markedAsUnread, cached.isArchived)
            }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let parsed = Self.parseAnnotationReadState(from: text)
            if annotationReadCache.count > 800 {
                annotationReadCache.removeAll(keepingCapacity: true)
            }
            annotationReadCache[path] = (mtime, parsed.lastUserViewTime, parsed.markedAsUnread, parsed.isArchived)
            return parsed
        }
        return (nil, nil, false)
    }

    private func isConversationReadInAnnotations(conversationId: String, dataDir: String, lastModifiedAt: Date) -> Bool {
        let state = readAnnotationReadState(conversationId: conversationId, dataDir: dataDir)
        if state.isArchived { return true }
        if state.markedAsUnread == true { return false }
        if let viewTime = state.lastUserViewTime {
            return viewTime >= lastModifiedAt.addingTimeInterval(-0.5)
        }
        return false
    }

    /// Marks one or more conversations as read in the Antigravity desktop app
    /// via the local Language Server `UpdateConversationAnnotations` RPC so the
    /// sidebar unread blue dot clears immediately.
    func syncConversationReadStateToAntigravity(_ conversationId: String, force: Bool = false) {
        syncConversationsReadStateToAntigravity([conversationId], force: force)
    }

    func syncConversationsReadStateToAntigravity(_ conversationIds: [String], force: Bool = false) {
        let now = Date()
        let idsToSync = conversationIds.filter { id in
            guard !id.isEmpty else { return false }
            if !force, let last = lastDesktopReadSyncAt[id], now.timeIntervalSince(last) < 4.0 {
                return false
            }
            lastDesktopReadSyncAt[id] = now
            return true
        }
        guard !idsToSync.isEmpty else { return }

        Task.detached(priority: .utility) { [weak self] in
            let ok = await AntigravityLanguageServerClient.shared.markConversationsAsRead(cascadeIds: idsToSync)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if ok {
                    self.pendingDesktopReadSyncIds.subtract(idsToSync)
                } else {
                    self.pendingDesktopReadSyncIds.formUnion(idsToSync)
                }
            }
        }
    }

    // MARK: - Open Exact Conversation in Antigravity

    func activateConversation(_ chat: ChatActivity) {
        markCompletedAsSeen(chat.id)
        syncConversationReadStateToAntigravity(chat.id, force: true)

        let conversationId = chat.id
        let projectId = chat.projectId

        // 1. Navigate inside Antigravity SPA via local DevTools port (instant tab switch, no reload)
        if !conversationId.isEmpty {
            Task.detached(priority: .userInitiated) {
                await Self.navigateAntigravityViaCDP(conversationId: conversationId, projectId: projectId)
            }
        }

        // 2. Bring Antigravity window to foreground reliably on macOS 14/15+
        bringAntigravityAppToFront()
    }

    @discardableResult
    func activateNextChat(for category: QuickStatusCategory) -> Bool {
        let candidates: [ChatActivity]
        switch category {
        case .waiting:
            candidates = items.filter { $0.phase == .waitingForUser }
        case .completed:
            candidates = items.filter { $0.phase.isCompleted }
        case .running:
            candidates = items.filter { $0.phase == .running || $0.phase == .backgroundTask }
        }

        guard !candidates.isEmpty else { return false }

        let chosen: ChatActivity
        if category == .completed {
            // Activating a completed chat marks it read and pops it from the queue, so index 0 always steps to the next one
            chosen = candidates[0]
        } else if candidates.count == 1 {
            chosen = candidates[0]
        } else if let prevId = lastQuickCycledChatIdByCategory[category],
                  let prevIdx = candidates.firstIndex(where: { $0.id == prevId }) {
            chosen = candidates[(prevIdx + 1) % candidates.count]
        } else {
            chosen = candidates[0]
        }

        lastQuickCycledChatIdByCategory[category] = chosen.id
        activateConversation(chosen)
        return true
    }

    /// Sends a text message (e.g. voice-dictated from Apple Watch) directly into an Antigravity conversation via CDP.
    /// Pass `forceSend: true` to deliver immediately (`NEXT_INVOCATION` / `Alt+Enter`) even while the agent is busy or waiting on a timer.
    func sendMessageToConversation(
        conversationId: String,
        projectId: String,
        text: String,
        model: String? = nil,
        forceSend: Bool? = nil
    ) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !conversationId.isEmpty else {
            return (false, "Empty conversationId")
        }
        guard !trimmed.isEmpty else {
            return (false, "Empty message text")
        }

        // Resolve projectId from current items if caller didn't supply one
        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId ?? "")
            : projectId

        let result = await Task.detached(priority: .userInitiated) {
            await Self.sendMessageViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId,
                text: trimmed,
                model: model,
                forceSend: forceSend
            )
        }.value

        if result.ok {
            if chatDoneStates[conversationId] == true {
                _ = setChatDone(conversationId: conversationId, done: false)
            }
            let shouldQueue = (forceSend == nil)
                ? !Self.isDesktopDefaultImmediateSend()
                : (forceSend == false)
            // If the chat is currently working and this message was queued (WHEN_IDLE), track it until transcript.jsonl picks it up
            if shouldQueue,
               let existing = activeSnapshot[conversationId],
               (existing.phase == .running || existing.phase == .backgroundTask) {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime]
                queuedMessagesByChat[conversationId, default: []].append((text: trimmed, timestamp: iso.string(from: Date())))
                persistQueuedMessages()
            }
            // Trigger a quick refresh so HUD + Watch immediately see the updated state
            scheduleDebouncedRefresh(delay: 0.35)
        }
        return result
    }

    struct QuestionAnswerItem {
        let optionIndices: [Int]
        let writeIn: String
        let skip: Bool
    }

    /// Submits an answer (selected options, custom write-in, skip, or cancel) to an active `ask_question` / `ask_permission` prompt in Antigravity via CDP.
    func answerPendingQuestion(
        conversationId: String,
        projectId: String,
        answers: [QuestionAnswerItem],
        action: String = "submit"
    ) async -> (ok: Bool, error: String?) {
        guard !conversationId.isEmpty else {
            return (false, "Empty conversationId")
        }

        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId ?? "")
            : projectId

        let result = await Task.detached(priority: .userInitiated) {
            await Self.answerPendingQuestionViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId,
                answers: answers,
                action: action
            )
        }.value

        if result.ok {
            scheduleDebouncedRefresh(delay: 0.4)
        }
        return result
    }

    /// Creates a brand-new conversation in Antigravity (either Global or inside a specific projectId) and submits the initial prompt via CDP.
    func createNewConversation(projectId: String, text: String) async -> (ok: Bool, chatId: String?, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, nil, "Empty message text")
        }

        let result = await Task.detached(priority: .userInitiated) {
            await Self.createNewConversationViaCDP(projectId: projectId, text: trimmed)
        }.value

        if result.ok {
            scheduleDebouncedRefresh(delay: 0.4)
        }
        return result
    }

    /// Stops an active generation/turn in an Antigravity conversation via CDP without switching windows.
    func stopConversation(conversationId: String, projectId: String) async -> (ok: Bool, error: String?) {
        guard !conversationId.isEmpty else {
            return (false, "Empty conversationId")
        }

        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId ?? "")
            : projectId

        let result = await Task.detached(priority: .userInitiated) {
            await Self.stopGenerationViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId
            )
        }.value

        if result.ok {
            scheduleDebouncedRefresh(delay: 0.35)
        }
        return result
    }

    /// Resumes an Antigravity conversation that terminated with an error (clicks Desktop's "Retry" / "Try again"
    /// button via CDP, with direct `SendUserCascadeMessage` RPC fallback when the banner was dismissed or closed).
    func retryConversation(conversationId: String, projectId: String = "") async -> (ok: Bool, error: String?) {
        guard !conversationId.isEmpty else {
            return (false, "Empty conversationId")
        }

        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId
                ?? errorHold[conversationId]?.projectId
                ?? "")
            : projectId

        // Optimistically clear local error hold and transition UI immediately
        let previousErrChat = errorHold.removeValue(forKey: conversationId)
        completedHold.removeValue(forKey: conversationId)
        locallyRetriedAt[conversationId] = Date()
        if var optimistic = previousErrChat {
            optimistic.phase = .running
            optimistic.currentAction = "Retrying..."
            optimistic.actionIcon = "arrow.clockwise"
            optimistic.errorText = nil
            optimistic.pendingQuestionText = nil
            activeSnapshot[conversationId] = optimistic
        }
        rebuildPublishedList()
        WatchBridgeServer.shared.broadcastStatusUpdate()

        // 1. Try clicking the native "Retry" / "Try again" button in Antigravity Desktop via CDP
        let cdpRes = await Task.detached(priority: .userInitiated) {
            await Self.retryConversationViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId
            )
        }.value

        if cdpRes.ok {
            scheduleDebouncedRefresh(delay: 0.35)
            return (true, nil)
        }

        // 2. Direct LanguageServer RPC fallback (`SendUserCascadeMessage` with empty items — identical to `V2b` / `type: 7`)
        let rpcOk = await AntigravityLanguageServerClient.shared.retryConversation(cascadeId: conversationId)
        if rpcOk {
            scheduleDebouncedRefresh(delay: 0.35)
            return (true, nil)
        }

        // 3. Final fallback: submit an explicit continuation prompt via CDP
        let promptFallback = await Task.detached(priority: .userInitiated) {
            await Self.sendMessageViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId,
                text: "Continue from where you stopped.",
                model: nil,
                forceSend: true
            )
        }.value

        if promptFallback.ok {
            scheduleDebouncedRefresh(delay: 0.35)
            return (true, nil)
        }

        // Restore error state if all retry strategies failed
        locallyRetriedAt.removeValue(forKey: conversationId)
        activeSnapshot.removeValue(forKey: conversationId)
        if let previousErrChat {
            errorHold[conversationId] = previousErrChat
        }
        rebuildPublishedList()
        WatchBridgeServer.shared.broadcastStatusUpdate()
        return (false, cdpRes.error ?? promptFallback.error ?? "Failed to retry conversation")
    }

    nonisolated static func cleanAgentErrorMessage(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("error:") {
            text = String(text.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip verbose internal Go HTTP wrapper prefixes while preserving attempt count and root cause
        let noisyFragments = [
            "request failed: Post \"https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse\": ",
            "Post \"https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse\": ",
            "Post \"https://oauth2.googleapis.com/token\": "
        ]
        for frag in noisyFragments {
            text = text.replacingOccurrences(of: frag, with: "")
        }
        if text.isEmpty {
            return "This error is likely temporary. Tap Retry to continue."
        }
        if text.count > 360 {
            return String(text.prefix(359)) + "…"
        }
        return text
    }

    func detectTerminalAgentError(
        conversationId: String,
        appDataDir: String? = nil
    ) -> (title: String, message: String, stepIndex: Int?, timestamp: String)? {
        guard !conversationId.isEmpty else { return nil }
        if let retriedAt = locallyRetriedAt[conversationId], Date().timeIntervalSince(retriedAt) < 8.0 {
            return nil
        }
        let searchDirs = appDataDir.map { [$0] } ?? candidateDataDirs
        var transcriptPath: String?
        var fileStat = stat()
        for dir in searchDirs where !dir.isEmpty {
            let candidate = "\(dir)/brain/\(conversationId)/.system_generated/logs/transcript.jsonl"
            if stat(candidate, &fileStat) == 0 {
                transcriptPath = candidate
                break
            }
        }
        guard let path = transcriptPath, fileStat.st_size > 0 else {
            return nil
        }

        let sizeVal = Int64(fileStat.st_size)
        let mSec = fileStat.st_mtimespec.tv_sec
        let mNsec = fileStat.st_mtimespec.tv_nsec
        if let cached = terminalErrorCache[path],
           cached.size == sizeVal,
           cached.mtimeSec == mSec,
           cached.mtimeNsec == mNsec {
            return cached.value
        }

        guard let fh = FileHandle(forReadingAtPath: path) else {
            return nil
        }
        defer { try? fh.close() }

        let fileSize = UInt64(sizeVal)
        let tailWindow: UInt64 = 32_768
        let startOffset = fileSize > tailWindow ? (fileSize - tailWindow) : 0
        try? fh.seek(toOffset: startOffset)
        guard let rawTailData = try? fh.readToEnd(), !rawTailData.isEmpty else {
            return nil
        }

        let alignedData: Data
        if startOffset > 0, let firstNewline = rawTailData.firstIndex(of: 0x0A) {
            alignedData = rawTailData[rawTailData.index(after: firstNewline)...]
        } else {
            alignedData = rawTailData
        }
        let lines = String(decoding: alignedData, as: UTF8.self)
            .components(separatedBy: "\n")
            .filter { !$0.isEmpty }

        var parsedResult: (title: String, message: String, stepIndex: Int?, timestamp: String)? = nil
        for line in lines.reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stepType = obj["type"] as? String else {
                continue
            }
            if stepType == "CHECKPOINT" {
                continue
            }
            if stepType == "ERROR_MESSAGE" {
                let rawErr = (obj["error"] as? String) ?? (obj["content"] as? String) ?? ""
                let cleaned = Self.cleanAgentErrorMessage(rawErr)
                let stepIdx = obj["step_index"] as? Int
                let createdAt = obj["created_at"] as? String ?? ""
                parsedResult = ("Agent terminated due to error", cleaned, stepIdx, createdAt)
            }
            break
        }

        if terminalErrorCache.count > 512 {
            terminalErrorCache.removeAll(keepingCapacity: true)
        }
        terminalErrorCache[path] = CachedTerminalError(
            size: sizeVal,
            mtimeSec: mSec,
            mtimeNsec: mNsec,
            value: parsedResult
        )
        return parsedResult
    }

    nonisolated private static func retryConversationViaCDP(
        conversationId: String,
        projectId: String
    ) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }
        guard !candidatePorts.isEmpty else {
            return (false, "Antigravity DevTools port not found")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 2.0
        sessionConfig.timeoutIntervalForResource = 6.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return nil
                }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            let validSection = (!projectId.isEmpty && projectId != "outside-of-project" && projectId != "Global") ? projectId : ""
            let routePath = validSection.isEmpty ? "/c/\(conversationId)" : "/c/\(conversationId)?section=\(validSection)"
            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                window.history.pushState({}, '', target);
                window.dispatchEvent(new PopStateEvent('popstate'));
                return 'navigated';
              }
              return 'already_open';
            })()
            """
            let navRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])
            let navState = ((navRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
            if navState == "navigated" {
                try? await Task.sleep(nanoseconds: 320_000_000)
            }

            let clickExpr = """
            (() => {
              const scope = document.querySelector('[data-testid="conversation-view"]') || document.body;
              const nav = document.querySelector('[role="navigation"]');
              const buttons = Array.from(scope.querySelectorAll('button'));
              for (const btn of buttons) {
                if (nav && nav.contains(btn)) continue;
                if (btn.disabled) continue;
                const rect = btn.getBoundingClientRect();
                if (rect.width <= 0 || rect.height <= 0) continue;
                const label = (btn.innerText || btn.textContent || '').trim().toLowerCase();
                if (label === 'retry' || label === 'try again') {
                  btn.click();
                  return 'clicked:' + label;
                }
              }
              return 'not_found';
            })()
            """

            for attempt in 0..<8 {
                let clickRes = await cdpCall(id: 10 + attempt, method: "Runtime.evaluate", params: [
                    "expression": clickExpr,
                    "returnByValue": true
                ])
                if let val = ((clickRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String,
                   val.hasPrefix("clicked:") {
                    return (true, nil)
                }
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            return (false, "Retry button not mounted in Antigravity window")
        }

        return (false, "No reachable Antigravity page target")
    }

    /// Cancels/removes a queued message from Antigravity's queue via CDP so the client can return it to the chat input box.
    func cancelQueuedMessage(conversationId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !conversationId.isEmpty else {
            return (false, "Empty conversationId")
        }
        guard !trimmed.isEmpty else {
            return (false, "Empty message text")
        }

        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId ?? "")
            : projectId

        let result = await Task.detached(priority: .userInitiated) {
            await Self.cancelQueuedMessageViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId,
                text: trimmed
            )
        }.value

        if result.ok {
            removeMatchingTrackedQueuedMessage(conversationId: conversationId, text: trimmed)
            scheduleDebouncedRefresh(delay: 0.25)
        }
        return result
    }

    /// Immediately force-sends a queued message in Antigravity Desktop (`Send Now` / `NEXT_INVOCATION`) via CDP,
    /// interrupting an idle wakeup timer or injecting at the next invocation just like clicking `Send Now` on Desktop.
    func sendQueuedMessageNow(conversationId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !conversationId.isEmpty else {
            return (false, "Empty conversationId")
        }
        guard !trimmed.isEmpty else {
            return (false, "Empty message text")
        }

        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId ?? "")
            : projectId

        let result = await Task.detached(priority: .userInitiated) {
            await Self.sendQueuedMessageNowViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId,
                text: trimmed
            )
        }.value

        if result.ok {
            removeMatchingTrackedQueuedMessage(conversationId: conversationId, text: trimmed)
            scheduleDebouncedRefresh(delay: 0.25)
        }
        return result
    }

    private func removeMatchingTrackedQueuedMessage(conversationId: String, text: String) {
        guard var pending = queuedMessagesByChat[conversationId], !pending.isEmpty else { return }
        let normTarget = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if let idx = pending.firstIndex(where: {
            let normItem = $0.text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            return normItem == normTarget || normItem.contains(normTarget) || normTarget.contains(normItem)
        }) {
            pending.remove(at: idx)
        } else if pending.count == 1 {
            pending.removeFirst()
        }
        queuedMessagesByChat[conversationId] = pending.isEmpty ? nil : pending
        persistQueuedMessages()
    }

    /// Returns the latest assistant response text for quick preview in the HUD.
    func fetchLastAssistantMessage(conversationId: String, appDataDir: String? = nil) -> String? {
        let state = readChatStreamState(conversationId: conversationId, appDataDir: appDataDir, limit: 8)
        for msg in state.messages.reversed() {
            if (msg["role"] as? String) == "assistant",
               let text = msg["text"] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    // MARK: - Fast Scannable TL;DR & Action-Needed Extraction (32KB Tail + O(1) Cache)

    private static let tldrLinePrefixes: [String] = [
        "tl;dr", "tldr", "итог", "суть", "коротко", "bottom line", "summary"
    ]

    private static let actionLinePrefixes: [String] = [
        "от тебя", "что нужно от тебя", "нужно от тебя",
        "action needed", "need from you", "needed from you", "your action", "action"
    ]

    private static let emptyActionValues: Set<String> = [
        "none", "nothing", "nothing needed", "no action", "no action needed", "n/a", "-",
        "ничего", "ничего не нужно", "ничего не требуется", "нет"
    ]

    static func parsePrefixedOutcomeLine(_ rawLine: String, prefixes: [String], filterEmptyAction: Bool) -> String? {
        var s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        while true {
            let before = s
            if s.hasPrefix(">") {
                s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("#") {
                s = String(s.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if s == before { break }
        }

        var hadBoldOpen = false
        if s.hasPrefix("**") || s.hasPrefix("__") {
            hadBoldOpen = true
            s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }

        let lower = s.lowercased()
        for prefix in prefixes {
            guard lower.hasPrefix(prefix) else { continue }
            var rest = String(s.dropFirst(prefix.count))
            if hadBoldOpen && (rest.hasPrefix("**") || rest.hasPrefix("__")) {
                rest = String(rest.dropFirst(2))
            }
            rest = rest.trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") || rest.hasPrefix("—") || rest.hasPrefix("–") else {
                continue
            }
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            if hadBoldOpen && (rest.hasPrefix("**") || rest.hasPrefix("__")) {
                rest = String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard !rest.isEmpty else { return nil }
            if filterEmptyAction {
                let norm = rest.trimmingCharacters(in: CharacterSet(charactersIn: ".! ")).lowercased()
                if emptyActionValues.contains(norm)
                    || norm.hasPrefix("ничего не нуж")
                    || norm.hasPrefix("ничего не треб")
                    || norm.hasPrefix("nothing need")
                    || norm.hasPrefix("no action need") {
                    return nil
                }
            }
            return rest
        }
        return nil
    }

    static func cleanInlineMarkdownForPreview(_ raw: String, maxChars: Int = 165) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        while true {
            let before = s
            if s.hasPrefix(">") {
                s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("#") {
                s = String(s.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("[ ] ") || s.hasPrefix("[x] ") || s.hasPrefix("[X] ") {
                s = String(s.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            if s == before { break }
        }

        if let dotIdx = s.firstIndex(of: "."),
           dotIdx > s.startIndex,
           s[..<dotIdx].allSatisfy(\.isNumber) {
            let nextIdx = s.index(after: dotIdx)
            if nextIdx < s.endIndex && s[nextIdx] == " " {
                s = String(s[s.index(after: nextIdx)...]).trimmingCharacters(in: .whitespaces)
            }
        }

        let chars = Array(s)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                var j = i + 1
                while j < chars.count && chars[j] != "`" { j += 1 }
                if j < chars.count {
                    out += String(chars[(i + 1)..<j])
                    i = j + 1
                    continue
                }
            }
            if (chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*")
                || (chars[i] == "_" && i + 1 < chars.count && chars[i + 1] == "_") {
                let delim = chars[i]
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == delim && chars[j + 1] == delim) { j += 1 }
                if j + 1 < chars.count {
                    let inner = String(chars[(i + 2)..<j])
                    out += cleanInlineMarkdownForPreview(inner, maxChars: maxChars * 2)
                    i = j + 2
                    continue
                }
            }
            if (chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "[") || chars[i] == "[" {
                let isImg = (chars[i] == "!")
                let openB = isImg ? (i + 1) : i
                var closeB = openB + 1
                var bDepth = 1
                while closeB < chars.count && bDepth > 0 {
                    if chars[closeB] == "[" { bDepth += 1 }
                    else if chars[closeB] == "]" { bDepth -= 1 }
                    if bDepth > 0 { closeB += 1 }
                }
                if bDepth == 0 && closeB + 1 < chars.count && chars[closeB + 1] == "(" {
                    var closeP = closeB + 2
                    var pDepth = 1
                    while closeP < chars.count && pDepth > 0 {
                        if chars[closeP] == "(" { pDepth += 1 }
                        else if chars[closeP] == ")" { pDepth -= 1 }
                        if pDepth > 0 { closeP += 1 }
                    }
                    if pDepth == 0 && closeP < chars.count {
                        var label = String(chars[(openB + 1)..<closeB]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if label.hasPrefix("`") && label.hasSuffix("`") && label.count >= 2 {
                            label = String(label.dropFirst().dropLast())
                        }
                        if !isImg || !label.isEmpty {
                            out += label
                        }
                        i = closeP + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }

        if out.contains("file:///"),
           let fileRegex = try? NSRegularExpression(pattern: #"file:///[^\s)\]`"']+"#) {
            let ns = out as NSString
            let matches = fileRegex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed()
            var mutable = out
            for m in matches {
                let rawURL = (mutable as NSString).substring(with: m.range)
                let pathOnly = rawURL.components(separatedBy: "#").first ?? rawURL
                let baseName = (pathOnly as NSString).lastPathComponent
                if !baseName.isEmpty, let swiftRange = Range(m.range, in: mutable) {
                    mutable.replaceSubrange(swiftRange, with: baseName)
                }
            }
            out = mutable
        }

        out = Self.humanizeOutcomeSummary(out)

        out = out
            .replacingOccurrences(of: " — ", with: ", ")
            .replacingOccurrences(of: " – ", with: ", ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard out.count > maxChars else { return out }
        let prefix = String(out.prefix(maxChars))
        if let lastSpace = prefix.lastIndex(of: " "),
           out.distance(from: out.startIndex, to: lastSpace) >= max(24, maxChars - 24) {
            return String(prefix[..<lastSpace]).trimmingCharacters(in: CharacterSet(charactersIn: ",;: ")) + "..."
        }
        return prefix.trimmingCharacters(in: CharacterSet(charactersIn: ",;: ")) + "..."
    }

    private static let rawFilesystemPathRegex = try? NSRegularExpression(
        pattern: #"(?:/Users/[^\s,;)\]`"']+|~/[^\s,;)\]`"']+)"#
    )
    private static let leadingCodeFilesRegex = try? NSRegularExpression(
        pattern: #"^(?:в|во|in)\s+(?:файлах?\s+|files?\s+)?`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)(?:#L\d+(?:-L?\d+)?)?`?(?:\s*(?:,|и|and)\s*`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)(?:#L\d+(?:-L?\d+)?)?`?)*\s+(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let midSentenceSourceFileRegex = try? NSRegularExpression(
        pattern: #"\s+(?:в|во|in)\s+(?:файле\s+|file\s+)?`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|plist|xcodeproj|xcworkspace)(?:#L\d+(?:-L?\d+)?)?`?(?=[,;:.\s]|$)"#,
        options: [.caseInsensitive]
    )
    private static let parenBlockRegex = try? NSRegularExpression(pattern: #"\(([^()]{1,140})\)"#)
    private static let parenSplitRegex = try? NSRegularExpression(pattern: #",\s+"#)
    private static let noiseCodeFileSegRegex = try? NSRegularExpression(
        pattern: #"^(?:[\w./~-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace)(?:#L\d+(?:-L?\d+)?)?|(?:SKILL|GEMINI|AGENTS|LESSONS_LEARNED)\.md)$"#,
        options: [.caseInsensitive]
    )
    private static let noiseSegPatterns: [NSRegularExpression] = [
        #"^(?:коммит|commit)?\s*[0-9a-f]{7,40}$"#,
        #"^\d+\s*/\s*\d+\s*(?:тест\w*|tests?|checks?|спеков|specs?)(?:\s+(?:ок|ok|зеленые|зелёные|успешн\w*|прошл\w*|passed|green))?$"#,
        #"^(?:все\s+)?(?:тесты|tests?|сборка|билд|build|typecheck|lint)\s+(?:ок|ok|зеленые|зелёные|чист\w*|успешн\w*|прошл\w*|passed|succeeded|clean|green)$"#,
        #"^(?:ветк\w*|branch|worktree)?\s*(?:feat|fix|chore|refactor|hotfix)/[\w./-]+$"#,
        #"^[\d,\s]+\s*(?:байт\w*|bytes?|b)\b.*(?:лимит|limit|20[,\s]*000|20\s*kb).*$"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let inlineCleanupRegexes: [(NSRegularExpression, String)] = [
        (#"\s+(?:в\s+ветке|на\s+ветке|в\s+worktree|в|in\s+branch|on\s+branch|on|in)\s+`?(?:feat|fix|chore|refactor|hotfix)/[\w./-]+`?"#, ""),
        (#"[,;]\s*\d+\s*/\s*\d+\s*(?:тест\w*|tests?)(?:\s+(?:ок|ok|зеленые|зелёные|успешн\w*|прошл\w*|passed|green))?"#, ""),
        (#"[,;]\s*(?:сборка|билд|build)\s+(?:ок|ok|чист\w*|успешн\w*|прошл\w*|passed|succeeded)"#, ""),
        (#"[,;]\s*(?:коммит|commit)\s+`?[0-9a-f]{7,40}`?"#, ""),
        (#"\s+и\s+закоммитил\b"#, ""),
        (#"\s+([.,;:!?])"#, "$1")
    ].compactMap { pat, repl in
        (try? NSRegularExpression(pattern: pat, options: [.caseInsensitive])).map { ($0, repl) }
    }

    private static func isTechnicalNoiseSegment(_ rawSeg: String) -> Bool {
        let s = rawSeg
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
        guard !s.isEmpty else { return true }
        let range = NSRange(location: 0, length: (s as NSString).length)
        if let re = noiseCodeFileSegRegex, re.firstMatch(in: s, range: range) != nil {
            return true
        }
        for pat in noiseSegPatterns where pat.firstMatch(in: s, range: range) != nil {
            return true
        }
        return false
    }

    /// Strips low-level developer clutter (raw `/Users/...` paths, source code filenames, commit hashes,
    /// git branch names, and `N/N tests passed` trailers) so TL;DR previews stay 100% human-readable.
    static func humanizeOutcomeSummary(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var s = input
            .replacingOccurrences(of: "\\$", with: "$")
            .replacingOccurrences(of: "\\+", with: "+")
            .replacingOccurrences(of: "\\_", with: "_")

        if (s.contains("/Users/") || s.contains("~/")), let pathRe = rawFilesystemPathRegex {
            let ns = s as NSString
            let matches = pathRe.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed()
            for m in matches {
                let rawPath = (s as NSString).substring(with: m.range)
                let cleanPath = rawPath.components(separatedBy: "#").first ?? rawPath
                let base = (cleanPath as NSString).lastPathComponent
                if !base.isEmpty, let r = Range(m.range, in: s) {
                    s.replaceSubrange(r, with: base)
                }
            }
        }

        if let leadRe = leadingCodeFilesRegex,
           let m = leadRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
           m.numberOfRanges > 1,
           let restRange = Range(m.range(at: 1), in: s) {
            let rest = String(s[restRange]).trimmingCharacters(in: .whitespaces)
            if let first = rest.first {
                s = String(first).uppercased() + rest.dropFirst()
            }
        }

        if let midRe = midSentenceSourceFileRegex {
            s = midRe.stringByReplacingMatches(
                in: s,
                range: NSRange(location: 0, length: (s as NSString).length),
                withTemplate: ""
            )
        }

        if s.contains("("), let parenRe = parenBlockRegex {
            let matches = parenRe.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).reversed()
            for m in matches where m.numberOfRanges > 1 {
                guard let fullRange = Range(m.range, in: s),
                      let innerRange = Range(m.range(at: 1), in: s) else { continue }
                let inner = String(s[innerRange])
                let parts: [String] = {
                    guard let splitRe = parenSplitRegex else { return [inner] }
                    let nsInner = inner as NSString
                    let splits = splitRe.matches(in: inner, range: NSRange(location: 0, length: nsInner.length))
                    guard !splits.isEmpty else { return [inner] }
                    var pieces: [String] = []
                    var lastLoc = 0
                    for sp in splits {
                        pieces.append(nsInner.substring(with: NSRange(location: lastLoc, length: sp.range.location - lastLoc)))
                        lastLoc = sp.range.location + sp.range.length
                    }
                    pieces.append(nsInner.substring(from: lastLoc))
                    return pieces
                }()
                let kept = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !isTechnicalNoiseSegment($0) }
                if kept.count == parts.count {
                    continue
                }
                if kept.isEmpty {
                    s.replaceSubrange(fullRange, with: "")
                } else {
                    s.replaceSubrange(fullRange, with: "(\(kept.joined(separator: ", ")))")
                }
            }
        }

        for (re, template) in inlineCleanupRegexes {
            s = re.stringByReplacingMatches(
                in: s,
                range: NSRange(location: 0, length: (s as NSString).length),
                withTemplate: template
            )
        }

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractScannableOutcome(from raw: String) -> (summary: String?, actionNeeded: String?) {
        let rawLines = raw.components(separatedBy: "\n")
        var contentLines: [String] = []
        var activeFenceLen = 0

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let ticks = trimmed.prefix(while: { $0 == "`" }).count
            if activeFenceLen > 0 {
                if ticks >= activeFenceLen && trimmed.dropFirst(ticks).trimmingCharacters(in: .whitespaces).isEmpty {
                    activeFenceLen = 0
                }
                continue
            }
            if ticks >= 3 {
                activeFenceLen = ticks
                continue
            }
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("<!--") && trimmed.hasSuffix("-->") { continue }
            if trimmed == "---" || trimmed == "***" { continue }
            if trimmed.hasPrefix("|") && trimmed.replacingOccurrences(of: "|", with: "")
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }
            contentLines.append(trimmed)
        }

        guard !contentLines.isEmpty else { return (nil, nil) }

        var explicitSummary: String? = nil
        var actionNeeded: String? = nil

        for (idx, line) in contentLines.enumerated() {
            if explicitSummary == nil {
                if let matchedTLDR = parsePrefixedOutcomeLine(line, prefixes: tldrLinePrefixes, filterEmptyAction: false) {
                    let cleaned = cleanInlineMarkdownForPreview(matchedTLDR, maxChars: 170)
                    if !cleaned.isEmpty {
                        explicitSummary = cleaned
                    }
                } else {
                    let bare = line
                        .trimmingCharacters(in: CharacterSet(charactersIn: "#>*_ \t:"))
                        .lowercased()
                    if (bare == "tl;dr" || bare == "tldr" || bare == "итог" || bare == "bottom line"),
                       idx + 1 < contentLines.count {
                        let nextCleaned = cleanInlineMarkdownForPreview(contentLines[idx + 1], maxChars: 170)
                        if !nextCleaned.isEmpty {
                            explicitSummary = nextCleaned
                        }
                    }
                }
            }
            if actionNeeded == nil,
               let matchedAction = parsePrefixedOutcomeLine(line, prefixes: actionLinePrefixes, filterEmptyAction: true) {
                let cleanedAction = cleanInlineMarkdownForPreview(matchedAction, maxChars: 145)
                if !cleanedAction.isEmpty {
                    actionNeeded = cleanedAction
                }
            }
        }

        if let explicitSummary {
            return (explicitSummary, actionNeeded)
        }

        // Smart fallback for historical / non-TL;DR responses: pick the first substantive sentence or bullet
        for (idx, line) in contentLines.enumerated() {
            if parsePrefixedOutcomeLine(line, prefixes: actionLinePrefixes, filterEmptyAction: false) != nil,
               contentLines.count > 1 {
                continue
            }
            let cleaned = cleanInlineMarkdownForPreview(line, maxChars: 170)
            if cleaned.isEmpty { continue }

            let isHeaderOnlyLabel = (line.hasPrefix("#") || cleaned.hasSuffix(":") || cleaned.count <= 28)
                && cleaned.count <= 36
                && idx + 1 < contentLines.count
                && !cleaned.contains(".")
            if isHeaderOnlyLabel {
                continue
            }
            return (cleaned, actionNeeded)
        }

        let firstCleaned = cleanInlineMarkdownForPreview(contentLines[0], maxChars: 170)
        return (firstCleaned.isEmpty ? nil : firstCleaned, actionNeeded)
    }

    func resolvedOutcomeSummary(
        conversationId: String,
        appDataDir: String,
        lastModifiedAt: Date,
        stepCount: Int
    ) -> (summary: String?, actionNeeded: String?) {
        guard !conversationId.isEmpty, stepCount > 0 else { return (nil, nil) }
        let modSec = Int64(lastModifiedAt.timeIntervalSince1970.rounded())
        if let hit = outcomeSummaryCache[conversationId],
           hit.modTimeSec == modSec && hit.stepCount == stepCount {
            return (hit.summary, hit.actionNeeded)
        }

        func storeAndReturn(_ summary: String?, _ actionNeeded: String?) -> (summary: String?, actionNeeded: String?) {
            if outcomeSummaryCache.count > 1600 {
                outcomeSummaryCache.removeAll(keepingCapacity: true)
            }
            outcomeSummaryCache[conversationId] = CachedOutcomeSummary(
                modTimeSec: modSec,
                stepCount: stepCount,
                summary: summary,
                actionNeeded: actionNeeded
            )
            return (summary, actionNeeded)
        }

        let searchDirs = appDataDir.isEmpty ? candidateDataDirs : [appDataDir]
        var transcriptPath: String?
        for dir in searchDirs {
            let candidate = "\(dir)/brain/\(conversationId)/.system_generated/logs/transcript.jsonl"
            if FileManager.default.fileExists(atPath: candidate) {
                transcriptPath = candidate
                break
            }
        }
        guard let path = transcriptPath, let fh = FileHandle(forReadingAtPath: path) else {
            return storeAndReturn(nil, nil)
        }
        defer { try? fh.close() }

        let fileSize = (try? fh.seekToEnd()) ?? 0
        let tailWindow: UInt64 = 32_768
        let startOffset = fileSize > tailWindow ? (fileSize - tailWindow) : 0
        try? fh.seek(toOffset: startOffset)

        guard let rawTailData = try? fh.readToEnd(), !rawTailData.isEmpty else {
            return storeAndReturn(nil, nil)
        }

        let alignedData: Data
        if startOffset > 0, let firstNewline = rawTailData.firstIndex(of: 0x0A) {
            let nextIdx = rawTailData.index(after: firstNewline)
            alignedData = rawTailData[nextIdx...]
        } else {
            alignedData = rawTailData
        }

        let tailString = String(decoding: alignedData, as: UTF8.self)
        let lines = tailString.components(separatedBy: "\n")

        for line in lines.reversed() where !line.isEmpty {
            guard line.contains("\"PLANNER_RESPONSE\"")
                || line.contains("\"USER_INPUT\"")
                || line.contains("\"ERROR_MESSAGE\"") else {
                continue
            }
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stepType = obj["type"] as? String else {
                continue
            }

            if stepType == "ERROR_MESSAGE" {
                return storeAndReturn(nil, nil)
            }
            if stepType == "USER_INPUT" {
                let raw = obj["content"] as? String ?? ""
                let cleaned = cleanUserInputContent(raw)
                if !cleaned.isEmpty {
                    let createdISO = obj["created_at"] as? String
                    if let createdISO,
                       let dt = parseSQLiteDate(createdISO),
                       abs(Date().timeIntervalSince(dt)) <= 180 {
                        VoiceVocabularyManager.shared.observeSubmittedAntigravityUserInput(
                            text: cleaned,
                            createdAtISO: createdISO
                        )
                    }
                    return storeAndReturn(nil, nil)
                }
                continue
            }
            if stepType == "PLANNER_RESPONSE" {
                var rawContent = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawContent.isEmpty {
                    let truncatedFields = obj["truncated_fields"] as? [String] ?? []
                    if truncatedFields.contains("content"),
                       let si = obj["step_index"] as? Int {
                        let fullPath = path.replacingOccurrences(of: "/transcript.jsonl", with: "/transcript_full.jsonl")
                        if let fullText = loadFullStepContents(from: fullPath, stepIndices: [si])[si]?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !fullText.isEmpty {
                            rawContent = fullText
                        }
                    }
                    let outcome = Self.extractScannableOutcome(from: rawContent)
                    return storeAndReturn(outcome.summary, outcome.actionNeeded)
                }
            }
        }

        return storeAndReturn(nil, nil)
    }

    private func enrichWithOutcomeSummary(
        _ chat: ChatActivity,
        updateCurrentActionWhenCompleted: Bool = false
    ) -> ChatActivity {
        if chat.isClaudeCode { return chat }
        guard chat.stepCount > 0 else { return chat }
        var copy = chat
        let outcome = resolvedOutcomeSummary(
            conversationId: chat.id,
            appDataDir: chat.appDataDir,
            lastModifiedAt: chat.lastModifiedAt,
            stepCount: chat.stepCount
        )
        copy.summaryText = outcome.summary
        copy.actionNeededText = outcome.actionNeeded
        if updateCurrentActionWhenCompleted, let s = outcome.summary, !s.isEmpty {
            copy.currentAction = s
        }
        return copy
    }

    /// Attaches a local file (uploaded from iPhone) directly into an Antigravity conversation via CDP `DOM.setFileInputFiles`.
    func attachFileToConversation(
        conversationId: String,
        projectId: String,
        filePath: String,
        caption: String,
        autoSend: Bool,
        model: String? = nil,
        forceSend: Bool? = nil
    ) async -> (ok: Bool, error: String?) {
        guard !conversationId.isEmpty else { return (false, "Empty conversationId") }
        guard FileManager.default.fileExists(atPath: filePath) else { return (false, "Uploaded file not found") }

        let resolvedProjectId = projectId.isEmpty
            ? (items.first(where: { $0.id == conversationId })?.projectId ?? "")
            : projectId

        let result = await Task.detached(priority: .userInitiated) {
            await Self.attachFileViaCDP(
                conversationId: conversationId,
                projectId: resolvedProjectId,
                filePath: filePath,
                caption: caption.trimmingCharacters(in: .whitespacesAndNewlines),
                autoSend: autoSend,
                model: model,
                forceSend: forceSend
            )
        }.value

        if result.ok {
            scheduleDebouncedRefresh(delay: 0.45)
        }
        return (result.ok, result.error)
    }

    /// Attaches a local file (uploaded from iPhone) directly into a brand-new Antigravity conversation via CDP.
    func attachFileToNewChat(
        projectId: String,
        filePath: String,
        caption: String,
        autoSend: Bool,
        resetNewChat: Bool,
        model: String? = nil
    ) async -> (ok: Bool, chatId: String?, error: String?) {
        guard FileManager.default.fileExists(atPath: filePath) else { return (false, nil, "Uploaded file not found") }

        let result = await Task.detached(priority: .userInitiated) {
            await Self.attachFileViaCDP(
                conversationId: "__new__",
                projectId: projectId,
                filePath: filePath,
                caption: caption.trimmingCharacters(in: .whitespacesAndNewlines),
                autoSend: autoSend,
                resetNewChat: resetNewChat,
                model: model
            )
        }.value

        if result.ok && autoSend {
            scheduleDebouncedRefresh(delay: 0.45)
        }
        return result
    }

    /// Creates a brand-new conversation inside a specific Antigravity project via CDP and submits the first prompt.
    func createChatInProject(projectId: String, text: String, model: String? = nil) async -> (ok: Bool, chatId: String?, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, nil, "Empty message")
        }

        let result = await Task.detached(priority: .userInitiated) {
            await Self.createChatViaCDP(projectId: projectId, text: trimmed, model: model)
        }.value

        if result.ok {
            scheduleDebouncedRefresh(delay: 0.35)
        }
        return result
    }

    /// Reads the currently active model and available models from the Antigravity composer via CDP.
    /// The model list is cached for 5 minutes so repeated calls only read the trigger button with zero UI flicker.
    func fetchAvailableModels(forceRefresh: Bool = false) async -> (ok: Bool, currentModel: String, models: [[String: Any]], error: String?) {
        let shouldScrapeList = forceRefresh || cachedModels.isEmpty || Date().timeIntervalSince(cachedModelsAt) > 300
        let existingList = cachedModels

        let res = await Task.detached(priority: .userInitiated) {
            await Self.fetchModelsViaCDP(scrapeList: shouldScrapeList)
        }.value

        if !res.models.isEmpty {
            cachedModels = res.models
            cachedModelsAt = Date()
            return (res.ok, res.currentModel, res.models, res.error)
        }
        return (res.ok, res.currentModel, existingList, res.error)
    }

    /// Passively reads the active model label from the composer trigger button without opening any dropdown menus.
    func fetchCurrentModelLabelPassive() async -> String {
        let res = await Task.detached(priority: .utility) {
            await Self.fetchModelsViaCDP(scrapeList: false)
        }.value
        return res.currentModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Switches the active model in the Antigravity composer via CDP.
    func selectModel(_ modelName: String) async -> (ok: Bool, currentModel: String?, error: String?) {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, nil, "Empty model name")
        }
        return await Task.detached(priority: .userInitiated) {
            await Self.selectModelViaCDP(modelName: trimmed)
        }.value
    }

    private static func buildClaudeQuotaGroupDict(iso: ISO8601DateFormatter) -> [String: Any]? {
        guard let acct = ClaudeCodeRuntime.shared.cachedCatalogSnapshot().account else { return nil }
        var buckets: [[String: Any]] = []
        if let fh = acct.fiveHour {
            let rem = max(0.0, min(1.0, 1.0 - fh.utilization))
            let resetIso = fh.resetsAtEpochSec.map { iso.string(from: Date(timeIntervalSince1970: $0)) } ?? ""
            buckets.append([
                "id": "claude_code_5h",
                "name": "5-Hour",
                "displayName": "Claude Code 5-Hour",
                "window": "5h",
                "remainingFraction": rem,
                "remainingPercent": Int((rem * 100.0).rounded()),
                "resetTime": resetIso
            ])
        }
        if let sd = acct.sevenDay {
            let rem = max(0.0, min(1.0, 1.0 - sd.utilization))
            let resetIso = sd.resetsAtEpochSec.map { iso.string(from: Date(timeIntervalSince1970: $0)) } ?? ""
            buckets.append([
                "id": "claude_code_weekly",
                "name": "Weekly",
                "displayName": "Claude Code Weekly",
                "window": "weekly",
                "remainingFraction": rem,
                "remainingPercent": Int((rem * 100.0).rounded()),
                "resetTime": resetIso
            ])
        }
        let planLabel = acct.subscriptionType ?? "Claude Code"
        if buckets.isEmpty {
            buckets.append([
                "id": "claude_code_ready",
                "name": planLabel,
                "displayName": "Claude Code · \(planLabel)",
                "window": "ready",
                "remainingFraction": 1.0,
                "remainingPercent": 100,
                "resetTime": ""
            ])
        }
        return [
            "id": "claude_code",
            "name": "Claude Code (\(planLabel))",
            "description": "Local Claude Code runtime quota windows",
            "buckets": buckets
        ]
    }

    /// Fetches account info, plan status, credits, and per-model quota limits directly from Antigravity's LanguageServerService.
    func fetchAccountStatus(forceRefresh: Bool = false) async -> [String: Any] {
        if !forceRefresh,
           let cached = cachedAccountStatus,
           Date().timeIntervalSince(cachedAccountStatusAt) < 15 {
            return cached
        }

        async let rawStatusTask = AntigravityLanguageServerClient.shared.fetchUserStatus()
        async let rawQuotaSummaryTask = AntigravityLanguageServerClient.shared.fetchUserQuotaSummary()

        guard let raw = await rawStatusTask,
              let userStatus = raw["userStatus"] as? [String: Any] else {
            _ = await rawQuotaSummaryTask
            if let cached = cachedAccountStatus {
                return cached
            }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            if let ccSnap = ClaudeCodeRuntime.shared.cachedCatalogSnapshot().account {
                var groups: [[String: Any]] = []
                if let ccGrp = Self.buildClaudeQuotaGroupDict(iso: iso) {
                    groups.append(ccGrp)
                }
                return [
                    "ok": true,
                    "account": [
                        "name": "Claude Code",
                        "email": ccSnap.organization ?? "",
                        "planName": ccSnap.subscriptionType ?? "Claude Code",
                        "tierName": ccSnap.subscriptionType ?? "Claude Code",
                        "tierDescription": "Local Claude Code fallback active (Antigravity Desktop is offline)"
                    ],
                    "modelQuotas": [[String: Any]](),
                    "quotaGroups": groups,
                    "fetchedAt": iso.string(from: Date())
                ]
            }
            return [
                "ok": false,
                "error": "Antigravity desktop app is not running or account status is unavailable"
            ]
        }
        let rawQuotaSummary = await rawQuotaSummaryTask

        let name = (userStatus["name"] as? String) ?? ""
        let email = (userStatus["email"] as? String) ?? ""

        var avatarBase64: String? = nil
        if var pic = userStatus["profilePictureUrl"] as? String, !pic.isEmpty {
            if let commaIdx = pic.firstIndex(of: ","), pic.hasPrefix("data:") {
                pic = String(pic[pic.index(after: commaIdx)...])
            }
            // Keep avatar payload reasonably compact (< 40 KB)
            if pic.count < 40_000 {
                avatarBase64 = pic
            }
        }

        let planStatus = userStatus["planStatus"] as? [String: Any] ?? [:]
        let planInfo = planStatus["planInfo"] as? [String: Any] ?? [:]
        let userTier = userStatus["userTier"] as? [String: Any] ?? [:]

        let planName = (planInfo["planName"] as? String) ?? ""
        let teamsTier = (planInfo["teamsTier"] as? String) ?? ""
        let tierName = (userTier["name"] as? String) ?? planName
        let tierDescription = (userTier["description"] as? String) ?? ""

        let availablePromptCredits = (planStatus["availablePromptCredits"] as? NSNumber)?.intValue
        let monthlyPromptCredits = (planInfo["monthlyPromptCredits"] as? NSNumber)?.intValue
        let availableFlowCredits = (planStatus["availableFlowCredits"] as? NSNumber)?.intValue
        let monthlyFlowCredits = (planInfo["monthlyFlowCredits"] as? NSNumber)?.intValue

        var features: [String] = []
        if (planInfo["browserEnabled"] as? Bool) == true { features.append("Browser") }
        if (planInfo["cascadeWebSearchEnabled"] as? Bool) == true { features.append("Web Search") }
        if (planInfo["knowledgeBaseEnabled"] as? Bool) == true { features.append("Knowledge Base") }
        if let teamCfg = planInfo["defaultTeamConfig"] as? [String: Any],
           (teamCfg["allowMcpServers"] as? Bool) == true {
            features.append("MCP Servers")
        }
        if (planInfo["canAllowCascadeInBackground"] as? Bool) == true { features.append("Background Agents") }
        if (planInfo["cascadeCanAutoRunCommands"] as? Bool) == true { features.append("Auto-Run Commands") }

        var accountDict: [String: Any] = [
            "name": name,
            "email": email,
            "planName": planName,
            "teamsTier": teamsTier,
            "tierName": tierName,
            "tierDescription": tierDescription,
            "features": features
        ]
        if let avatarBase64 { accountDict["avatarBase64"] = avatarBase64 }
        if let availablePromptCredits { accountDict["availablePromptCredits"] = availablePromptCredits }
        if let monthlyPromptCredits { accountDict["monthlyPromptCredits"] = monthlyPromptCredits }
        if let availableFlowCredits { accountDict["availableFlowCredits"] = availableFlowCredits }
        if let monthlyFlowCredits { accountDict["monthlyFlowCredits"] = monthlyFlowCredits }

        // Parse & group model quotas by base model family while preserving Antigravity's recommended sort order
        let modelConfigData = userStatus["cascadeModelConfigData"] as? [String: Any] ?? [:]
        let rawConfigs = modelConfigData["clientModelConfigs"] as? [[String: Any]] ?? []
        let rawSorts = modelConfigData["clientModelSorts"] as? [[String: Any]] ?? []

        var sortOrder: [String: Int] = [:]
        var sortIdx = 0
        for sortEntry in rawSorts {
            let groups = sortEntry["groups"] as? [[String: Any]] ?? []
            for grp in groups {
                let labels = grp["modelLabels"] as? [String] ?? []
                for label in labels {
                    if sortOrder[label] == nil {
                        sortOrder[label] = sortIdx
                        sortIdx += 1
                    }
                }
            }
        }

        let sortedConfigs = rawConfigs.sorted { a, b in
            let la = (a["label"] as? String) ?? ""
            let lb = (b["label"] as? String) ?? ""
            let ia = sortOrder[la] ?? Int.max
            let ib = sortOrder[lb] ?? Int.max
            if ia != ib { return ia < ib }
            return la < lb
        }

        struct FamilyBucket {
            let baseName: String
            var efforts: [String]
            var remainingFraction: Double
            var resetTime: String
            var tagTitle: String?
            var tagDescription: String?
            var isRecommended: Bool
        }

        let effortSuffixes = ["Low", "Medium", "High", "XHigh"]
        var familyOrder: [String] = []
        var families: [String: FamilyBucket] = [:]

        func splitLabel(_ label: String) -> (base: String, effort: String?) {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            for effort in effortSuffixes {
                let suffix = " (\(effort))"
                if trimmed.hasSuffix(suffix) {
                    let base = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    return (base, effort)
                }
            }
            return (trimmed, nil)
        }

        for cfg in sortedConfigs {
            guard let label = cfg["label"] as? String, !label.isEmpty else { continue }
            let quotaInfo = cfg["quotaInfo"] as? [String: Any] ?? [:]
            let fraction = (quotaInfo["remainingFraction"] as? NSNumber)?.doubleValue ?? 1.0
            let clampedFraction = max(0.0, min(1.0, fraction))
            let resetTime = (quotaInfo["resetTime"] as? String) ?? ""
            let tagTitle = cfg["tagTitle"] as? String
            let tagDesc = cfg["tagDescription"] as? String
            let isRec = (cfg["isRecommended"] as? Bool) ?? false

            let parsed = splitLabel(label)
            if var bucket = families[parsed.base] {
                if let eff = parsed.effort, !bucket.efforts.contains(eff) {
                    bucket.efforts.append(eff)
                }
                if clampedFraction < bucket.remainingFraction {
                    bucket.remainingFraction = clampedFraction
                }
                if bucket.resetTime.isEmpty && !resetTime.isEmpty {
                    bucket.resetTime = resetTime
                }
                if bucket.tagTitle == nil, let tagTitle, !tagTitle.isEmpty {
                    bucket.tagTitle = tagTitle
                }
                if bucket.tagDescription == nil, let tagDesc, !tagDesc.isEmpty {
                    bucket.tagDescription = tagDesc
                }
                bucket.isRecommended = bucket.isRecommended || isRec
                families[parsed.base] = bucket
            } else {
                familyOrder.append(parsed.base)
                families[parsed.base] = FamilyBucket(
                    baseName: parsed.base,
                    efforts: parsed.effort.map { [$0] } ?? [],
                    remainingFraction: clampedFraction,
                    resetTime: resetTime,
                    tagTitle: (tagTitle?.isEmpty == false) ? tagTitle : nil,
                    tagDescription: (tagDesc?.isEmpty == false) ? tagDesc : nil,
                    isRecommended: isRec
                )
            }
        }

        let effortRank: [String: Int] = ["Low": 0, "Medium": 1, "High": 2, "XHigh": 3]
        var modelQuotas: [[String: Any]] = []
        for baseName in familyOrder {
            guard let bucket = families[baseName] else { continue }
            let orderedEfforts = bucket.efforts.sorted { (effortRank[$0] ?? 99) < (effortRank[$1] ?? 99) }
            let pct = Int((bucket.remainingFraction * 100.0).rounded())
            var item: [String: Any] = [
                "id": baseName,
                "name": baseName,
                "efforts": orderedEfforts,
                "remainingFraction": bucket.remainingFraction,
                "remainingPercent": pct,
                "resetTime": bucket.resetTime,
                "isRecommended": bucket.isRecommended
            ]
            if let tag = bucket.tagTitle { item["tagTitle"] = tag }
            if let desc = bucket.tagDescription { item["tagDescription"] = desc }
            modelQuotas.append(item)
        }

        // Parse grouped weekly & 5-hour quota buckets from RetrieveUserQuotaSummary
        var quotaGroups: [[String: Any]] = []
        var quotaSummaryDescription: String? = nil
        if let summaryResp = (rawQuotaSummary?["response"] as? [String: Any]) ?? rawQuotaSummary {
            if let desc = summaryResp["description"] as? String, !desc.isEmpty {
                quotaSummaryDescription = desc
            }
            let rawGroups = summaryResp["groups"] as? [[String: Any]] ?? []
            for grp in rawGroups {
                guard let groupName = grp["displayName"] as? String, !groupName.isEmpty else { continue }
                let groupDesc = (grp["description"] as? String) ?? ""
                let rawBuckets = grp["buckets"] as? [[String: Any]] ?? []
                var buckets: [[String: Any]] = []
                for b in rawBuckets {
                    let bucketId = (b["bucketId"] as? String) ?? UUID().uuidString
                    let displayName = (b["displayName"] as? String) ?? ""
                    let window = (b["window"] as? String) ?? ""
                    let resetTime = (b["resetTime"] as? String) ?? ""
                    let rawFraction: Double
                    if let num = b["remainingFraction"] as? NSNumber {
                        rawFraction = num.doubleValue
                    } else {
                        // In proto3 JSON, 0 is omitted; if a resetTime is present, the bucket is exhausted (0%).
                        rawFraction = resetTime.isEmpty ? 1.0 : 0.0
                    }
                    let clamped = max(0.0, min(1.0, rawFraction))
                    let pct = Int((clamped * 100.0).rounded())
                    let shortName: String
                    switch window.lowercased() {
                    case "weekly":
                        shortName = "Weekly"
                    case "5h":
                        shortName = "5-Hour"
                    default:
                        shortName = displayName.isEmpty ? window : displayName
                    }
                    var bucketDict: [String: Any] = [
                        "id": bucketId,
                        "name": shortName,
                        "displayName": displayName,
                        "window": window,
                        "remainingFraction": clamped,
                        "remainingPercent": pct,
                        "resetTime": resetTime
                    ]
                    if let bDesc = b["description"] as? String, !bDesc.isEmpty {
                        bucketDict["description"] = bDesc
                    }
                    buckets.append(bucketDict)
                }
                if !buckets.isEmpty {
                    var groupDict: [String: Any] = [
                        "id": groupName,
                        "name": groupName,
                        "buckets": buckets
                    ]
                    if !groupDesc.isEmpty {
                        groupDict["description"] = groupDesc
                    }
                    quotaGroups.append(groupDict)
                }
            }
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let ccGroup = Self.buildClaudeQuotaGroupDict(iso: iso) {
            quotaGroups.append(ccGroup)
        }
        var result: [String: Any] = [
            "ok": true,
            "account": accountDict,
            "modelQuotas": modelQuotas,
            "quotaGroups": quotaGroups,
            "fetchedAt": iso.string(from: Date())
        ]
        if let quotaSummaryDescription {
            result["quotaSummaryDescription"] = quotaSummaryDescription
        }
        cachedAccountStatus = result
        cachedAccountStatusAt = Date()
        return result
    }

    /// Discovers built-in Antigravity slash commands, installed skills (global, plugin, built-in, and project workspace),
    /// and workflows so iPhone / Web UI can render a native `/` autocomplete menu.
    func fetchSlashCommands(projectId: String? = nil) -> [[String: Any]] {
        var workspacePath: String? = nil
        var projectDisplayName: String = ""
        if let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pid.isEmpty, pid != "outside-of-project", pid != "Global" {
            if let match = items.first(where: { $0.projectId == pid || $0.projectName == pid }),
               let wp = match.workspacePath, !wp.isEmpty {
                workspacePath = wp
                projectDisplayName = match.projectName
            } else if let configured = configuredProject(for: pid),
                      let wp = configured.workspacePath, !wp.isEmpty {
                workspacePath = wp
                projectDisplayName = configured.name
            } else {
                let groups = fetchProjectsWithChats(maxPerProject: 2)
                if let group = groups.first(where: { $0.projectId == pid || $0.name == pid }) {
                    if let wp = group.workspacePath, !wp.isEmpty {
                        workspacePath = wp
                        projectDisplayName = group.name
                    } else if let wp = group.chats.compactMap({ $0.chat.workspacePath }).first(where: { !$0.isEmpty }) {
                        workspacePath = wp
                        projectDisplayName = group.name
                    }
                }
            }
        }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        func parseFrontmatter(at filePath: String) -> (name: String?, description: String?) {
            guard let raw = try? String(contentsOfFile: filePath, encoding: .utf8) else {
                return (nil, nil)
            }
            let lines = raw.components(separatedBy: .newlines)
            guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
                return (nil, nil)
            }
            var parsedName: String? = nil
            var parsedDesc: String? = nil
            var i = 1
            while i < lines.count {
                let line = lines[i]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "---" { break }
                if trimmed.lowercased().hasPrefix("name:") {
                    var val = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if !val.isEmpty { parsedName = val }
                } else if trimmed.lowercased().hasPrefix("description:") {
                    var val = String(trimmed.dropFirst(12)).trimmingCharacters(in: .whitespaces)
                    val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if val == ">" || val == "|" || val.isEmpty {
                        var parts: [String] = []
                        var j = i + 1
                        while j < lines.count && (lines[j].hasPrefix(" ") || lines[j].hasPrefix("\t")) {
                            let piece = lines[j].trimmingCharacters(in: .whitespaces)
                            if !piece.isEmpty { parts.append(piece) }
                            j += 1
                        }
                        if !parts.isEmpty { parsedDesc = parts.joined(separator: " ") }
                    } else {
                        parsedDesc = val
                    }
                }
                i += 1
            }
            return (parsedName, parsedDesc)
        }

        func discoverSkills(in rootDir: String, source: String, icon: String) -> [[String: Any]] {
            guard fm.fileExists(atPath: rootDir) else { return [] }
            guard let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: rootDir),
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }

            var found: [[String: Any]] = []
            for case let fileURL as URL in enumerator {
                guard fileURL.lastPathComponent == "SKILL.md" else { continue }
                let meta = parseFrontmatter(at: fileURL.path)
                let fallbackName = fileURL.deletingLastPathComponent().lastPathComponent
                let name = (meta.name?.isEmpty == false ? meta.name! : fallbackName)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name != "skills" else { continue }
                let desc = (meta.description ?? "Skill \(name)").trimmingCharacters(in: .whitespacesAndNewlines)
                found.append([
                    "id": "skill:\(name)",
                    "name": name,
                    "description": desc,
                    "category": "skill",
                    "source": source,
                    "icon": icon
                ])
            }
            return found
        }

        func discoverWorkflows(in rootDir: String, source: String) -> [[String: Any]] {
            guard fm.fileExists(atPath: rootDir),
                  let entries = try? fm.contentsOfDirectory(atPath: rootDir) else { return [] }
            var found: [[String: Any]] = []
            for entry in entries where entry.hasSuffix(".md") {
                let fullPath = (rootDir as NSString).appendingPathComponent(entry)
                let meta = parseFrontmatter(at: fullPath)
                let stem = (entry as NSString).deletingPathExtension
                let name = (meta.name?.isEmpty == false ? meta.name! : stem)
                let desc = (meta.description ?? "Workflow /\(name)").trimmingCharacters(in: .whitespacesAndNewlines)
                found.append([
                    "id": "workflow:\(name)",
                    "name": name,
                    "description": desc,
                    "category": "workflow",
                    "source": source,
                    "icon": "arrow.triangle.branch"
                ])
            }
            return found
        }

        // 1. Built-in Antigravity slash commands
        let builtInCommands: [[String: Any]] = [
            ["id": "cmd:goal", "name": "goal", "description": "Run until the specified goal is completely finished.", "category": "command", "source": "", "icon": "timer"],
            ["id": "cmd:compact", "name": "compact", "description": "Compact the conversation now (summarize history to free up context).", "category": "command", "source": "", "icon": "arrow.down.right.and.arrow.up.left"],
            ["id": "cmd:schedule", "name": "schedule", "description": "Run an instruction on a recurring schedule or as a one-time timer.", "category": "command", "source": "", "icon": "clock"],
            ["id": "cmd:browser", "name": "browser", "description": "Invoke a browser agent for web tasks.", "category": "command", "source": "", "icon": "globe"],
            ["id": "cmd:plan", "name": "plan", "description": "Plan carefully before executing a task.", "category": "command", "source": "", "icon": "list.bullet.rectangle"],
            ["id": "cmd:grill-me", "name": "grill-me", "description": "Interview me to align on a plan.", "category": "command", "source": "", "icon": "bubble.left.and.text.bubble.right"],
            ["id": "cmd:teamwork-preview", "name": "teamwork-preview", "description": "Invoke a team of agents to autonomously tackle a project.", "category": "command", "source": "", "icon": "person.3"],
            ["id": "cmd:learn", "name": "learn", "description": "Reflect on recent successes or corrections to capture reusable rules.", "category": "command", "source": "", "icon": "lightbulb"],
            ["id": "cmd:boost", "name": "boost", "description": "Deep thinking, strategic planning, and rigorous verification.", "category": "command", "source": "", "icon": "bolt.fill"]
        ]

        // 2. Discover skills & workflows in priority order (project > global > plugins > built-in)
        var discovered: [[String: Any]] = []

        if let wp = workspacePath {
            let label = projectDisplayName.isEmpty ? "Project" : projectDisplayName
            discovered.append(contentsOf: discoverSkills(in: "\(wp)/.agents/skills", source: label, icon: "chevron.left.forwardslash.chevron.right"))
            discovered.append(contentsOf: discoverSkills(in: "\(wp)/.agent/skills", source: label, icon: "chevron.left.forwardslash.chevron.right"))
            discovered.append(contentsOf: discoverWorkflows(in: "\(wp)/.agents/workflows", source: label))
            discovered.append(contentsOf: discoverWorkflows(in: "\(wp)/.agent/workflows", source: label))
        }

        discovered.append(contentsOf: discoverSkills(in: "\(home)/.gemini/config/skills", source: "Global", icon: "chevron.left.forwardslash.chevron.right"))
        discovered.append(contentsOf: discoverWorkflows(in: "\(home)/.gemini/antigravity/global_workflows", source: "Workflow"))

        // Plugins under ~/.gemini/config/plugins/<plugin-name>
        let pluginsRoot = "\(home)/.gemini/config/plugins"
        if let pluginDirs = try? fm.contentsOfDirectory(atPath: pluginsRoot) {
            for pluginDir in pluginDirs where !pluginDir.hasPrefix(".") {
                let pluginPath = "\(pluginsRoot)/\(pluginDir)"
                var pluginDisplay = pluginDir
                    .replacingOccurrences(of: "-plugin", with: "")
                    .replacingOccurrences(of: "-", with: " ")
                    .capitalized
                if let manifestData = try? Data(contentsOf: URL(fileURLWithPath: "\(pluginPath)/plugin.json")),
                   let manifest = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
                   let displayName = (manifest["displayName"] as? String) ?? (manifest["name"] as? String),
                   !displayName.isEmpty {
                    pluginDisplay = displayName
                }
                discovered.append(contentsOf: discoverSkills(in: "\(pluginPath)/skills", source: pluginDisplay, icon: "chevron.left.forwardslash.chevron.right"))
            }
        }

        discovered.append(contentsOf: discoverSkills(in: "\(home)/.gemini/antigravity/builtin/skills", source: "", icon: "chevron.left.forwardslash.chevron.right"))

        // Deduplicate by lowercase name while keeping highest-priority definition
        var seen = Set<String>()
        var result: [[String: Any]] = []

        // Built-in slash commands first for instant access on mobile
        for item in builtInCommands {
            let key = (item["name"] as? String ?? "").lowercased()
            if !key.isEmpty && !seen.contains(key) {
                seen.insert(key)
                result.append(item)
            }
        }

        // Skills & workflows sorted alphabetically
        let sortedDiscovered = discovered.sorted {
            let a = ($0["name"] as? String ?? "").lowercased()
            let b = ($1["name"] as? String ?? "").lowercased()
            return a < b
        }
        for item in sortedDiscovered {
            let key = (item["name"] as? String ?? "").lowercased()
            if !key.isEmpty && !seen.contains(key) {
                seen.insert(key)
                result.append(item)
            }
        }

        return result
    }

    private func isLocallyArchived(_ id: String) -> Bool {
        guard let entry = localArchiveOverrides[id] else { return false }
        if Date().timeIntervalSince(entry.at) > 20.0 {
            localArchiveOverrides.removeValue(forKey: id)
            return false
        }
        return entry.archived
    }

    private func isLocallyDeleted(_ id: String) -> Bool {
        guard let deletedAt = locallyDeletedIds[id] else { return false }
        if Date().timeIntervalSince(deletedAt) > 25.0 {
            locallyDeletedIds.removeValue(forKey: id)
            return false
        }
        return true
    }

    private func activeDeletedIds() -> Set<String> {
        let now = Date()
        locallyDeletedIds = locallyDeletedIds.filter { now.timeIntervalSince($0.value) <= 25.0 }
        return Set(locallyDeletedIds.keys)
    }

    private func invalidateIdleSQLiteQueryTTLs() {
        lastRecentIdleFetchUptime = 0
        lastTodayIdleFetchUptime = 0
        lastRecentIdleCountUptime = 0
        lastArchivedCountUptime = 0
        lastPinnedChatsFetchUptime = 0
        lastLabeledChatsFetchUptime = 0
        cachedProjectsUptimeByKey.removeAll()
    }

    private func invalidateArchiveCaches() {
        cachedRecentIdleChats = []
        cachedTodayIdleChats = []
        cachedRecentIdleCount = nil
        cachedAllIdleChatsForPaging = nil
        cachedProjectsByKey = [:]
        cachedArchivedCount = nil
        cachedPinnedChats = []
        cachedLabeledChats = []
        cachedAnnotationMeta = nil
        lastAnnotationMetaScanUptime = 0
        cachedArchivedRawByDB.removeAll()
        invalidateIdleSQLiteQueryTTLs()
    }

    // MARK: - Pinned Conversations Sync (Antigravity Desktop <-> Mobile)

    /// Parses a `.pbtxt` conversation annotation file outside quoted string literals
    /// to detect `pinned:true`, `archived:true`, and unarchive timestamps (`archived:false` + `archival_status_timestamp`)
    /// without false positives from chat titles.
    private static func parseAnnotationFlags(from text: String) -> (isPinned: Bool, isArchived: Bool, restoredAt: Date?) {
        // Strip double-quoted string literals (handling escaped quotes) so words inside `title:"..."` never match
        var stripped = ""
        stripped.reserveCapacity(text.count)
        var inQuotes = false
        var escaped = false
        for ch in text {
            if inQuotes {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inQuotes = false
                }
            } else {
                if ch == "\"" {
                    inQuotes = true
                    stripped.append(" ")
                } else {
                    stripped.append(ch)
                }
            }
        }

        func hasBoolValue(_ key: String, expected: String) -> Bool {
            var searchStart = stripped.startIndex
            while let range = stripped.range(of: key, range: searchStart..<stripped.endIndex) {
                let validStart: Bool = {
                    guard range.lowerBound > stripped.startIndex else { return true }
                    let prev = stripped[stripped.index(before: range.lowerBound)]
                    return prev.isWhitespace || prev == "{" || prev == "}" || prev == ";"
                }()
                if validStart {
                    var idx = range.upperBound
                    while idx < stripped.endIndex && (stripped[idx] == " " || stripped[idx] == "\t") {
                        idx = stripped.index(after: idx)
                    }
                    if idx < stripped.endIndex && stripped[idx] == ":" {
                        idx = stripped.index(after: idx)
                        while idx < stripped.endIndex && (stripped[idx] == " " || stripped[idx] == "\t") {
                            idx = stripped.index(after: idx)
                        }
                        let rest = stripped[idx...]
                        if rest.hasPrefix(expected) {
                            let afterVal = stripped.index(idx, offsetBy: expected.count, limitedBy: stripped.endIndex) ?? stripped.endIndex
                            if afterVal == stripped.endIndex || (!stripped[afterVal].isLetter && !stripped[afterVal].isNumber && stripped[afterVal] != "_") {
                                return true
                            }
                        }
                    }
                }
                searchStart = range.upperBound
            }
            return false
        }

        func extractInt64(_ fieldName: String, in slice: Substring) -> Int64? {
            var searchStart = slice.startIndex
            while let range = slice.range(of: fieldName, range: searchStart..<slice.endIndex) {
                let validStart: Bool = {
                    guard range.lowerBound > slice.startIndex else { return true }
                    let prev = slice[slice.index(before: range.lowerBound)]
                    return prev.isWhitespace || prev == "{" || prev == "}" || prev == ";"
                }()
                if validStart {
                    var idx = range.upperBound
                    while idx < slice.endIndex && (slice[idx] == " " || slice[idx] == "\t") {
                        idx = slice.index(after: idx)
                    }
                    if idx < slice.endIndex && slice[idx] == ":" {
                        idx = slice.index(after: idx)
                        while idx < slice.endIndex && (slice[idx] == " " || slice[idx] == "\t") {
                            idx = slice.index(after: idx)
                        }
                        let numStart = idx
                        while idx < slice.endIndex && slice[idx].isASCII && slice[idx].isNumber {
                            idx = slice.index(after: idx)
                        }
                        if idx > numStart, let value = Int64(slice[numStart..<idx]) {
                            return value
                        }
                    }
                }
                searchStart = range.upperBound
            }
            return nil
        }

        func parseArchivalStatusTimestamp() -> Date? {
            let key = "archival_status_timestamp"
            var searchStart = stripped.startIndex
            while let range = stripped.range(of: key, range: searchStart..<stripped.endIndex) {
                let validStart: Bool = {
                    guard range.lowerBound > stripped.startIndex else { return true }
                    let prev = stripped[stripped.index(before: range.lowerBound)]
                    return prev.isWhitespace || prev == "{" || prev == "}" || prev == ";"
                }()
                if validStart,
                   let openBrace = stripped[range.upperBound...].firstIndex(of: "{"),
                   let closeBrace = stripped[openBrace...].firstIndex(of: "}") {
                    let block = stripped[openBrace...closeBrace]
                    if let secs = extractInt64("seconds", in: block), secs > 0 {
                        let nanos = extractInt64("nanos", in: block) ?? 0
                        return Date(timeIntervalSince1970: TimeInterval(secs) + TimeInterval(nanos) / 1_000_000_000.0)
                    }
                }
                searchStart = range.upperBound
            }
            return nil
        }

        let isPinned = hasBoolValue("pinned", expected: "true")
        let isArchived = hasBoolValue("archived", expected: "true")
        let restoredAt: Date? = (!isArchived && hasBoolValue("archived", expected: "false"))
            ? parseArchivalStatusTimestamp()
            : nil
        return (isPinned, isArchived, restoredAt)
    }

    /// Reads Desktop's custom `pinned_conversations_order` from `app_storage.json` (mtime-cached).
    private func readDesktopPinnedOrder() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidatePaths = [
            "\(home)/Library/Application Support/Antigravity/app_storage.json",
            "\(home)/Library/Application Support/Antigravity 2/app_storage.json",
            "\(home)/Library/Application Support/Antigravity-2/app_storage.json"
        ]
        let fm = FileManager.default
        guard let storagePath = candidatePaths.first(where: { fm.fileExists(atPath: $0) }) else {
            return cachedPinnedOrder
        }

        let url = URL(fileURLWithPath: storagePath)
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let mtime, let prevMTime = cachedPinnedOrderMTime, mtime == prevMTime {
            return cachedPinnedOrder
        }

        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return cachedPinnedOrder
        }

        var parsed: [String] = []
        if let rawStr = root["pinned_conversations_order"] as? String,
           let rawData = rawStr.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: rawData) as? [String] {
            parsed = arr.filter { !$0.isEmpty }
        } else if let arr = root["pinned_conversations_order"] as? [String] {
            parsed = arr.filter { !$0.isEmpty }
        }

        cachedPinnedOrder = parsed
        cachedPinnedOrderMTime = mtime
        return parsed
    }

    /// Scans `~/.gemini/antigravity/annotations/*.pbtxt` using a 2.0s monotonic directory TTL + per-file mtime cache.
    private func scanAnnotationMetadata() -> (pinnedIds: Set<String>, restoredAt: [String: Date]) {
        let nowUp = ProcessInfo.processInfo.systemUptime
        if let meta = cachedAnnotationMeta, (nowUp - lastAnnotationMetaScanUptime) < 2.0 {
            return meta
        }

        let fm = FileManager.default
        var pinned = Set<String>()
        var restored: [String: Date] = [:]
        var seenPaths = Set<String>()

        for dataDir in candidateDataDirs {
            let annDirURL = URL(fileURLWithPath: "\(dataDir)/annotations", isDirectory: true)
            guard fm.fileExists(atPath: annDirURL.path),
                  let entries = try? fm.contentsOfDirectory(
                    at: annDirURL,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }

            for url in entries where url.pathExtension == "pbtxt" {
                let path = url.path
                seenPaths.insert(path)
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast

                let flags: (isPinned: Bool, isArchived: Bool, restoredAt: Date?)
                if let cached = annotationPinCache[path], cached.mtime == mtime {
                    flags = (cached.isPinned, cached.isArchived, cached.restoredAt)
                } else {
                    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                    flags = Self.parseAnnotationFlags(from: text)
                    annotationPinCache[path] = (
                        mtime: mtime,
                        isPinned: flags.isPinned,
                        isArchived: flags.isArchived,
                        restoredAt: flags.restoredAt
                    )
                }

                let chatId = url.deletingPathExtension().lastPathComponent
                guard !chatId.isEmpty else { continue }

                if flags.isPinned && !flags.isArchived {
                    pinned.insert(chatId)
                }
                if !flags.isArchived, let restoredTs = flags.restoredAt {
                    if let existing = restored[chatId] {
                        if restoredTs > existing { restored[chatId] = restoredTs }
                    } else {
                        restored[chatId] = restoredTs
                    }
                }
            }
        }

        // Prune removed annotation files from cache
        if annotationPinCache.count > seenPaths.count + 32 {
            annotationPinCache = annotationPinCache.filter { seenPaths.contains($0.key) }
        }

        let res = (pinnedIds: pinned, restoredAt: restored)
        cachedAnnotationMeta = res
        lastAnnotationMetaScanUptime = nowUp
        return res
    }

    private func readAnnotationPinnedIds() -> Set<String> {
        scanAnnotationMetadata().pinnedIds
    }

    /// Returns timestamps for conversations that were restored from archive (`archived:false` + `archival_status_timestamp`),
    /// combined with immediate in-memory overrides from mobile unarchive calls so restored chats immediately surface in Recent.
    private func effectiveRestoredTimestamps() -> [String: Date] {
        var restored = scanAnnotationMetadata().restoredAt
        let now = Date()
        localRestoredAt = localRestoredAt.filter { now.timeIntervalSince($0.value) <= 60.0 }
        for (id, ts) in localRestoredAt {
            if let existing = restored[id] {
                if ts > existing { restored[id] = ts }
            } else {
                restored[id] = ts
            }
        }
        let deletedIds = activeDeletedIds()
        for id in deletedIds {
            restored.removeValue(forKey: id)
        }
        for (id, arch) in localArchiveOverrides where arch.archived && now.timeIntervalSince(arch.at) <= 20.0 {
            restored.removeValue(forKey: id)
        }
        return restored
    }

    private func effectiveRecencyDate(for id: String, lastModifiedAt: Date, restoredTimestamps: [String: Date]) -> Date {
        if let restored = restoredTimestamps[id], restored > lastModifiedAt {
            return restored
        }
        return lastModifiedAt
    }

    /// Returns all currently pinned (and non-archived, non-deleted) conversation IDs,
    /// combining Antigravity Desktop's annotations with any recent local mobile overrides.
    func effectivePinnedIds() -> Set<String> {
        var pinned = readAnnotationPinnedIds()
        pinned.formUnion(ClaudeCodeMonitor.shared.pinnedIds)
        let now = Date()
        localPinOverrides = localPinOverrides.filter { now.timeIntervalSince($0.value.at) <= 20.0 }
        for (id, entry) in localPinOverrides {
            if entry.pinned {
                pinned.insert(id)
            } else {
                pinned.remove(id)
            }
        }
        let deletedIds = activeDeletedIds()
        for id in deletedIds {
            pinned.remove(id)
        }
        for (id, arch) in localArchiveOverrides where arch.archived && now.timeIntervalSince(arch.at) <= 20.0 {
            pinned.remove(id)
        }
        return pinned
    }

    func isChatPinned(_ conversationId: String) -> Bool {
        guard !conversationId.isEmpty else { return false }
        return effectivePinnedIds().contains(conversationId)
    }

    /// Lightweight ordered signature of pinned conversations used to trigger instant SSE pushes
    /// whenever the user pins, unpins, or reorders chats on Antigravity Desktop.
    private func orderedPinnedSignature() -> [String] {
        let pinnedSet = effectivePinnedIds()
        guard !pinnedSet.isEmpty else { return [] }
        let desktopOrder = readDesktopPinnedOrder()
        let listed = desktopOrder.filter { pinnedSet.contains($0) }
        let listedSet = Set(listed)
        let unlisted = pinnedSet.subtracting(listedSet).sorted()
        return unlisted + listed
    }

    /// Looks up a single conversation by `conversationId` across live active chats and SQLite summaries
    /// so deep-linked push notifications can immediately resolve full metadata even outside top-20 recent chats.
    func fetchChatById(_ conversationId: String) -> (chat: ChatActivity, isIdle: Bool)? {
        let cleanId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return nil }
        if ClaudeCodeMonitor.isClaudeChatId(cleanId) {
            return ClaudeCodeMonitor.shared.fetchChatById(cleanId)
        }
        let deletedIds = activeDeletedIds()
        guard !deletedIds.contains(cleanId) else { return nil }
        let pinnedSet = effectivePinnedIds()

        if var active = items.first(where: { $0.id == cleanId }) {
            if pinnedSet.contains(cleanId) {
                active.isPinned = true
            }
            return (active, false)
        }

        var bestIdle: ChatActivity?
        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 600)

            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE conversation_id = ?
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleanId, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            guard sqlite3_step(stmt) == SQLITE_ROW else { continue }

            let id = columnString(stmt, 0)
            guard !id.isEmpty else { continue }
            let title = columnString(stmt, 1)
            let preview = columnString(stmt, 2)
            let stepCount = Int(sqlite3_column_int(stmt, 3))
            let workspaceUris = columnString(stmt, 4)
            let projectId = columnString(stmt, 5)
            let inputTimeStr = columnString(stmt, 6)
            let modTimeStr = columnString(stmt, 7)
            let modDate = parseSQLiteDate(modTimeStr) ?? Date()

            let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
            let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? title
                : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

            let activity = ChatActivity(
                id: id,
                title: resolvedTitle,
                projectName: projectName,
                projectId: projectId,
                workspacePath: workspacePath,
                stepCount: stepCount,
                activeSubagents: 0,
                currentAction: "Idle",
                actionIcon: "bubble.left",
                phase: .completed(finishedAt: modDate),
                startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                lastModifiedAt: modDate,
                appDataDir: dataDir,
                isPinned: pinnedSet.contains(id)
            )
            if let prev = bestIdle {
                if activity.lastModifiedAt > prev.lastModifiedAt {
                    bestIdle = activity
                }
            } else {
                bestIdle = activity
            }
        }

        if let bestIdle {
            return (enrichWithOutcomeSummary(bestIdle), true)
        }
        return nil
    }

    /// Fetches full `ChatActivity` entries for ALL pinned conversations (even older ones outside top 20 recent),
    /// ordered identically to Antigravity Desktop's Pinned section.
    func fetchPinnedChats() -> [(chat: ChatActivity, isIdle: Bool)] {
        let pinnedSet = effectivePinnedIds()
        guard !pinnedSet.isEmpty else {
            cachedPinnedChats = []
            lastPinnedChatsFetchUptime = 0
            return []
        }

        let nowUp = ProcessInfo.processInfo.systemUptime
        if !cachedPinnedChats.isEmpty && (nowUp - lastPinnedChatsFetchUptime) < 2.5 {
            let liveById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            return cachedPinnedChats.map { entry in
                if var live = liveById[entry.chat.id] {
                    live.isPinned = true
                    return (live, false)
                }
                return entry
            }
        }

        let deletedIds = activeDeletedIds()
        var resolvedById: [String: (chat: ChatActivity, isIdle: Bool)] = [:]
        var allArchivedIds = Set<String>()
        var hadReadFailure = false

        // 1. Seed with any pinned chats currently active / waiting / completed (Antigravity + Claude Code)
        for var active in items where pinnedSet.contains(active.id) && !deletedIds.contains(active.id) && !isLocallyArchived(active.id) {
            active.isPinned = true
            resolvedById[active.id] = (active, false)
        }
        for cid in pinnedSet where ClaudeCodeMonitor.isClaudeChatId(cid) && resolvedById[cid] == nil {
            if var found = ClaudeCodeMonitor.shared.fetchChatById(cid),
               found.chat.currentAction != "Archived" {
                found.chat.isPinned = true
                resolvedById[cid] = found
            }
        }

        // 2. Query SQLite for all remaining pinned IDs (including older chats from weeks/months ago)
        let remainingIds = Array(pinnedSet.subtracting(resolvedById.keys))
        if !remainingIds.isEmpty {
            for dataDir in candidateDataDirs {
                let dbPath = "\(dataDir)/conversation_summaries.db"
                guard FileManager.default.fileExists(atPath: dbPath) else { continue }

                var db: OpaquePointer?
                guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                    if let db { sqlite3_close(db) }
                    hadReadFailure = true
                    continue
                }
                defer { sqlite3_close(db) }
                sqlite3_busy_timeout(db, 45)

                let archivedIds = archivedConversationIds(in: db)
                allArchivedIds.formUnion(archivedIds)

                let toQuery = remainingIds.filter { !archivedIds.contains($0) && !deletedIds.contains($0) }
                guard !toQuery.isEmpty else { continue }

                let placeholders = Array(repeating: "?", count: toQuery.count).joined(separator: ",")
                let sql = """
                SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                       status, parent_conversation_id, nesting_depth, not_fully_idle,
                       last_user_input_time, last_modified_time
                FROM conversation_summaries
                WHERE conversation_id IN (\(placeholders));
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    hadReadFailure = true
                    continue
                }
                defer { sqlite3_finalize(stmt) }

                for (idx, cid) in toQuery.enumerated() {
                    sqlite3_bind_text(stmt, Int32(idx + 1), cid, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                }

                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else {
                        hadReadFailure = true
                        break
                    }
                    let id = columnString(stmt, 0)
                    if id.isEmpty || archivedIds.contains(id) || deletedIds.contains(id) { continue }

                    let title = columnString(stmt, 1)
                    let preview = columnString(stmt, 2)
                    let stepCount = Int(sqlite3_column_int(stmt, 3))
                    let workspaceUris = columnString(stmt, 4)
                    let projectId = columnString(stmt, 5)
                    let inputTimeStr = columnString(stmt, 10)
                    let modTimeStr = columnString(stmt, 11)
                    let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                    let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                    let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? title
                        : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                    let activity = ChatActivity(
                        id: id,
                        title: resolvedTitle,
                        projectName: projectName,
                        projectId: projectId,
                        workspacePath: workspacePath,
                        stepCount: stepCount,
                        activeSubagents: 0,
                        currentAction: "Idle",
                        actionIcon: "bubble.left",
                        phase: .completed(finishedAt: modDate),
                        startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                        lastModifiedAt: modDate,
                        appDataDir: dataDir,
                        isPinned: true
                    )

                    if let existing = resolvedById[id] {
                        if existing.isIdle && activity.lastModifiedAt > existing.chat.lastModifiedAt {
                            resolvedById[id] = (activity, true)
                        }
                    } else {
                        resolvedById[id] = (activity, true)
                    }
                }
            }
        }

        // Remove any archived items
        if !allArchivedIds.isEmpty {
            resolvedById = resolvedById.filter { !allArchivedIds.contains($0.key) }
        }

        // Merge cached items on transient SQLite lock
        if hadReadFailure && !cachedPinnedChats.isEmpty {
            for cached in cachedPinnedChats {
                if pinnedSet.contains(cached.chat.id),
                   !deletedIds.contains(cached.chat.id),
                   !allArchivedIds.contains(cached.chat.id),
                   resolvedById[cached.chat.id] == nil {
                    resolvedById[cached.chat.id] = cached
                }
            }
        }

        // Order identically to Antigravity Desktop (`QY()`):
        // newly pinned items not yet in `pinned_conversations_order` go first, followed by Desktop's custom order.
        let desktopOrder = readDesktopPinnedOrder()
        let orderIndex = Dictionary(uniqueKeysWithValues: desktopOrder.enumerated().map { ($1, $0) })
        let storageMTime = cachedPinnedOrderMTime ?? .distantPast

        var unlisted: [(chat: ChatActivity, isIdle: Bool)] = []
        var listed: [(chat: ChatActivity, isIdle: Bool)] = []

        for entry in resolvedById.values {
            let cid = entry.chat.id
            let newlyLocallyPinned: Bool = {
                if let ov = localPinOverrides[cid], ov.pinned, ov.at > storageMTime {
                    return true
                }
                return false
            }()
            if newlyLocallyPinned || orderIndex[cid] == nil {
                unlisted.append(entry)
            } else {
                listed.append(entry)
            }
        }

        unlisted.sort { lhs, rhs in
            let lTime = localPinOverrides[lhs.chat.id]?.at ?? lhs.chat.lastModifiedAt
            let rTime = localPinOverrides[rhs.chat.id]?.at ?? rhs.chat.lastModifiedAt
            return lTime > rTime
        }
        listed.sort { lhs, rhs in
            (orderIndex[lhs.chat.id] ?? Int.max) < (orderIndex[rhs.chat.id] ?? Int.max)
        }

        let ordered = (unlisted + listed).map { entry -> (chat: ChatActivity, isIdle: Bool) in
            entry.isIdle ? (enrichWithOutcomeSummary(entry.chat), true) : entry
        }
        if !hadReadFailure {
            cachedPinnedChats = ordered
            lastPinnedChatsFetchUptime = ProcessInfo.processInfo.systemUptime
        }
        return ordered
    }

    /// Fetches all non-archived color-labeled conversations across active and historical SQLite records
    /// so mobile `Active` label filtering (`Labeled` / per-color) surfaces every tagged chat regardless of age.
    func fetchLabeledChats() -> [(chat: ChatActivity, isIdle: Bool)] {
        let colorMap = chatColorTags
        guard !colorMap.isEmpty else {
            cachedLabeledChats = []
            lastLabeledChatsFetchUptime = 0
            return []
        }

        let nowUp = ProcessInfo.processInfo.systemUptime
        if !cachedLabeledChats.isEmpty && (nowUp - lastLabeledChatsFetchUptime) < 2.5 {
            let liveById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let pinnedSet = effectivePinnedIds()
            return cachedLabeledChats.compactMap { entry in
                guard let tag = colorMap[entry.chat.id] else { return nil }
                if var live = liveById[entry.chat.id] {
                    live.colorTag = tag
                    live.isPinned = pinnedSet.contains(live.id)
                    live.isDone = (chatDoneStates[live.id] == true)
                    return (live, false)
                }
                var copy = entry.chat
                copy.colorTag = tag
                copy.isPinned = pinnedSet.contains(copy.id)
                copy.isDone = (chatDoneStates[copy.id] == true)
                return (copy, entry.isIdle)
            }
        }

        let pinnedSet = effectivePinnedIds()
        let deletedIds = activeDeletedIds()
        var resolvedById: [String: (chat: ChatActivity, isIdle: Bool)] = [:]
        var allArchivedIds = Set<String>()
        var hadReadFailure = false

        // 1. Seed with any color-labeled chats currently active / waiting / completed (Antigravity + Claude Code)
        for var active in items {
            guard let tag = colorMap[active.id],
                  !deletedIds.contains(active.id),
                  !isLocallyArchived(active.id) else {
                continue
            }
            active.colorTag = tag
            active.isPinned = pinnedSet.contains(active.id)
            active.isDone = (chatDoneStates[active.id] == true)
            resolvedById[active.id] = (active, false)
        }
        for (cid, tag) in colorMap where ClaudeCodeMonitor.isClaudeChatId(cid) && resolvedById[cid] == nil {
            if var found = ClaudeCodeMonitor.shared.fetchChatById(cid),
               found.chat.currentAction != "Archived" {
                found.chat.colorTag = tag
                found.chat.isPinned = pinnedSet.contains(cid)
                found.chat.isDone = (chatDoneStates[cid] == true)
                resolvedById[cid] = found
            }
        }

        // 2. Query SQLite for all remaining color-labeled IDs (including older chats from weeks/months ago)
        let remainingIds = Array(Set(colorMap.keys).subtracting(resolvedById.keys))
        if !remainingIds.isEmpty {
            for dataDir in candidateDataDirs {
                let dbPath = "\(dataDir)/conversation_summaries.db"
                guard FileManager.default.fileExists(atPath: dbPath) else { continue }

                var db: OpaquePointer?
                guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                    if let db { sqlite3_close(db) }
                    hadReadFailure = true
                    continue
                }
                defer { sqlite3_close(db) }
                sqlite3_busy_timeout(db, 45)

                let archivedIds = archivedConversationIds(in: db)
                allArchivedIds.formUnion(archivedIds)

                let toQuery = remainingIds.filter { !archivedIds.contains($0) && !deletedIds.contains($0) }
                guard !toQuery.isEmpty else { continue }

                let placeholders = Array(repeating: "?", count: toQuery.count).joined(separator: ",")
                let sql = """
                SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                       status, parent_conversation_id, nesting_depth, not_fully_idle,
                       last_user_input_time, last_modified_time
                FROM conversation_summaries
                WHERE conversation_id IN (\(placeholders));
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    hadReadFailure = true
                    continue
                }
                defer { sqlite3_finalize(stmt) }

                for (idx, cid) in toQuery.enumerated() {
                    sqlite3_bind_text(stmt, Int32(idx + 1), cid, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                }

                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else {
                        hadReadFailure = true
                        break
                    }
                    let id = columnString(stmt, 0)
                    guard !id.isEmpty,
                          let tag = colorMap[id],
                          !archivedIds.contains(id),
                          !deletedIds.contains(id) else {
                        continue
                    }

                    let title = columnString(stmt, 1)
                    let preview = columnString(stmt, 2)
                    let stepCount = Int(sqlite3_column_int(stmt, 3))
                    let workspaceUris = columnString(stmt, 4)
                    let projectId = columnString(stmt, 5)
                    let inputTimeStr = columnString(stmt, 10)
                    let modTimeStr = columnString(stmt, 11)
                    let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                    let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                    let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? title
                        : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                    let activity = ChatActivity(
                        id: id,
                        title: resolvedTitle,
                        projectName: projectName,
                        projectId: projectId,
                        workspacePath: workspacePath,
                        stepCount: stepCount,
                        activeSubagents: 0,
                        currentAction: "Idle",
                        actionIcon: "bubble.left",
                        phase: .completed(finishedAt: modDate),
                        startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                        lastModifiedAt: modDate,
                        appDataDir: dataDir,
                        isPinned: pinnedSet.contains(id),
                        colorTag: tag,
                        isDone: chatDoneStates[id] == true
                    )

                    if let existing = resolvedById[id] {
                        if existing.isIdle && activity.lastModifiedAt > existing.chat.lastModifiedAt {
                            resolvedById[id] = (activity, true)
                        }
                    } else {
                        resolvedById[id] = (activity, true)
                    }
                }
            }
        }

        if !allArchivedIds.isEmpty {
            resolvedById = resolvedById.filter { !allArchivedIds.contains($0.key) }
        }

        if hadReadFailure && !cachedLabeledChats.isEmpty {
            for cached in cachedLabeledChats {
                if let tag = colorMap[cached.chat.id],
                   !deletedIds.contains(cached.chat.id),
                   !allArchivedIds.contains(cached.chat.id),
                   resolvedById[cached.chat.id] == nil {
                    var updated = cached.chat
                    updated.colorTag = tag
                    updated.isPinned = pinnedSet.contains(updated.id)
                    updated.isDone = (chatDoneStates[updated.id] == true)
                    resolvedById[updated.id] = (updated, cached.isIdle)
                }
            }
        }

        let ordered = resolvedById.values.sorted { lhs, rhs in
            if lhs.isIdle != rhs.isIdle {
                return !lhs.isIdle
            }
            if lhs.chat.lastModifiedAt != rhs.chat.lastModifiedAt {
                return lhs.chat.lastModifiedAt > rhs.chat.lastModifiedAt
            }
            return lhs.chat.id < rhs.chat.id
        }.map { entry -> (chat: ChatActivity, isIdle: Bool) in
            entry.isIdle ? (enrichWithOutcomeSummary(entry.chat), true) : entry
        }
        if !hadReadFailure {
            cachedLabeledChats = ordered
            lastLabeledChatsFetchUptime = ProcessInfo.processInfo.systemUptime
        }
        return ordered
    }

    /// Reads archived conversation IDs from SQLite FTS table (`archived = 1`) with a 2.0s monotonic cache and overlays
    /// any recent local archive/unarchive overrides so UI reflects changes in 0ms without repeated FTS5 full scans.
    private func archivedConversationIds(in db: OpaquePointer) -> Set<String> {
        let dbKey = sqlite3_db_filename(db, "main").map { String(cString: $0) } ?? "default"
        let nowUp = ProcessInfo.processInfo.systemUptime
        var archived: Set<String>
        if let hit = cachedArchivedRawByDB[dbKey], (nowUp - hit.uptime) < 2.0 {
            archived = hit.ids
        } else {
            archived = Set<String>()
            let sql = "SELECT DISTINCT conversation_id FROM conversations_fts WHERE archived = 1;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = columnString(stmt, 0)
                    if !id.isEmpty {
                        archived.insert(id)
                    }
                }
                cachedArchivedRawByDB[dbKey] = (uptime: nowUp, ids: archived)
            }
        }
        let now = Date()
        localArchiveOverrides = localArchiveOverrides.filter { now.timeIntervalSince($0.value.at) <= 20.0 }
        for (id, entry) in localArchiveOverrides {
            if entry.archived {
                archived.insert(id)
            } else {
                archived.remove(id)
            }
        }
        return archived
    }

    /// Fetches the latest N idle chats from SQLite (excluding ones currently in `items` and archived chats) so Apple Watch & iPhone can also reply to recent chats.
    func fetchRecentIdleChats(limit: Int = 6) -> [ChatActivity] {
        let existingIds = Set(items.map(\.id))
        let deletedIds = activeDeletedIds()
        let nowUp = ProcessInfo.processInfo.systemUptime
        if !cachedRecentIdleChats.isEmpty,
           limit <= lastRecentIdleFetchLimit,
           (nowUp - lastRecentIdleFetchUptime) < 2.5 {
            return Array(
                cachedRecentIdleChats
                    .filter { !existingIds.contains($0.id) && !deletedIds.contains($0.id) && !isLocallyArchived($0.id) }
                    .prefix(limit)
            )
        }

        let restoredTimestamps = effectiveRestoredTimestamps()
        var byId: [String: ChatActivity] = [:]
        var hadReadFailure = false

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                hadReadFailure = true
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 45)

            let archivedIds = archivedConversationIds(in: db)

            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   status, parent_conversation_id, nesting_depth, not_fully_idle,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
              AND status = 'CASCADE_RUN_STATUS_IDLE'
            ORDER BY last_modified_time DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadReadFailure = true
                continue
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_int(stmt, 1, Int32(limit + existingIds.count + archivedIds.count + deletedIds.count + 4))

            var dirCount = 0
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    hadReadFailure = true
                    break
                }
                let id = columnString(stmt, 0)
                if id.isEmpty || existingIds.contains(id) || archivedIds.contains(id) || deletedIds.contains(id) { continue }
                let title = columnString(stmt, 1)
                let preview = columnString(stmt, 2)
                let stepCount = Int(sqlite3_column_int(stmt, 3))
                let workspaceUris = columnString(stmt, 4)
                let projectId = columnString(stmt, 5)
                let inputTimeStr = columnString(stmt, 10)
                let modTimeStr = columnString(stmt, 11)
                let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? title
                    : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                let activity = ChatActivity(
                    id: id,
                    title: resolvedTitle,
                    projectName: projectName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    stepCount: stepCount,
                    activeSubagents: 0,
                    currentAction: "Idle",
                    actionIcon: "bubble.left",
                    phase: .completed(finishedAt: modDate),
                    startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                    lastModifiedAt: modDate,
                    appDataDir: dataDir
                )
                if let existing = byId[id] {
                    if activity.lastModifiedAt > existing.lastModifiedAt {
                        byId[id] = activity
                    }
                } else {
                    byId[id] = activity
                }
                dirCount += 1
                if dirCount >= limit { break }
            }

            // Explicitly fetch any recently restored (unarchived) chats whose original last_modified_time
            // falls outside the SQLite LIMIT window so they still surface in Recent.
            let missingRestoredIds = restoredTimestamps.keys.filter {
                byId[$0] == nil && !existingIds.contains($0) && !archivedIds.contains($0) && !deletedIds.contains($0)
            }
            if !missingRestoredIds.isEmpty {
                let placeholders = Array(repeating: "?", count: missingRestoredIds.count).joined(separator: ",")
                let restoredSql = """
                SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                       status, parent_conversation_id, nesting_depth, not_fully_idle,
                       last_user_input_time, last_modified_time
                FROM conversation_summaries
                WHERE conversation_id IN (\(placeholders))
                  AND (parent_conversation_id IS NULL OR parent_conversation_id = '')
                  AND nesting_depth = 0
                  AND status = 'CASCADE_RUN_STATUS_IDLE';
                """
                var restoredStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, restoredSql, -1, &restoredStmt, nil) == SQLITE_OK, let restoredStmt {
                    defer { sqlite3_finalize(restoredStmt) }
                    for (idx, cid) in missingRestoredIds.enumerated() {
                        sqlite3_bind_text(restoredStmt, Int32(idx + 1), cid, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    }
                    while sqlite3_step(restoredStmt) == SQLITE_ROW {
                        let id = columnString(restoredStmt, 0)
                        if id.isEmpty || existingIds.contains(id) || archivedIds.contains(id) || deletedIds.contains(id) { continue }
                        let title = columnString(restoredStmt, 1)
                        let preview = columnString(restoredStmt, 2)
                        let stepCount = Int(sqlite3_column_int(restoredStmt, 3))
                        let workspaceUris = columnString(restoredStmt, 4)
                        let projectId = columnString(restoredStmt, 5)
                        let inputTimeStr = columnString(restoredStmt, 10)
                        let modTimeStr = columnString(restoredStmt, 11)
                        let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                        let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                        let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? title
                            : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                        let activity = ChatActivity(
                            id: id,
                            title: resolvedTitle,
                            projectName: projectName,
                            projectId: projectId,
                            workspacePath: workspacePath,
                            stepCount: stepCount,
                            activeSubagents: 0,
                            currentAction: "Idle",
                            actionIcon: "bubble.left",
                            phase: .completed(finishedAt: modDate),
                            startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                            lastModifiedAt: modDate,
                            appDataDir: dataDir
                        )
                        if let existing = byId[id] {
                            if activity.lastModifiedAt > existing.lastModifiedAt {
                                byId[id] = activity
                            }
                        } else {
                            byId[id] = activity
                        }
                    }
                }
            }
        }

        for entry in ClaudeCodeMonitor.shared.fetchIdleChats(includeAutomations: true).prefix(limit) {
            byId[entry.chat.id] = entry.chat
        }

        if hadReadFailure && !cachedRecentIdleChats.isEmpty {
            return Array(cachedRecentIdleChats.filter { !existingIds.contains($0.id) && !deletedIds.contains($0.id) }.prefix(limit))
        }

        let sorted = Array(
            byId.values.sorted { lhs, rhs in
                let lDate = effectiveRecencyDate(for: lhs.id, lastModifiedAt: lhs.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                let rDate = effectiveRecencyDate(for: rhs.id, lastModifiedAt: rhs.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                return lDate > rDate
            }.prefix(limit)
        ).map { enrichWithOutcomeSummary($0) }
        if !hadReadFailure && (!sorted.isEmpty || cachedRecentIdleChats.isEmpty) {
            if sorted.count >= cachedRecentIdleChats.count || limit >= 20 {
                cachedRecentIdleChats = sorted
                lastRecentIdleFetchLimit = max(limit, sorted.count)
                lastRecentIdleFetchUptime = ProcessInfo.processInfo.systemUptime
            }
        }
        return sorted
    }

    /// Returns all top-level non-archived idle chats created or active today (in local calendar time),
    /// ensuring the mobile `Today` tab shows 100% of today's conversations even when >20 chats occurred today.
    func fetchTodayIdleChats(maxLimit: Int = 200) -> [ChatActivity] {
        let cal = Calendar.current
        let existingIds = Set(items.map(\.id))
        let deletedIds = activeDeletedIds()
        let nowUp = ProcessInfo.processInfo.systemUptime
        if !cachedTodayIdleChats.isEmpty && (nowUp - lastTodayIdleFetchUptime) < 2.5 {
            return Array(
                cachedTodayIdleChats
                    .filter { !existingIds.contains($0.id) && !deletedIds.contains($0.id) && !isLocallyArchived($0.id) }
                    .prefix(maxLimit)
            )
        }

        let startOfToday = cal.startOfDay(for: Date())
        let cutoff = startOfToday.addingTimeInterval(-7200) // 2h safety margin before strict `isDateInToday` filter
        let restoredTimestamps = effectiveRestoredTimestamps()
        var byId: [String: ChatActivity] = [:]
        var hadReadFailure = false

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                hadReadFailure = true
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 45)

            let archivedIds = archivedConversationIds(in: db)

            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   status, parent_conversation_id, nesting_depth, not_fully_idle,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
              AND status = 'CASCADE_RUN_STATUS_IDLE'
            ORDER BY last_modified_time DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadReadFailure = true
                continue
            }
            defer { sqlite3_finalize(stmt) }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    hadReadFailure = true
                    break
                }
                let id = columnString(stmt, 0)
                let modTimeStr = columnString(stmt, 11)
                let modDate = parseSQLiteDate(modTimeStr) ?? .distantPast
                let inputTimeStr = columnString(stmt, 10)
                let startDate = parseSQLiteDate(inputTimeStr) ?? modDate

                // Because rows are sorted DESC by `last_modified_time`, once `modDate < cutoff` and no restored override exists, we can stop early
                if modDate < cutoff && restoredTimestamps.isEmpty {
                    break
                }
                if id.isEmpty || existingIds.contains(id) || archivedIds.contains(id) || deletedIds.contains(id) {
                    continue
                }
                let effDate = effectiveRecencyDate(for: id, lastModifiedAt: modDate, restoredTimestamps: restoredTimestamps)
                guard cal.isDateInToday(effDate) || cal.isDateInToday(startDate) else {
                    continue
                }

                let title = columnString(stmt, 1)
                let preview = columnString(stmt, 2)
                let stepCount = Int(sqlite3_column_int(stmt, 3))
                let workspaceUris = columnString(stmt, 4)
                let projectId = columnString(stmt, 5)
                let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? title
                    : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                let activity = ChatActivity(
                    id: id,
                    title: resolvedTitle,
                    projectName: projectName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    stepCount: stepCount,
                    activeSubagents: 0,
                    currentAction: "Idle",
                    actionIcon: "bubble.left",
                    phase: .completed(finishedAt: modDate),
                    startedAt: startDate,
                    lastModifiedAt: modDate,
                    appDataDir: dataDir,
                    colorTag: chatColorTags[id],
                    isDone: isChatDone(for: id)
                )
                if let existing = byId[id] {
                    if activity.lastModifiedAt > existing.lastModifiedAt {
                        byId[id] = activity
                    }
                } else {
                    byId[id] = activity
                }
                if byId.count >= maxLimit {
                    break
                }
            }
        }

        for entry in ClaudeCodeMonitor.shared.fetchIdleChats(includeAutomations: true) {
            let chat = entry.chat
            if cal.isDateInToday(chat.lastModifiedAt) || (chat.startedAt.map(cal.isDateInToday) ?? false) {
                byId[chat.id] = chat
            }
        }

        if hadReadFailure, byId.isEmpty {
            return cachedRecentIdleChats.filter {
                !existingIds.contains($0.id)
                    && !deletedIds.contains($0.id)
                    && (cal.isDateInToday($0.lastModifiedAt) || ($0.startedAt.map(cal.isDateInToday) ?? false))
            }
        }

        let todayResult = Array(
            byId.values.sorted { lhs, rhs in
                let lDate = effectiveRecencyDate(for: lhs.id, lastModifiedAt: lhs.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                let rDate = effectiveRecencyDate(for: rhs.id, lastModifiedAt: rhs.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                return lDate > rDate
            }.prefix(maxLimit)
        ).map { enrichWithOutcomeSummary($0) }
        if !hadReadFailure {
            cachedTodayIdleChats = todayResult
            lastTodayIdleFetchUptime = ProcessInfo.processInfo.systemUptime
        }
        return todayResult
    }

    /// Returns total count of top-level idle chats in SQLite (excluding ones currently in `items`).
    func countRecentIdleChats() -> Int {
        let nowUp = ProcessInfo.processInfo.systemUptime
        if let cached = cachedRecentIdleCount, (nowUp - lastRecentIdleCountUptime) < 2.5 {
            return cached
        }

        let existingIds = Set(items.map(\.id))
        let deletedIds = activeDeletedIds()
        var seenIds = Set<String>()
        var hadReadFailure = false

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                hadReadFailure = true
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 45)

            let archivedIds = archivedConversationIds(in: db)

            let sql = """
            SELECT conversation_id
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
              AND status = 'CASCADE_RUN_STATUS_IDLE';
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadReadFailure = true
                continue
            }
            defer { sqlite3_finalize(stmt) }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    hadReadFailure = true
                    break
                }
                let id = columnString(stmt, 0)
                if !id.isEmpty && !existingIds.contains(id) && !archivedIds.contains(id) && !deletedIds.contains(id) {
                    seenIds.insert(id)
                }
            }
        }
        for entry in ClaudeCodeMonitor.shared.fetchIdleChats(includeAutomations: true) {
            seenIds.insert(entry.chat.id)
        }
        if hadReadFailure, let cached = cachedRecentIdleCount {
            return cached
        }
        if !hadReadFailure {
            cachedRecentIdleCount = seenIds.count
            lastRecentIdleCountUptime = ProcessInfo.processInfo.systemUptime
        }
        return seenIds.count
    }

    /// Paginated fetch of all top-level idle chats from SQLite, ordered newest-first down to the very first chat.
    func fetchRecentIdleChatsPage(offset: Int = 0, limit: Int = 40, query: String? = nil) -> (chats: [ChatActivity], total: Int, hasMore: Bool) {
        let existingIds = Set(items.map(\.id))
        let deletedIds = activeDeletedIds()
        let restoredTimestamps = effectiveRestoredTimestamps()
        let trimmedQuery = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var byId: [String: ChatActivity] = [:]
        var hadReadFailure = false

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                hadReadFailure = true
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 2000)

            let archivedIds = archivedConversationIds(in: db)

            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   status, parent_conversation_id, nesting_depth, not_fully_idle,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
              AND status = 'CASCADE_RUN_STATUS_IDLE'
            ORDER BY last_modified_time DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadReadFailure = true
                continue
            }
            defer { sqlite3_finalize(stmt) }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    hadReadFailure = true
                    break
                }
                let id = columnString(stmt, 0)
                if id.isEmpty || existingIds.contains(id) || archivedIds.contains(id) || deletedIds.contains(id) { continue }
                let title = columnString(stmt, 1)
                let preview = columnString(stmt, 2)
                let stepCount = Int(sqlite3_column_int(stmt, 3))
                let workspaceUris = columnString(stmt, 4)
                let projectId = columnString(stmt, 5)
                let inputTimeStr = columnString(stmt, 10)
                let modTimeStr = columnString(stmt, 11)
                let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? title
                    : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                if !trimmedQuery.isEmpty {
                    let cachedSummary = outcomeSummaryCache[id]?.summary ?? ""
                    let cachedAction = outcomeSummaryCache[id]?.actionNeeded ?? ""
                    let hay = "\(resolvedTitle) \(projectName) \(preview) \(cachedSummary) \(cachedAction)".lowercased()
                    if !hay.contains(trimmedQuery) { continue }
                }

                let activity = ChatActivity(
                    id: id,
                    title: resolvedTitle,
                    projectName: projectName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    stepCount: stepCount,
                    activeSubagents: 0,
                    currentAction: "Idle",
                    actionIcon: "bubble.left",
                    phase: .completed(finishedAt: modDate),
                    startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                    lastModifiedAt: modDate,
                    appDataDir: dataDir
                )

                if let existing = byId[id] {
                    if activity.lastModifiedAt > existing.lastModifiedAt {
                        byId[id] = activity
                    }
                } else {
                    byId[id] = activity
                }
            }
        }

        for entry in ClaudeCodeMonitor.shared.fetchIdleChats(includeAutomations: true) {
            let chat = entry.chat
            if !trimmedQuery.isEmpty {
                let hay = "\(chat.title) \(chat.projectName) \(chat.summaryText ?? "") \(chat.actionNeededText ?? "")".lowercased()
                if !hay.contains(trimmedQuery) { continue }
            }
            byId[chat.id] = chat
        }

        let sorted: [ChatActivity]
        if hadReadFailure, let cached = cachedAllIdleChatsForPaging {
            sorted = cached.filter { chat in
                guard !existingIds.contains(chat.id) && !deletedIds.contains(chat.id) else { return false }
                if trimmedQuery.isEmpty { return true }
                return "\(chat.title) \(chat.projectName)".lowercased().contains(trimmedQuery)
            }
        } else {
            sorted = byId.values.sorted { lhs, rhs in
                let lDate = effectiveRecencyDate(for: lhs.id, lastModifiedAt: lhs.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                let rDate = effectiveRecencyDate(for: rhs.id, lastModifiedAt: rhs.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                return lDate > rDate
            }
            if !hadReadFailure && trimmedQuery.isEmpty {
                cachedAllIdleChatsForPaging = sorted
            }
        }

        let total = sorted.count
        let safeOffset = max(0, offset)
        let safeLimit = max(1, min(limit, 200))
        let page = safeOffset < total
            ? Array(sorted[safeOffset..<min(total, safeOffset + safeLimit)]).map { enrichWithOutcomeSummary($0) }
            : []
        let hasMore = (safeOffset + page.count) < total
        return (page, total, hasMore)
    }

    /// Returns total count of top-level archived chats in SQLite.
    func countArchivedChats() -> Int {
        let nowUp = ProcessInfo.processInfo.systemUptime
        if let cached = cachedArchivedCount, (nowUp - lastArchivedCountUptime) < 2.5 {
            return cached
        }

        var seenIds = Set<String>()
        var hadReadFailure = false

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                hadReadFailure = true
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 45)

            let archivedIds = archivedConversationIds(in: db)
            let deletedIds = activeDeletedIds()
            guard !archivedIds.isEmpty else { continue }

            let sql = """
            SELECT conversation_id
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadReadFailure = true
                continue
            }
            defer { sqlite3_finalize(stmt) }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    hadReadFailure = true
                    break
                }
                let id = columnString(stmt, 0)
                if !id.isEmpty && archivedIds.contains(id) && !deletedIds.contains(id) {
                    seenIds.insert(id)
                }
            }
        }
        for ccArch in ClaudeCodeMonitor.shared.fetchArchivedChats() {
            seenIds.insert(ccArch.id)
        }
        if hadReadFailure, let cached = cachedArchivedCount {
            return cached
        }
        if !hadReadFailure {
            cachedArchivedCount = seenIds.count
            lastArchivedCountUptime = ProcessInfo.processInfo.systemUptime
        }
        return seenIds.count
    }

    /// Paginated fetch of all top-level archived chats from SQLite, ordered newest-first.
    func fetchArchivedChatsPage(offset: Int = 0, limit: Int = 40, query: String? = nil) -> (chats: [ChatActivity], total: Int, hasMore: Bool) {
        let trimmedQuery = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var byId: [String: ChatActivity] = [:]

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 600)

            let archivedIds = archivedConversationIds(in: db)
            let deletedIds = activeDeletedIds()
            guard !archivedIds.isEmpty else { continue }

            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   status, parent_conversation_id, nesting_depth, not_fully_idle,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
            ORDER BY last_modified_time DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                continue
            }
            defer { sqlite3_finalize(stmt) }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { break }
                let id = columnString(stmt, 0)
                if id.isEmpty || !archivedIds.contains(id) || deletedIds.contains(id) { continue }
                let title = columnString(stmt, 1)
                let preview = columnString(stmt, 2)
                let stepCount = Int(sqlite3_column_int(stmt, 3))
                let workspaceUris = columnString(stmt, 4)
                let projectId = columnString(stmt, 5)
                let inputTimeStr = columnString(stmt, 10)
                let modTimeStr = columnString(stmt, 11)
                let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? title
                    : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                if !trimmedQuery.isEmpty {
                    let cachedSummary = outcomeSummaryCache[id]?.summary ?? ""
                    let cachedAction = outcomeSummaryCache[id]?.actionNeeded ?? ""
                    let hay = "\(resolvedTitle) \(projectName) \(preview) \(cachedSummary) \(cachedAction)".lowercased()
                    if !hay.contains(trimmedQuery) { continue }
                }

                let activity = ChatActivity(
                    id: id,
                    title: resolvedTitle,
                    projectName: projectName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    stepCount: stepCount,
                    activeSubagents: 0,
                    currentAction: "Archived",
                    actionIcon: "archivebox",
                    phase: .completed(finishedAt: modDate),
                    startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                    lastModifiedAt: modDate,
                    appDataDir: dataDir
                )

                if let existing = byId[id] {
                    if activity.lastModifiedAt > existing.lastModifiedAt {
                        byId[id] = activity
                    }
                } else {
                    byId[id] = activity
                }
            }
        }

        for ccArch in ClaudeCodeMonitor.shared.fetchArchivedChats() {
            if !trimmedQuery.isEmpty {
                let hay = "\(ccArch.title) \(ccArch.projectName) \(ccArch.summaryText ?? "")".lowercased()
                if !hay.contains(trimmedQuery) { continue }
            }
            byId[ccArch.id] = ccArch
        }

        let sorted = byId.values.sorted { $0.lastModifiedAt > $1.lastModifiedAt }
        if trimmedQuery.isEmpty {
            cachedArchivedCount = sorted.count
        }
        let total = sorted.count
        let safeOffset = max(0, offset)
        let safeLimit = max(1, min(limit, 200))
        let page = safeOffset < total
            ? Array(sorted[safeOffset..<min(total, safeOffset + safeLimit)]).map { enrichWithOutcomeSummary($0) }
            : []
        let hasMore = (safeOffset + page.count) < total
        return (page, total, hasMore)
    }

    struct ConfiguredProject: Equatable {
        let id: String
        let name: String
        let workspacePath: String?
        let hasResources: Bool
        let isArchived: Bool
        let isWorkspaceOnly: Bool
        let hasIsWorkspaceOnlyKey: Bool
        let hasTurboReviewMode: Bool
        let isAutomation: Bool
        let modifiedAt: Date

        /// Matches real user projects (and non-plugin scheduled automations) that should remain visible
        /// even with 0 conversations, excluding internal CLI, UI plugin sidecars (`/`), archived, and workspace-only placeholders.
        var isVisibleWhenEmpty: Bool {
            guard !id.isEmpty,
                  id != "outside-of-project",
                  id != "default-cli-project",
                  !isArchived,
                  !isWorkspaceOnly,
                  !name.contains("/") else {
                return false
            }
            if isAutomation {
                return false
            }
            return hasResources || !hasTurboReviewMode
        }
    }

    private func loadSidecarMetadata() -> (projectIds: Set<String>, sidecarNames: Set<String>) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if (nowUptime - lastSidecarNamesScanUptime) < 2.0 && cachedSidecarConfigMTimeMs >= 0 {
            return (cachedSidecarProjectIds, cachedSidecarNames)
        }

        let fm = FileManager.default
        let cfgURL = URL(fileURLWithPath: geminiConfigFile)
        let cfgVals = try? cfgURL.resourceValues(forKeys: [.contentModificationDateKey])
        let cfgMTimeMs = Int64(((cfgVals?.contentModificationDate ?? Date.distantPast).timeIntervalSince1970 * 1000.0).rounded())

        if cfgMTimeMs != cachedSidecarConfigMTimeMs {
            var pids = Set<String>()
            if let data = try? Data(contentsOf: cfgURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sidecars = obj["sidecars"] as? [String: Any] {
                for (_, val) in sidecars {
                    if let dict = val as? [String: Any],
                       let pid = (dict["projectId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pid.isEmpty {
                        pids.insert(pid)
                    }
                }
            }
            cachedSidecarProjectIds = pids
            cachedSidecarConfigMTimeMs = cfgMTimeMs
        }

        var names = Set<String>()
        for dir in [sidecarsConfigDir, sidecarDataDir] {
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                for item in items where !item.hasPrefix(".") {
                    names.insert(item)
                }
            }
        }
        cachedSidecarNames = names
        lastSidecarNamesScanUptime = nowUptime
        return (cachedSidecarProjectIds, names)
    }

    private static func fileURIStringToPath(_ uri: String) -> String? {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.isFileURL {
            return url.path
        }
        return trimmed.replacingOccurrences(of: "file://", with: "")
    }

    /// Reads Antigravity project config JSON files from `~/.gemini/config/projects/*.json`
    /// with per-file mtime caching so newly added projects appear immediately even before their first chat.
    func loadConfiguredProjects() -> [ConfiguredProject] {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if (nowUptime - lastConfiguredProjectsScanUptime) < 1.5 && !cachedConfiguredProjectsList.isEmpty {
            return cachedConfiguredProjectsList
        }

        let fm = FileManager.default
        let (sidecarProjectIds, sidecarNames) = loadSidecarMetadata()
        let dirURL = URL(fileURLWithPath: projectsConfigDir, isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            cachedConfiguredProjectsById = [:]
            cachedConfiguredProjectsList = []
            cachedConfiguredProjectFileCache = [:]
            workspacePathMatchCache.removeAll(keepingCapacity: true)
            lastConfiguredProjectsScanUptime = nowUptime
            return []
        }

        var didMutateCatalog = false
        var activePaths = Set<String>()
        var projects: [ConfiguredProject] = []
        var byId: [String: ConfiguredProject] = [:]

        for url in entries where url.pathExtension.lowercased() == "json" {
            let path = url.path
            activePaths.insert(path)
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            let modDate = vals?.contentModificationDate ?? Date.distantPast
            let mtimeMs = Int64((modDate.timeIntervalSince1970 * 1000.0).rounded())

            if let cached = cachedConfiguredProjectFileCache[path], cached.mtimeMs == mtimeMs {
                let p = cached.project
                let recomputedAuto = (p.id != "default-cli-project" && p.id != "outside-of-project") && (
                    sidecarProjectIds.contains(p.id)
                    || sidecarNames.contains(p.name)
                    || p.name.contains("/")
                    || (!p.hasIsWorkspaceOnlyKey && p.hasTurboReviewMode)
                )
                let updated = (recomputedAuto == p.isAutomation) ? p : ConfiguredProject(
                    id: p.id,
                    name: p.name,
                    workspacePath: p.workspacePath,
                    hasResources: p.hasResources,
                    isArchived: p.isArchived,
                    isWorkspaceOnly: p.isWorkspaceOnly,
                    hasIsWorkspaceOnlyKey: p.hasIsWorkspaceOnlyKey,
                    hasTurboReviewMode: p.hasTurboReviewMode,
                    isAutomation: recomputedAuto,
                    modifiedAt: p.modifiedAt
                )
                if updated != p {
                    cachedConfiguredProjectFileCache[path] = (mtimeMs, updated)
                    didMutateCatalog = true
                }
                projects.append(updated)
                byId[updated.id] = updated
                continue
            }

            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let fallbackId = url.deletingPathExtension().lastPathComponent
            let id = ((obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackId
            let rawName = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isArchived = (obj["archived"] as? Bool) ?? false
            let hasIsWorkspaceOnlyKey = (obj["isWorkspaceOnly"] != nil)
            let isWorkspaceOnly = (obj["isWorkspaceOnly"] as? Bool) ?? false
            let settings = obj["settings"] as? [String: Any]
            let reviewMode = (settings?["artifactReviewMode"] as? String) ?? ""
            let hasTurboReviewMode = (reviewMode == "ARTIFACT_REVIEW_MODE_TURBO")

            let resources = ((obj["projectResources"] as? [String: Any])?["resources"] as? [[String: Any]]) ?? []
            var workspacePath: String? = nil
            for res in resources {
                if let gitFolder = res["gitFolder"] as? [String: Any],
                   let uri = gitFolder["folderUri"] as? String,
                   let path = Self.fileURIStringToPath(uri) {
                    workspacePath = path
                    break
                }
                if let uri = res["folderUri"] as? String,
                   let path = Self.fileURIStringToPath(uri) {
                    workspacePath = path
                    break
                }
            }

            let resolvedName: String = {
                if !rawName.isEmpty { return rawName }
                if let wp = workspacePath {
                    let base = (wp as NSString).lastPathComponent
                    if !base.isEmpty { return base }
                }
                return id
            }()

            let isAutomation = (id != "default-cli-project" && id != "outside-of-project") && (
                sidecarProjectIds.contains(id)
                || sidecarNames.contains(resolvedName)
                || resolvedName.contains("/")
                || (!hasIsWorkspaceOnlyKey && hasTurboReviewMode)
            )

            let project = ConfiguredProject(
                id: id,
                name: resolvedName,
                workspacePath: workspacePath,
                hasResources: !resources.isEmpty,
                isArchived: isArchived,
                isWorkspaceOnly: isWorkspaceOnly,
                hasIsWorkspaceOnlyKey: hasIsWorkspaceOnlyKey,
                hasTurboReviewMode: hasTurboReviewMode,
                isAutomation: isAutomation,
                modifiedAt: modDate
            )
            cachedConfiguredProjectFileCache[path] = (mtimeMs, project)
            didMutateCatalog = true
            projects.append(project)
            byId[id] = project
        }

        for existingPath in Array(cachedConfiguredProjectFileCache.keys) where !activePaths.contains(existingPath) {
            cachedConfiguredProjectFileCache.removeValue(forKey: existingPath)
            didMutateCatalog = true
        }
        if didMutateCatalog || cachedConfiguredProjectsList.count != projects.count {
            workspacePathMatchCache.removeAll(keepingCapacity: true)
        }
        cachedConfiguredProjectsById = byId
        cachedConfiguredProjectsList = projects
        lastConfiguredProjectsScanUptime = nowUptime
        return projects
    }

    func configuredProject(for projectId: String) -> ConfiguredProject? {
        guard !projectId.isEmpty, projectId != "outside-of-project" else { return nil }
        if cachedConfiguredProjectsById.isEmpty {
            _ = loadConfiguredProjects()
        }
        if let hit = cachedConfiguredProjectsById[projectId] {
            return hit
        }
        // Fallback lookup by display name when callers pass project name instead of UUID
        return cachedConfiguredProjectsById.values.first(where: { $0.name == projectId })
    }

    func configuredProjectMtimesMs() -> [String: Int64] {
        let projects = loadConfiguredProjects()
        var out: [String: Int64] = [:]
        out.reserveCapacity(projects.count)
        for p in projects {
            let ms = Int64((p.modifiedAt.timeIntervalSince1970 * 1000.0).rounded())
            if ms > 0 {
                out[p.id] = ms
            }
        }
        return out
    }

    func configuredAutomationProjectIds() -> [String: Bool] {
        let projects = loadConfiguredProjects()
        var out: [String: Bool] = [:]
        for p in projects where p.isAutomation {
            out[p.id] = true
        }
        let (sidecarProjectIds, _) = loadSidecarMetadata()
        for pid in sidecarProjectIds where !pid.isEmpty {
            out[pid] = true
        }
        return out
    }

    private func configuredProjectsSignature() -> [String] {
        loadConfiguredProjects()
            .map { p in
                let ms = Int64((p.modifiedAt.timeIntervalSince1970 * 1000.0).rounded())
                return "\(p.id)|\(p.name)|\(p.isArchived ? 1 : 0)|\(p.isWorkspaceOnly ? 1 : 0)|\(p.hasResources ? 1 : 0)|\(p.isAutomation ? 1 : 0)|\(ms)"
            }
            .sorted()
    }

    struct ProjectGroup {
        let name: String
        let projectId: String
        let workspacePath: String?
        let isAutomation: Bool
        let activeCount: Int
        let totalCount: Int
        let chats: [(chat: ChatActivity, isIdle: Bool)]
        let lastModifiedAt: Date
    }

    /// Returns all projects (including newly added empty projects from `~/.gemini/config/projects`)
    /// with their recent + active chats, sorted by latest activity.
    func fetchProjectsWithChats(maxPerProject: Int = 12, totalLimit: Int? = nil) -> [ProjectGroup] {
        let cacheKey = "\(maxPerProject)_\(totalLimit ?? -1)"
        let nowUp = ProcessInfo.processInfo.systemUptime
        if let cached = cachedProjectsByKey[cacheKey],
           let cachedUp = cachedProjectsUptimeByKey[cacheKey],
           (nowUp - cachedUp) < 2.5 {
            var liveLookup: [String: ChatActivity] = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            for cc in ClaudeCodeMonitor.shared.items {
                liveLookup[cc.id] = cc
            }
            if liveLookup.isEmpty {
                return cached
            }
            return cached.map { grp in
                let updatedChats = grp.chats.map { entry -> (chat: ChatActivity, isIdle: Bool) in
                    if let live = liveLookup[entry.chat.id] {
                        return (live, false)
                    }
                    return entry
                }
                let activeCnt = updatedChats.filter { !$0.isIdle && $0.chat.phase.isActive }.count
                return ProjectGroup(
                    name: grp.name,
                    projectId: grp.projectId,
                    workspacePath: grp.workspacePath,
                    isAutomation: grp.isAutomation,
                    activeCount: activeCnt,
                    totalCount: grp.totalCount,
                    chats: updatedChats,
                    lastModifiedAt: grp.lastModifiedAt
                )
            }
        }

        let configuredProjects = loadConfiguredProjects()
        let configuredById = Dictionary(uniqueKeysWithValues: configuredProjects.map { ($0.id, $0) })
        let activeById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let deletedIds = activeDeletedIds()
        let restoredTimestamps = effectiveRestoredTimestamps()

        struct GroupBucket {
            var name: String
            var projectId: String
            var workspacePath: String?
            var fallbackModifiedAt: Date?
            var chats: [(chat: ChatActivity, isIdle: Bool)]
            var seenIds: Set<String>
        }

        func bucketKey(projectId: String, projectName: String) -> String {
            if !projectId.isEmpty && projectId != "outside-of-project" {
                return "id:\(projectId)"
            }
            if projectName.isEmpty || projectName == "Global" {
                return "global"
            }
            return "name:\(projectName)"
        }

        var grouped: [String: GroupBucket] = [:]
        var hadReadFailure = false

        // First seed with all currently active / waiting / completed items
        for chat in items where !deletedIds.contains(chat.id) {
            if let cfg = configuredById[chat.projectId], cfg.isArchived { continue }
            let resolvedName = configuredById[chat.projectId]?.name
                ?? (chat.projectName.isEmpty ? "Global" : chat.projectName)
            let resolvedWorkspace = chat.workspacePath ?? configuredById[chat.projectId]?.workspacePath
            let key = bucketKey(projectId: chat.projectId, projectName: resolvedName)
            var entry = grouped[key] ?? GroupBucket(
                name: resolvedName,
                projectId: chat.projectId,
                workspacePath: resolvedWorkspace,
                fallbackModifiedAt: configuredById[chat.projectId]?.modifiedAt,
                chats: [],
                seenIds: []
            )
            if entry.workspacePath == nil { entry.workspacePath = resolvedWorkspace }
            if !entry.seenIds.contains(chat.id) {
                entry.chats.append((chat, false))
                entry.seenIds.insert(chat.id)
                grouped[key] = entry
            }
        }

        // Then fill from SQLite top-level conversations across all projects
        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                hadReadFailure = true
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 600)

            let archivedIds = archivedConversationIds(in: db)

            let limitClause = (totalLimit ?? 0) > 0 ? "\nLIMIT ?;" : ";"
            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   status, parent_conversation_id, nesting_depth, not_fully_idle,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
            ORDER BY last_modified_time DESC\(limitClause)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadReadFailure = true
                continue
            }
            defer { sqlite3_finalize(stmt) }
            if let totalLimit, totalLimit > 0 {
                sqlite3_bind_int(stmt, 1, Int32(totalLimit))
            }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    hadReadFailure = true
                    break
                }
                let id = columnString(stmt, 0)
                if activeById[id] != nil || archivedIds.contains(id) || deletedIds.contains(id) { continue }

                let workspaceUris = columnString(stmt, 4)
                let projectId = columnString(stmt, 5)
                if let cfg = configuredById[projectId], cfg.isArchived { continue }

                let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                let resolvedName = projectName.isEmpty ? "Global" : projectName
                let key = bucketKey(projectId: projectId, projectName: resolvedName)
                var entry = grouped[key] ?? GroupBucket(
                    name: resolvedName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    fallbackModifiedAt: configuredById[projectId]?.modifiedAt,
                    chats: [],
                    seenIds: []
                )
                if (entry.projectId.isEmpty || entry.projectId == "outside-of-project")
                    && !projectId.isEmpty && projectId != "outside-of-project" {
                    entry.projectId = projectId
                }
                if entry.workspacePath == nil, let wp = workspacePath {
                    entry.workspacePath = wp
                }
                if entry.seenIds.contains(id) {
                    grouped[key] = entry
                    continue
                }
                entry.seenIds.insert(id)
                let colorTag = chatColorTags[id]
                let keepForColor = (colorTag != nil && maxPerProject >= 6)
                if entry.chats.count >= maxPerProject && restoredTimestamps[id] == nil && !keepForColor {
                    grouped[key] = entry
                    continue
                }

                let title = columnString(stmt, 1)
                let preview = columnString(stmt, 2)
                let stepCount = Int(sqlite3_column_int(stmt, 3))
                let inputTimeStr = columnString(stmt, 10)
                let modTimeStr = columnString(stmt, 11)
                let modDate = parseSQLiteDate(modTimeStr) ?? Date()

                let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? title
                    : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                let chat = ChatActivity(
                    id: id,
                    title: resolvedTitle,
                    projectName: resolvedName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    stepCount: stepCount,
                    activeSubagents: 0,
                    currentAction: "Idle",
                    actionIcon: "bubble.left",
                    phase: .completed(finishedAt: modDate),
                    startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                    lastModifiedAt: modDate,
                    appDataDir: dataDir,
                    colorTag: colorTag
                )
                entry.chats.append((chat, true))
                grouped[key] = entry
            }
        }

        // Merge active & idle Claude Code sessions into their matching workspace project buckets
        var claudeAutomationBucketKeys = Set<String>()
        for ccActive in ClaudeCodeMonitor.shared.items where !deletedIds.contains(ccActive.id) {
            let resolvedName = configuredById[ccActive.projectId]?.name
                ?? (ccActive.projectName.isEmpty ? "Global" : ccActive.projectName)
            let key = bucketKey(projectId: ccActive.projectId, projectName: resolvedName)
            if ClaudeCodeMonitor.shared.isAutomationChat(ccActive.id) {
                claudeAutomationBucketKeys.insert(key)
            }
            var entry = grouped[key] ?? GroupBucket(
                name: resolvedName,
                projectId: ccActive.projectId,
                workspacePath: ccActive.workspacePath ?? configuredById[ccActive.projectId]?.workspacePath,
                fallbackModifiedAt: configuredById[ccActive.projectId]?.modifiedAt,
                chats: [],
                seenIds: []
            )
            if entry.workspacePath == nil { entry.workspacePath = ccActive.workspacePath }
            if !entry.seenIds.contains(ccActive.id) {
                entry.chats.append((ccActive, false))
                entry.seenIds.insert(ccActive.id)
                grouped[key] = entry
            }
        }

        for ccEntry in ClaudeCodeMonitor.shared.fetchIdleChats(includeAutomations: true) {
            let ccIdle = ccEntry.chat
            if deletedIds.contains(ccIdle.id) { continue }
            let resolvedName = configuredById[ccIdle.projectId]?.name
                ?? (ccIdle.projectName.isEmpty ? "Global" : ccIdle.projectName)
            let key = bucketKey(projectId: ccIdle.projectId, projectName: resolvedName)
            if ccEntry.isAutomation && configuredById[ccIdle.projectId] == nil {
                claudeAutomationBucketKeys.insert(key)
            }
            var entry = grouped[key] ?? GroupBucket(
                name: resolvedName,
                projectId: ccIdle.projectId,
                workspacePath: ccIdle.workspacePath ?? configuredById[ccIdle.projectId]?.workspacePath,
                fallbackModifiedAt: configuredById[ccIdle.projectId]?.modifiedAt,
                chats: [],
                seenIds: []
            )
            if entry.workspacePath == nil { entry.workspacePath = ccIdle.workspacePath }
            if !entry.seenIds.contains(ccIdle.id) {
                entry.seenIds.insert(ccIdle.id)
                entry.chats.append((ccIdle, true))
                grouped[key] = entry
            }
        }

        // Seed all configured user projects (including newly created projects with 0 conversations)
        for project in configuredProjects where project.isVisibleWhenEmpty {
            let key = "id:\(project.id)"
            if var existing = grouped[key] {
                if !project.name.isEmpty { existing.name = project.name }
                if existing.workspacePath == nil { existing.workspacePath = project.workspacePath }
                if existing.fallbackModifiedAt == nil { existing.fallbackModifiedAt = project.modifiedAt }
                grouped[key] = existing
            } else {
                grouped[key] = GroupBucket(
                    name: project.name,
                    projectId: project.id,
                    workspacePath: project.workspacePath,
                    fallbackModifiedAt: project.modifiedAt,
                    chats: [],
                    seenIds: []
                )
            }
        }

        if hadReadFailure, let cached = cachedProjectsByKey[cacheKey] {
            return cached
        }

        let result = grouped.map { bucketK, entry in
            let orderedChats: [(chat: ChatActivity, isIdle: Bool)] = {
                let baseChats = entry.chats.sorted { lhs, rhs in
                    if lhs.isIdle != rhs.isIdle {
                        return !lhs.isIdle
                    }
                    let lDate = effectiveRecencyDate(for: lhs.chat.id, lastModifiedAt: lhs.chat.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                    let rDate = effectiveRecencyDate(for: rhs.chat.id, lastModifiedAt: rhs.chat.lastModifiedAt, restoredTimestamps: restoredTimestamps)
                    return lDate > rDate
                }
                guard maxPerProject >= 6 else {
                    return Array(baseChats.prefix(maxPerProject))
                }
                return baseChats.enumerated().compactMap { idx, item in
                    if idx < maxPerProject || !item.isIdle || item.chat.colorTag != nil {
                        return item
                    }
                    return nil
                }
            }()
            let enrichedChats = orderedChats.map { item -> (chat: ChatActivity, isIdle: Bool) in
                item.isIdle ? (enrichWithOutcomeSummary(item.chat), true) : item
            }
            let activeCnt = enrichedChats.filter { !$0.isIdle && $0.chat.phase.isActive }.count
            let latestChatDate = enrichedChats
                .map { effectiveRecencyDate(for: $0.chat.id, lastModifiedAt: $0.chat.lastModifiedAt, restoredTimestamps: restoredTimestamps) }
                .max()
            let latest = latestChatDate ?? entry.fallbackModifiedAt ?? Date.distantPast
            let isAuto = configuredById[entry.projectId]?.isAutomation
                ?? (claudeAutomationBucketKeys.contains(bucketK) || entry.name.contains("/"))
            return ProjectGroup(
                name: entry.name,
                projectId: entry.projectId,
                workspacePath: entry.workspacePath,
                isAutomation: isAuto,
                activeCount: activeCnt,
                totalCount: entry.seenIds.count,
                chats: enrichedChats,
                lastModifiedAt: latest
            )
        }.filter { group in
            !(group.totalCount == 0 && group.name.contains("/"))
        }.sorted { lhs, rhs in
            let lGlobal = (lhs.name == "Global" || lhs.projectId == "outside-of-project")
            let rGlobal = (rhs.name == "Global" || rhs.projectId == "outside-of-project")
            if lGlobal != rGlobal {
                return lGlobal
            }
            if lhs.isAutomation != rhs.isAutomation {
                return !lhs.isAutomation
            }
            if lhs.activeCount != rhs.activeCount {
                return lhs.activeCount > rhs.activeCount
            }
            if lhs.lastModifiedAt != rhs.lastModifiedAt {
                return lhs.lastModifiedAt > rhs.lastModifiedAt
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        if !hadReadFailure {
            cachedProjectsByKey[cacheKey] = result
            cachedProjectsUptimeByKey[cacheKey] = ProcessInfo.processInfo.systemUptime
        }
        return result
    }

    /// 1-Tap Cross-Engine Fallback Handoff (`Antigravity <-> Claude Code`):
    /// Transfers conversation goal, recent messages, and error/progress context into a fresh session
    /// on the alternate engine inside the exact same project workspace.
    func handoffConversation(
        sourceChatId: String,
        projectId: String,
        targetEngine: String? = nil,
        extraInstruction: String? = nil,
        model: String? = nil
    ) async -> (ok: Bool, chatId: String?, engine: String, error: String?) {
        let sourceIsClaude = ClaudeCodeMonitor.isClaudeChatId(sourceChatId)
        let resolvedTarget = (targetEngine?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")
        let toClaude: Bool = {
            if resolvedTarget == "claude_code" || resolvedTarget == "claude" { return true }
            if resolvedTarget == "antigravity" || resolvedTarget == "agy" { return false }
            return !sourceIsClaude
        }()

        let sourceMeta = fetchChatById(sourceChatId)?.chat
        let effectiveProjectId = !projectId.isEmpty ? projectId : (sourceMeta?.projectId ?? "")
        let title = sourceMeta?.title ?? "Task continuation"
        let stream = readChatStreamState(
            conversationId: sourceChatId,
            appDataDir: sourceMeta?.appDataDir,
            limit: 8
        )

        var transcriptExcerpt: [String] = []
        for msg in stream.messages.suffix(8) {
            let role = ((msg["role"] as? String) == "user") ? "User" : "Previous Agent"
            let rawText = ((msg["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }
            let clipped = rawText.count > 900 ? String(rawText.prefix(900)) + "..." : rawText
            transcriptExcerpt.append("[\(role)]:\n\(clipped)")
        }

        var promptParts: [String] = [
            "Continue this task seamlessly from the previous \(sourceIsClaude ? "Claude Code" : "Antigravity") session (\"\(title)\").",
            "Inspect the current workspace state / git diff first so you do not redo already-completed edits."
        ]
        if let errObj = stream.agentError, let errMsg = errObj["message"] as? String, !errMsg.isEmpty {
            promptParts.append("Note: the previous runtime stopped with: \(String(errMsg.prefix(280)))")
        }
        if !transcriptExcerpt.isEmpty {
            promptParts.append("Recent conversation context:\n" + transcriptExcerpt.joined(separator: "\n\n"))
        }
        if let extra = extraInstruction?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            promptParts.append("User instruction:\n\(extra)")
        } else {
            promptParts.append("Pick up right where the previous session left off and finish the requested outcome.")
        }
        let handoffPrompt = promptParts.joined(separator: "\n\n")

        if toClaude {
            let res = await ClaudeCodeMonitor.shared.createChatInProject(
                projectId: effectiveProjectId,
                text: handoffPrompt,
                model: model
            )
            return (res.ok, res.chatId, "claude_code", res.error)
        } else {
            let res = await createChatInProject(
                projectId: effectiveProjectId,
                text: handoffPrompt,
                model: model
            )
            return (res.ok, res.chatId, "antigravity", res.error)
        }
    }

    /// Reads the last `limit` human-readable user & assistant messages, plus live thinking/tools, queued messages, pending questions & terminal error.
    func readChatStreamState(conversationId: String, appDataDir: String? = nil, limit: Int = 10) -> (
        messages: [[String: Any]],
        liveThinking: String,
        liveTools: [String],
        queuedMessages: [[String: Any]],
        pendingQuestions: [[String: Any]],
        agentError: [String: Any]?
    ) {
        if ClaudeCodeMonitor.isClaudeChatId(conversationId) {
            return ClaudeCodeMonitor.shared.readChatStreamState(chatId: conversationId, limit: limit)
        }
        let currentPhase = activeSnapshot[conversationId]?.phase
        let isRunningNow = (currentPhase == .running || currentPhase == .backgroundTask)
        if !isRunningNow && !isFirstPoll {
            if queuedMessagesByChat.removeValue(forKey: conversationId) != nil {
                persistQueuedMessages()
            }
        }

        let searchDirs = appDataDir.map { [$0] } ?? candidateDataDirs
        var transcriptPath: String?
        for dir in searchDirs {
            let candidate = "\(dir)/brain/\(conversationId)/.system_generated/logs/transcript.jsonl"
            if FileManager.default.fileExists(atPath: candidate) {
                transcriptPath = candidate
                break
            }
        }
        guard let path = transcriptPath, let fh = FileHandle(forReadingAtPath: path) else {
            let queued = (queuedMessagesByChat[conversationId] ?? []).map { ["text": $0.text, "timestamp": $0.timestamp] }
            return ([], "", [], queued, [], nil)
        }
        defer { try? fh.close() }

        let fileSize = (try? fh.seekToEnd()) ?? 0
        let tailWindow: UInt64 = 524_288
        let startOffset = fileSize > tailWindow ? (fileSize - tailWindow) : 0
        try? fh.seek(toOffset: startOffset)

        guard let rawTailData = try? fh.readToEnd(), !rawTailData.isEmpty else {
            let queued = (queuedMessagesByChat[conversationId] ?? []).map { ["text": $0.text, "timestamp": $0.timestamp] }
            return ([], "", [], queued, [], nil)
        }

        // If we seeked into the middle of the file, drop bytes up to and including the first '\n'
        // BEFORE UTF-8 decoding so we never fail on a split multi-byte UTF-8 character (e.g. Cyrillic).
        let alignedData: Data
        if startOffset > 0, let firstNewline = rawTailData.firstIndex(of: 0x0A) {
            let nextIdx = rawTailData.index(after: firstNewline)
            alignedData = rawTailData[nextIdx...]
        } else {
            alignedData = rawTailData
        }

        let tailString = String(decoding: alignedData, as: UTF8.self)
        let lines = tailString.components(separatedBy: "\n").filter { !$0.isEmpty }

        struct ParsedMessage {
            let role: String
            var text: String
            let timestamp: String
            let stepIndex: Int?
            let isTruncated: Bool
            var media: [[String: Any]] = []
        }

        var parsedSteps: [[String: Any]] = []
        var parsedMessages: [ParsedMessage] = []
        var latestThinking = ""
        var latestTools: [String] = []
        var recentUserInputs: [(text: String, createdAt: String)] = []
        let fullPath = path.replacingOccurrences(of: "/transcript.jsonl", with: "/transcript_full.jsonl")

        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stepType = obj["type"] as? String else {
                continue
            }
            parsedSteps.append(obj)

            let createdAt = obj["created_at"] as? String ?? ""
            let stepIndex = obj["step_index"] as? Int
            let truncatedFields = obj["truncated_fields"] as? [String] ?? []
            let contentTruncated = truncatedFields.contains("content")

            if stepType == "USER_INPUT" {
                let raw = obj["content"] as? String ?? ""
                let cleaned = cleanUserInputContent(raw)
                let media = extractMediaAttachments(from: obj, rawContent: raw, conversationId: conversationId)
                if !cleaned.isEmpty || !media.isEmpty {
                    if !cleaned.isEmpty {
                        recentUserInputs.append((text: cleaned, createdAt: createdAt))
                    }
                    parsedMessages.append(ParsedMessage(
                        role: "user",
                        text: String(cleaned.prefix(60_000)),
                        timestamp: createdAt,
                        stepIndex: stepIndex,
                        isTruncated: contentTruncated,
                        media: media
                    ))
                    // New user turn started -> clear previous turn's thinking/tools
                    latestThinking = ""
                    latestTools = []
                }
            } else if stepType == "PLANNER_RESPONSE" {
                let thinking = (obj["thinking"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !thinking.isEmpty {
                    latestThinking = String(thinking.suffix(1_200))
                }

                if let toolCalls = obj["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                    latestTools = toolCalls.map { formatToolCall($0).text }
                }

                let raw = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let media = extractMediaAttachments(from: obj, rawContent: raw, conversationId: conversationId)
                if !raw.isEmpty || !media.isEmpty {
                    parsedMessages.append(ParsedMessage(
                        role: "assistant",
                        text: String(raw.prefix(60_000)),
                        timestamp: createdAt,
                        stepIndex: stepIndex,
                        isTruncated: contentTruncated,
                        media: media
                    ))
                }

                if let toolCalls = obj["tool_calls"] as? [[String: Any]],
                   let askTool = toolCalls.first(where: { ($0["name"] as? String) == "ask_question" }) {
                    let entries = parseAskQuestionEntries(
                        from: askTool,
                        fullTranscriptPath: fullPath,
                        stepIndex: stepIndex,
                        toolCallsTruncated: truncatedFields.contains("tool_calls")
                    )
                    if let firstQ = entries.first?["question"] as? String, !firstQ.isEmpty {
                        let summary: String
                        if entries.count > 1 {
                            summary = "❓ \(firstQ) (+\(entries.count - 1) more)"
                        } else {
                            summary = "❓ \(firstQ)"
                        }
                        parsedMessages.append(ParsedMessage(
                            role: "assistant",
                            text: summary,
                            timestamp: createdAt,
                            stepIndex: stepIndex,
                            isTruncated: false
                        ))
                    }
                }
            }
        }

        // Detect currently pending (unanswered) ask_question from the latest PLANNER_RESPONSE,
        // and check whether the parent turn paused waiting on subagents or background tasks.
        var pendingQuestions: [[String: Any]] = []
        var parentTurnPausedForAsync = false
        if let lastPlannerIdx = parsedSteps.lastIndex(where: { ($0["type"] as? String) == "PLANNER_RESPONSE" }) {
            let plannerStep = parsedSteps[lastPlannerIdx]
            let toolCalls = plannerStep["tool_calls"] as? [[String: Any]] ?? []
            var completedAfterPlanner = 0
            var userInputArrivedAfter = false
            var systemWakeupAfter = false
            if lastPlannerIdx + 1 < parsedSteps.count {
                for step in parsedSteps[(lastPlannerIdx + 1)...] {
                    let st = step["type"] as? String ?? ""
                    if st == "GENERIC" {
                        completedAfterPlanner += 1
                    } else if st == "USER_INPUT" {
                        userInputArrivedAfter = true
                    } else if st == "SYSTEM_MESSAGE" {
                        systemWakeupAfter = true
                    }
                }
            }
            if !userInputArrivedAfter && !toolCalls.isEmpty && completedAfterPlanner < toolCalls.count {
                let remainingTools = Array(toolCalls[completedAfterPlanner...])
                if let askTool = remainingTools.first(where: { ($0["name"] as? String) == "ask_question" }) {
                    let truncatedFields = plannerStep["truncated_fields"] as? [String] ?? []
                    pendingQuestions = parseAskQuestionEntries(
                        from: askTool,
                        fullTranscriptPath: fullPath,
                        stepIndex: plannerStep["step_index"] as? Int,
                        toolCallsTruncated: truncatedFields.contains("tool_calls")
                    )
                }
            } else if !userInputArrivedAfter && !systemWakeupAfter && completedAfterPlanner >= toolCalls.count {
                let plannerText = (plannerStep["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if toolCalls.isEmpty && !plannerText.isEmpty {
                    parentTurnPausedForAsync = true
                }
            }
        }

        if isRunningNow {
            let dataDirForChat = (path as NSString)
                .deletingLastPathComponent // logs
                .components(separatedBy: "/brain/").first ?? searchDirs.first ?? ""
            let inspection = inspectTranscript(
                conversationId: conversationId,
                dataDir: dataDirForChat,
                now: Date(),
                fallbackDate: activeSnapshot[conversationId]?.lastModifiedAt ?? Date()
            )
            let activeTasks = inspection.nonDaemonTasks + (currentPhase == .backgroundTask ? inspection.daemonTasks : [])
            let subStream = readActiveSubagentsLiveStream(
                parentId: conversationId,
                dataDir: dataDirForChat,
                roleMap: inspection.subagentRolesById
            )
            if parentTurnPausedForAsync && (!activeTasks.isEmpty || !subStream.tools.isEmpty || !subStream.thinking.isEmpty) {
                latestThinking = ""
                latestTools = []
            }
            if !subStream.thinking.isEmpty {
                latestThinking = subStream.thinking
            }
            for task in activeTasks {
                if !latestTools.contains(task.summary) {
                    latestTools.append(task.summary)
                }
            }
            for subTool in subStream.tools {
                if !latestTools.contains(subTool) {
                    latestTools.append(subTool)
                }
            }
        }

        var recent = Array(parsedMessages.suffix(limit))

        // Hydrate any messages that were truncated in compact transcript.jsonl from transcript_full.jsonl
        let neededSteps = Set(recent.compactMap { $0.isTruncated ? $0.stepIndex : nil })
        if !neededSteps.isEmpty {
            let fullContents = loadFullStepContents(from: fullPath, stepIndices: neededSteps)
            if !fullContents.isEmpty {
                for idx in recent.indices {
                    if recent[idx].isTruncated,
                       let si = recent[idx].stepIndex,
                       let fullRaw = fullContents[si] {
                        let resolved = recent[idx].role == "user"
                            ? cleanUserInputContent(fullRaw)
                            : fullRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !resolved.isEmpty {
                            recent[idx].text = String(resolved.prefix(60_000))
                        }
                    }
                }
            }
        }

        let messages: [[String: Any]] = recent.map { msg in
            var dict: [String: Any] = [
                "role": msg.role,
                "text": msg.text,
                "timestamp": msg.timestamp
            ]
            if !msg.media.isEmpty {
                dict["media"] = msg.media
            }
            return dict
        }

        // Remove any queued messages that have already been picked up as USER_INPUT in transcript.jsonl
        if var pending = queuedMessagesByChat[conversationId], !pending.isEmpty {
            let beforeCount = pending.count
            let isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoPlain = ISO8601DateFormatter()
            isoPlain.formatOptions = [.withInternetDateTime]
            func parseDate(_ raw: String) -> Date? {
                guard !raw.isEmpty else { return nil }
                return isoFrac.date(from: raw) ?? isoPlain.date(from: raw)
            }

            pending.removeAll { item in
                let queuedAt = parseDate(item.timestamp)
                return recentUserInputs.contains { u in
                    if let qDate = queuedAt, let uDate = parseDate(u.createdAt), uDate < qDate.addingTimeInterval(-15) {
                        return false
                    }
                    return u.text.contains(item.text) || item.text.contains(u.text)
                }
            }
            if pending.count != beforeCount {
                queuedMessagesByChat[conversationId] = pending.isEmpty ? nil : pending
                persistQueuedMessages()
            }
        }

        let queuedPayload = (queuedMessagesByChat[conversationId] ?? []).map {
            ["text": $0.text, "timestamp": $0.timestamp] as [String: Any]
        }

        var agentErrorPayload: [String: Any]? = nil
        let isWithinRetryGrace = locallyRetriedAt[conversationId].map { Date().timeIntervalSince($0) < 8.0 } ?? false
        if !isRunningNow && !isWithinRetryGrace {
            for step in parsedSteps.reversed() {
                let st = step["type"] as? String ?? ""
                if st == "CHECKPOINT" { continue }
                if st == "ERROR_MESSAGE" {
                    let rawErr = (step["error"] as? String) ?? (step["content"] as? String) ?? ""
                    let cleaned = Self.cleanAgentErrorMessage(rawErr)
                    var dict: [String: Any] = [
                        "title": "Agent terminated due to error",
                        "message": cleaned,
                        "timestamp": (step["created_at"] as? String) ?? ""
                    ]
                    if let si = step["step_index"] as? Int {
                        dict["stepIndex"] = si
                    }
                    agentErrorPayload = dict
                }
                break
            }
        }

        return (
            messages,
            isRunningNow ? latestThinking : "",
            isRunningNow ? latestTools : [],
            queuedPayload,
            pendingQuestions,
            agentErrorPayload
        )
    }

    /// Parses `ask_question` tool_call arguments (handles both JSON-stringified `questions` and direct array,
    /// with optional hydration from `transcript_full.jsonl` when `tool_calls` was truncated).
    private func parseAskQuestionEntries(
        from toolCall: [String: Any],
        fullTranscriptPath: String?,
        stepIndex: Int?,
        toolCallsTruncated: Bool
    ) -> [[String: Any]] {
        var effectiveTool = toolCall

        if toolCallsTruncated, let fullPath = fullTranscriptPath, let targetIdx = stepIndex {
            if let fullTool = loadFullAskQuestionToolCall(from: fullPath, stepIndex: targetIdx) {
                effectiveTool = fullTool
            }
        }

        guard let args = effectiveTool["args"] as? [String: Any] else { return [] }

        var rawQuestions: [[String: Any]] = []
        if let arr = args["questions"] as? [[String: Any]] {
            rawQuestions = arr
        } else if let str = args["questions"] as? String,
                  let data = str.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            rawQuestions = parsed
        } else if let fullPath = fullTranscriptPath, let targetIdx = stepIndex,
                  let fullTool = loadFullAskQuestionToolCall(from: fullPath, stepIndex: targetIdx),
                  let fullArgs = fullTool["args"] as? [String: Any] {
            if let arr = fullArgs["questions"] as? [[String: Any]] {
                rawQuestions = arr
            } else if let str = fullArgs["questions"] as? String,
                      let data = str.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                rawQuestions = parsed
            }
        }

        var normalized: [[String: Any]] = []
        for (idx, q) in rawQuestions.enumerated() {
            let questionText = (q["question"] as? String ?? q["Question"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !questionText.isEmpty else { continue }
            let isMulti = (q["is_multi_select"] as? Bool)
                ?? (q["isMultiSelect"] as? Bool)
                ?? (q["IsMultiSelect"] as? Bool)
                ?? false

            var options: [String] = []
            if let strOpts = q["options"] as? [String] {
                options = strOpts
            } else if let anyOpts = q["options"] as? [Any] {
                for opt in anyOpts {
                    if let s = opt as? String {
                        options.append(s)
                    } else if let dict = opt as? [String: Any],
                              let t = (dict["text"] as? String) ?? (dict["Text"] as? String) {
                        options.append(t)
                    }
                }
            }

            normalized.append([
                "index": idx,
                "question": questionText,
                "isMultiSelect": isMulti,
                "options": options
            ])
        }
        return normalized
    }

    private func loadFullAskQuestionToolCall(from fullPath: String, stepIndex: Int) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)), !data.isEmpty else {
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.components(separatedBy: "\n").reversed() where !line.isEmpty {
            guard line.contains("ask_question"),
                  let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  (obj["step_index"] as? Int) == stepIndex,
                  let tcs = obj["tool_calls"] as? [[String: Any]] else {
                continue
            }
            if let ask = tcs.first(where: { ($0["name"] as? String) == "ask_question" }) {
                return ask
            }
        }
        return nil
    }

    /// Reads full untruncated `content` fields for specific `step_index` values from `transcript_full.jsonl`.
    private func loadFullStepContents(from fullPath: String, stepIndices: Set<Int>) -> [Int: String] {
        guard !stepIndices.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
              !data.isEmpty else {
            return [:]
        }

        let text = String(decoding: data, as: UTF8.self)
        var result: [Int: String] = [:]
        var remaining = stepIndices

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if remaining.isEmpty { break }
            // Quick substring pre-filter before paying JSONSerialization cost
            guard line.contains("\"PLANNER_RESPONSE\"") || line.contains("\"USER_INPUT\"") else { continue }
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let si = obj["step_index"] as? Int,
                  remaining.contains(si),
                  let content = obj["content"] as? String else {
                continue
            }
            result[si] = content
            remaining.remove(si)
        }
        return result
    }

    /// Backward-compatible wrapper
    func readRecentMessages(conversationId: String, appDataDir: String? = nil, limit: Int = 8) -> [[String: Any]] {
        readChatStreamState(conversationId: conversationId, appDataDir: appDataDir, limit: limit).messages
    }

    /// Extracts attached media (photos, files) from a transcript step's `media` array,
    /// inline markdown image embeds `![alt](path)`, direct `file://` image links, and
    /// images embedded inside `.md` artifacts referenced by the message (e.g. carousels).
    private func extractMediaAttachments(from obj: [String: Any], rawContent: String, conversationId: String) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var seenPaths = Set<String>()

        func appendIfValid(rawURI: String, explicitMime: String?, ownerConversationId: String = conversationId) {
            let path = normalizeMediaPath(rawURI, conversationId: ownerConversationId)
            guard !path.isEmpty, !seenPaths.contains(path) else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                return
            }
            seenPaths.insert(path)
            let mime = (explicitMime?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? Self.inferMimeType(forPath: path)
            let name = (path as NSString).lastPathComponent
            let encodedPath = Self.encodeQueryValue(path)
            result.append([
                "name": name,
                "mimeType": mime,
                "url": "/api/chat/\(conversationId)/media?path=\(encodedPath)"
            ])
        }

        if let mediaArr = obj["media"] as? [[String: Any]] {
            for item in mediaArr {
                let uri = (item["uri"] as? String) ?? (item["path"] as? String) ?? ""
                let mime = (item["mime_type"] as? String) ?? (item["mimeType"] as? String)
                appendIfValid(rawURI: uri, explicitMime: mime)
            }
        }

        // 1. Inline markdown image embeds like ![alt](/Users/.../foo.png) (handles nested brackets in alt)
        if !rawContent.isEmpty, rawContent.contains("![") {
            for candidate in Self.extractMarkdownImageSources(from: rawContent) {
                let mime = Self.inferMimeType(forPath: candidate)
                if mime.hasPrefix("image/") {
                    appendIfValid(rawURI: candidate, explicitMime: mime)
                }
            }
        }

        // 2. Referenced .md artifacts (e.g. [amazfit_gtr4_photo_candidates.md](file:///.../brain/<id>/...md))
        //    and direct file:// image links inside assistant replies so mobile clients immediately see
        //    the candidate/carousel photos right in the chat stream as well as inside the Artifacts sheet.
        if !rawContent.isEmpty, rawContent.contains("](") {
            var visitedArtifacts = Set<String>()
            for target in Self.extractMarkdownLinkTargets(from: rawContent) {
                let pathOnly = target.components(separatedBy: "#").first ?? target
                let lower = pathOnly.lowercased()
                let directMime = Self.inferMimeType(forPath: pathOnly)
                if directMime.hasPrefix("image/") {
                    appendIfValid(rawURI: pathOnly, explicitMime: directMime)
                    continue
                }
                guard lower.hasSuffix(".md") else { continue }
                let resolvedPath = normalizeMediaPath(pathOnly, conversationId: conversationId)
                let fileName = (resolvedPath as NSString).lastPathComponent
                guard !fileName.isEmpty else { continue }

                var artifactConvId = conversationId
                let comps = (resolvedPath as NSString).pathComponents
                if let brainIdx = comps.firstIndex(of: "brain"), brainIdx + 1 < comps.count {
                    let cid = comps[brainIdx + 1]
                    if !cid.isEmpty, cid != fileName {
                        artifactConvId = cid
                    }
                }
                let visitKey = "\(artifactConvId)/\(fileName)"
                guard visitedArtifacts.insert(visitKey).inserted else { continue }

                if let mdText = readArtifact(conversationId: artifactConvId, name: fileName),
                   mdText.contains("![") {
                    var addedFromArtifact = 0
                    for imgSrc in Self.extractMarkdownImageSources(from: mdText) {
                        let mime = Self.inferMimeType(forPath: imgSrc)
                        if mime.hasPrefix("image/") {
                            let before = result.count
                            appendIfValid(rawURI: imgSrc, explicitMime: mime, ownerConversationId: artifactConvId)
                            if result.count > before {
                                addedFromArtifact += 1
                                if addedFromArtifact >= 12 { break }
                            }
                        }
                    }
                }
            }
        }

        return result
    }

    /// Scans `![alt](src)` across `text` with balanced square brackets inside `alt`.
    private static func extractMarkdownImageSources(from text: String) -> [String] {
        let chars = Array(text)
        let n = chars.count
        var out: [String] = []
        var i = 0
        while i + 4 < n {
            if chars[i] == "!" && chars[i + 1] == "[" {
                var depth = 1
                var j = i + 2
                while j < n && depth > 0 {
                    if chars[j] == "[" { depth += 1 }
                    else if chars[j] == "]" { depth -= 1 }
                    else if chars[j] == "\n" { break }
                    j += 1
                }
                if depth == 0 && j < n && chars[j] == "(" {
                    var k = j + 1
                    var parenDepth = 1
                    while k < n && parenDepth > 0 {
                        if chars[k] == "(" { parenDepth += 1 }
                        else if chars[k] == ")" { parenDepth -= 1 }
                        else if chars[k] == "\n" { break }
                        k += 1
                    }
                    if parenDepth == 0 {
                        let rawSrc = String(chars[(j + 1)..<(k - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rawSrc.isEmpty && !rawSrc.hasPrefix("http://") && !rawSrc.hasPrefix("https://") {
                            out.append(rawSrc)
                        }
                        i = k
                        continue
                    }
                }
            }
            i += 1
        }
        return out
    }

    /// Scans `[label](target)` (excluding `![alt](src)`) across `text` with balanced brackets.
    private static func extractMarkdownLinkTargets(from text: String) -> [String] {
        let chars = Array(text)
        let n = chars.count
        var out: [String] = []
        var i = 0
        while i + 3 < n {
            if chars[i] == "[" && (i == 0 || chars[i - 1] != "!") {
                var depth = 1
                var j = i + 1
                while j < n && depth > 0 {
                    if chars[j] == "[" { depth += 1 }
                    else if chars[j] == "]" { depth -= 1 }
                    else if chars[j] == "\n" { break }
                    j += 1
                }
                if depth == 0 && j < n && chars[j] == "(" {
                    var k = j + 1
                    var parenDepth = 1
                    while k < n && parenDepth > 0 {
                        if chars[k] == "(" { parenDepth += 1 }
                        else if chars[k] == ")" { parenDepth -= 1 }
                        else if chars[k] == "\n" { break }
                        k += 1
                    }
                    if parenDepth == 0 {
                        let rawTarget = String(chars[(j + 1)..<(k - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rawTarget.isEmpty {
                            out.append(rawTarget)
                        }
                        i = k
                        continue
                    }
                }
            }
            i += 1
        }
        return out
    }

    private func normalizeMediaPath(_ raw: String, conversationId: String = "") -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hashIdx = trimmed.firstIndex(of: "#") {
            trimmed = String(trimmed[..<hashIdx])
        }
        if trimmed.hasPrefix("file://") {
            if let url = URL(string: trimmed) {
                return url.path
            }
            let stripped = String(trimmed.dropFirst("file://".count))
            return stripped.removingPercentEncoding ?? stripped
        }
        if let decoded = trimmed.removingPercentEncoding, decoded.hasPrefix("/") {
            return decoded
        }
        // Relative filename inside conversation brain directory (e.g. "01_photo.jpg")
        if !trimmed.hasPrefix("/"), !trimmed.contains("://"), !conversationId.isEmpty {
            let safeName = (trimmed as NSString).lastPathComponent
            if !safeName.isEmpty, !safeName.hasPrefix(".") {
                for dir in candidateDataDirs {
                    let candidate = "\(dir)/brain/\(conversationId)/\(safeName)"
                    if FileManager.default.fileExists(atPath: candidate) {
                        return candidate
                    }
                }
            }
        }
        return trimmed
    }

    /// Validates that a requested media file path belongs to the conversation's brain directory,
    /// HUD uploads cache, or (for image/video/audio media) the active project workspace / brain store.
    func resolveAllowedMediaFile(conversationId: String, requestedPath: String) -> (url: URL, mimeType: String)? {
        let cleaned = normalizeMediaPath(requestedPath, conversationId: conversationId)
        guard !cleaned.isEmpty, cleaned.hasPrefix("/") else { return nil }

        let targetURL = URL(fileURLWithPath: cleaned).standardizedFileURL.resolvingSymlinksInPath()
        let targetPath = targetURL.path
        let mimeType = Self.inferMimeType(forPath: targetPath)
        let isRichMedia = mimeType.hasPrefix("image/") || mimeType.hasPrefix("video/") || mimeType.hasPrefix("audio/")

        var fullAccessRoots: [String] = candidateDataDirs.map { dir in
            URL(fileURLWithPath: "\(dir)/brain/\(conversationId)")
                .standardizedFileURL.resolvingSymlinksInPath().path
        }
        let uploadsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/AntigravityHUD/uploads")
            .standardizedFileURL.resolvingSymlinksInPath().path
        fullAccessRoots.append(uploadsRoot)

        var mediaOnlyRoots: [String] = candidateDataDirs.map { dir in
            URL(fileURLWithPath: "\(dir)/brain")
                .standardizedFileURL.resolvingSymlinksInPath().path
        }
        if let wp = resolveWorkspacePath(conversationId: conversationId, projectId: ""), !wp.isEmpty {
            let wpResolved = URL(fileURLWithPath: wp).standardizedFileURL.resolvingSymlinksInPath().path
            mediaOnlyRoots.append(wpResolved)
        }

        let inFullRoot = fullAccessRoots.contains { root in
            targetPath == root || targetPath.hasPrefix(root + "/")
        }
        let inMediaRoot = isRichMedia && mediaOnlyRoots.contains { root in
            targetPath == root || targetPath.hasPrefix(root + "/")
        }
        guard inFullRoot || inMediaRoot else { return nil }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetPath, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: targetPath),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 30 * 1024 * 1024 {
            return nil
        }

        return (targetURL, mimeType)
    }

    private static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    nonisolated static func inferMimeType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic", "heif": return "image/heic"
        case "bmp": return "image/bmp"
        case "tiff", "tif": return "image/tiff"
        case "svg": return "image/svg+xml"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    private func cleanUserInputContent(_ raw: String) -> String {
        if let start = raw.range(of: "<USER_REQUEST>") {
            let after = raw[start.upperBound...]
            let body: Substring
            if let end = after.range(of: "</USER_REQUEST>") {
                body = after[..<end.lowerBound]
            } else {
                body = after
            }
            return body.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func bringAntigravityAppToFront() {
        let workspace = NSWorkspace.shared
        let runningApps = workspace.runningApplications.filter { app in
            guard let name = app.localizedName?.lowercased() else { return false }
            let bundleId = app.bundleIdentifier?.lowercased() ?? ""
            if bundleId == "com.solotounicorn.antigravityhud" { return false }
            return name.contains("antigravity") || bundleId.contains("antigravity")
        }

        if let targetApp = runningApps.first, let bundleURL = targetApp.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            workspace.openApplication(at: bundleURL, configuration: config, completionHandler: nil)
            return
        }

        let fallbackPaths = [
            "/Applications/Antigravity.app",
            "/Applications/Antigravity 2.app",
            "/Applications/Antigravity (Dual).app"
        ]
        for path in fallbackPaths where FileManager.default.fileExists(atPath: path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            workspace.openApplication(at: URL(fileURLWithPath: path), configuration: config, completionHandler: nil)
            break
        }
    }

    /// Detects the project currently open in the active Antigravity Desktop window via CDP `/json`.
    /// Falls back to `("", "Global")` if Global is open or no project window is active.
    func detectActiveDesktopProject() async -> (projectId: String, projectName: String) {
        let groups = fetchProjectsWithChats(maxPerProject: 4)
        let rawTarget = await Task.detached(priority: .userInitiated) { () -> (section: String, convId: String, titleProject: String)? in
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let portFiles = [
                "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
            ]
            var candidatePorts: [Int] = []
            for file in portFiles {
                if let content = try? String(contentsOfFile: file, encoding: .utf8),
                   let firstLine = content.components(separatedBy: .newlines).first,
                   let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
                   port > 0, !candidatePorts.contains(port) {
                    candidatePorts.append(port)
                }
            }
            guard !candidatePorts.isEmpty else { return nil }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 0.7
            cfg.timeoutIntervalForResource = 1.2
            let session = URLSession(configuration: cfg)

            for port in candidatePorts {
                guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                      let (data, _) = try? await session.data(from: listURL),
                      let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    continue
                }
                let validPages = targets.filter { t in
                    let type = t["type"] as? String ?? ""
                    let url = t["url"] as? String ?? ""
                    return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
                }
                guard let topPage = validPages.first else { continue }
                let urlStr = topPage["url"] as? String ?? ""
                let titleStr = topPage["title"] as? String ?? ""

                var sectionVal = ""
                var convIdVal = ""
                if let comps = URLComponents(string: urlStr) {
                    sectionVal = comps.queryItems?.first(where: { $0.name == "section" })?.value ?? ""
                    if comps.path.hasPrefix("/c/") {
                        convIdVal = String(comps.path.dropFirst(3)).components(separatedBy: "/").first ?? ""
                    }
                }

                // Antigravity window titles follow: "<Chat Title> - <projectName> - Antigravity" or "<projectName> - Antigravity"
                var parsedTitleProject = ""
                let titleParts = titleStr.components(separatedBy: " - ")
                if titleParts.count >= 2, titleParts.last?.trimmingCharacters(in: .whitespaces).lowercased().contains("antigravity") == true {
                    parsedTitleProject = titleParts[titleParts.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
                }

                return (sectionVal, convIdVal, parsedTitleProject)
            }
            return nil
        }.value

        guard let rawTarget else {
            return ("", "Global")
        }

        if rawTarget.section == "outside-of-project" || rawTarget.section == "Global" {
            return ("", "Global")
        }

        if !rawTarget.section.isEmpty {
            if let match = groups.first(where: { $0.projectId == rawTarget.section }) {
                return (match.projectId, match.name)
            }
            return (rawTarget.section, rawTarget.titleProject.isEmpty ? "Project" : rawTarget.titleProject)
        }

        if !rawTarget.convId.isEmpty {
            if let active = items.first(where: { $0.id == rawTarget.convId }), !active.projectId.isEmpty, active.projectId != "outside-of-project" {
                return (active.projectId, active.projectName.isEmpty ? "Project" : active.projectName)
            }
            for g in groups where !g.projectId.isEmpty && g.projectId != "outside-of-project" {
                if g.chats.contains(where: { $0.chat.id == rawTarget.convId }) {
                    return (g.projectId, g.name)
                }
            }
        }

        if !rawTarget.titleProject.isEmpty {
            let lowered = rawTarget.titleProject.lowercased()
            if let match = groups.first(where: { !$0.projectId.isEmpty && $0.projectId != "outside-of-project" && $0.name.lowercased() == lowered }) {
                return (match.projectId, match.name)
            }
        }

        return ("", "Global")
    }

    /// Ensures Antigravity Desktop is running with a reachable CDP page target, launching it if needed.
    func ensureAntigravityReadyForVoice(bringToFront: Bool) async -> Bool {
        if bringToFront {
            bringAntigravityAppToFront()
        }

        func hasLiveTarget() async -> Bool {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let portFiles = [
                "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
            ]
            var ports: [Int] = []
            for file in portFiles {
                if let content = try? String(contentsOfFile: file, encoding: .utf8),
                   let firstLine = content.components(separatedBy: .newlines).first,
                   let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
                   port > 0, !ports.contains(port) {
                    ports.append(port)
                }
            }
            guard !ports.isEmpty else { return false }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 0.7
            cfg.timeoutIntervalForResource = 1.2
            let session = URLSession(configuration: cfg)
            for port in ports {
                guard let url = URL(string: "http://127.0.0.1:\(port)/json"),
                      let (data, _) = try? await session.data(from: url),
                      let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    continue
                }
                let ok = targets.contains { t in
                    let type = t["type"] as? String ?? ""
                    let u = t["url"] as? String ?? ""
                    return type == "page" && !u.hasPrefix("devtools://") && !u.hasPrefix("plugin://")
                }
                if ok { return true }
            }
            return false
        }

        if await Task.detached(priority: .userInitiated, operation: { await hasLiveTarget() }).value {
            return true
        }

        // Launch Antigravity if it wasn't running yet
        if !bringToFront {
            bringAntigravityAppToFront()
        }

        for _ in 0..<24 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if await Task.detached(priority: .userInitiated, operation: { await hasLiveTarget() }).value {
                try? await Task.sleep(nanoseconds: 350_000_000)
                return true
            }
        }
        return false
    }

    /// Opens an empty New Conversation composer in Antigravity Desktop (used when the user says e.g. "Orbit, open a new chat" with no message body).
    func openEmptyNewConversation(projectId: String) async -> (ok: Bool, error: String?) {
        let ready = await ensureAntigravityReadyForVoice(bringToFront: true)
        guard ready else {
            return (false, "Antigravity is not running")
        }
        return await Task.detached(priority: .userInitiated) { () -> (ok: Bool, error: String?) in
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let portFiles = [
                "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
            ]
            var ports: [Int] = []
            for file in portFiles {
                if let content = try? String(contentsOfFile: file, encoding: .utf8),
                   let firstLine = content.components(separatedBy: .newlines).first,
                   let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
                   port > 0, !ports.contains(port) {
                    ports.append(port)
                }
            }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 1.5
            cfg.timeoutIntervalForResource = 5.0
            let session = URLSession(configuration: cfg)
            let validSection = (!projectId.isEmpty && projectId != "outside-of-project" && projectId != "Global") ? projectId : ""
            let routePath = validSection.isEmpty ? "/?section=outside-of-project" : "/?section=\(validSection)"

            for port in ports {
                guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                      let (data, _) = try? await session.data(from: listURL),
                      let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                      let pageTarget = targets.first(where: {
                          let type = $0["type"] as? String ?? ""
                          let u = $0["url"] as? String ?? ""
                          return type == "page" && !u.hasPrefix("devtools://") && !u.hasPrefix("plugin://")
                      }),
                      let wsUrlStr = pageTarget["webSocketDebuggerUrl"] as? String,
                      let wsUrl = URL(string: wsUrlStr) else {
                    continue
                }
                let ws = session.webSocketTask(with: wsUrl)
                ws.resume()
                defer { ws.cancel(with: .normalClosure, reason: nil) }

                let expr = """
                (() => {
                  const target = \(Self.jsStringLiteral(routePath));
                  window.history.pushState({}, '', target);
                  window.dispatchEvent(new PopStateEvent('popstate'));
                  setTimeout(() => {
                    const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                      || document.querySelector('[contenteditable="true"][role="combobox"]')
                      || document.querySelector('[contenteditable="true"]');
                    if (el) el.focus();
                  }, 250);
                  return true;
                })()
                """
                let payload: [String: Any] = [
                    "id": 1,
                    "method": "Runtime.evaluate",
                    "params": ["expression": expr, "returnByValue": true]
                ]
                if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                   let jsonStr = String(data: jsonData, encoding: .utf8) {
                    try? await ws.send(.string(jsonStr))
                    _ = try? await ws.receive()
                    return (true, nil)
                }
            }
            return (false, "No reachable Antigravity window")
        }.value
    }

    nonisolated private static func navigateAntigravityViaCDP(conversationId: String, projectId: String) async {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else { return }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 0.6
        sessionConfig.timeoutIntervalForResource = 1.2
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            // Prefer window already open to this conversation or project section
            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()

            let validSection = (!projectId.isEmpty && projectId != "outside-of-project") ? projectId : ""
            let routePath = validSection.isEmpty
                ? "/c/\(conversationId)"
                : "/c/\(conversationId)?section=\(validSection)"

            let jsExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              window.history.pushState({}, '', target);
              window.dispatchEvent(new PopStateEvent('popstate'));
              window.focus();
              return true;
            })()
            """

            let bringFrontPayload: [String: Any] = [
                "id": 1,
                "method": "Page.bringToFront"
            ]
            let evalPayload: [String: Any] = [
                "id": 2,
                "method": "Runtime.evaluate",
                "params": [
                    "expression": jsExpr,
                    "returnByValue": true
                ]
            ]

            if let frontData = try? JSONSerialization.data(withJSONObject: bringFrontPayload),
               let frontStr = String(data: frontData, encoding: .utf8) {
                try? await ws.send(.string(frontStr))
            }

            if let evalData = try? JSONSerialization.data(withJSONObject: evalPayload),
               let evalStr = String(data: evalData, encoding: .utf8) {
                try? await ws.send(.string(evalStr))
                // Wait briefly for Electron to process the command before closing socket
                _ = try? await ws.receive()
            }

            ws.cancel(with: .normalClosure, reason: nil)
            break
        }
    }

    nonisolated private static func stopGenerationViaCDP(conversationId: String, projectId: String) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, "Antigravity DevTools port not found")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 4.0
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
                      let reqStr = String(data: reqData, encoding: .utf8) else { return nil }
                do {
                    try await ws.send(.string(reqStr))
                    for _ in 0..<24 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            let validSection = (!projectId.isEmpty && projectId != "outside-of-project") ? projectId : ""
            let routePath = validSection.isEmpty
                ? "/c/\(conversationId)"
                : "/c/\(conversationId)?section=\(validSection)"

            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                window.history.pushState({}, '', target);
                window.dispatchEvent(new PopStateEvent('popstate'));
                return 'navigated';
              }
              return 'already';
            })()
            """
            let navRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])
            let navState = ((navRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
            if navState == "navigated" {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            let clickStopExpr = """
            (() => {
              const btns = Array.from(document.querySelectorAll('button')).filter(b => {
                if (b.disabled) return false;
                const r = b.getBoundingClientRect();
                return r.width > 0 && r.height > 0;
              });
              // Prefer composer Cancel button (e.g. aria-label="Cancel (⌃C)") at bottom of page
              const composerCancels = btns.filter(b => {
                const label = ((b.getAttribute('aria-label') || '') + ' ' + (b.getAttribute('title') || '') + ' ' + (b.innerText || '')).trim();
                return /^cancel(\\s|$|\\()/i.test(label) || /^stop\\s*(generat|response|turn|agent)/i.test(label);
              }).sort((a, b) => b.getBoundingClientRect().y - a.getBoundingClientRect().y);

              let target = composerCancels[0];
              if (!target) {
                target = btns.find(b => /stop execution/i.test(b.getAttribute('aria-label') || ''));
              }
              if (!target) return 'not_found';
              target.click();
              return 'clicked:' + (target.getAttribute('aria-label') || target.innerText || 'stop');
            })()
            """

            var callId = 2
            for _ in 0..<8 {
                let res = await cdpCall(id: callId, method: "Runtime.evaluate", params: [
                    "expression": clickStopExpr,
                    "returnByValue": true
                ])
                callId += 1
                let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
                if val.hasPrefix("clicked:") {
                    return (true, nil)
                }
                try? await Task.sleep(nanoseconds: 220_000_000)
            }

            return (false, "Stop button not found (chat already finished)")
        }

        return (false, "No active Antigravity window")
    }

    nonisolated private static func cancelQueuedMessageViaCDP(conversationId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, "Antigravity DevTools port not found")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 4.0
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
                      let reqStr = String(data: reqData, encoding: .utf8) else { return nil }
                do {
                    try await ws.send(.string(reqStr))
                    for _ in 0..<24 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            let validSection = (!projectId.isEmpty && projectId != "outside-of-project") ? projectId : ""
            let routePath = validSection.isEmpty
                ? "/c/\(conversationId)"
                : "/c/\(conversationId)?section=\(validSection)"

            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                window.history.pushState({}, '', target);
                window.dispatchEvent(new PopStateEvent('popstate'));
                return 'navigated';
              }
              return 'already';
            })()
            """
            let navRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])
            let navState = ((navRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
            if navState == "navigated" {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }

            let cancelQueuedExpr = """
            (() => {
              const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim();
              const targetNorm = norm(\(Self.jsStringLiteral(text)));
              const shortLabel = targetNorm.length > 60 ? (targetNorm.slice(0, 57) + '...') : targetNorm;
              const expectedDeleteAria = 'Delete: ' + shortLabel;

              const expandBtn = document.querySelector('[data-testid="queued-messages-expand-button"]');
              if (expandBtn && expandBtn.getAttribute('aria-expanded') === 'false') {
                expandBtn.click();
                return 'expanded';
              }

              const isVisible = (el) => {
                if (!el || el.disabled) return false;
                const r = el.getBoundingClientRect();
                return r.width > 0 && r.height > 0;
              };

              const decorators = Array.from(document.querySelectorAll('[data-testid="queued-decorators"]'));
              const deleteBtns = [];
              for (const dec of decorators) {
                const btns = Array.from(dec.querySelectorAll('button')).filter(isVisible);
                for (const b of btns) {
                  const aria = (b.getAttribute('aria-label') || '').trim();
                  if (/^Delete(:|$)/i.test(aria) || /^Cancel Sending Message$/i.test(aria)) {
                    deleteBtns.push({ btn: b, dec, aria });
                  }
                }
              }

              if (deleteBtns.length === 0) return 'not_found';

              // 1. Exact aria-label match ("Delete: <first 57 chars>...")
              let match = deleteBtns.find(x => x.aria === expectedDeleteAria);

              // 2. Match by row text next to the decorator
              if (!match && targetNorm) {
                match = deleteBtns.find(x => {
                  const row = x.dec.closest('.flex-row, [role="listitem"], div')?.parentElement || x.dec.parentElement?.parentElement;
                  const rowText = norm(row ? row.innerText : '');
                  return rowText && (rowText.includes(targetNorm) || targetNorm.includes(rowText) || (shortLabel && rowText.includes(shortLabel.replace(/\\.\\.\\.$/, ''))));
                });
              }

              // 3. Single queued item fallback
              if (!match && deleteBtns.length === 1) {
                match = deleteBtns[0];
              }

              if (!match) return 'not_matched';
              match.btn.click();
              return 'clicked:' + (match.aria || 'delete');
            })()
            """

            var callId = 2
            for _ in 0..<7 {
                let res = await cdpCall(id: callId, method: "Runtime.evaluate", params: [
                    "expression": cancelQueuedExpr,
                    "returnByValue": true
                ])
                callId += 1
                let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
                if val.hasPrefix("clicked:") {
                    return (true, nil)
                }
                if val == "expanded" {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                try? await Task.sleep(nanoseconds: 220_000_000)
            }

            return (false, "Queued message is no longer in the queue")
        }

        return (false, "No active Antigravity window")
    }

    /// Reads Antigravity's `~/.gemini/config/config.json` to check whether `queuedMessageDeliveryStrategy`
    /// is configured to `NEXT_INVOCATION` (`Send Immediately` on plain `Enter`) rather than the default `WHEN_IDLE` (`Queue`).
    nonisolated private static func isDesktopDefaultImmediateSend() -> Bool {
        let cfgPath = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.gemini/config/config.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["queuedMessageDeliveryStrategy"] else {
            return false
        }
        if let num = raw as? Int {
            return num == 1 // T.MessageDeliveryStrategy.NEXT_INVOCATION == 1
        }
        if let str = raw as? String {
            let upper = str.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return upper == "NEXT_INVOCATION" || upper == "MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION" || upper == "1"
        }
        return false
    }

    /// Clicks any visible `Send all (...)` button inside `[data-testid="pending-user-messages"]`
    /// and, if `text` accidentally landed in `[data-testid="queued-messages-card"]`, clicks its `Send Now` button.
    nonisolated private static func flushImmediateDeliveryOnOpenWS(
        text: String,
        cdpCall: (Int, String, [String: Any]) async -> [String: Any]?,
        baseId: Int
    ) async {
        let expr = """
        (() => {
          const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim();
          const targetNorm = norm(\(Self.jsStringLiteral(text)));
          const shortLabel = targetNorm.length > 60 ? (targetNorm.slice(0, 57) + '...') : targetNorm;
          const expectedSendNowAria = targetNorm ? ('Send now: ' + shortLabel) : 'Send Now';

          const isVisible = (el) => {
            if (!el || el.disabled) return false;
            const r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          };

          // 1. If the message landed in QueuedMessagesCard (WHEN_IDLE), click its Send Now button
          const expandBtn = document.querySelector('[data-testid="queued-messages-expand-button"]');
          if (expandBtn && expandBtn.getAttribute('aria-expanded') === 'false') {
            expandBtn.click();
          }
          const decorators = Array.from(document.querySelectorAll('[data-testid="queued-decorators"]'));
          for (const dec of decorators) {
            const btns = Array.from(dec.querySelectorAll('button')).filter(isVisible);
            for (const b of btns) {
              const aria = (b.getAttribute('aria-label') || '').trim();
              if (!/^Send now(:|$)/i.test(aria)) continue;
              if (aria === expectedSendNowAria) {
                b.click();
                return 'clicked_send_now';
              }
              if (targetNorm) {
                const row = dec.closest('.flex-row, [role="listitem"], div')?.parentElement || dec.parentElement?.parentElement;
                const rowText = norm(row ? row.innerText : '');
                if (rowText && (rowText.includes(targetNorm) || targetNorm.includes(rowText))) {
                  b.click();
                  return 'clicked_send_now_row';
                }
              }
            }
          }

          // 2. If status === IDLE left a NEXT_INVOCATION message in pending-user-messages with "Send all (N)", click it
          const pendingBox = document.querySelector('[data-testid="pending-user-messages"]');
          if (pendingBox) {
            const sendAllBtn = Array.from(pendingBox.querySelectorAll('button'))
              .find(b => isVisible(b) && /^Send all\\b/i.test((b.innerText || b.textContent || '').trim()));
            if (sendAllBtn) {
              sendAllBtn.click();
              return 'clicked_send_all';
            }
          }

          return 'ok';
        })()
        """
        try? await Task.sleep(nanoseconds: 160_000_000)
        let res = await cdpCall(baseId, "Runtime.evaluate", [
            "expression": expr,
            "returnByValue": true
        ])
        let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
        if val.hasPrefix("clicked_send_now") {
            // Check once more 150ms later in case pending-user-messages "Send all" appeared while IDLE
            try? await Task.sleep(nanoseconds: 150_000_000)
            _ = await cdpCall(baseId + 1, "Runtime.evaluate", [
                "expression": expr,
                "returnByValue": true
            ])
        }
    }

    nonisolated private static func sendQueuedMessageNowViaCDP(conversationId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, "Antigravity DevTools port not found")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 4.5
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
                      let reqStr = String(data: reqData, encoding: .utf8) else { return nil }
                do {
                    try await ws.send(.string(reqStr))
                    for _ in 0..<24 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            let validSection = (!projectId.isEmpty && projectId != "outside-of-project") ? projectId : ""
            let routePath = validSection.isEmpty
                ? "/c/\(conversationId)"
                : "/c/\(conversationId)?section=\(validSection)"

            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                window.history.pushState({}, '', target);
                window.dispatchEvent(new PopStateEvent('popstate'));
                return 'navigated';
              }
              return 'already';
            })()
            """
            let navRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])
            let navState = ((navRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
            if navState == "navigated" {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }

            let sendQueuedNowExpr = """
            (() => {
              const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim();
              const targetNorm = norm(\(Self.jsStringLiteral(text)));
              const shortLabel = targetNorm.length > 60 ? (targetNorm.slice(0, 57) + '...') : targetNorm;
              const expectedSendNowAria = targetNorm ? ('Send now: ' + shortLabel) : 'Send Now';

              const expandBtn = document.querySelector('[data-testid="queued-messages-expand-button"]');
              if (expandBtn && expandBtn.getAttribute('aria-expanded') === 'false') {
                expandBtn.click();
                return 'expanded';
              }

              const isVisible = (el) => {
                if (!el || el.disabled) return false;
                const r = el.getBoundingClientRect();
                return r.width > 0 && r.height > 0;
              };

              const decorators = Array.from(document.querySelectorAll('[data-testid="queued-decorators"]'));
              const sendNowBtns = [];
              for (const dec of decorators) {
                const btns = Array.from(dec.querySelectorAll('button')).filter(isVisible);
                for (const b of btns) {
                  const aria = (b.getAttribute('aria-label') || '').trim();
                  if (/^Send now(:|$)/i.test(aria)) {
                    sendNowBtns.push({ btn: b, dec, aria });
                  }
                }
              }

              if (sendNowBtns.length > 0) {
                // 1. Exact aria-label match ("Send now: <first 57 chars>...")
                let match = sendNowBtns.find(x => x.aria === expectedSendNowAria);

                // 2. Match by row text next to the decorator
                if (!match && targetNorm) {
                  match = sendNowBtns.find(x => {
                    const row = x.dec.closest('.flex-row, [role="listitem"], div')?.parentElement || x.dec.parentElement?.parentElement;
                    const rowText = norm(row ? row.innerText : '');
                    return rowText && (rowText.includes(targetNorm) || targetNorm.includes(rowText) || (shortLabel && rowText.includes(shortLabel.replace(/\\.\\.\\.$/, ''))));
                  });
                }

                // 3. Single queued item fallback
                if (!match && sendNowBtns.length === 1) {
                  match = sendNowBtns[0];
                }

                if (!match) return 'not_matched';
                match.btn.click();
                return 'clicked:' + (match.aria || 'send_now');
              }

              // Fallback: If already promoted to pending-user-messages while IDLE, click "Send all (N)"
              const pendingBox = document.querySelector('[data-testid="pending-user-messages"]');
              if (pendingBox) {
                const sendAllBtn = Array.from(pendingBox.querySelectorAll('button'))
                  .find(b => isVisible(b) && /^Send all\\b/i.test((b.innerText || b.textContent || '').trim()));
                if (sendAllBtn) {
                  sendAllBtn.click();
                  return 'clicked:send_all';
                }
              }

              return 'not_found';
            })()
            """

            var callId = 2
            for _ in 0..<7 {
                let res = await cdpCall(id: callId, method: "Runtime.evaluate", params: [
                    "expression": sendQueuedNowExpr,
                    "returnByValue": true
                ])
                callId += 1
                let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
                if val.hasPrefix("clicked:") {
                    await Self.flushImmediateDeliveryOnOpenWS(
                        text: text,
                        cdpCall: { id, method, params in await cdpCall(id: id, method: method, params: params) },
                        baseId: callId + 10
                    )
                    return (true, nil)
                }
                if val == "expanded" {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                try? await Task.sleep(nanoseconds: 220_000_000)
            }

            return (false, "Queued message is no longer in the queue")
        }

        return (false, "No active Antigravity window")
    }

    /// Inserts dictated text directly at the caret inside the active Antigravity Desktop composer without submitting.
    func insertDictationIntoFocusedComposer(text: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let portFiles = [
                "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
                "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
            ]
            var candidatePorts: [Int] = []
            for file in portFiles {
                if let content = try? String(contentsOfFile: file, encoding: .utf8),
                   let firstLine = content.components(separatedBy: .newlines).first,
                   let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
                   port > 0, !candidatePorts.contains(port) {
                    candidatePorts.append(port)
                }
            }
            guard !candidatePorts.isEmpty else { return false }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 1.2
            cfg.timeoutIntervalForResource = 2.5
            let session = URLSession(configuration: cfg)
            defer { session.finishTasksAndInvalidate() }

            for port in candidatePorts {
                guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                      let (data, _) = try? await session.data(from: listURL),
                      let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    continue
                }
                let validPages = targets.filter { t in
                    let type = t["type"] as? String ?? ""
                    let url = t["url"] as? String ?? ""
                    return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
                }
                guard let topPage = validPages.first,
                      let wsStr = topPage["webSocketDebuggerUrl"] as? String,
                      let wsURL = URL(string: wsStr) else {
                    continue
                }

                let ws = session.webSocketTask(with: wsURL)
                ws.resume()
                defer { ws.cancel(with: .normalClosure, reason: nil) }

                func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                    let payload: [String: Any] = ["id": id, "method": method, "params": params]
                    guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                          let jsonStr = String(data: jsonData, encoding: .utf8) else {
                        return nil
                    }
                    do {
                        try await ws.send(.string(jsonStr))
                        for _ in 0..<20 {
                            let msg = try await ws.receive()
                            if case .string(let s) = msg,
                               let d = s.data(using: .utf8),
                               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                               (obj["id"] as? Int) == id {
                                return obj
                            }
                        }
                    } catch {
                        return nil
                    }
                    return nil
                }

                let focusExpr = """
                (() => {
                  const active = document.activeElement;
                  if (active && (active.isContentEditable || active.tagName === 'TEXTAREA' || active.tagName === 'INPUT')) {
                    return true;
                  }
                  const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                    || document.querySelector('[contenteditable="true"][role="combobox"]')
                    || document.querySelector('[contenteditable="true"]');
                  if (!el) return false;
                  el.focus();
                  const sel = window.getSelection();
                  if (sel && sel.rangeCount === 0) {
                    const range = document.createRange();
                    range.selectNodeContents(el);
                    range.collapse(false);
                    sel.removeAllRanges();
                    sel.addRange(range);
                  }
                  return true;
                })()
                """
                let focusRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                    "expression": focusExpr,
                    "returnByValue": true
                ])
                let focused = ((focusRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool ?? false
                guard focused else { continue }

                if await cdpCall(id: 2, method: "Input.insertText", params: ["text": text]) != nil {
                    return true
                }
            }
            return false
        }.value
    }

    nonisolated private static func sendMessageViaCDP(
        conversationId: String,
        projectId: String,
        text: String,
        model: String? = nil,
        forceSend: Bool? = nil
    ) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, "Antigravity DevTools port not found — is Antigravity running?")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 4.0
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = [
                    "id": id,
                    "method": method,
                    "params": params
                ]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return nil
                }
                do {
                    try await ws.send(.string(jsonStr))
                    // Drain messages until we receive the response matching `id`
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            // 1. Navigate to the target conversation if not already open
            let validSection = (!projectId.isEmpty && projectId != "outside-of-project") ? projectId : ""
            let routePath = validSection.isEmpty
                ? "/c/\(conversationId)"
                : "/c/\(conversationId)?section=\(validSection)"

            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                window.history.pushState({}, '', target);
                window.dispatchEvent(new PopStateEvent('popstate'));
                return 'navigated';
              }
              return 'already_open';
            })()
            """
            let navRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])
            let navStatus = ((navRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
            if navStatus == "navigated" {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }

            // 1.5. Switch model if explicitly requested and different from current
            if let requestedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedModel.isEmpty {
                _ = await Self.applyModelOnOpenWS(modelName: requestedModel, cdpCall: cdpCall, baseId: 80)
            }

            // 2. Locate and focus the Message input contenteditable box (retry up to 6 times)
            let focusExpr = """
            (() => {
              const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]')
                || document.querySelector('[contenteditable="true"]');
              if (!el) return false;
              el.focus();
              const sel = window.getSelection();
              if (sel) {
                const range = document.createRange();
                range.selectNodeContents(el);
                range.collapse(false);
                sel.removeAllRanges();
                sel.addRange(range);
              }
              return true;
            })()
            """

            var focused = false
            for attempt in 0..<6 {
                let res = await cdpCall(id: 10 + attempt, method: "Runtime.evaluate", params: [
                    "expression": focusExpr,
                    "returnByValue": true
                ])
                if let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool, val {
                    focused = true
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard focused else {
                return (false, "Message input field not found in Antigravity window")
            }

            // 3 & 4. Insert the prompt (with slash-command autocomplete handling) and submit via Enter / Alt+Enter
            let sent = await Self.insertPromptOnOpenWS(
                text: text,
                submit: true,
                clearExisting: true,
                forceSend: forceSend,
                cdpCall: { id, method, params in await cdpCall(id: id, method: method, params: params) },
                baseId: 200
            )
            if !sent {
                return (false, "CDP Input.insertText failed")
            }

            return (true, nil)
        }

        return (false, "No reachable Antigravity page target")
    }

    nonisolated private static let builtInSystemSlashCommands: Set<String> = [
        "goal", "compact", "schedule", "browser", "plan",
        "grill-me", "teamwork-preview", "learn", "boost"
    ]

    /// Splits a leading `/command` token and optional remainder from `text`.
    /// Also recovers when a mobile keyboard/backspace removed the space between an ASCII `/command`
    /// and non-ASCII text (e.g. `/goal🚀 ship this` -> `cmdToken = "goal"`, `remainder = "🚀 ship this"`).
    nonisolated private static func parseLeadingSlashCommand(_ rawText: String) -> (cmdToken: String, remainder: String)? {
        let trimmedLeading = rawText.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmedLeading.hasPrefix("/") else { return nil }
        let afterSlash = trimmedLeading.dropFirst()
        guard !afterSlash.isEmpty else { return nil }

        let validCmdChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:")
        let prefixEnd = afterSlash.firstIndex(where: { ch in
            !ch.unicodeScalars.allSatisfy { validCmdChars.contains($0) }
        }) ?? afterSlash.endIndex

        let candidate = String(afterSlash[..<prefixEnd])
        guard !candidate.isEmpty else { return nil }

        let restSub = afterSlash[prefixEnd...]
        if restSub.isEmpty {
            return (candidate, "")
        }

        if let firstRest = restSub.first {
            // Standard `/command args` separated by whitespace/newline
            if firstRest.isWhitespace || firstRest.isNewline {
                let rem = String(restSub).trimmingCharacters(in: .whitespacesAndNewlines)
                return (candidate, rem)
            }
            // Glued `/command<non-ASCII>`, never `/Users/...` (since `/` is ASCII)
            if !firstRest.isASCII {
                let rem = String(restSub).trimmingCharacters(in: .whitespacesAndNewlines)
                return (candidate, rem)
            }
        }
        return nil
    }

    /// Inserts prompt text into the already-focused Antigravity composer and optionally presses Enter to submit.
    /// When the prompt begins with a `/command` token, binds the real Lexical `contextScopeItemMention`
    /// slash-command chip before inserting any trailing arguments and submitting.
    nonisolated private static func insertPromptOnOpenWS(
        text: String,
        submit: Bool,
        clearExisting: Bool = false,
        forceSend: Bool? = nil,
        cdpCall: (Int, String, [String: Any]) async -> [String: Any]?,
        baseId: Int
    ) async -> Bool {
        var nextId = baseId
        func allocId() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        let useAltEnter: Bool = {
            guard let forceSend else { return false }
            let defaultImmediate = Self.isDesktopDefaultImmediateSend()
            return forceSend ? !defaultImmediate : defaultImmediate
        }()

        func sendKey(_ key: String, code: String, vk: Int, textVal: String? = nil, modifiers: Int = 0) async {
            var downParams: [String: Any] = [
                "type": "rawKeyDown",
                "key": key,
                "code": code,
                "windowsVirtualKeyCode": vk,
                "nativeVirtualKeyCode": vk
            ]
            if modifiers != 0 {
                downParams["modifiers"] = modifiers
            }
            if let textVal {
                downParams["text"] = textVal
                downParams["unmodifiedText"] = textVal
            }
            _ = await cdpCall(allocId(), "Input.dispatchKeyEvent", downParams)
            var upParams: [String: Any] = [
                "type": "keyUp",
                "key": key,
                "code": code,
                "windowsVirtualKeyCode": vk,
                "nativeVirtualKeyCode": vk
            ]
            if modifiers != 0 {
                upParams["modifiers"] = modifiers
            }
            _ = await cdpCall(allocId(), "Input.dispatchKeyEvent", upParams)
        }

        func sendEnter() async {
            if useAltEnter {
                // CDP modifiers bitmask 1 = Alt/Option -> Antigravity Lexical Alt+Enter toggles deliveryStrategy (NEXT_INVOCATION)
                await sendKey("Enter", code: "Enter", vk: 13, textVal: nil, modifiers: 1)
            } else {
                await sendKey("Enter", code: "Enter", vk: 13, textVal: "\r")
            }
            if forceSend == true {
                let flushBase = allocId()
                nextId += 4
                await Self.flushImmediateDeliveryOnOpenWS(text: text, cdpCall: cdpCall, baseId: flushBase)
            }
        }

        // Optionally clear any stale unsubmitted text/chips left in the composer from an earlier aborted input
        if clearExisting {
            let selectExistingExpr = """
            (() => {
              const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]')
                || document.querySelector('[contenteditable="true"]');
              if (!el) return false;
              const hasText = (el.innerText || '').trim().length > 0;
              const hasChip = el.querySelectorAll('[data-lexical-decorator="true"]').length > 0;
              if (!hasText && !hasChip) return false;
              el.focus();
              const sel = window.getSelection();
              if (!sel) return false;
              const range = document.createRange();
              range.selectNodeContents(el);
              sel.removeAllRanges();
              sel.addRange(range);
              return true;
            })()
            """
            let selRes = await cdpCall(allocId(), "Runtime.evaluate", [
                "expression": selectExistingExpr,
                "returnByValue": true
            ])
            let hadExisting = ((selRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool ?? false
            if hadExisting {
                await sendKey("Backspace", code: "Backspace", vk: 8)
                try? await Task.sleep(nanoseconds: 70_000_000)
            }
        }

        if let parsed = Self.parseLeadingSlashCommand(text) {
            let cmdToken = parsed.cmdToken
            let remainder = parsed.remainder
            let lowerCmd = cmdToken.lowercased()

            let countDecoratorsExpr = """
            (() => {
              const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]')
                || document.querySelector('[contenteditable="true"]');
              return el ? el.querySelectorAll('[data-lexical-decorator="true"]').length : 0;
            })()
            """
            let beforeRes = await cdpCall(allocId(), "Runtime.evaluate", [
                "expression": countDecoratorsExpr,
                "returnByValue": true
            ])
            let decoratorsBefore = ((beforeRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Int ?? 0

            guard await cdpCall(allocId(), "Input.insertText", ["text": "/\(cmdToken)"]) != nil else {
                return false
            }

            // Antigravity's d8a renders `<div role="option">` as an outer wrapper WITHOUT an onClick listener;
            // the actual `onClickCapture={selectAndClose}` lives on b8a's inner child div / `[data-testid="menu-option-label"]`.
            let selectCmdExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(lowerCmd));
              const menu = document.querySelector('[data-mention-menu][role="listbox"]')
                || document.querySelector('[data-mention-menu]')
                || document.getElementById('typeahead-menu');
              if (!menu) return 'no_popup';
              const options = Array.from(menu.querySelectorAll('[role="option"]'))
                .filter(opt => {
                  if (opt.getAttribute('aria-disabled') === 'true') return false;
                  const inner = opt.firstElementChild;
                  if (inner && inner.getAttribute('aria-disabled') === 'true') return false;
                  const r = opt.getBoundingClientRect();
                  return r.width > 0 && r.height > 0;
                });
              if (!options.length) return 'no_popup';
              const getLabel = (opt) => {
                const lbl = opt.querySelector('[data-testid="menu-option-label"]');
                if (lbl) return (lbl.innerText || lbl.textContent || '').trim().toLowerCase();
                const txt = (opt.innerText || opt.textContent || '').trim().toLowerCase();
                return (txt.split(/\\s+/)[0] || '');
              };
              let best = options.find(opt => {
                const lbl = getLabel(opt);
                return lbl === target || lbl === ('/' + target);
              });
              if (!best) {
                best = options.find(opt => {
                  const lbl = getLabel(opt);
                  return lbl.startsWith(target) || lbl.startsWith('/' + target);
                });
              }
              if (!best) return 'popup_no_match';
              const clickTarget = best.querySelector('[data-testid="menu-option-label"]')
                || best.firstElementChild
                || best;
              clickTarget.dispatchEvent(new MouseEvent('mouseenter', { bubbles: true, cancelable: true, view: window }));
              clickTarget.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
              return 'clicked';
            })()
            """

            var selStatus = "no_popup"
            for attempt in 0..<8 {
                try? await Task.sleep(nanoseconds: attempt == 0 ? 120_000_000 : 90_000_000)
                let selRes = await cdpCall(allocId(), "Runtime.evaluate", [
                    "expression": selectCmdExpr,
                    "returnByValue": true
                ])
                selStatus = ((selRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? "no_popup"
                if selStatus == "clicked" || selStatus == "popup_no_match" {
                    break
                }
            }

            if selStatus == "clicked" {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }

            let inspectStateExpr = """
            (() => {
              const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]')
                || document.querySelector('[contenteditable="true"]');
              if (!el) return { chipCreated: false, menuOpen: false, endsWithSpace: false };
              const decCount = el.querySelectorAll('[data-lexical-decorator="true"]').length;
              const menuOpen = !!document.querySelector('[data-mention-menu]');
              const raw = el.textContent || '';
              const endsWithSpace = raw.length > 0 && /\\s$/.test(raw);
              return {
                chipCreated: decCount > \(decoratorsBefore),
                menuOpen,
                endsWithSpace
              };
            })()
            """

            func readComposerState() async -> (chipCreated: Bool, menuOpen: Bool, endsWithSpace: Bool) {
                let res = await cdpCall(allocId(), "Runtime.evaluate", [
                    "expression": inspectStateExpr,
                    "returnByValue": true
                ])
                let dict = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? [String: Any]
                return (
                    chipCreated: dict?["chipCreated"] as? Bool ?? false,
                    menuOpen: dict?["menuOpen"] as? Bool ?? false,
                    endsWithSpace: dict?["endsWithSpace"] as? Bool ?? false
                )
            }

            var state = await readComposerState()

            // Fallback 1: If the typeahead menu matched and is still open, accept the highlighted option via Tab
            if !state.chipCreated && state.menuOpen && selStatus == "clicked" {
                await sendKey("Tab", code: "Tab", vk: 9)
                try? await Task.sleep(nanoseconds: 110_000_000)
                state = await readComposerState()
            }

            // Fallback 2: If the popup hadn't loaded yet for a known built-in command (e.g. cold renderer),
            // convert via Antigravity's native Lexical Z7a paste parser (`[/cmd](slashCommand;cmd) `).
            if !state.chipCreated && Self.builtInSystemSlashCommands.contains(lowerCmd) {
                if state.menuOpen {
                    await sendKey("Escape", code: "Escape", vk: 27)
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
                let pasteChipExpr = """
                (() => {
                  const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                    || document.querySelector('[contenteditable="true"][role="combobox"]')
                    || document.querySelector('[contenteditable="true"]');
                  if (!el) return false;
                  el.focus();
                  const sel = window.getSelection();
                  if (sel) {
                    const range = document.createRange();
                    range.selectNodeContents(el);
                    sel.removeAllRanges();
                    sel.addRange(range);
                  }
                  const dt = new DataTransfer();
                  const cmd = \(Self.jsStringLiteral(lowerCmd));
                  dt.setData('text/plain', '[/' + cmd + '](slashCommand;' + cmd + ') ');
                  const evt = new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: dt });
                  el.dispatchEvent(evt);
                  return true;
                })()
                """
                _ = await cdpCall(allocId(), "Runtime.evaluate", [
                    "expression": pasteChipExpr,
                    "returnByValue": true
                ])
                try? await Task.sleep(nanoseconds: 120_000_000)
                state = await readComposerState()
            }

            if !remainder.isEmpty {
                // Only omit leading space when a chip was actually created AND Lexical already appended a trailing space
                let prefixSpace = (state.chipCreated && state.endsWithSpace) ? "" : " "
                guard await cdpCall(allocId(), "Input.insertText", ["text": prefixSpace + remainder]) != nil else {
                    return false
                }
                try? await Task.sleep(nanoseconds: 110_000_000)
            }

            if submit {
                // Ensure an unclosed typeahead menu never swallows Enter instead of submitting the message
                let finalState = await readComposerState()
                if finalState.menuOpen {
                    await sendKey("Escape", code: "Escape", vk: 27)
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }

                let hasContentExpr = """
                (() => {
                  const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                    || document.querySelector('[contenteditable="true"][role="combobox"]')
                    || document.querySelector('[contenteditable="true"]');
                  if (!el) return false;
                  return (el.innerText || '').trim().length > 0 || el.querySelectorAll('[data-lexical-decorator="true"], [data-lexical-decorator]').length > 0;
                })()
                """
                let checkRes = await cdpCall(allocId(), "Runtime.evaluate", [
                    "expression": hasContentExpr,
                    "returnByValue": true
                ])
                let hasContent = ((checkRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool ?? true
                if hasContent || !remainder.isEmpty {
                    await sendEnter()
                }
            }
            return true
        }

        guard await cdpCall(allocId(), "Input.insertText", ["text": text]) != nil else {
            return false
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        if submit {
            await sendEnter()
        }
        return true
    }

    nonisolated private static func createNewConversationViaCDP(projectId: String, text: String) async -> (ok: Bool, chatId: String?, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, nil, "Antigravity DevTools port not found — is Antigravity running?")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 2.0
        sessionConfig.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            guard let pageTarget = validPages.first,
                  let wsUrlStr = pageTarget["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return nil
                }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            let isGlobal = projectId.isEmpty || projectId == "outside-of-project" || projectId == "Global"
            let routePath = isGlobal ? "/?section=outside-of-project" : "/?section=\(projectId)"

            // 1. Click native sidebar link if present, otherwise navigate via pushState + popstate.
            // Never fall back to [data-testid="new-conversation-button"] (href="/") for Global chats,
            // because "/" without ?section=outside-of-project makes Antigravity default to the
            // project of the most recently active conversation.
            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              const link = document.querySelector('a[href="' + target + '"]');
              if (link) {
                link.click();
                return 'clicked';
              }
              window.history.pushState({}, '', target);
              window.dispatchEvent(new PopStateEvent('popstate'));
              return 'pushed';
            })()
            """
            _ = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])
            try? await Task.sleep(nanoseconds: 400_000_000)

            // 2. Focus empty Message input
            let focusExpr = """
            (() => {
              const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]')
                || document.querySelector('[contenteditable="true"]');
              if (!el) return false;
              el.focus();
              const sel = window.getSelection();
              if (sel) {
                const range = document.createRange();
                range.selectNodeContents(el);
                range.collapse(false);
                sel.removeAllRanges();
                sel.addRange(range);
              }
              return true;
            })()
            """

            var focused = false
            for attempt in 0..<6 {
                let res = await cdpCall(id: 10 + attempt, method: "Runtime.evaluate", params: [
                    "expression": focusExpr,
                    "returnByValue": true
                ])
                if let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool, val {
                    focused = true
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard focused else {
                return (false, nil, "New chat input field not found in Antigravity window")
            }

            // 3. Insert prompt text (with slash-command autocomplete support) and submit with Enter
            let sent = await Self.insertPromptOnOpenWS(
                text: text,
                submit: true,
                clearExisting: true,
                cdpCall: { id, method, params in await cdpCall(id: id, method: method, params: params) },
                baseId: 200
            )
            if !sent {
                return (false, nil, "CDP Input.insertText failed")
            }

            // 4. Briefly poll URL to capture newly created /c/<conversationId>
            var createdId: String? = nil
            for poll in 0..<6 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let locRes = await cdpCall(id: 40 + poll, method: "Runtime.evaluate", params: [
                    "expression": "window.location.pathname",
                    "returnByValue": true
                ])
                if let path = ((locRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String,
                   path.hasPrefix("/c/") {
                    let candidate = String(path.dropFirst(3)).components(separatedBy: "/").first ?? ""
                    if !candidate.isEmpty {
                        createdId = candidate
                        break
                    }
                }
            }

            return (true, createdId, nil)
        }

        return (false, nil, "No reachable Antigravity page target")
    }

    nonisolated private static func attachFileViaCDP(
        conversationId: String,
        projectId: String,
        filePath: String,
        caption: String,
        autoSend: Bool,
        resetNewChat: Bool = false,
        model: String? = nil,
        forceSend: Bool? = nil
    ) async -> (ok: Bool, chatId: String?, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, nil, "Antigravity DevTools port not found — is Antigravity running?")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 2.0
        sessionConfig.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return nil
                }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<30 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            // 1. Navigate to target conversation (or new chat composer) if not already open
            let isNewChat = (conversationId == "__new__")
            let validSection = (!projectId.isEmpty && projectId != "outside-of-project" && projectId != "Global") ? projectId : ""

            if isNewChat {
                if resetNewChat {
                    let routePath = validSection.isEmpty ? "/?section=outside-of-project" : "/?section=\(validSection)"
                    let navExpr = """
                    (() => {
                      const target = \(Self.jsStringLiteral(routePath));
                      const link = document.querySelector('a[href="' + target + '"]');
                      if (link) {
                        link.click();
                        return 'clicked';
                      }
                      window.history.pushState({}, '', target);
                      window.dispatchEvent(new PopStateEvent('popstate'));
                      return 'pushed';
                    })()
                    """
                    _ = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                        "expression": navExpr,
                        "returnByValue": true
                    ])
                    try? await Task.sleep(nanoseconds: 450_000_000)
                }
            } else {
                let routePath = validSection.isEmpty
                    ? "/c/\(conversationId)"
                    : "/c/\(conversationId)?section=\(validSection)"

                let navExpr = """
                (() => {
                  const target = \(Self.jsStringLiteral(routePath));
                  if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                    window.history.pushState({}, '', target);
                    window.dispatchEvent(new PopStateEvent('popstate'));
                    return 'navigated';
                  }
                  return 'already_open';
                })()
                """
                let navRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                    "expression": navExpr,
                    "returnByValue": true
                ])
                let navStatus = ((navRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
                if navStatus == "navigated" {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }

            // 2. Locate <input type="file"> via CDP DOM API and attach file natively
            _ = await cdpCall(id: 2, method: "DOM.enable")
            let docRes = await cdpCall(id: 3, method: "DOM.getDocument", params: ["depth": 0])
            guard let rootNodeId = ((docRes?["result"] as? [String: Any])?["root"] as? [String: Any])?["nodeId"] as? Int else {
                return (false, nil, "DOM.getDocument failed")
            }

            var fileInputNodeId: Int? = nil
            for attempt in 0..<5 {
                let qRes = await cdpCall(id: 10 + attempt, method: "DOM.querySelector", params: [
                    "nodeId": rootNodeId,
                    "selector": "input[type=\"file\"]"
                ])
                if let nid = (qRes?["result"] as? [String: Any])?["nodeId"] as? Int, nid > 0 {
                    fileInputNodeId = nid
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard let inputNodeId = fileInputNodeId else {
                return (false, nil, "File upload input not found in Antigravity window")
            }

            let setFilesRes = await cdpCall(id: 20, method: "DOM.setFileInputFiles", params: [
                "nodeId": inputNodeId,
                "files": [filePath]
            ])
            if setFilesRes?["error"] != nil {
                return (false, nil, "CDP DOM.setFileInputFiles failed")
            }

            // Wait for Electron / React to stage the file attachment into the composer (up to ~1.8s for multi-MB photos)
            try? await Task.sleep(nanoseconds: 450_000_000)
            for waitStep in 0..<7 {
                let readyRes = await cdpCall(id: 60 + waitStep, method: "Runtime.evaluate", params: [
                    "expression": """
                    (() => {
                      const btn = document.querySelector('[data-testid="send-button"]:not([disabled]), button[aria-label*="Send" i]:not([disabled])');
                      if (btn) return true;
                      const chips = document.querySelectorAll('[data-testid*="attachment" i], [data-testid*="upload" i], img[src^="blob:"], img[src^="data:"]');
                      return chips.length > 0;
                    })()
                    """,
                    "returnByValue": true
                ])
                if (((readyRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool) == true {
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            // 3. Optionally switch model, insert caption text and press Enter to send
            if autoSend, let requestedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedModel.isEmpty {
                _ = await Self.applyModelOnOpenWS(modelName: requestedModel, cdpCall: cdpCall, baseId: 80)
            }
            if autoSend || !caption.isEmpty {
                let focusExpr = """
                (() => {
                  const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                    || document.querySelector('[contenteditable="true"][role="combobox"]')
                    || document.querySelector('[contenteditable="true"]');
                  if (!el) return false;
                  el.focus();
                  return true;
                })()
                """
                _ = await cdpCall(id: 25, method: "Runtime.evaluate", params: [
                    "expression": focusExpr,
                    "returnByValue": true
                ])

                if !caption.isEmpty {
                    _ = await Self.insertPromptOnOpenWS(
                        text: caption,
                        submit: autoSend,
                        clearExisting: false,
                        forceSend: forceSend,
                        cdpCall: { id, method, params in await cdpCall(id: id, method: method, params: params) },
                        baseId: 200
                    )
                } else if autoSend {
                    let useAltEnter: Bool = {
                        guard let forceSend else { return false }
                        let defaultImmediate = Self.isDesktopDefaultImmediateSend()
                        return forceSend ? !defaultImmediate : defaultImmediate
                    }()
                    var downParams: [String: Any] = [
                        "type": "rawKeyDown",
                        "key": "Enter",
                        "code": "Enter",
                        "windowsVirtualKeyCode": 13,
                        "nativeVirtualKeyCode": 13
                    ]
                    var upParams: [String: Any] = [
                        "type": "keyUp",
                        "key": "Enter",
                        "code": "Enter",
                        "windowsVirtualKeyCode": 13,
                        "nativeVirtualKeyCode": 13
                    ]
                    if useAltEnter {
                        downParams["modifiers"] = 1
                        upParams["modifiers"] = 1
                    } else {
                        downParams["text"] = "\r"
                        downParams["unmodifiedText"] = "\r"
                    }
                    _ = await cdpCall(id: 27, method: "Input.dispatchKeyEvent", params: downParams)
                    _ = await cdpCall(id: 28, method: "Input.dispatchKeyEvent", params: upParams)
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    _ = await cdpCall(id: 29, method: "Runtime.evaluate", params: [
                        "expression": """
                        (() => {
                          const sendBtn = document.querySelector('[data-testid="send-button"]:not([disabled]), button[aria-label="Send message"]:not([disabled]), button[aria-label="Send"]:not([disabled])');
                          if (sendBtn) { sendBtn.click(); return 'clicked_send'; }
                          return 'already_sent';
                        })()
                        """,
                        "returnByValue": true
                    ])
                    if forceSend == true {
                        await Self.flushImmediateDeliveryOnOpenWS(
                            text: "",
                            cdpCall: { id, method, params in await cdpCall(id: id, method: method, params: params) },
                            baseId: 30
                        )
                    }
                }
            }

            var createdChatId: String? = isNewChat ? nil : conversationId
            if isNewChat && autoSend {
                for poll in 0..<6 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    let locRes = await cdpCall(id: 40 + poll, method: "Runtime.evaluate", params: [
                        "expression": "window.location.pathname",
                        "returnByValue": true
                    ])
                    if let path = ((locRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String,
                       path.hasPrefix("/c/") {
                        let candidate = String(path.dropFirst(3)).components(separatedBy: "/").first ?? ""
                        if !candidate.isEmpty {
                            createdChatId = candidate
                            break
                        }
                    }
                }
            }

            return (true, createdChatId, nil)
        }

        return (false, nil, "No reachable Antigravity page target")
    }

    nonisolated private static func createChatViaCDP(projectId: String, text: String, model: String? = nil) async -> (ok: Bool, chatId: String?, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, nil, "Antigravity DevTools port not found — is Antigravity running?")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = [
                    "id": id,
                    "method": method,
                    "params": params
                ]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else {
                    return nil
                }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch {
                    return nil
                }
                return nil
            }

            // 1. Navigate to the New Conversation route for this project: /?section=<projectId>
            // Explicitly use ?section=outside-of-project for Global chats so Antigravity does not
            // fall back to the project of the most recently active conversation.
            let validSection = (!projectId.isEmpty && projectId != "outside-of-project" && projectId != "Global") ? projectId : ""
            let routePath = validSection.isEmpty ? "/?section=outside-of-project" : "/?section=\(validSection)"

            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              window.history.pushState({}, '', target);
              window.dispatchEvent(new PopStateEvent('popstate'));
              return true;
            })()
            """
            _ = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": navExpr,
                "returnByValue": true
            ])

            // Give React/TanStack Router a moment to mount the New Conversation composer
            try? await Task.sleep(nanoseconds: 450_000_000)

            // 1.5. Switch model if explicitly requested
            if let requestedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedModel.isEmpty {
                _ = await Self.applyModelOnOpenWS(modelName: requestedModel, cdpCall: cdpCall, baseId: 80)
            }

            // 2. Focus the Message input contenteditable box (retry up to 8 times)
            let focusExpr = """
            (() => {
              const el = document.querySelector('[contenteditable="true"][aria-label="Message input"]')
                || document.querySelector('[contenteditable="true"][role="combobox"]')
                || document.querySelector('[contenteditable="true"]');
              if (!el) return false;
              el.focus();
              const sel = window.getSelection();
              if (sel) {
                const range = document.createRange();
                range.selectNodeContents(el);
                range.collapse(false);
                sel.removeAllRanges();
                sel.addRange(range);
              }
              return true;
            })()
            """

            var focused = false
            for attempt in 0..<8 {
                let res = await cdpCall(id: 10 + attempt, method: "Runtime.evaluate", params: [
                    "expression": focusExpr,
                    "returnByValue": true
                ])
                if let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool, val {
                    focused = true
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard focused else {
                return (false, nil, "New chat input field not found in Antigravity")
            }

            // 3 & 4. Insert the initial prompt (with slash-command autocomplete support) and submit via Enter
            let sent = await Self.insertPromptOnOpenWS(
                text: text,
                submit: true,
                clearExisting: true,
                cdpCall: { id, method, params in await cdpCall(id: id, method: method, params: params) },
                baseId: 200
            )
            if !sent {
                return (false, nil, "CDP Input.insertText failed")
            }

            // 5. Wait briefly for Antigravity SPA to redirect to /c/<newChatId> so Watch can open it immediately
            var createdChatId: String? = nil
            let checkUrlExpr = """
            (() => {
              const m = window.location.pathname.match(/^\\/c\\/([^\\/]+)/);
              return m ? m[1] : '';
            })()
            """
            for attempt in 0..<15 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                let res = await cdpCall(id: 50 + attempt, method: "Runtime.evaluate", params: [
                    "expression": checkUrlExpr,
                    "returnByValue": true
                ])
                if let val = ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String,
                   !val.isEmpty {
                    createdChatId = val
                    break
                }
            }

            return (true, createdChatId, nil)
        }

        return (false, nil, "No reachable Antigravity page target")
    }

    /// Reliably opens the Antigravity model selector dropdown via real CDP mouse click and polls until menu items mount.
    nonisolated private static func openModelSelectorMenuViaCDP(
        cdpCall: (Int, String, [String: Any]) async -> [String: Any]?,
        nextId: () -> Int
    ) async -> Bool {
        let checkOpenExpr = """
        (() => {
          const btn = document.querySelector('[data-testid="model-selector-trigger"]');
          if (!btn || btn.getAttribute('aria-expanded') !== 'true') return false;
          const items = Array.from(document.querySelectorAll('[data-testid="model-selector-effort-group"], [data-testid="model-selector-item"]'));
          return items.some(el => {
            const menu = el.closest('[role="menu"]');
            return !menu || menu.getAttribute('data-state') !== 'closed';
          });
        })()
        """
        let alreadyRes = await cdpCall(nextId(), "Runtime.evaluate", [
            "expression": checkOpenExpr,
            "returnByValue": true
        ])
        if ((alreadyRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool == true {
            return true
        }

        let rectExpr = """
        (() => {
          const btn = document.querySelector('[data-testid="model-selector-trigger"]');
          if (!btn) return null;
          const r = btn.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return null;
          return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
        })()
        """
        let rectRes = await cdpCall(nextId(), "Runtime.evaluate", [
            "expression": rectExpr,
            "returnByValue": true
        ])
        guard let pt = ((rectRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? [String: Any],
              let x = pt["x"] as? Double, let y = pt["y"] as? Double else {
            return false
        }

        _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
            "type": "mousePressed",
            "x": x,
            "y": y,
            "button": "left",
            "clickCount": 1
        ])
        _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
            "type": "mouseReleased",
            "x": x,
            "y": y,
            "button": "left",
            "clickCount": 1
        ])

        for attempt in 0..<8 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let pollRes = await cdpCall(nextId(), "Runtime.evaluate", [
                "expression": checkOpenExpr,
                "returnByValue": true
            ])
            if ((pollRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool == true {
                return true
            }
            if attempt == 2 || attempt == 5 {
                _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
                    "type": "mousePressed",
                    "x": x,
                    "y": y,
                    "button": "left",
                    "clickCount": 1
                ])
                _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
                    "type": "mouseReleased",
                    "x": x,
                    "y": y,
                    "button": "left",
                    "clickCount": 1
                ])
            }
        }
        return false
    }

    /// Cleanly closes any open Antigravity model selector dropdown (including effort submenu).
    nonisolated private static func closeModelSelectorMenuViaCDP(
        cdpCall: (Int, String, [String: Any]) async -> [String: Any]?,
        nextId: () -> Int
    ) async {
        for i in 0..<2 {
            _ = await cdpCall(nextId(), "Input.dispatchKeyEvent", [
                "type": "rawKeyDown", "key": "Escape", "code": "Escape",
                "windowsVirtualKeyCode": 27, "nativeVirtualKeyCode": 27
            ])
            _ = await cdpCall(nextId(), "Input.dispatchKeyEvent", [
                "type": "keyUp", "key": "Escape", "code": "Escape",
                "windowsVirtualKeyCode": 27, "nativeVirtualKeyCode": 27
            ])
            if i == 0 {
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
    }

    /// Switches the model inside an already-open CDP WebSocket page if it differs from the current selection.
    nonisolated private static func applyModelOnOpenWS(
        modelName: String,
        cdpCall: (Int, String, [String: Any]) async -> [String: Any]?,
        baseId: Int
    ) async -> (ok: Bool, currentModel: String?) {
        var callId = baseId * 100
        func nextId() -> Int {
            defer { callId += 1 }
            return callId
        }

        let checkExpr = """
        (() => {
          const btn = document.querySelector('[data-testid="model-selector-trigger"]');
          return btn ? (btn.innerText || '').trim() : '';
        })()
        """
        let curRes = await cdpCall(nextId(), "Runtime.evaluate", [
            "expression": checkExpr,
            "returnByValue": true
        ])
        let currentText = ((curRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
        // Normalize legacy generation numbers (e.g. "gemini 4 neon" -> "gemini neon")
        func normalizeModelKey(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: #"^gemini\s+\d+(?:\.\d+)?\s+"#, with: "gemini ", options: .regularExpression)
        }
        let normTarget = normalizeModelKey(modelName)
        let normCurrent = normalizeModelKey(currentText)

        // Split requested modelName into base model + optional effort (Low / Medium / High / XHigh / Extra)
        let effortTokens = ["xhigh", "extra high", "extra", "high", "medium", "low"]
        var requestedBase = normTarget
        var requestedEffort = ""
        for eff in effortTokens {
            if normTarget.hasSuffix(" " + eff) {
                requestedEffort = eff
                requestedBase = String(normTarget.dropLast(eff.count + 1)).trimmingCharacters(in: .whitespaces)
                break
            } else if normTarget.hasSuffix("(\(eff))") {
                requestedEffort = eff
                requestedBase = String(normTarget.dropLast(eff.count + 2)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        if !normCurrent.isEmpty {
            if !requestedEffort.isEmpty {
                let isReqXHigh = requestedEffort == "xhigh" || requestedEffort == "extra high" || requestedEffort == "extra"
                let isCurXHigh = normCurrent.contains("xhigh") || normCurrent.contains("extra high") || normCurrent.hasSuffix(" extra") || normCurrent.contains("(extra)")
                let effortMatches: Bool
                if isReqXHigh {
                    effortMatches = isCurXHigh
                } else if requestedEffort == "high" {
                    effortMatches = normCurrent.contains("high") && !isCurXHigh
                } else {
                    effortMatches = normCurrent.contains(requestedEffort)
                }
                if normCurrent.contains(requestedBase) && effortMatches {
                    return (true, currentText)
                }
            } else if normCurrent == normTarget || normCurrent.hasPrefix(normTarget + " ") || normTarget.hasPrefix(normCurrent + " ") {
                return (true, currentText)
            }
        }

        // Open model selector menu reliably (works even when Mac display is asleep)
        let opened = await Self.openModelSelectorMenuViaCDP(cdpCall: cdpCall, nextId: nextId)
        guard opened else { return (false, currentText.isEmpty ? nil : currentText) }

        // If an explicit effort was requested, hover the model row via CDP mouseMoved to open its effort submenu
        var clicked = false
        if !requestedEffort.isEmpty {
            let rectExpr = """
            (() => {
              const norm = s => (s || '').trim().toLowerCase().replace(/^gemini\\s+\\d+(?:\\.\\d+)?\\s+/, 'gemini ');
              const baseTarget = norm(\(Self.jsStringLiteral(requestedBase)));
              const items = Array.from(document.querySelectorAll('[role="menuitem"]'));
              for (const el of items) {
                const baseEl = el.querySelector('[data-testid="model-selector-effort-group"]');
                const base = norm(baseEl?.getAttribute('data-model-base') || '');
                if (base && (base === baseTarget || base.includes(baseTarget))) {
                  const r = el.getBoundingClientRect();
                  return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
                }
              }
              return null;
            })()
            """
            let rectRes = await cdpCall(nextId(), "Runtime.evaluate", [
                "expression": rectExpr,
                "returnByValue": true
            ])
            if let pt = ((rectRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? [String: Any],
               let x = pt["x"] as? Double, let y = pt["y"] as? Double {
                _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
                    "type": "mouseMoved",
                    "x": x,
                    "y": y
                ])

                // Poll for effort submenu radio items (strictly [role="menuitemradio"] so we NEVER click unrelated top-level models like GPT-OSS 120B (Medium))
                let clickEffortExpr = """
                (() => {
                  const eff = \(Self.jsStringLiteral(requestedEffort));
                  const radioItems = Array.from(document.querySelectorAll('[role="menuitemradio"]'))
                    .filter(el => el.getAttribute('data-testid') !== 'model-selector-item' && !el.querySelector('[data-testid="model-selector-effort-group"]'));
                  if (radioItems.length === 0) return 'waiting';
                  for (const el of radioItems) {
                    const txt = (el.innerText || '').trim().toLowerCase();
                    const firstLine = txt.split('\\n')[0].trim();
                    const label = (el.getAttribute('data-model-label') || '').trim().toLowerCase();
                    const matchesXHigh = (eff === 'xhigh' || eff === 'extra high' || eff === 'extra') && (firstLine === 'xhigh' || firstLine === 'extra high' || firstLine === 'extra' || txt.includes('xhigh') || txt.includes('extra') || label.includes('xhigh') || label.includes('extra'));
                    if (firstLine === eff || txt.startsWith(eff + '\\n') || label.endsWith(' ' + eff) || label.includes('(' + eff + ')') || matchesXHigh) {
                      el.click();
                      return 'clicked';
                    }
                  }
                  return 'not_found';
                })()
                """

                for attempt in 0..<6 {
                    try? await Task.sleep(nanoseconds: 130_000_000)
                    let subRes = await cdpCall(nextId(), "Runtime.evaluate", [
                        "expression": clickEffortExpr,
                        "returnByValue": true
                    ])
                    let status = ((subRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? "waiting"
                    if status == "clicked" {
                        clicked = true
                        break
                    } else if status == "not_found" {
                        break
                    }
                    if attempt == 2 {
                        // Slight mouse nudge to re-trigger hover intent in Radix/FloatingUI
                        _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
                            "type": "mouseMoved",
                            "x": x + 2,
                            "y": y + 1
                        ])
                        _ = await cdpCall(nextId(), "Input.dispatchMouseEvent", [
                            "type": "mouseMoved",
                            "x": x,
                            "y": y
                        ])
                    }
                }
            }
        }

        // Fallback: click the base model item directly (exact match on requestedBase or normTarget)
        if !clicked {
            let clickExpr = """
            (() => {
              const norm = s => (s || '').trim().toLowerCase().replace(/^gemini\\s+\\d+(?:\\.\\d+)?\\s+/, 'gemini ');
              const target = norm(\(Self.jsStringLiteral(requestedBase)));
              const fullTarget = norm(\(Self.jsStringLiteral(normTarget)));
              const items = Array.from(document.querySelectorAll('[role="menuitem"]'));
              for (const el of items) {
                const baseEl = el.querySelector('[data-testid="model-selector-effort-group"]');
                const base = norm(baseEl?.getAttribute('data-model-base') || '');
                const direct = norm(el.getAttribute('data-model-label') || '');
                const firstLine = norm((el.innerText || '').split('\\n')[0] || '');
                if (
                  (base && (base === target || target.startsWith(base + ' '))) ||
                  (direct && (direct === fullTarget || direct === target || fullTarget.startsWith(direct))) ||
                  (firstLine && (firstLine === target || firstLine === fullTarget))
                ) {
                  el.click();
                  return true;
                }
              }
              return false;
            })()
            """
            let clickRes = await cdpCall(nextId(), "Runtime.evaluate", [
                "expression": clickExpr,
                "returnByValue": true
            ])
            clicked = ((clickRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Bool ?? false
        }

        if !clicked {
            // Close menu so we never leave a stray dropdown open
            await Self.closeModelSelectorMenuViaCDP(cdpCall: cdpCall, nextId: nextId)
            return (false, currentText.isEmpty ? nil : currentText)
        }

        try? await Task.sleep(nanoseconds: 200_000_000)

        let afterRes = await cdpCall(nextId(), "Runtime.evaluate", [
            "expression": checkExpr,
            "returnByValue": true
        ])
        let updatedText = ((afterRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
        return (true, updatedText.isEmpty ? modelName : updatedText)
    }

    nonisolated private static func fetchModelsViaCDP(scrapeList: Bool) async -> (ok: Bool, currentModel: String, models: [[String: Any]], error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, "", [], "Antigravity DevTools port not found")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 2.0
        sessionConfig.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            guard let wsUrlStr = validPages.first?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else { return nil }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch { return nil }
                return nil
            }

            let curExpr = """
            (() => {
              const btn = document.querySelector('[data-testid="model-selector-trigger"]');
              return btn ? (btn.innerText || '').trim() : '';
            })()
            """
            let curRes = await cdpCall(id: 1, method: "Runtime.evaluate", params: [
                "expression": curExpr,
                "returnByValue": true
            ])
            let currentModel = ((curRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""

            if !scrapeList {
                return (true, currentModel, [], nil)
            }

            var callId = 10
            func nextId() -> Int {
                defer { callId += 1 }
                return callId
            }

            let opened = await Self.openModelSelectorMenuViaCDP(cdpCall: cdpCall, nextId: nextId)
            guard opened else {
                return (true, currentModel, [], nil)
            }

            let scrapeExpr = """
            (() => {
              const out = [];
              const seen = new Set();
              const items = Array.from(document.querySelectorAll('[role="menuitem"]'));
              for (const el of items) {
                const baseEl = el.querySelector('[data-testid="model-selector-effort-group"]');
                if (baseEl) {
                  const name = (baseEl.getAttribute('data-model-base') || baseEl.innerText || '').trim();
                  if (!name || seen.has(name)) continue;
                  seen.add(name);
                  const lines = (el.innerText || '').split('\\n').map(s => s.trim()).filter(Boolean);
                  const effort = lines.length > 1 && ['Low', 'Medium', 'High', 'Minimal', 'Max'].includes(lines[1]) ? lines[1] : '';
                  const badge = lines.find(l => l === 'New' || l === 'Leaving Soon' || l === 'Notice') || '';
                  out.push({ id: name, name, effort, badge });
                } else if (el.getAttribute('data-testid') === 'model-selector-item') {
                  const label = (el.getAttribute('data-model-label') || '').trim();
                  if (!label || seen.has(label)) continue;
                  seen.add(label);
                  const lines = (el.innerText || '').split('\\n').map(s => s.trim()).filter(Boolean);
                  const badge = lines.find(l => l === 'New' || l === 'Leaving Soon' || l === 'Notice') || '';
                  out.push({ id: label, name: label, effort: '', badge });
                }
              }
              return JSON.stringify(out);
            })()
            """
            let scrapeRes = await cdpCall(id: nextId(), method: "Runtime.evaluate", params: [
                "expression": scrapeExpr,
                "returnByValue": true
            ])

            // Always close menu immediately
            await Self.closeModelSelectorMenuViaCDP(cdpCall: cdpCall, nextId: nextId)

            let jsonStr = ((scrapeRes?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? "[]"
            let parsed = (try? JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [[String: Any]]) ?? []
            return (true, currentModel, parsed, nil)
        }

        return (false, "", [], "No reachable Antigravity page target")
    }

    nonisolated private static func selectModelViaCDP(modelName: String) async -> (ok: Bool, currentModel: String?, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, nil, "Antigravity DevTools port not found")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 2.0
        sessionConfig.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            guard let wsUrlStr = validPages.first?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            func cdpCall(id: Int, method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let payload: [String: Any] = ["id": id, "method": method, "params": params]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else { return nil }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == id {
                            return obj
                        }
                    }
                } catch { return nil }
                return nil
            }

            let res = await Self.applyModelOnOpenWS(modelName: modelName, cdpCall: cdpCall, baseId: 10)
            if res.ok {
                return (true, res.currentModel, nil)
            } else {
                return (false, res.currentModel, "Model \"\(modelName)\" not found in Antigravity menu")
            }
        }

        return (false, nil, "No reachable Antigravity page target")
    }

    nonisolated private static func answerPendingQuestionViaCDP(
        conversationId: String,
        projectId: String,
        answers: [QuestionAnswerItem],
        action: String
    ) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }

        guard !candidatePorts.isEmpty else {
            return (false, "Antigravity DevTools port not found — is Antigravity running?")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 6.0
        let session = URLSession(configuration: sessionConfig)

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            let pageTarget = validPages.first(where: { ($0["url"] as? String ?? "").contains(conversationId) })
                ?? (!projectId.isEmpty ? validPages.first(where: { ($0["url"] as? String ?? "").contains(projectId) }) : nil)
                ?? validPages.first

            guard let wsUrlStr = pageTarget?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            var nextId = 1
            func cdpCall(method: String, params: [String: Any] = [:]) async -> [String: Any]? {
                let reqId = nextId
                nextId += 1
                let payload: [String: Any] = ["id": reqId, "method": method, "params": params]
                guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                      let jsonStr = String(data: jsonData, encoding: .utf8) else { return nil }
                do {
                    try await ws.send(.string(jsonStr))
                    for _ in 0..<25 {
                        let msg = try await ws.receive()
                        if case .string(let s) = msg,
                           let d = s.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           (obj["id"] as? Int) == reqId {
                            return obj
                        }
                    }
                } catch { return nil }
                return nil
            }

            func evalString(_ expr: String) async -> String {
                let res = await cdpCall(method: "Runtime.evaluate", params: [
                    "expression": expr,
                    "returnByValue": true
                ])
                return ((res?["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
            }

            // 1. Navigate to the target conversation if needed
            let validSection = (!projectId.isEmpty && projectId != "outside-of-project") ? projectId : ""
            let routePath = validSection.isEmpty
                ? "/c/\(conversationId)"
                : "/c/\(conversationId)?section=\(validSection)"

            let navExpr = """
            (() => {
              const target = \(Self.jsStringLiteral(routePath));
              if (!window.location.pathname.includes(\(Self.jsStringLiteral(conversationId)))) {
                window.history.pushState({}, '', target);
                window.dispatchEvent(new PopStateEvent('popstate'));
                return 'navigated';
              }
              return 'already_open';
            })()
            """
            let navStatus = await evalString(navExpr)
            if navStatus == "navigated" {
                try? await Task.sleep(nanoseconds: 450_000_000)
            }

            // 2. Wait up to ~2s for the ask_question / interaction card to be visible in DOM
            var modalReady = false
            for _ in 0..<10 {
                let check = await evalString("""
                (() => {
                  const hasUI = !!(document.querySelector('[data-testid="ask-question-option"]')
                    || document.querySelector('[data-testid="ask-question-writein"]')
                    || document.querySelector('[data-testid="interaction-continue-button"]')
                    || document.querySelector('[data-testid="interaction-skip-button"]'));
                  return hasUI ? 'ready' : 'waiting';
                })()
                """)
                if check == "ready" {
                    modalReady = true
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard modalReady else {
                return (false, "Question dialog not found in Antigravity chat (may already be answered)")
            }

            // 3. Handle explicit Cancel / Skip actions
            if action == "cancel" {
                let res = await evalString("""
                (() => {
                  const btn = document.querySelector('[data-testid="ask-question-dismiss-button"]');
                  if (!btn) return 'missing';
                  btn.click();
                  return 'ok';
                })()
                """)
                return res == "ok" ? (true, nil) : (false, "Cancel button not found")
            }

            if action == "skip" && answers.isEmpty {
                let res = await evalString("""
                (() => {
                  const btn = document.querySelector('[data-testid="interaction-skip-button"]');
                  if (!btn) return 'missing';
                  btn.click();
                  return 'ok';
                })()
                """)
                return res == "ok" ? (true, nil) : (false, "Skip button not found")
            }

            guard !answers.isEmpty else {
                return (false, "No answer selected")
            }

            // 4. Step through each question answer in order
            for (qPos, ans) in answers.enumerated() {
                let isLastAnswer = (qPos == answers.count - 1)

                if ans.skip {
                    _ = await evalString("""
                    (() => {
                      const btn = document.querySelector('[data-testid="interaction-skip-button"]');
                      if (btn) { btn.click(); return 'ok'; }
                      return 'missing';
                    })()
                    """)
                    try? await Task.sleep(nanoseconds: 280_000_000)
                    continue
                }

                let trimmedWriteIn = ans.writeIn.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedWriteIn.isEmpty {
                    let focused = await evalString("""
                    (() => {
                      const ta = document.querySelector('[data-testid="ask-question-writein"]');
                      if (!ta) return 'missing';
                      ta.click();
                      ta.focus();
                      return 'ok';
                    })()
                    """)
                    guard focused == "ok" else {
                        return (false, "Custom answer input field not found")
                    }
                    try? await Task.sleep(nanoseconds: 120_000_000)

                    _ = await cdpCall(method: "Input.insertText", params: ["text": trimmedWriteIn])
                    try? await Task.sleep(nanoseconds: 150_000_000)

                    _ = await evalString("""
                    (() => {
                      const btn = document.querySelector('[data-testid="interaction-continue-button"]');
                      if (btn && !btn.disabled) { btn.click(); return 'ok'; }
                      return 'disabled';
                    })()
                    """)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue
                }

                if !ans.optionIndices.isEmpty {
                    let indicesJS = ans.optionIndices.map(String.init).joined(separator: ",")
                    let selectResult = await evalString("""
                    (() => {
                      const opts = Array.from(document.querySelectorAll('[data-testid="ask-question-option"]'));
                      if (!opts.length) return 'no_options';
                      const isMulti = !!document.querySelector('[data-testid="ask-question-option"] input[type="checkbox"]');
                      const headerBefore = document.querySelector('[data-testid="ask-question-header-text"]')?.textContent || '';
                      const idxs = [\(indicesJS)];
                      let clicked = 0;
                      for (const i of idxs) {
                        if (i >= 0 && i < opts.length) {
                          const input = opts[i].querySelector('input');
                          if (input) {
                            if (isMulti && input.checked) {
                              clicked++;
                              continue;
                            }
                            input.click();
                          } else {
                            opts[i].click();
                          }
                          clicked++;
                        }
                      }
                      if (clicked === 0) return 'out_of_range';
                      return JSON.stringify({ isMulti, headerBefore });
                    })()
                    """)

                    if selectResult == "no_options" || selectResult == "out_of_range" || selectResult.isEmpty {
                        return (false, "Failed to select answer option in Antigravity")
                    }

                    var isMulti = false
                    var headerBefore = ""
                    if let d = selectResult.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        isMulti = parsed["isMulti"] as? Bool ?? false
                        headerBefore = parsed["headerBefore"] as? String ?? ""
                    }

                    // For single-select on non-final question, Antigravity auto-advances after 200ms.
                    // Wait 320ms, then click Continue/Submit if still on the same question or if multi-select/final.
                    try? await Task.sleep(nanoseconds: isMulti || isLastAnswer ? 160_000_000 : 340_000_000)

                    let submitRes = await evalString("""
                    (() => {
                      const btn = document.querySelector('[data-testid="interaction-continue-button"]');
                      if (!btn) return 'done';
                      const headerNow = document.querySelector('[data-testid="ask-question-header-text"]')?.textContent || '';
                      const isLast = \(isLastAnswer ? "true" : "false");
                      const isMulti = \(isMulti ? "true" : "false");
                      const headerBefore = \(Self.jsStringLiteral(headerBefore));
                      if (isLast || isMulti || headerNow === headerBefore) {
                        if (!btn.disabled) {
                          btn.click();
                          return 'clicked';
                        }
                        return 'disabled';
                      }
                      return 'auto_advanced';
                    })()
                    """)
                    if submitRes == "disabled" {
                        return (false, "Submit button is disabled")
                    }
                    try? await Task.sleep(nanoseconds: 280_000_000)
                }
            }

            return (true, nil)
        }

        return (false, "No reachable Antigravity page target")
    }

    /// Sets (or toggles when `pinned == nil`) the pinned state of a conversation via Antigravity's
    /// Language Server `UpdateConversationAnnotations` RPC so Antigravity Desktop pins/unpins immediately
    /// even if the conversation is collapsed or not currently visible in the sidebar.
    func setChatPinned(conversationId: String, pinned: Bool?) async -> (ok: Bool, pinned: Bool, error: String?) {
        guard !conversationId.isEmpty else { return (false, false, "Empty conversationId") }

        let targetPinned = pinned ?? !isChatPinned(conversationId)
        var ok = await AntigravityLanguageServerClient.shared.setConversationPinned(
            cascadeIds: [conversationId],
            pinned: targetPinned
        )
        var fallbackError: String? = nil
        if !ok {
            let cdpRes = await Task.detached(priority: .userInitiated) {
                await Self.performChatActionViaCDP(conversationId: conversationId, action: "pin")
            }.value
            ok = cdpRes.ok
            fallbackError = cdpRes.error
        }
        guard ok else {
            return (false, !targetPinned, fallbackError ?? (targetPinned ? "Failed to pin chat" : "Failed to unpin chat"))
        }

        localPinOverrides[conversationId] = (pinned: targetPinned, at: Date())
        cachedPinnedChats = []
        lastPinnedChatsFetchUptime = 0
        lastLabeledChatsFetchUptime = 0
        lastAnnotationMetaScanUptime = 0
        lastKnownPinnedSignature = orderedPinnedSignature()
        WatchBridgeServer.shared.broadcastStatusUpdate()
        scheduleDebouncedRefresh(delay: 0.4)
        return (true, targetPinned, nil)
    }

    func performChatAction(conversationId: String, action: String) async -> (ok: Bool, error: String?) {
        guard !conversationId.isEmpty else { return (false, "Empty conversationId") }

        if action == "pin" || action == "unpin" {
            let explicitState: Bool? = (action == "unpin") ? false : nil
            let res = await setChatPinned(conversationId: conversationId, pinned: explicitState)
            return (res.ok, res.error)
        }

        if action == "delete" {
            let ok = await AntigravityLanguageServerClient.shared.deleteConversation(cascadeId: conversationId)
            guard ok else {
                return (false, "Failed to delete chat")
            }
            locallyDeletedIds[conversationId] = Date()
            localArchiveOverrides.removeValue(forKey: conversationId)
            localRestoredAt.removeValue(forKey: conversationId)
            localPinOverrides.removeValue(forKey: conversationId)
            let removedColor = chatColorTags.removeValue(forKey: conversationId) != nil
            let removedColorTs = chatColorUpdatedAtMs.removeValue(forKey: conversationId) != nil
            let removedDone = chatDoneStates.removeValue(forKey: conversationId) != nil
            let removedDoneTs = chatDoneUpdatedAtMs.removeValue(forKey: conversationId) != nil
            if removedDone {
                UserDefaults.standard.set(chatDoneStates, forKey: Self.chatDoneStatesDefaultsKey)
            }
            if removedDoneTs {
                UserDefaults.standard.set(chatDoneUpdatedAtMs, forKey: Self.chatDoneUpdatedAtMsDefaultsKey)
            }
            if removedColorTs {
                UserDefaults.standard.set(chatColorUpdatedAtMs, forKey: Self.chatColorUpdatedAtMsDefaultsKey)
            }
            if removedColor {
                UserDefaults.standard.set(chatColorTags, forKey: Self.chatColorTagsDefaultsKey)
                self.cachedProjectsByKey = [:]
                AntigravitySidebarPatcher.shared.syncChatColors(
                    chatColorTags,
                    updatedAtMs: chatColorUpdatedAtMs,
                    clearPendingChatId: conversationId
                )
            }
            completedHold.removeValue(forKey: conversationId)
            errorHold.removeValue(forKey: conversationId)
            activeSnapshot.removeValue(forKey: conversationId)
            invalidateArchiveCaches()
            rebuildPublishedList()
            WatchBridgeServer.shared.broadcastStatusUpdate()
            scheduleDebouncedRefresh(delay: 0.4)
            return (true, nil)
        }

        if action == "archive" || action == "unarchive" {
            let isArchive = (action == "archive")
            var ok = await AntigravityLanguageServerClient.shared.setConversationArchived(
                cascadeIds: [conversationId],
                archived: isArchive
            )
            var fallbackError: String? = nil
            if !ok && isArchive {
                let cdpRes = await Task.detached(priority: .userInitiated) {
                    await Self.performChatActionViaCDP(conversationId: conversationId, action: "archive")
                }.value
                ok = cdpRes.ok
                fallbackError = cdpRes.error
            }
            guard ok else {
                return (false, fallbackError ?? (isArchive ? "Failed to archive chat" : "Failed to unarchive chat"))
            }

            let now = Date()
            localArchiveOverrides[conversationId] = (archived: isArchive, at: now)
            if isArchive {
                localPinOverrides.removeValue(forKey: conversationId)
                localRestoredAt.removeValue(forKey: conversationId)
            } else {
                localRestoredAt[conversationId] = now
            }
            invalidateArchiveCaches()
            if isArchive {
                completedHold.removeValue(forKey: conversationId)
                errorHold.removeValue(forKey: conversationId)
                activeSnapshot.removeValue(forKey: conversationId)
            }
            rebuildPublishedList()
            WatchBridgeServer.shared.broadcastStatusUpdate()
            scheduleDebouncedRefresh(delay: 0.4)
            return (true, nil)
        }

        let res = await Task.detached(priority: .userInitiated) {
            await Self.performChatActionViaCDP(conversationId: conversationId, action: action)
        }.value
        if res.ok {
            scheduleDebouncedRefresh(delay: 0.4)
        }
        return res
    }

    nonisolated private static func performChatActionViaCDP(conversationId: String, action: String) async -> (ok: Bool, error: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var candidatePorts: [Int] = []
        for file in portFiles {
            if let content = try? String(contentsOfFile: file, encoding: .utf8),
               let firstLine = content.components(separatedBy: .newlines).first,
               let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
               port > 0, !candidatePorts.contains(port) {
                candidatePorts.append(port)
            }
        }
        guard !candidatePorts.isEmpty else { return (false, "Antigravity is not running") }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 1.5
        sessionConfig.timeoutIntervalForResource = 4.0
        let session = URLSession(configuration: sessionConfig)

        let testId = (action == "pin") ? "conversation-pin-button" : "conversation-archive-button"

        for port in candidatePorts {
            guard let listURL = URL(string: "http://127.0.0.1:\(port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            let validPages = targets.filter { t in
                let type = t["type"] as? String ?? ""
                let url = t["url"] as? String ?? ""
                return type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("plugin://")
            }

            guard let wsUrlStr = validPages.first?["webSocketDebuggerUrl"] as? String,
                  let wsUrl = URL(string: wsUrlStr) else {
                continue
            }

            let ws = session.webSocketTask(with: wsUrl)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            let expr = """
            (() => {
              const cid = \(Self.jsStringLiteral(conversationId));
              const tid = \(Self.jsStringLiteral(testId));
              const links = Array.from(document.querySelectorAll('a[href*="/c/' + cid + '"]'));
              for (const link of links) {
                let node = link;
                for (let depth = 0; depth < 6 && node; depth++) {
                  const btn = node.querySelector('[data-testid="' + tid + '"]');
                  if (btn) {
                    btn.click();
                    return 'clicked';
                  }
                  node = node.parentElement;
                }
              }
              return 'not_found';
            })()
            """

            let payload: [String: Any] = [
                "id": 1,
                "method": "Runtime.evaluate",
                "params": ["expression": expr, "returnByValue": true]
            ]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                  let jsonStr = String(data: jsonData, encoding: .utf8) else { continue }
            do {
                try await ws.send(.string(jsonStr))
                for _ in 0..<15 {
                    let msg = try await ws.receive()
                    if case .string(let s) = msg,
                       let d = s.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       (obj["id"] as? Int) == 1 {
                        let val = ((obj["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? String ?? ""
                        if val == "clicked" {
                            return (true, nil)
                        } else {
                            return (false, "Chat is not visible in Antigravity sidebar")
                        }
                    }
                }
            } catch {
                continue
            }
        }
        return (false, "Unable to connect to Antigravity window")
    }

    nonisolated private static func jsStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "")
        return "'\(escaped)'"
    }

    // MARK: - File System Watchers

    private func setupFileWatchers() {
        let fm = FileManager.default
        for dir in candidateDataDirs where fm.fileExists(atPath: dir) {
            watchFile(at: dir)
            let walPath = "\(dir)/conversation_summaries.db-wal"
            let dbPath = "\(dir)/conversation_summaries.db"
            let annotationsDir = "\(dir)/annotations"
            for path in [walPath, dbPath, annotationsDir] where fm.fileExists(atPath: path) {
                watchFile(at: path)
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let appStoragePaths = [
            "\(home)/Library/Application Support/Antigravity/app_storage.json",
            "\(home)/Library/Application Support/Antigravity 2/app_storage.json"
        ]
        for path in appStoragePaths where fm.fileExists(atPath: path) {
            watchFile(at: path)
        }
        if fm.fileExists(atPath: projectsConfigDir) {
            watchFile(at: projectsConfigDir)
        } else {
            let configDir = "\(home)/.gemini/config"
            if fm.fileExists(atPath: configDir) {
                watchFile(at: configDir)
            }
        }
        if fm.fileExists(atPath: geminiConfigFile) {
            watchFile(at: geminiConfigFile)
        }
        if fm.fileExists(atPath: sidecarsConfigDir) {
            watchFile(at: sidecarsConfigDir)
        }
    }

    private func watchFile(at path: String) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        watchedFileDescriptors.append(fd)

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: .main
        )

        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if path == self.projectsConfigDir || path == self.geminiConfigFile || path == self.sidecarsConfigDir {
                self.invalidateConfiguredProjectsCache()
            }
            if let src = source, src.data.contains(.delete) || src.data.contains(.rename) {
                // SQLite rotated WAL inode — rebind watchers cleanly
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.rebindWatchers()
                }
            }
            self.scheduleDebouncedRefresh()
        }

        source.setCancelHandler {
            close(fd)
        }

        source.resume()
        fileWatchers.append(source)
    }

    private func rebindWatchers() {
        for watcher in fileWatchers {
            watcher.cancel()
        }
        fileWatchers.removeAll()
        watchedFileDescriptors.removeAll()
        setupFileWatchers()
    }

    private func scheduleDebouncedRefresh(delay: TimeInterval = 0.15) {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.refresh()
            }
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Core Poll & State Machine

    func refresh() {
        let settings = HUDSettings.shared
        let now = Date()

        var currentActive: [String: ChatActivity] = [:]

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }
            // If SQLite is momentarily locked/busy during a WAL checkpoint, abort this tick
            // so we NEVER falsely mark still-running tasks as completed!
            guard let fetched = fetchActiveFromDatabase(
                dbPath: dbPath,
                dataDir: dataDir,
                includeBackground: settings.showBackgroundTasks
            ) else {
                scheduleDebouncedRefresh(delay: 0.25)
                return
            }
            for chat in fetched {
                currentActive[chat.id] = chat
            }
        }

        // Snapshot IDs that are genuinely active in SQLite right now (BEFORE pendingIdleSince holds)
        let genuinelyRunningIds = Set(currentActive.keys)

        // Clear pendingIdleSince for any chat that is actively running right now
        for activeId in genuinelyRunningIds {
            pendingIdleSince.removeValue(forKey: activeId)
        }

        if !isFirstPoll {
            let idleConfirmationThreshold: TimeInterval = 0.85

            for (prevId, prevChat) in activeSnapshot {
                guard prevChat.phase == .running || prevChat.phase == .waitingForUser || prevChat.phase == .backgroundTask else { continue }
                guard currentActive[prevId] == nil else { continue }

                // Explicitly verify this specific conversation (and any child subagents / tasks) is genuinely IDLE
                guard let verification = fetchConversationCompletionState(
                    conversationId: prevId,
                    dataDir: prevChat.appDataDir,
                    includeBackground: settings.showBackgroundTasks,
                    now: now
                ) else {
                    // DB busy on point lookup -> keep previous active state untouched
                    currentActive[prevId] = prevChat
                    scheduleDebouncedRefresh(delay: 0.25)
                    continue
                }

                if !verification.isGenuinelyIdle {
                    // Still running (LLM turn, active subagent, or active non-daemon task)! Keep it active.
                    currentActive[prevId] = prevChat
                    pendingIdleSince.removeValue(forKey: prevId)
                    continue
                }

                // Require continuous IDLE for ~0.85s to filter out transient step transitions
                if let firstIdleAt = pendingIdleSince[prevId] {
                    if now.timeIntervalSince(firstIdleAt) < idleConfirmationThreshold {
                        currentActive[prevId] = prevChat
                        continue
                    }
                } else {
                    pendingIdleSince[prevId] = now
                    currentActive[prevId] = prevChat
                    scheduleDebouncedRefresh(delay: idleConfirmationThreshold + 0.05)
                    continue
                }

                // Confirmed genuinely completed!
                pendingIdleSince.removeValue(forKey: prevId)

                // Background daemons (IsDaemon=true) simply disappear when stopped without firing completion chimes
                if prevChat.phase == .backgroundTask {
                    continue
                }

                let finalTitle = verification.title.isEmpty ? prevChat.title : verification.title
                let actualModTime = verification.lastModifiedTime ?? prevChat.lastModifiedAt
                let isArchivedOrDeleted = isLocallyArchived(prevId) || isLocallyDeleted(prevId)

                if let errInfo = detectTerminalAgentError(conversationId: prevId, appDataDir: prevChat.appDataDir) {
                    var errChat = prevChat
                    errChat.title = finalTitle
                    errChat.lastModifiedAt = actualModTime
                    errChat.phase = .waitingForUser
                    errChat.currentAction = "Agent terminated due to error"
                    errChat.actionIcon = "exclamationmark.triangle.fill"
                    errChat.pendingQuestionText = errInfo.message
                    errChat.errorText = errInfo.message
                    errChat.activeSubagents = 0
                    if !isArchivedOrDeleted {
                        errorHold[prevId] = errChat
                    }
                    if settings.playWaitingSound {
                        HUDSettings.playSound(named: settings.waitingSoundName)
                    }
                    sendExternalPushNotification(
                        title: "⚠️ Error: \(prevChat.projectName)",
                        body: errInfo.message,
                        chatId: prevId,
                        isWaiting: true,
                        projectName: prevChat.projectName,
                        chatTitle: finalTitle,
                        projectId: prevChat.projectId
                    )
                    WalkAndTalkEngine.shared.notifyAgentTransition(kind: .workerError, chat: errChat)
                    continue
                }

                let wasReadLocally: Bool = {
                    if let readAt = recentlyReadAt[prevId] {
                        if readAt >= actualModTime.addingTimeInterval(-1.5) || now.timeIntervalSince(readAt) < 12.0 {
                            return true
                        }
                    }
                    if let confirmedMod = readConfirmedModTime[prevId], confirmedMod >= actualModTime.addingTimeInterval(-1.0) {
                        return true
                    }
                    return false
                }()
                let wasReadInDesktop = isConversationReadInAnnotations(
                    conversationId: prevId,
                    dataDir: prevChat.appDataDir,
                    lastModifiedAt: actualModTime
                )

                var doneChat = prevChat
                doneChat.title = finalTitle
                doneChat.lastModifiedAt = actualModTime
                doneChat.phase = .completed(finishedAt: now)
                doneChat.currentAction = "Response ready"
                doneChat.actionIcon = "checkmark.circle.fill"
                doneChat.errorText = nil
                doneChat.activeSubagents = 0
                doneChat = enrichWithOutcomeSummary(doneChat, updateCurrentActionWhenCompleted: true)

                if settings.completionHoldSeconds != 0 && !wasReadLocally && !wasReadInDesktop && !isArchivedOrDeleted {
                    completedHold[prevId] = doneChat
                }

                if settings.playCompletionSound {
                    HUDSettings.playSound(named: settings.completionSoundName)
                }
                let pushTitle = "✅ \(prevChat.projectName) · \(finalTitle)"
                let pushBody: String = {
                    if let tldr = doneChat.summaryText, !tldr.isEmpty {
                        if let act = doneChat.actionNeededText, !act.isEmpty {
                            return "\(tldr)\n⚡ \(act)"
                        }
                        return tldr
                    }
                    return finalTitle
                }()
                sendExternalPushNotification(
                    title: pushTitle,
                    body: pushBody,
                    chatId: prevId,
                    isWaiting: false,
                    projectName: prevChat.projectName,
                    chatTitle: finalTitle,
                    projectId: prevChat.projectId
                )
                if !isArchivedOrDeleted {
                    WalkAndTalkEngine.shared.notifyAgentTransition(kind: .workerCompleted, chat: doneChat)
                }
            }
        }

        // Notify once when a chat transitions into waitingForUser (separate sound from completion)
        if !isFirstPoll {
            var shouldPlayWaitingSound = false
            for (chatId, chat) in currentActive where chat.phase == .waitingForUser {
                let prevPhase = activeSnapshot[chatId]?.phase
                let alreadyAlertedStep = alertedWaitingStepByChat[chatId]
                if prevPhase != .waitingForUser && alreadyAlertedStep != chat.stepCount {
                    alertedWaitingStepByChat[chatId] = chat.stepCount
                    shouldPlayWaitingSound = true
                    let qPreview = chat.pendingQuestionText?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let bodyText = (qPreview?.isEmpty == false) ? qPreview! : chat.title
                    sendExternalPushNotification(
                        title: "🟠 Needs input: \(chat.projectName)",
                        body: bodyText,
                        chatId: chatId,
                        isWaiting: true,
                        projectName: chat.projectName,
                        chatTitle: chat.title,
                        projectId: chat.projectId
                    )
                    WalkAndTalkEngine.shared.notifyAgentTransition(kind: .workerWaiting, chat: chat)
                }
            }
            // Clean up alerted tracking for chats no longer waiting
            for chatId in Array(alertedWaitingStepByChat.keys) {
                if currentActive[chatId]?.phase != .waitingForUser {
                    alertedWaitingStepByChat.removeValue(forKey: chatId)
                }
            }
            if shouldPlayWaitingSound && settings.playWaitingSound {
                HUDSettings.playSound(named: settings.waitingSoundName)
            }
        } else {
            for (chatId, chat) in currentActive where chat.phase == .waitingForUser {
                alertedWaitingStepByChat[chatId] = chat.stepCount
            }
        }

        for (id, stepCount) in dismissedStepCounts {
            if let chat = currentActive[id], chat.stepCount != stepCount {
                dismissedStepCounts.removeValue(forKey: id)
            } else if currentActive[id] == nil {
                dismissedStepCounts.removeValue(forKey: id)
            }
        }

        // Only clear completed/read markers for chats that are genuinely active in SQLite
        // (NEVER wipe recentlyReadAt for chats held in pendingIdleSince, and only clear read state
        // when genuinely new output/input arrives AFTER the user read the chat!)
        locallyRetriedAt = locallyRetriedAt.filter { now.timeIntervalSince($0.value) < 8.0 }
        for activeId in genuinelyRunningIds {
            completedHold.removeValue(forKey: activeId)
            errorHold.removeValue(forKey: activeId)
            locallyRetriedAt.removeValue(forKey: activeId)
            if let chat = currentActive[activeId] {
                if let readAt = recentlyReadAt[activeId] {
                    let hasNewActivity = chat.lastModifiedAt > readAt.addingTimeInterval(1.5)
                        || (chat.startedAt ?? .distantPast) > readAt
                    if hasNewActivity {
                        recentlyReadAt.removeValue(forKey: activeId)
                    }
                }
                if let confirmedMod = readConfirmedModTime[activeId],
                   chat.lastModifiedAt > confirmedMod.addingTimeInterval(1.5) {
                    readConfirmedModTime.removeValue(forKey: activeId)
                    pendingDesktopReadSyncIds.remove(activeId)
                    persistReadConfirmedModTimes()
                }
            }
        }
        recentlyReadAt = recentlyReadAt.filter { now.timeIntervalSince($0.value) < 120.0 }
        let beforeConfirmedCount = readConfirmedModTime.count
        readConfirmedModTime = readConfirmedModTime.filter { now.timeIntervalSince($0.value) < Self.readConfirmedRetentionSeconds }
        if readConfirmedModTime.count != beforeConfirmedCount {
            persistReadConfirmedModTimes()
        }
        if !pendingDesktopReadSyncIds.isEmpty && now.timeIntervalSince(lastPendingDesktopSyncAttemptAt) >= 8.0 {
            lastPendingDesktopSyncAttemptAt = now
            let queued = Array(pendingDesktopReadSyncIds)
            syncConversationsReadStateToAntigravity(queued, force: true)
        }

        errorHold = errorHold.filter { id, chat in
            if genuinelyRunningIds.contains(id) || locallyRetriedAt[id] != nil {
                return false
            }
            if isLocallyArchived(id) || isLocallyDeleted(id) {
                return false
            }
            if now.timeIntervalSince(chat.lastModifiedAt) > 12 * 3600 {
                return false
            }
            if let dismissedAt = dismissedErrorModTimes[id], dismissedAt >= chat.lastModifiedAt.addingTimeInterval(-1.0) {
                return false
            }
            return detectTerminalAgentError(conversationId: id, appDataDir: chat.appDataDir) != nil
        }

        let holdSec = settings.completionHoldSeconds
        if holdSec == 0 {
            completedHold.removeAll()
        } else {
            completedHold = completedHold.filter { id, chat in
                if isLocallyArchived(id) || isLocallyDeleted(id) {
                    return false
                }
                if holdSec > 0 {
                    if case .completed(let finishedAt) = chat.phase {
                        if now.timeIntervalSince(finishedAt) >= Double(holdSec) {
                            return false
                        }
                    } else {
                        return false
                    }
                }
                // Evict immediately if user read or archived the conversation in Antigravity Desktop
                if isConversationReadInAnnotations(
                    conversationId: id,
                    dataDir: chat.appDataDir,
                    lastModifiedAt: chat.lastModifiedAt
                ) {
                    return false
                }
                return true
            }
        }

        let nowUp = ProcessInfo.processInfo.systemUptime
        let runningCountDropped = genuinelyRunningIds.count < activeSnapshot.count
        if isFirstPoll || runningCountDropped || (nowUp - lastUnreadAnnotationsSyncUptime) >= 2.5 {
            lastUnreadAnnotationsSyncUptime = nowUp
            syncUnreadCompletedFromAnnotations(
                now: now,
                settings: settings,
                genuinelyRunningIds: genuinelyRunningIds,
                isColdStart: isFirstPoll
            )
        }

        activeSnapshot = currentActive
        isFirstPoll = false

        rebuildPublishedList()
    }

    /// Hydrates genuinely unread completed conversations (and recent error-terminated chats) from Antigravity's annotation files
    /// so: (1) restarting HUD preserves recent unread green/error chats, (2) ultra-fast completions
    /// between poll ticks are never missed, and (3) Desktop "Mark as unread" syncs to Mobile/HUD.
    private func syncUnreadCompletedFromAnnotations(
        now: Date,
        settings: HUDSettings,
        genuinelyRunningIds: Set<String>,
        isColdStart: Bool
    ) {
        let holdSec = settings.completionHoldSeconds

        let autoUnreadWindow: TimeInterval = {
            if holdSec > 0 { return Double(holdSec) }
            return isColdStart ? (30 * 60) : 120.0
        }()
        let explicitUnreadWindow: TimeInterval = 24 * 3600

        for dataDir in candidateDataDirs {
            let dbPath = "\(dataDir)/conversation_summaries.db"
            guard FileManager.default.fileExists(atPath: dbPath) else { continue }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 250)

            let archivedIds = archivedConversationIds(in: db)
            let deletedIds = activeDeletedIds()

            let sql = """
            SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
                   last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE (parent_conversation_id IS NULL OR parent_conversation_id = '')
              AND nesting_depth = 0
              AND status = 'CASCADE_RUN_STATUS_IDLE'
              AND killed = 0
              AND step_count > 0
            ORDER BY last_modified_time DESC
            LIMIT 25;
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
            defer { sqlite3_finalize(stmt) }

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = columnString(stmt, 0)
                if id.isEmpty
                    || genuinelyRunningIds.contains(id)
                    || completedHold[id] != nil
                    || pendingIdleSince[id] != nil
                    || archivedIds.contains(id)
                    || deletedIds.contains(id)
                    || isLocallyArchived(id) {
                    continue
                }

                let modTimeStr = columnString(stmt, 7)
                guard let modDate = parseSQLiteDate(modTimeStr) else { continue }
                let age = now.timeIntervalSince(modDate)
                if age < 0 || age > explicitUnreadWindow { continue }

                if let confirmedMod = readConfirmedModTime[id], confirmedMod >= modDate.addingTimeInterval(-1.0) {
                    continue
                }
                if let readAt = recentlyReadAt[id], readAt >= modDate.addingTimeInterval(-1.5) {
                    continue
                }

                let ann = readAnnotationReadState(conversationId: id, dataDir: dataDir)
                if ann.isArchived { continue }

                let title = columnString(stmt, 1)
                let preview = columnString(stmt, 2)
                let stepCount = Int(sqlite3_column_int(stmt, 3))
                let workspaceUris = columnString(stmt, 4)
                let projectId = columnString(stmt, 5)
                let inputTimeStr = columnString(stmt, 6)
                let (projectName, workspacePath) = parseWorkspaceInfo(workspaceUris, projectId: projectId)
                let resolvedTitle = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? title
                    : (!preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preview : "Chat")

                // Never misclassify an error-terminated conversation as "Response ready" / Done!
                if let errInfo = detectTerminalAgentError(conversationId: id, appDataDir: dataDir) {
                    let wasDismissed = dismissedErrorModTimes[id].map { $0 >= modDate.addingTimeInterval(-1.0) } ?? false
                    if age <= 12 * 3600 && !wasDismissed && errorHold[id] == nil && locallyRetriedAt[id] == nil {
                        errorHold[id] = ChatActivity(
                            id: id,
                            title: resolvedTitle,
                            projectName: projectName,
                            projectId: projectId,
                            workspacePath: workspacePath,
                            stepCount: stepCount,
                            activeSubagents: 0,
                            currentAction: "Agent terminated due to error",
                            actionIcon: "exclamationmark.triangle.fill",
                            phase: .waitingForUser,
                            startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                            lastModifiedAt: modDate,
                            appDataDir: dataDir,
                            pendingQuestionText: errInfo.message,
                            errorText: errInfo.message
                        )
                    }
                    continue
                }

                let isExplicitlyUnread = (ann.markedAsUnread == true)
                let isUnviewedRecent: Bool = {
                    guard age <= autoUnreadWindow, ann.markedAsUnread != false else { return false }
                    if let viewTime = ann.lastUserViewTime {
                        return viewTime < modDate.addingTimeInterval(-1.5)
                    }
                    // No view time recorded yet -> treat as unread only if very recent (< 10 min)
                    return age <= min(autoUnreadWindow, 600.0)
                }()

                guard holdSec != 0, isExplicitlyUnread || isUnviewedRecent else { continue }

                let hydratedDone = ChatActivity(
                    id: id,
                    title: resolvedTitle,
                    projectName: projectName,
                    projectId: projectId,
                    workspacePath: workspacePath,
                    stepCount: stepCount,
                    activeSubagents: 0,
                    currentAction: "Response ready",
                    actionIcon: "checkmark.circle.fill",
                    phase: .completed(finishedAt: modDate),
                    startedAt: parseSQLiteDate(inputTimeStr) ?? modDate,
                    lastModifiedAt: modDate,
                    appDataDir: dataDir
                )
                completedHold[id] = enrichWithOutcomeSummary(hydratedDone, updateCurrentActionWhenCompleted: true)
            }
        }
    }

    private func rebuildPublishedList() {
        let activeWaiting = activeSnapshot.values
            .filter {
                $0.phase == .waitingForUser
                    && dismissedStepCounts[$0.id] != $0.stepCount
                    && !isLocallyArchived($0.id)
                    && !isLocallyDeleted($0.id)
            }
        let activeWaitingIds = Set(activeWaiting.map(\.id))
        let errorWaiting = errorHold.values
            .filter {
                !activeWaitingIds.contains($0.id)
                    && activeSnapshot[$0.id] == nil
                    && locallyRetriedAt[$0.id] == nil
                    && dismissedStepCounts[$0.id] != $0.stepCount
                    && !isLocallyArchived($0.id)
                    && !isLocallyDeleted($0.id)
            }
        let visibleWaiting = (activeWaiting + errorWaiting)
            .sorted { lhs, rhs in
                if lhs.lastModifiedAt != rhs.lastModifiedAt {
                    return lhs.lastModifiedAt > rhs.lastModifiedAt
                }
                return lhs.id < rhs.id
            }

        let visibleCompleted = completedHold.values
            .filter { !isLocallyArchived($0.id) && !isLocallyDeleted($0.id) }
            .sorted { lhs, rhs in
                let lDate: Date = {
                    if case .completed(let d) = lhs.phase { return d }
                    return lhs.lastModifiedAt
                }()
                let rDate: Date = {
                    if case .completed(let d) = rhs.phase { return d }
                    return rhs.lastModifiedAt
                }()
                if lDate != rDate {
                    return lDate > rDate
                }
                return lhs.id < rhs.id
            }

        let visibleRunning = activeSnapshot.values
            .filter {
                $0.phase != .waitingForUser
                    && dismissedStepCounts[$0.id] != $0.stepCount
                    && !isLocallyArchived($0.id)
                    && !isLocallyDeleted($0.id)
            }
            .sorted { lhs, rhs in
                if lhs.phase == .running && rhs.phase == .backgroundTask { return true }
                if rhs.phase == .running && lhs.phase == .backgroundTask { return false }
                if lhs.lastModifiedAt != rhs.lastModifiedAt {
                    return lhs.lastModifiedAt > rhs.lastModifiedAt
                }
                return lhs.id < rhs.id
            }

        // Priority order: orange (waitingForUser) & green (completed) on top, running & background tasks below
        let combined = (visibleWaiting + visibleCompleted + visibleRunning).map { item -> ChatActivity in
            var copy = item
            copy.colorTag = chatColorTags[item.id]
            copy.isDone = isChatDone(for: item.id)
            return copy
        }
        let newActiveCount = visibleWaiting.count + visibleRunning.count
        let newRunningCount = visibleRunning.count
        let newWaitingCount = visibleWaiting.count
        let newCompletedCount = visibleCompleted.count

        let currentPinnedSig = orderedPinnedSignature()
        let pinnedChanged = (currentPinnedSig != self.lastKnownPinnedSignature)
        if pinnedChanged {
            self.lastKnownPinnedSignature = currentPinnedSig
            self.cachedPinnedChats = []
            self.lastPinnedChatsFetchUptime = 0
        }

        let currentRestoredSig = Dictionary(
            uniqueKeysWithValues: effectiveRestoredTimestamps().map { ($0.key, Int64($0.value.timeIntervalSince1970)) }
        )
        let restoredChanged = (currentRestoredSig != self.lastKnownRestoredSignature)
        if restoredChanged {
            self.lastKnownRestoredSignature = currentRestoredSig
            invalidateArchiveCaches()
        }

        let currentProjectsSig = configuredProjectsSignature()
        let projectsChanged = (currentProjectsSig != self.lastKnownProjectsSignature)
        if projectsChanged {
            self.lastKnownProjectsSignature = currentProjectsSig
            self.cachedProjectsByKey = [:]
            self.cachedProjectsUptimeByKey.removeAll()
            AntigravitySidebarPatcher.shared.syncProjectMtimes(configuredProjectMtimesMs())
            AntigravitySidebarPatcher.shared.syncAutomationProjects(configuredAutomationProjectIds())
        }

        let currentActiveIdSet = Set(combined.map(\.id))
        if currentActiveIdSet != self.lastCachedActiveIdSet {
            self.lastCachedActiveIdSet = currentActiveIdSet
            invalidateIdleSQLiteQueryTTLs()
        }

        let changed = (combined != self.items)
            || (newActiveCount != self.activeCount)
            || (newRunningCount != self.runningCount)
            || (newWaitingCount != self.waitingCount)
            || (newCompletedCount != self.completedCount)
            || pinnedChanged
            || restoredChanged
            || projectsChanged
        self.items = combined
        self.activeCount = newActiveCount
        self.runningCount = newRunningCount
        self.waitingCount = newWaitingCount
        self.completedCount = newCompletedCount
        updateSleepAssertion()

        if changed {
            onItemsChanged?()
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    // MARK: - SQLite Reader

    private struct RawSummaryRow {
        let id: String
        let title: String
        let preview: String
        let stepCount: Int
        let workspaceUris: String
        let projectId: String
        let status: String
        let parentId: String
        let nestingDepth: Int
        let notFullyIdle: Bool
        let agentName: String
        let lastUserInputTime: Date?
        let lastModifiedTime: Date
    }

    private func fetchActiveFromDatabase(dbPath: String, dataDir: String, includeBackground: Bool) -> [ChatActivity]? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, 45)

        let archivedIds = archivedConversationIds(in: db)
        let deletedIds = activeDeletedIds()

        let sql = """
        SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
               status, parent_conversation_id, nesting_depth, not_fully_idle,
               last_user_input_time, last_modified_time, agent_name
        FROM conversation_summaries
        WHERE (status != 'CASCADE_RUN_STATUS_IDLE'
           OR not_fully_idle != 0)
          AND killed = 0
        ORDER BY last_modified_time DESC;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var rawRows: [RawSummaryRow] = []
        let now = Date()

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE {
                break
            }
            guard rc == SQLITE_ROW else {
                // SQLITE_BUSY / SQLITE_LOCKED / interrupted scan -> return nil so caller retries!
                return nil
            }
            let id = columnString(stmt, 0)
            let title = columnString(stmt, 1)
            let preview = columnString(stmt, 2)
            let stepCount = Int(sqlite3_column_int(stmt, 3))
            let workspaceUris = columnString(stmt, 4)
            let projectId = columnString(stmt, 5)
            let status = columnString(stmt, 6)
            let parentId = columnString(stmt, 7)
            let nestingDepth = Int(sqlite3_column_int(stmt, 8))
            let notFullyIdle = sqlite3_column_int(stmt, 9) != 0
            let inputTimeStr = columnString(stmt, 10)
            let modTimeStr = columnString(stmt, 11)
            let agentName = columnString(stmt, 12)

            if parentId.isEmpty && nestingDepth == 0 && (archivedIds.contains(id) || deletedIds.contains(id)) {
                continue
            }

            let modDate = parseSQLiteDate(modTimeStr) ?? now
            rawRows.append(RawSummaryRow(
                id: id,
                title: title,
                preview: preview,
                stepCount: stepCount,
                workspaceUris: workspaceUris,
                projectId: projectId,
                status: status,
                parentId: parentId,
                nestingDepth: nestingDepth,
                notFullyIdle: notFullyIdle,
                agentName: agentName,
                lastUserInputTime: parseSQLiteDate(inputTimeStr),
                lastModifiedTime: modDate
            ))
        }

        var rowLookup: [String: RawSummaryRow] = Dictionary(uniqueKeysWithValues: rawRows.map { ($0.id, $0) })

        func resolveRootRow(for childRow: RawSummaryRow) -> RawSummaryRow? {
            var current = childRow
            var visited: Set<String> = [current.id]
            var hops = 0
            while (!current.parentId.isEmpty || current.nestingDepth > 0) && hops < 8 {
                let pid = current.parentId
                guard !pid.isEmpty, !visited.contains(pid) else { return nil }
                visited.insert(pid)
                if let cached = rowLookup[pid] {
                    current = cached
                } else if let fetched = fetchRowById(db: db, id: pid) {
                    rowLookup[pid] = fetched
                    current = fetched
                } else {
                    return nil
                }
                hops += 1
            }
            guard current.parentId.isEmpty && current.nestingDepth == 0 else { return nil }
            return current
        }

        struct ActiveSubagentEntry {
            let row: RawSummaryRow
            let info: TranscriptInspection
            let effectiveMod: Date
        }

        var activeSubagentsByRoot: [String: [ActiveSubagentEntry]] = [:]
        for row in rawRows where !row.parentId.isEmpty || row.nestingDepth > 0 {
            let subInfo = inspectTranscript(
                conversationId: row.id,
                dataDir: dataDir,
                now: now,
                fallbackDate: row.lastModifiedTime
            )
            let subMod = max(row.lastModifiedTime, subInfo.transcriptModifiedAt ?? .distantPast)
            guard now.timeIntervalSince(subMod) <= 12 * 3600 else { continue }

            let subDirectRunning = (row.status == "CASCADE_RUN_STATUS_RUNNING" || row.status == "CASCADE_RUN_STATUS_BUSY")
            let subHasActiveTask = row.notFullyIdle && (
                !subInfo.nonDaemonTasks.isEmpty
                || !subInfo.daemonTasks.isEmpty
                || (subInfo.allBackgroundTaskIdsCount == 0 && now.timeIntervalSince(subMod) <= 3 * 3600)
            )
            guard subDirectRunning || subHasActiveTask else { continue }

            if let rootRow = resolveRootRow(for: row),
               !archivedIds.contains(rootRow.id),
               !deletedIds.contains(rootRow.id) {
                activeSubagentsByRoot[rootRow.id, default: []].append(
                    ActiveSubagentEntry(row: row, info: subInfo, effectiveMod: subMod)
                )
            }
        }

        let primaryRows = rawRows.filter { $0.parentId.isEmpty && $0.nestingDepth == 0 }
        var seenParentIds = Set(primaryRows.map(\.id))
        var allPrimaryRows = primaryRows

        for rootId in activeSubagentsByRoot.keys where !seenParentIds.contains(rootId) {
            if let rootRow = rowLookup[rootId] ?? fetchRowById(db: db, id: rootId) {
                allPrimaryRows.append(rootRow)
                seenParentIds.insert(rootId)
            }
        }

        var results: [ChatActivity] = []

        for row in allPrimaryRows {
            if archivedIds.contains(row.id) || deletedIds.contains(row.id) {
                continue
            }
            let transcriptInfo = inspectTranscript(
                conversationId: row.id,
                dataDir: dataDir,
                now: now,
                fallbackDate: row.lastModifiedTime
            )
            let effectiveMod = max(row.lastModifiedTime, transcriptInfo.transcriptModifiedAt ?? .distantPast)
            let activeSubs = activeSubagentsByRoot[row.id] ?? []

            let isDirectRunning = (row.status == "CASCADE_RUN_STATUS_RUNNING" || row.status == "CASCADE_RUN_STATUS_BUSY")
                && now.timeIntervalSince(effectiveMod) <= 12 * 3600

            let nonDaemonTasks = transcriptInfo.nonDaemonTasks
            let daemonTasks = transcriptInfo.daemonTasks
            let hasFallbackRecentTask = row.notFullyIdle
                && transcriptInfo.allBackgroundTaskIdsCount == 0
                && now.timeIntervalSince(effectiveMod) <= 3 * 3600

            let hasActiveNonDaemonTask = row.notFullyIdle && (!nonDaemonTasks.isEmpty || hasFallbackRecentTask)
            let hasActiveDaemonTask = row.notFullyIdle && !hasActiveNonDaemonTask && !daemonTasks.isEmpty && includeBackground

            guard isDirectRunning || !activeSubs.isEmpty || hasActiveNonDaemonTask || hasActiveDaemonTask else {
                continue
            }

            let (projectName, workspacePath) = parseWorkspaceInfo(row.workspaceUris, projectId: row.projectId)

            let resolvedTitle: String = {
                if !row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return row.title
                }
                if !row.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return row.preview
                }
                if let fallback = transcriptInfo.fallbackTitle, !fallback.isEmpty {
                    return fallback
                }
                return "New chat..."
            }()

            let phase: ChatPhase
            let actionText: String
            let actionIcon: String
            var pendingQuestionText: String? = nil
            var pendingQuestionOptions: [String] = []

            if isDirectRunning && transcriptInfo.phase == .waitingForUser {
                phase = .waitingForUser
                actionText = transcriptInfo.actionText
                actionIcon = transcriptInfo.actionIcon
                pendingQuestionText = transcriptInfo.pendingQuestionText
                pendingQuestionOptions = transcriptInfo.pendingQuestionOptions
            } else if let waitingSub = activeSubs.first(where: { $0.info.phase == .waitingForUser }) {
                phase = .waitingForUser
                actionText = waitingSub.info.actionText
                actionIcon = waitingSub.info.actionIcon
                pendingQuestionText = waitingSub.info.pendingQuestionText
                pendingQuestionOptions = waitingSub.info.pendingQuestionOptions
            } else if isDirectRunning {
                phase = .running
                actionText = transcriptInfo.actionText
                actionIcon = transcriptInfo.actionIcon
            } else if let freshestSub = activeSubs.max(by: { $0.effectiveMod < $1.effectiveMod }) {
                phase = .running
                actionIcon = "person.2.wave.2.fill"
                let roleLabel = transcriptInfo.subagentRolesById[freshestSub.row.id]
                    ?? (freshestSub.row.agentName.isEmpty ? nil : freshestSub.row.agentName)
                if activeSubs.count == 1 {
                    if let roleLabel, !roleLabel.isEmpty {
                        actionText = "Subagent (\(roleLabel)): \(freshestSub.info.actionText)"
                    } else {
                        actionText = "Subagent: \(freshestSub.info.actionText)"
                    }
                } else {
                    actionText = "Subagents (\(activeSubs.count)): \(freshestSub.info.actionText)"
                }
            } else if hasActiveNonDaemonTask {
                phase = .running
                if let latestTask = nonDaemonTasks.last {
                    actionText = latestTask.summary
                    actionIcon = latestTask.icon
                } else {
                    actionText = "Running background task..."
                    actionIcon = "terminal.fill"
                }
            } else {
                phase = .backgroundTask
                if let latestDaemon = daemonTasks.last {
                    actionText = latestDaemon.summary
                } else {
                    actionText = "Background daemon"
                }
                actionIcon = "clock.arrow.2.circlepath"
            }

            let subStepSum = activeSubs.reduce(0) { acc, sub in
                acc + max(sub.row.stepCount, sub.info.latestStepIndex.map { $0 + 1 } ?? 0)
            }
            let baseSteps = max(row.stepCount, transcriptInfo.latestStepIndex.map { $0 + 1 } ?? 0)
            let effectiveStepCount = max(baseSteps, row.stepCount + (isDirectRunning ? 0 : subStepSum))
            let latestMod = max(effectiveMod, activeSubs.map(\.effectiveMod).max() ?? .distantPast)

            results.append(ChatActivity(
                id: row.id,
                title: resolvedTitle,
                projectName: projectName,
                projectId: row.projectId,
                workspacePath: workspacePath,
                stepCount: effectiveStepCount,
                activeSubagents: activeSubs.count,
                currentAction: actionText,
                actionIcon: actionIcon,
                phase: phase,
                startedAt: row.lastUserInputTime ?? row.lastModifiedTime,
                lastModifiedAt: latestMod,
                appDataDir: dataDir,
                pendingQuestionText: phase == .waitingForUser ? pendingQuestionText : nil,
                pendingQuestionOptions: phase == .waitingForUser ? pendingQuestionOptions : []
            ))
        }

        return results
    }

    private func fetchRowById(db: OpaquePointer, id: String) -> RawSummaryRow? {
        let sql = """
        SELECT conversation_id, title, preview, step_count, workspace_uris, project_id,
               status, parent_conversation_id, nesting_depth, not_fully_idle,
               last_user_input_time, last_modified_time, agent_name
        FROM conversation_summaries
        WHERE conversation_id = ? LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        return RawSummaryRow(
            id: columnString(stmt, 0),
            title: columnString(stmt, 1),
            preview: columnString(stmt, 2),
            stepCount: Int(sqlite3_column_int(stmt, 3)),
            workspaceUris: columnString(stmt, 4),
            projectId: columnString(stmt, 5),
            status: columnString(stmt, 6),
            parentId: columnString(stmt, 7),
            nestingDepth: Int(sqlite3_column_int(stmt, 8)),
            notFullyIdle: sqlite3_column_int(stmt, 9) != 0,
            agentName: columnString(stmt, 12),
            lastUserInputTime: parseSQLiteDate(columnString(stmt, 10)),
            lastModifiedTime: parseSQLiteDate(columnString(stmt, 11)) ?? Date()
        )
    }

    private func fetchConversationCompletionState(
        conversationId: String,
        dataDir: String,
        includeBackground: Bool,
        now: Date
    ) -> (isGenuinelyIdle: Bool, title: String, lastModifiedTime: Date?)? {
        let dbPath = "\(dataDir)/conversation_summaries.db"
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)

        var stmt: OpaquePointer?
        let sql = "SELECT status, title, last_modified_time, not_fully_idle FROM conversation_summaries WHERE conversation_id = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, (conversationId as NSString).utf8String, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let status = columnString(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = columnString(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
        let modTime = parseSQLiteDate(columnString(stmt, 2))
        let notFullyIdle = sqlite3_column_int(stmt, 3) != 0

        if status != "CASCADE_RUN_STATUS_IDLE" {
            return (false, title, modTime)
        }

        // Check if any direct or nested child subagent is still active
        let childSql = """
        WITH RECURSIVE descendants(cid) AS (
            SELECT conversation_id FROM conversation_summaries
            WHERE parent_conversation_id = ? AND killed = 0
            UNION ALL
            SELECT cs.conversation_id FROM conversation_summaries cs
            INNER JOIN descendants d ON cs.parent_conversation_id = d.cid
            WHERE cs.killed = 0
        )
        SELECT cs.conversation_id, cs.status, cs.not_fully_idle, cs.last_modified_time
        FROM conversation_summaries cs
        INNER JOIN descendants d ON cs.conversation_id = d.cid
        WHERE cs.status != 'CASCADE_RUN_STATUS_IDLE' OR cs.not_fully_idle != 0;
        """
        var childStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, childSql, -1, &childStmt, nil) == SQLITE_OK, let childStmt {
            defer { sqlite3_finalize(childStmt) }
            sqlite3_bind_text(childStmt, 1, (conversationId as NSString).utf8String, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            while sqlite3_step(childStmt) == SQLITE_ROW {
                let cid = columnString(childStmt, 0)
                let cStatus = columnString(childStmt, 1)
                let cNfi = sqlite3_column_int(childStmt, 2) != 0
                let cMod = parseSQLiteDate(columnString(childStmt, 3)) ?? now
                let subInfo = inspectTranscript(conversationId: cid, dataDir: dataDir, now: now, fallbackDate: cMod)
                let effMod = max(cMod, subInfo.transcriptModifiedAt ?? .distantPast)
                guard now.timeIntervalSince(effMod) <= 12 * 3600 else { continue }
                if cStatus != "CASCADE_RUN_STATUS_IDLE" {
                    return (false, title, modTime)
                }
                if cNfi && (!subInfo.nonDaemonTasks.isEmpty || !subInfo.daemonTasks.isEmpty || (subInfo.allBackgroundTaskIdsCount == 0 && now.timeIntervalSince(effMod) <= 3 * 3600)) {
                    return (false, title, modTime)
                }
            }
        }

        if notFullyIdle {
            let fallback = modTime ?? now
            let info = inspectTranscript(conversationId: conversationId, dataDir: dataDir, now: now, fallbackDate: fallback)
            let effMod = max(fallback, info.transcriptModifiedAt ?? .distantPast)
            let hasFallbackRecent = info.allBackgroundTaskIdsCount == 0 && now.timeIntervalSince(effMod) <= 3 * 3600
            if !info.nonDaemonTasks.isEmpty || hasFallbackRecent || (includeBackground && !info.daemonTasks.isEmpty) {
                return (false, title, modTime)
            }
        }

        return (true, title, modTime)
    }

    private func readActiveSubagentsLiveStream(
        parentId: String,
        dataDir: String,
        roleMap: [String: String]
    ) -> (thinking: String, tools: [String]) {
        guard !dataDir.isEmpty else { return ("", []) }
        let dbPath = "\(dataDir)/conversation_summaries.db"
        guard FileManager.default.fileExists(atPath: dbPath) else { return ("", []) }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return ("", [])
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)

        let sql = """
        WITH RECURSIVE descendants(cid) AS (
            SELECT conversation_id FROM conversation_summaries
            WHERE parent_conversation_id = ? AND killed = 0
            UNION ALL
            SELECT cs.conversation_id FROM conversation_summaries cs
            INNER JOIN descendants d ON cs.parent_conversation_id = d.cid
            WHERE cs.killed = 0
        )
        SELECT cs.conversation_id, cs.agent_name, cs.status, cs.not_fully_idle, cs.last_modified_time
        FROM conversation_summaries cs
        INNER JOIN descendants d ON cs.conversation_id = d.cid
        WHERE cs.status != 'CASCADE_RUN_STATUS_IDLE' OR cs.not_fully_idle != 0
        ORDER BY cs.last_modified_time DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return ("", []) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (parentId as NSString).utf8String, -1, SQLITE_TRANSIENT_DESTRUCTOR)

        let now = Date()
        var latestThinking = ""
        var tools: [String] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let subId = columnString(stmt, 0)
            let agentName = columnString(stmt, 1)
            let status = columnString(stmt, 2)
            let nfi = sqlite3_column_int(stmt, 3) != 0
            let modDate = parseSQLiteDate(columnString(stmt, 4)) ?? now

            let info = inspectTranscript(conversationId: subId, dataDir: dataDir, now: now, fallbackDate: modDate)
            let effMod = max(modDate, info.transcriptModifiedAt ?? .distantPast)
            guard now.timeIntervalSince(effMod) <= 12 * 3600 else { continue }
            let isSubLive = (status != "CASCADE_RUN_STATUS_IDLE")
                || (nfi && (!info.nonDaemonTasks.isEmpty || !info.daemonTasks.isEmpty || (info.allBackgroundTaskIdsCount == 0 && now.timeIntervalSince(effMod) <= 3 * 3600)))
            guard isSubLive else { continue }

            let label = roleMap[subId] ?? (agentName.isEmpty ? "Subagent" : agentName)
            let action = status != "CASCADE_RUN_STATUS_IDLE"
                ? info.actionText
                : (info.nonDaemonTasks.last?.summary ?? info.actionText)
            let formattedTool = "\(label): \(action)"
            if !tools.contains(formattedTool) {
                tools.append(formattedTool)
            }
            if latestThinking.isEmpty && !info.latestThinking.isEmpty {
                latestThinking = info.latestThinking
            }
        }
        return (latestThinking, tools)
    }

    private func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    // MARK: - Transcript Tail Inspector

    private struct ActiveBackgroundTaskInfo {
        let taskId: String
        let summary: String
        let icon: String
        let isDaemon: Bool
        let startedAt: Date?
    }

    private struct TranscriptInspection {
        var phase: ChatPhase = .running
        var actionText: String = "Generating response..."
        var actionIcon: String = "sparkles"
        var fallbackTitle: String? = nil
        var pendingQuestionText: String? = nil
        var pendingQuestionOptions: [String] = []
        var latestStepIndex: Int? = nil
        var transcriptModifiedAt: Date? = nil
        var latestThinking: String = ""
        var nonDaemonTasks: [ActiveBackgroundTaskInfo] = []
        var daemonTasks: [ActiveBackgroundTaskInfo] = []
        var allBackgroundTaskIdsCount: Int = 0
        var subagentRolesById: [String: String] = [:]
    }

    private func materializeTranscriptInspection(
        base: TranscriptInspection,
        launchedTasks: [RawLaunchedTask],
        finishedTaskIds: Set<String>,
        now: Date,
        fallbackDate: Date
    ) -> TranscriptInspection {
        var out = base
        out.daemonTasks = []
        out.nonDaemonTasks = []
        let referenceMod = out.transcriptModifiedAt ?? fallbackDate
        for task in launchedTasks where !finishedTaskIds.contains(task.taskId) {
            let age = now.timeIntervalSince(task.startedAt ?? referenceMod)
            guard age <= task.maxExpectedAge else { continue }
            let info = ActiveBackgroundTaskInfo(
                taskId: task.taskId,
                summary: task.summary,
                icon: task.icon,
                isDaemon: task.isDaemon,
                startedAt: task.startedAt
            )
            if task.isDaemon {
                out.daemonTasks.append(info)
            } else {
                out.nonDaemonTasks.append(info)
            }
        }
        return out
    }

    private func inspectTranscript(
        conversationId: String,
        dataDir: String,
        now: Date = Date(),
        fallbackDate: Date = Date()
    ) -> TranscriptInspection {
        let path = "\(dataDir)/brain/\(conversationId)/.system_generated/logs/transcript.jsonl"
        var fileStat = stat()
        guard stat(path, &fileStat) == 0 else {
            return TranscriptInspection()
        }

        let sizeVal = Int64(fileStat.st_size)
        let mSec = fileStat.st_mtimespec.tv_sec
        let mNsec = fileStat.st_mtimespec.tv_nsec
        if let cached = transcriptTailCache[path],
           cached.size == sizeVal,
           cached.mtimeSec == mSec,
           cached.mtimeNsec == mNsec {
            return materializeTranscriptInspection(
                base: cached.base,
                launchedTasks: cached.launchedTasks,
                finishedTaskIds: cached.finishedTaskIds,
                now: now,
                fallbackDate: fallbackDate
            )
        }

        var result = TranscriptInspection()
        let modEpoch = Double(mSec) + Double(mNsec) / 1_000_000_000.0
        result.transcriptModifiedAt = Date(timeIntervalSince1970: modEpoch)

        guard sizeVal > 0, let fh = FileHandle(forReadingAtPath: path) else {
            return result
        }
        defer { try? fh.close() }

        if let headData = try? fh.read(upToCount: 4096) {
            let headText = String(decoding: headData, as: UTF8.self)
            result.fallbackTitle = extractUserRequestTitle(from: headText)
        }

        let fileSize = UInt64(sizeVal)
        let tailWindow: UInt64 = 98_304
        let startOffset = fileSize > tailWindow ? (fileSize - tailWindow) : 0
        try? fh.seek(toOffset: startOffset)

        guard let rawTailData = try? fh.readToEnd(), !rawTailData.isEmpty else {
            return result
        }

        let alignedData: Data
        if startOffset > 0, let firstNewline = rawTailData.firstIndex(of: 0x0A) {
            alignedData = rawTailData[rawTailData.index(after: firstNewline)...]
        } else {
            alignedData = rawTailData
        }
        let tailString = String(decoding: alignedData, as: UTF8.self)
        let lines = tailString.components(separatedBy: "\n").filter { !$0.isEmpty }

        var parsedSteps: [[String: Any]] = []
        for line in lines.suffix(80) {
            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                parsedSteps.append(obj)
            }
        }

        guard !parsedSteps.isEmpty else { return result }

        result.latestStepIndex = parsedSteps.compactMap { $0["step_index"] as? Int }.max()

        var launchedTasks: [RawLaunchedTask] = []
        var finishedTaskIds = Set<String>()
        var currentPlannerTools: [[String: Any]] = []
        var genericOffsetInTurn = 0

        func parseStepDate(_ raw: String?) -> Date? {
            guard let raw, !raw.isEmpty else { return nil }
            if let hit = transcriptStepDateCache[raw] {
                return hit
            }
            guard let parsed = Self.transcriptISOFrac.date(from: raw) ?? Self.transcriptISOPlain.date(from: raw) else {
                return nil
            }
            if transcriptStepDateCache.count > 2048 {
                transcriptStepDateCache.removeAll(keepingCapacity: true)
            }
            transcriptStepDateCache[raw] = parsed
            return parsed
        }

        func cleanToolArg(_ args: [String: Any], _ key: String) -> String {
            guard let raw = args[key] else { return "" }
            return String(describing: raw).trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n\t"))
        }

        func boolToolArg(_ args: [String: Any], _ key: String) -> Bool {
            if let b = args[key] as? Bool { return b }
            let str = cleanToolArg(args, key).lowercased()
            return str == "true" || str == "1"
        }

        func intToolArg(_ args: [String: Any], _ key: String) -> Int? {
            if let n = args[key] as? Int { return n }
            return Int(cleanToolArg(args, key))
        }

        for step in parsedSteps {
            let st = step["type"] as? String ?? ""
            if st == "PLANNER_RESPONSE" {
                let thinking = (step["thinking"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !thinking.isEmpty {
                    result.latestThinking = String(thinking.suffix(1_000))
                }
                currentPlannerTools = step["tool_calls"] as? [[String: Any]] ?? []
                genericOffsetInTurn = 0
                for tc in currentPlannerTools where (tc["name"] as? String) == "manage_task" {
                    let args = tc["args"] as? [String: Any] ?? [:]
                    if cleanToolArg(args, "Action").lowercased() == "kill" {
                        let tid = cleanToolArg(args, "TaskId")
                        if !tid.isEmpty {
                            finishedTaskIds.insert(tid)
                        }
                    }
                }
            } else if st == "USER_INPUT" {
                result.latestThinking = ""
            } else if st == "SYSTEM_MESSAGE" {
                let content = step["content"] as? String ?? ""
                if let senderRange = content.range(of: "sender=") {
                    let after = content[senderRange.upperBound...]
                    let endIdx = after.firstIndex(where: { $0.isWhitespace || $0 == "\n" || $0 == ">" }) ?? after.endIndex
                    let senderId = String(after[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !senderId.isEmpty {
                        finishedTaskIds.insert(senderId)
                    }
                }
                if let taskRange = content.range(of: "Task id \"") {
                    let after = content[taskRange.upperBound...]
                    if let quoteEnd = after.firstIndex(of: "\"") {
                        let tid = String(after[..<quoteEnd])
                        if !tid.isEmpty {
                            finishedTaskIds.insert(tid)
                        }
                    }
                }
            } else if st == "GENERIC" {
                let matchedTool = genericOffsetInTurn < currentPlannerTools.count ? currentPlannerTools[genericOffsetInTurn] : nil
                genericOffsetInTurn += 1

                let content = step["content"] as? String ?? ""
                if content.contains("Created the following subagent:"),
                   let cidRange = content.range(of: "\"conversationId\"") {
                    let after = content[cidRange.upperBound...]
                    if let colonIdx = after.firstIndex(of: ":"),
                       let firstQuote = after[after.index(after: colonIdx)...].firstIndex(of: "\"") {
                        let start = after.index(after: firstQuote)
                        if let secondQuote = after[start...].firstIndex(of: "\"") {
                            let subId = String(after[start..<secondQuote])
                            if !subId.isEmpty, let matchedTool {
                                let args = matchedTool["args"] as? [String: Any] ?? [:]
                                let role = cleanToolArg(args, "Role")
                                let typeName = cleanToolArg(args, "TypeName")
                                let label = !role.isEmpty ? role : typeName
                                if !label.isEmpty {
                                    result.subagentRolesById[subId] = label
                                }
                            }
                        }
                    }
                }

                let stepStatus = step["status"] as? String ?? ""
                if stepStatus == "RUNNING",
                   let idMarker = content.range(of: "Tool is running as a background task with task id:") {
                    let afterId = content[idMarker.upperBound...]
                    let lineEnd = afterId.firstIndex(of: "\n") ?? afterId.endIndex
                    let taskId = String(afterId[..<lineEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !taskId.isEmpty else { continue }

                    var taskDesc = ""
                    if let descMarker = content.range(of: "Task Description:") {
                        let afterDesc = content[descMarker.upperBound...]
                        let descEnd = afterDesc.firstIndex(of: "\n") ?? afterDesc.endIndex
                        taskDesc = String(afterDesc[..<descEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }

                    let toolName = matchedTool?["name"] as? String ?? ""
                    let args = matchedTool?["args"] as? [String: Any] ?? [:]
                    let isDaemon = boolToolArg(args, "IsDaemon")
                    let startedAt = parseStepDate(step["created_at"] as? String)

                    let isSchedule = (toolName == "schedule") || taskDesc.hasPrefix("Timer:") || taskDesc.hasPrefix("Cron:")
                    let icon = isSchedule ? "timer" : "terminal.fill"

                    let summary: String = {
                        if isSchedule {
                            if let dur = intToolArg(args, "DurationSeconds"), dur > 0 {
                                let durStr = dur >= 60 ? "\((dur + 30) / 60)m" : "\(dur)s"
                                return "Waiting on timer (\(durStr))..."
                            }
                            if !taskDesc.isEmpty {
                                return String(taskDesc.prefix(64))
                            }
                            return "Scheduled timer..."
                        }
                        let toolSummary = cleanToolArg(args, "toolSummary")
                        if !toolSummary.isEmpty {
                            return isDaemon ? "Daemon: \(toolSummary)" : toolSummary
                        }
                        if !taskDesc.isEmpty {
                            let short = String(taskDesc.prefix(64))
                            return isDaemon ? "Daemon: \(short)" : short
                        }
                        return isDaemon ? "Background daemon" : "Running background command..."
                    }()

                    let maxExpectedAge: TimeInterval = {
                        if isDaemon { return 24 * 3600 }
                        if isSchedule, let dur = intToolArg(args, "DurationSeconds"), dur > 0 {
                            return max(Double(dur) + 900, 3600)
                        }
                        if let nto = intToolArg(args, "NotificationTimeoutSeconds"), nto > 0 {
                            return max(Double(nto) * 3.0, Double(nto) + 3600)
                        }
                        return 6 * 3600
                    }()

                    launchedTasks.append(RawLaunchedTask(
                        taskId: taskId,
                        summary: summary,
                        icon: icon,
                        isDaemon: isDaemon,
                        startedAt: startedAt,
                        maxExpectedAge: maxExpectedAge
                    ))
                }
            }
        }

        result.allBackgroundTaskIdsCount = launchedTasks.count

        if let lastPlannerIdx = parsedSteps.lastIndex(where: { ($0["type"] as? String) == "PLANNER_RESPONSE" }) {
            let plannerStep = parsedSteps[lastPlannerIdx]
            let toolCalls = plannerStep["tool_calls"] as? [[String: Any]] ?? []

            var completedAfterPlanner = 0
            var userInputArrivedAfter = false
            if lastPlannerIdx + 1 < parsedSteps.count {
                for step in parsedSteps[(lastPlannerIdx + 1)...] {
                    let stepType = step["type"] as? String ?? ""
                    if stepType == "GENERIC" {
                        completedAfterPlanner += 1
                    } else if stepType == "USER_INPUT" {
                        userInputArrivedAfter = true
                    }
                }
            }

            if userInputArrivedAfter {
                result.actionText = "Analyzing request..."
                result.actionIcon = "sparkles"
            } else if !toolCalls.isEmpty && completedAfterPlanner < toolCalls.count {
                let remainingTools = Array(toolCalls[completedAfterPlanner...])
                if let askTool = remainingTools.first(where: { ($0["name"] as? String) == "ask_question" }) {
                    result.phase = .waitingForUser
                    result.actionText = "Waiting for your reply"
                    result.actionIcon = "bubble.left.and.exclamationmark.bubble.right.fill"
                    let fullPath = path.replacingOccurrences(of: "/transcript.jsonl", with: "/transcript_full.jsonl")
                    let truncatedFields = plannerStep["truncated_fields"] as? [String] ?? []
                    let entries = parseAskQuestionEntries(
                        from: askTool,
                        fullTranscriptPath: fullPath,
                        stepIndex: plannerStep["step_index"] as? Int,
                        toolCallsTruncated: truncatedFields.contains("tool_calls")
                    )
                    if let qText = entries.first?["question"] as? String, !qText.isEmpty {
                        result.pendingQuestionText = String(qText.prefix(240))
                    }
                    if let opts = entries.first?["options"] as? [String], !opts.isEmpty {
                        result.pendingQuestionOptions = opts
                    }
                } else {
                    let currentTool = toolCalls[completedAfterPlanner]
                    let formatted = formatToolCall(currentTool)
                    result.actionText = formatted.text
                    result.actionIcon = formatted.icon
                }
            } else {
                result.actionText = "Composing response..."
                result.actionIcon = "sparkles"
            }
        }

        if transcriptTailCache.count > 256 {
            transcriptTailCache.removeAll(keepingCapacity: true)
        }
        transcriptTailCache[path] = CachedTranscriptTail(
            size: sizeVal,
            mtimeSec: mSec,
            mtimeNsec: mNsec,
            base: result,
            launchedTasks: launchedTasks,
            finishedTaskIds: finishedTaskIds
        )

        return materializeTranscriptInspection(
            base: result,
            launchedTasks: launchedTasks,
            finishedTaskIds: finishedTaskIds,
            now: now,
            fallbackDate: fallbackDate
        )
    }

    private func formatToolCall(_ tool: [String: Any]) -> (text: String, icon: String) {
        let name = tool["name"] as? String ?? ""
        let args = tool["args"] as? [String: Any] ?? [:]

        func cleanArg(_ key: String) -> String {
            guard let raw = args[key] else { return "" }
            let str = String(describing: raw)
            return str.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n\t"))
        }

        switch name {
        case "run_command":
            let summary = cleanArg("toolSummary")
            if !summary.isEmpty {
                return (summary, "terminal.fill")
            }
            let cmd = cleanArg("CommandLine")
            return (cmd.isEmpty ? "Running command..." : cmd, "terminal.fill")

        case "read_file", "view_file":
            let path = cleanArg("Path")
            let base = (path as NSString).lastPathComponent
            return (base.isEmpty ? "Reading file..." : "Reading \(base)", "doc.text.magnifyingglass")

        case "edit_file":
            let path = cleanArg("Path")
            let base = (path as NSString).lastPathComponent
            return (base.isEmpty ? "Editing code..." : "Editing \(base)", "pencil.line")

        case "write_file":
            let path = cleanArg("Path")
            let base = (path as NSString).lastPathComponent
            return (base.isEmpty ? "Creating file..." : "Creating \(base)", "doc.badge.plus")

        case "search_web":
            let query = cleanArg("query")
            return (query.isEmpty ? "Web search..." : "Search: \(query)", "globe")

        case "call_mcp_tool":
            let server = cleanArg("ServerName")
            let mcpTool = cleanArg("ToolName")
            if !server.isEmpty && !mcpTool.isEmpty {
                return ("\(server): \(mcpTool)", "puzzlepiece.extension.fill")
            }
            return ("MCP tool...", "puzzlepiece.extension.fill")

        case "invoke_subagent":
            let role = cleanArg("Role")
            return (role.isEmpty ? "Subagent..." : role, "person.2.wave.2.fill")

        case "manage_task":
            return ("Background task...", "checklist")

        case "schedule":
            return ("Timer...", "clock.fill")

        default:
            if name.hasPrefix("browser_") {
                return ("Browser...", "safari.fill")
            }
            return (name.isEmpty ? "Running step..." : name, "gearshape.2.fill")
        }
    }

    private func extractUserRequestTitle(from text: String) -> String? {
        guard let startRange = text.range(of: "<USER_REQUEST>") else { return nil }
        let afterStart = text[startRange.upperBound...]
        let body: Substring
        if let endRange = afterStart.range(of: "</USER_REQUEST>") {
            body = afterStart[..<endRange.lowerBound]
        } else {
            body = afterStart.prefix(120)
        }
        let cleaned = body
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > 42 {
            return String(cleaned.prefix(42)) + "…"
        }
        return cleaned
    }

    // MARK: - Helpers

    private func parseWorkspaceInfo(_ rawJson: String, projectId: String = "") -> (projectName: String, workspacePath: String?) {
        var parsedPath: String? = nil
        var parsedName: String? = nil
        if !rawJson.isEmpty,
           let data = rawJson.data(using: .utf8),
           let uris = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = uris.first {
            let path: String
            if let url = URL(string: first), url.isFileURL {
                path = url.path
            } else {
                path = first.replacingOccurrences(of: "file://", with: "")
            }
            parsedPath = path
            let name = (path as NSString).lastPathComponent
            parsedName = name.isEmpty ? "Workspace" : name
        }

        if !projectId.isEmpty,
           projectId != "outside-of-project",
           let configured = configuredProject(for: projectId) {
            let resolvedName = configured.name.isEmpty ? (parsedName ?? "Global") : configured.name
            let resolvedPath = parsedPath ?? configured.workspacePath
            return (resolvedName, resolvedPath)
        }

        if let parsedName {
            return (parsedName, parsedPath)
        }
        return ("Global", nil)
    }

    private static let sqliteFracFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let sqlitePlainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private var sqliteDateCache: [String: Date] = [:]

    private func parseSQLiteDate(_ raw: String) -> Date? {
        let str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return nil }
        if let cached = sqliteDateCache[str] {
            return cached
        }

        let isoCandidate = str.replacingOccurrences(of: " ", with: "T")

        var parsed: Date? = Self.sqliteFracFormatter.date(from: isoCandidate)
        if parsed == nil, let dotIdx = isoCandidate.firstIndex(of: ".") {
            let afterDot = isoCandidate[isoCandidate.index(after: dotIdx)...]
            if let tzIdx = afterDot.firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
                let frac = afterDot[..<tzIdx]
                let tz = afterDot[tzIdx...]
                let milli = String(frac.prefix(3))
                let normalized = String(isoCandidate[..<dotIdx]) + "." + milli + String(tz)
                parsed = Self.sqliteFracFormatter.date(from: normalized)
            }
        }
        if parsed == nil {
            parsed = Self.sqlitePlainFormatter.date(from: isoCandidate)
        }
        if let parsed {
            if sqliteDateCache.count > 2500 {
                sqliteDateCache.removeAll(keepingCapacity: true)
            }
            sqliteDateCache[str] = parsed
        }
        return parsed
    }
}

// MARK: - Antigravity Local Language Server RPC Client

private final class LocalhostInsecureTLSDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           (host == "127.0.0.1" || host == "localhost"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

actor AntigravityLanguageServerClient {
    static let shared = AntigravityLanguageServerClient()

    private struct Endpoint {
        let pid: Int32
        let baseURL: String
        let csrfToken: String
    }

    private var cachedEndpoint: Endpoint?
    private let tlsDelegate = LocalhostInsecureTLSDelegate()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 5.0
        return URLSession(configuration: cfg, delegate: tlsDelegate, delegateQueue: nil)
    }()

    func markConversationsAsRead(cascadeIds: [String]) async -> Bool {
        let cleanIds = cascadeIds.filter { !$0.isEmpty }
        guard !cleanIds.isEmpty else { return false }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let nowISO = iso.string(from: Date())
        let annotations: [String: Any] = [
            "markedAsUnread": false,
            "lastUserViewTime": nowISO
        ]
        return await updateConversationAnnotations(cascadeIds: cleanIds, annotations: annotations)
    }

    func setConversationArchived(cascadeIds: [String], archived: Bool) async -> Bool {
        let cleanIds = cascadeIds.filter { !$0.isEmpty }
        guard !cleanIds.isEmpty else { return false }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let nowISO = iso.string(from: Date())
        let annotations: [String: Any] = [
            "archived": archived,
            "archivalStatusTimestamp": nowISO
        ]
        return await updateConversationAnnotations(cascadeIds: cleanIds, annotations: annotations)
    }

    func setConversationPinned(cascadeIds: [String], pinned: Bool) async -> Bool {
        let cleanIds = cascadeIds.filter { !$0.isEmpty }
        guard !cleanIds.isEmpty else { return false }

        let annotations: [String: Any] = [
            "pinned": pinned
        ]
        return await updateConversationAnnotations(cascadeIds: cleanIds, annotations: annotations)
    }

    func deleteConversation(cascadeId: String) async -> Bool {
        let cleanId = cascadeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }

        if let endpoint = cachedEndpoint {
            if await postDeleteCascadeTrajectory(endpoint: endpoint, cascadeId: cleanId) {
                return true
            }
            cachedEndpoint = nil
        }

        let candidates = await discoverCandidateEndpoints()
        for candidate in candidates {
            if await postDeleteCascadeTrajectory(endpoint: candidate, cascadeId: cleanId) {
                cachedEndpoint = candidate
                return true
            }
        }
        return false
    }

    func retryConversation(cascadeId: String) async -> Bool {
        let cleanId = cascadeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }

        if let endpoint = cachedEndpoint {
            if await postRetryCascadeMessage(endpoint: endpoint, cascadeId: cleanId) {
                return true
            }
            cachedEndpoint = nil
        }

        let candidates = await discoverCandidateEndpoints()
        for candidate in candidates {
            if await postRetryCascadeMessage(endpoint: candidate, cascadeId: cleanId) {
                cachedEndpoint = candidate
                return true
            }
        }
        return false
    }

    private func postRetryCascadeMessage(endpoint: Endpoint, cascadeId: String) async -> Bool {
        guard let url = URL(string: "\(endpoint.baseURL)/exa.language_server_pb.LanguageServerService/SendUserCascadeMessage") else {
            return false
        }

        let payload: [String: Any] = [
            "cascadeId": cascadeId,
            "items": []
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return false
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")

        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return true
            }
        } catch {
            return false
        }
        return false
    }

    private func postDeleteCascadeTrajectory(endpoint: Endpoint, cascadeId: String) async -> Bool {
        guard let url = URL(string: "\(endpoint.baseURL)/exa.language_server_pb.LanguageServerService/DeleteCascadeTrajectory") else {
            return false
        }

        let payload: [String: Any] = ["cascadeId": cascadeId]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return false
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")

        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return true
            }
        } catch {
            return false
        }
        return false
    }

    private func updateConversationAnnotations(cascadeIds: [String], annotations: [String: Any]) async -> Bool {
        if let endpoint = cachedEndpoint {
            if await postUpdateConversationAnnotations(endpoint: endpoint, cascadeIds: cascadeIds, annotations: annotations) {
                return true
            }
            // Cached endpoint may be stale after Antigravity restart; re-discover once
            cachedEndpoint = nil
        }

        let candidates = await discoverCandidateEndpoints()
        for candidate in candidates {
            if await postUpdateConversationAnnotations(endpoint: candidate, cascadeIds: cascadeIds, annotations: annotations) {
                cachedEndpoint = candidate
                return true
            }
        }
        return false
    }

    func fetchUserStatus() async -> [String: Any]? {
        if let endpoint = cachedEndpoint {
            if let res = await postGetUserStatus(endpoint: endpoint) {
                return res
            }
            cachedEndpoint = nil
        }

        let candidates = await discoverCandidateEndpoints()
        for candidate in candidates {
            if let res = await postGetUserStatus(endpoint: candidate) {
                cachedEndpoint = candidate
                return res
            }
        }
        return nil
    }

    func fetchUserQuotaSummary() async -> [String: Any]? {
        if let endpoint = cachedEndpoint {
            if let res = await postRetrieveUserQuotaSummary(endpoint: endpoint) {
                return res
            }
        }

        let candidates = await discoverCandidateEndpoints()
        for candidate in candidates {
            if let res = await postRetrieveUserQuotaSummary(endpoint: candidate) {
                cachedEndpoint = candidate
                return res
            }
        }
        return nil
    }

    private func postGetUserStatus(endpoint: Endpoint) async -> [String: Any]? {
        return await postEmptyJSON(
            endpoint: endpoint,
            method: "GetUserStatus"
        )
    }

    private func postRetrieveUserQuotaSummary(endpoint: Endpoint) async -> [String: Any]? {
        return await postEmptyJSON(
            endpoint: endpoint,
            method: "RetrieveUserQuotaSummary"
        )
    }

    private func postEmptyJSON(endpoint: Endpoint, method: String) async -> [String: Any]? {
        guard let url = URL(string: "\(endpoint.baseURL)/exa.language_server_pb.LanguageServerService/\(method)") else {
            return nil
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")

        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
        } catch {
            return nil
        }
        return nil
    }

    private func postUpdateConversationAnnotations(endpoint: Endpoint, cascadeIds: [String], annotations: [String: Any]) async -> Bool {
        guard let url = URL(string: "\(endpoint.baseURL)/exa.language_server_pb.LanguageServerService/UpdateConversationAnnotations") else {
            return false
        }

        let payload: [String: Any] = [
            "cascadeIds": cascadeIds,
            "annotations": annotations,
            "mergeAnnotations": true
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return false
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")

        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return true
            }
        } catch {
            return false
        }
        return false
    }

    private func discoverCandidateEndpoints() async -> [Endpoint] {
        guard let serverProc = findLanguageServerProcess() else { return [] }

        var baseURLs: [String] = []
        var seen = Set<String>()

        // Fast path: read origin directly from Antigravity renderer DevTools page URL
        for origin in await discoverOriginsFromDevTools() {
            if !seen.contains(origin) {
                seen.insert(origin)
                baseURLs.append(origin)
            }
        }

        // Fallback path: inspect listening localhost ports of language_server_real via lsof
        for port in findListeningPorts(pid: serverProc.pid) {
            let httpsOrigin = "https://127.0.0.1:\(port)"
            if !seen.contains(httpsOrigin) {
                seen.insert(httpsOrigin)
                baseURLs.append(httpsOrigin)
            }
        }

        return baseURLs.map { Endpoint(pid: serverProc.pid, baseURL: $0, csrfToken: serverProc.csrfToken) }
    }

    private func findLanguageServerProcess() -> (pid: Int32, csrfToken: String)? {
        let out = runProcess("/bin/ps", args: ["-axo", "pid=,command="])
        for rawLine in out.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("language_server_real"),
                  !line.contains("multicall"),
                  let tokenRange = line.range(of: "--csrf_token ") else {
                continue
            }
            guard let firstSpace = line.firstIndex(of: " "),
                  let pid = Int32(line[..<firstSpace].trimmingCharacters(in: .whitespaces)) else {
                continue
            }
            let afterToken = line[tokenRange.upperBound...]
            let token = afterToken.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            guard !token.isEmpty else { continue }
            return (pid, token)
        }
        return nil
    }

    private func discoverOriginsFromDevTools() async -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let portFiles = [
            "\(home)/Library/Application Support/Antigravity/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity 2/DevToolsActivePort",
            "\(home)/Library/Application Support/Antigravity-2/DevToolsActivePort"
        ]

        var origins: [String] = []
        for file in portFiles {
            guard let text = try? String(contentsOfFile: file, encoding: .utf8),
                  let firstLine = text.components(separatedBy: .newlines).first,
                  let cdpPort = Int(firstLine.trimmingCharacters(in: .whitespaces)),
                  cdpPort > 0,
                  let listURL = URL(string: "http://127.0.0.1:\(cdpPort)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let pages = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            for page in pages {
                guard (page["type"] as? String) == "page",
                      let urlStr = page["url"] as? String,
                      let comps = URLComponents(string: urlStr),
                      let scheme = comps.scheme,
                      (scheme == "https" || scheme == "http"),
                      let host = comps.host,
                      (host == "127.0.0.1" || host == "localhost"),
                      let port = comps.port else {
                    continue
                }
                let origin = "\(scheme)://\(host):\(port)"
                if !origins.contains(origin) {
                    origins.append(origin)
                }
            }
        }
        return origins
    }

    private func findListeningPorts(pid: Int32) -> [Int] {
        let out = runProcess("/usr/sbin/lsof", args: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid)])
        var ports: [Int] = []
        for line in out.split(separator: "\n") {
            guard let range = line.range(of: "127.0.0.1:") else { continue }
            let after = line[range.upperBound...]
            let digits = after.prefix { $0.isNumber }
            if let port = Int(digits), port > 0, !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    private func runProcess(_ path: String, args: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}
