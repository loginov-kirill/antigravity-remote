import Foundation
import AppKit
import Darwin

/// Unified monitor & session store for all local Claude Code sessions on macOS:
/// 1. Live warm sessions spawned or resumed by `ClaudeCodeRuntime` (from iPhone, Watch, Mac HUD, Voice, or Web)
/// 2. CLI & Agent SDK transcripts in `~/.claude/projects/<slug>/<sessionUuid>.jsonl`
/// 3. Claude Desktop Code tab records in `~/Library/Application Support/Claude/claude-code-sessions/*/*/local_*.json`
///    + live process markers in `~/.claude/sessions/*.json`
///
/// Every Claude Code chat uses canonical bridge ID `cc:<cliSessionId>` (or `cc:<local_id>` before first CLI turn)
/// so it merges collision-free alongside Antigravity UUIDs across `/api/status`, projects, pins, color tags, and LWW Done states.
@MainActor
final class ClaudeCodeMonitor: ObservableObject {
    static let shared = ClaudeCodeMonitor()
    static let chatIdPrefix = "cc:"

    static func isClaudeChatId(_ id: String) -> Bool {
        id.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(chatIdPrefix)
    }

    static func makeChatId(_ rawId: String) -> String {
        let clean = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.hasPrefix(chatIdPrefix) ? clean : "\(chatIdPrefix)\(clean)"
    }

    static func rawSessionId(_ id: String) -> String {
        let clean = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix(chatIdPrefix) {
            return String(clean.dropFirst(chatIdPrefix.count))
        }
        return clean
    }

    @Published private(set) var items: [ChatActivity] = []
    @Published private(set) var runningCount: Int = 0
    @Published private(set) var waitingCount: Int = 0
    @Published private(set) var completedCount: Int = 0
    @Published private(set) var isAvailable: Bool = false

    var activeCount: Int { runningCount + waitingCount }

    private static let claudeBundleId = "com.anthropic.claudefordesktop"
    private static let dismissedDefaultsKey = "claudeCodeDismissedEdgesV1"
    private static let pinnedDefaultsKey = "claudeCodePinnedIdsV1"
    private static let archivedDefaultsKey = "claudeCodeArchivedIdsV1"
    private static let unarchivedOverridesKey = "claudeCodeUnarchivedIdsV1"
    private static let deletedDefaultsKey = "claudeCodeDeletedIdsV1"

    private static let waitingMaxAge: TimeInterval = 48 * 3600
    private static let completedMaxAge: TimeInterval = 24 * 3600
    private static let staleTurnAge: TimeInterval = 30 * 60
    /// How long a transcript-inferred open turn stays `running` without a new record. Long enough to
    /// cover a slow build or a long web fetch, short enough that a killed turn stops posing as live.
    private static let transcriptTurnStaleAge: TimeInterval = 10 * 60

    private var pollTimer: Timer?
    private let ioQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.ClaudeCodeMonitor", qos: .utility)
    private var isScanning = false
    private var pendingImmediateRescan = false

    private var dismissedEdges: [String: Double] = [:]
    private var locallySeenAt: [String: Date] = [:]
    private(set) var pinnedIds: Set<String> = []
    private var archivedIds: Set<String> = []
    private var unarchivedOverrideIds: Set<String> = []
    private var deletedIds: Set<String> = []
    private var lastStatusCycleIdByPhase: [String: String] = [:]

    /// Latest merged catalog of all discovered Claude sessions (active + idle + archived), keyed by canonical `cc:<id>`.
    private var indexedByChatId: [String: MergedClaudeRecord] = [:]
    /// Maps `local_<uuid>` -> canonical `cc:<cliSessionId>` when linked.
    private var desktopLocalToChatId: [String: String] = [:]

    private nonisolated let reader = ClaudeCodeSessionReader()

    struct MergedClaudeRecord {
        let chatId: String
        let rawSessionId: String
        var desktopLocalId: String?
        var transcriptPath: String?
        var title: String
        var cwd: String
        var isAutomation: Bool
        var isDesktopArchived: Bool
        var stepCount: Int
        var startedAt: Date
        var lastModifiedAt: Date
        var lastFocusedAtMs: Double
        var lastTurnEdgeAtMs: Double
        var turnOpenAtMs: Double?
        /// Set when the transcript itself still shows an open turn: records kept arriving after the
        /// last assistant reply. It is the only running signal a session the HUD never spawned has.
        var transcriptTurnOpenAtMs: Double?
        var transcriptActionHint: String?
        var interruptedAwaitingPerson: Bool
        var summaryCategory: String?
        var summaryText: String?
        var actionNeededText: String?
        var liveProcessStatus: String?
        var producedVisibleOutput: Bool
    }

    private init() {
        let defaults = UserDefaults.standard
        if let saved = defaults.dictionary(forKey: Self.dismissedDefaultsKey) as? [String: Double] {
            dismissedEdges = saved
        }
        if let arr = defaults.stringArray(forKey: Self.pinnedDefaultsKey) {
            pinnedIds = Set(arr)
        }
        if let arr = defaults.stringArray(forKey: Self.archivedDefaultsKey) {
            archivedIds = Set(arr)
        }
        if let arr = defaults.stringArray(forKey: Self.unarchivedOverridesKey) {
            unarchivedOverrideIds = Set(arr)
        }
        if let arr = defaults.stringArray(forKey: Self.deletedDefaultsKey) {
            deletedIds = Set(arr)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard pollTimer == nil else { return }
        importLegacyPodArchivedSessionsOnce()
        scan()
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
        timer.tolerance = 0.4
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        ClaudeAutomationScheduler.shared.start()

        // Warm model & command catalog quietly in background
        Task {
            _ = await ClaudeCodeRuntime.shared.fetchCatalog(forceRefresh: false)
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        ClaudeAutomationScheduler.shared.stop()
    }

    private func importLegacyPodArchivedSessionsOnce() {
        let migratedKey = "claudeCodeMigratedPodArchiveV1"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migratedKey) else { return }
        defaults.set(true, forKey: migratedKey)
        let stateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pod/state.json")
        guard let data = try? Data(contentsOf: stateURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = root["sessions"] as? [[String: Any]] else { return }
        var changed = false
        for s in sessions where (s["archived"] as? Bool) == true {
            if let ccId = s["claudeSessionId"] as? String, !ccId.isEmpty {
                let cid = Self.makeChatId(ccId)
                if !archivedIds.contains(cid) {
                    archivedIds.insert(cid)
                    changed = true
                }
            }
        }
        if changed {
            defaults.set(Array(archivedIds), forKey: Self.archivedDefaultsKey)
        }
    }

    func triggerImmediateRefresh() {
        if isScanning {
            pendingImmediateRescan = true
            return
        }
        scan()
    }

    // MARK: - Scanning & Unified Indexing

    private func scan() {
        guard !isScanning else {
            pendingImmediateRescan = true
            return
        }
        isScanning = true
        let reader = self.reader
        ioQueue.async { [weak self] in
            let snapshot = reader.readSnapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanning = false
                self.apply(snapshot)
                if self.pendingImmediateRescan {
                    self.pendingImmediateRescan = false
                    self.scan()
                }
            }
        }
    }

    private func isRecordArchived(_ rec: MergedClaudeRecord) -> Bool {
        if archivedIds.contains(rec.chatId) { return true }
        if rec.isDesktopArchived && !unarchivedOverrideIds.contains(rec.chatId) { return true }
        return false
    }

    private func apply(_ snapshot: ClaudeCodeSessionReader.Snapshot) {
        let cliExists = ClaudeCodeRuntime.findClaudeExecutable() != nil
        isAvailable = cliExists || snapshot.rootExists || snapshot.transcriptsRootExists

        let liveRuntimeMap = ClaudeCodeRuntime.shared.liveSnapshots()
        var mergedMap: [String: MergedClaudeRecord] = [:]
        var localMap: [String: String] = [:]

        // 1. Seed from `~/.claude/projects/<slug>/*.jsonl` transcripts
        for tr in snapshot.transcripts {
            let cid = Self.makeChatId(tr.sessionId)
            mergedMap[cid] = MergedClaudeRecord(
                chatId: cid,
                rawSessionId: tr.sessionId,
                desktopLocalId: nil,
                transcriptPath: tr.path,
                title: tr.title,
                cwd: tr.cwd,
                // Sessions this HUD spawned (phone, Walk & Talk, handoffs) are the person's even though
                // they also come in through the SDK; only unknown SDK spawners count as agent-launched.
                isAutomation: tr.isAutomation || (tr.isAgentLaunched && liveRuntimeMap[tr.sessionId] == nil),
                isDesktopArchived: false,
                stepCount: tr.stepCount,
                startedAt: tr.startedAt,
                lastModifiedAt: tr.lastModifiedAt,
                lastFocusedAtMs: 0,
                lastTurnEdgeAtMs: tr.lastModifiedAt.timeIntervalSince1970 * 1000.0,
                turnOpenAtMs: nil,
                transcriptTurnOpenAtMs: tr.turnOpenedAt.map { $0.timeIntervalSince1970 * 1000.0 },
                transcriptActionHint: tr.currentActionHint,
                interruptedAwaitingPerson: false,
                summaryCategory: nil,
                summaryText: tr.summaryText,
                actionNeededText: tr.actionNeededText,
                liveProcessStatus: nil,
                producedVisibleOutput: tr.producedVisibleOutput
            )
        }

        // 2. Overlay Claude Desktop `local_*.json` metadata (linking via `cliSessionId` when available)
        for rec in snapshot.records {
            let rawTarget = (rec.cliSessionId?.isEmpty == false) ? rec.cliSessionId! : rec.sessionId
            let cid = Self.makeChatId(rawTarget)
            localMap[rec.sessionId] = cid
            let liveProc = snapshot.liveByHostId[rec.sessionId]

            let desktopDetail = (rec.summaryDetail ?? rec.wrapUpDescription ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let desktopAction = (rec.summaryNeedsAction ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let desktopModDate = Date(timeIntervalSince1970: max(rec.lastActivityAt, rec.lastTurnEdgeAt) / 1000.0)

            if var existing = mergedMap[cid] {
                existing.desktopLocalId = rec.sessionId
                if !rec.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    existing.title = rec.title.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if existing.cwd.isEmpty && !rec.cwd.isEmpty {
                    existing.cwd = rec.cwd
                }
                if rec.isScheduledAutomation {
                    existing.isAutomation = true
                }
                existing.isDesktopArchived = rec.isArchived
                existing.stepCount = max(existing.stepCount, rec.completedTurns)
                if desktopModDate > existing.lastModifiedAt {
                    existing.lastModifiedAt = desktopModDate
                }
                existing.lastFocusedAtMs = rec.lastFocusedAt
                existing.lastTurnEdgeAtMs = max(existing.lastTurnEdgeAtMs, rec.lastTurnEdgeAt)
                existing.turnOpenAtMs = rec.turnOpenAt
                existing.interruptedAwaitingPerson = rec.interruptedAwaitingPerson
                existing.summaryCategory = rec.summaryCategory
                if !desktopDetail.isEmpty {
                    existing.summaryText = desktopDetail
                    existing.producedVisibleOutput = true
                }
                if !desktopAction.isEmpty {
                    existing.actionNeededText = desktopAction
                }
                existing.liveProcessStatus = liveProc?.status
                mergedMap[cid] = existing
            } else {
                // Skip empty unstarted scratch placeholders with 0 turns and no live process
                if rec.cwd.contains("/Claude/scratch-workspaces/") && rec.completedTurns == 0 && rec.turnOpenAt == nil && liveProc == nil {
                    continue
                }
                mergedMap[cid] = MergedClaudeRecord(
                    chatId: cid,
                    rawSessionId: rawTarget,
                    desktopLocalId: rec.sessionId,
                    transcriptPath: nil,
                    title: rec.title.isEmpty ? (liveProc?.name.isEmpty == false ? liveProc!.name : "Claude Code session") : rec.title,
                    cwd: rec.cwd,
                    isAutomation: rec.isScheduledAutomation,
                    isDesktopArchived: rec.isArchived,
                    stepCount: rec.completedTurns,
                    startedAt: desktopModDate,
                    lastModifiedAt: desktopModDate,
                    lastFocusedAtMs: rec.lastFocusedAt,
                    lastTurnEdgeAtMs: rec.lastTurnEdgeAt,
                    turnOpenAtMs: rec.turnOpenAt,
                    transcriptTurnOpenAtMs: nil,
                    transcriptActionHint: nil,
                    interruptedAwaitingPerson: rec.interruptedAwaitingPerson,
                    summaryCategory: rec.summaryCategory,
                    summaryText: desktopDetail.isEmpty ? nil : desktopDetail,
                    actionNeededText: desktopAction.isEmpty ? nil : desktopAction,
                    liveProcessStatus: liveProc?.status,
                    producedVisibleOutput: true
                )
            }
        }

        // 3. Overlay live `ClaudeCodeRuntime` warm sessions (e.g. brand-new sessions before first JSONL flush)
        for (rawId, liveSnap) in liveRuntimeMap {
            let cid = Self.makeChatId(rawId)
            if var existing = mergedMap[cid] {
                if liveSnap.lastActivityAt > existing.lastModifiedAt {
                    existing.lastModifiedAt = liveSnap.lastActivityAt
                }
                if existing.cwd.isEmpty { existing.cwd = liveSnap.cwd }
                if existing.title == "Claude Code session" && !liveSnap.titleHint.isEmpty {
                    existing.title = liveSnap.titleHint
                }
                if let finished = liveSnap.finishedTurnAt {
                    existing.lastTurnEdgeAtMs = max(existing.lastTurnEdgeAtMs, finished.timeIntervalSince1970 * 1000.0)
                }
                mergedMap[cid] = existing
            } else {
                mergedMap[cid] = MergedClaudeRecord(
                    chatId: cid,
                    rawSessionId: rawId,
                    desktopLocalId: nil,
                    transcriptPath: nil,
                    title: liveSnap.titleHint,
                    cwd: liveSnap.cwd,
                    isAutomation: liveSnap.cwd.contains("claude-sidecars"),
                    isDesktopArchived: false,
                    stepCount: 1,
                    startedAt: liveSnap.startedAt,
                    lastModifiedAt: liveSnap.lastActivityAt,
                    lastFocusedAtMs: 0,
                    lastTurnEdgeAtMs: (liveSnap.finishedTurnAt ?? liveSnap.lastActivityAt).timeIntervalSince1970 * 1000.0,
                    turnOpenAtMs: liveSnap.isRunningTurn ? liveSnap.startedAt.timeIntervalSince1970 * 1000.0 : nil,
                    transcriptTurnOpenAtMs: nil,
                    transcriptActionHint: nil,
                    interruptedAwaitingPerson: liveSnap.isWaitingForUser,
                    summaryCategory: nil,
                    summaryText: nil,
                    actionNeededText: liveSnap.pendingSummaryText,
                    liveProcessStatus: liveSnap.isRunningTurn ? "busy" : "idle",
                    producedVisibleOutput: true
                )
            }
        }

        self.indexedByChatId = mergedMap
        self.desktopLocalToChatId = localMap
        self.cachedIdleChatsAll = nil

        let now = Date()
        let holdSeconds = HUDSettings.shared.completionHoldSeconds
        var builtActive: [ChatActivity] = []

        for rec in mergedMap.values {
            if deletedIds.contains(rec.chatId) || isRecordArchived(rec) { continue }
            let liveRuntime = liveRuntimeMap[rec.rawSessionId]
            guard let phase = resolvePhase(rec, liveRuntime: liveRuntime, now: now, holdSeconds: holdSeconds) else {
                continue
            }
            let dismissedKey = rec.desktopLocalId ?? rec.chatId
            if let dismissedEdge = dismissedEdges[rec.chatId] ?? dismissedEdges[dismissedKey],
               dismissedEdge >= rec.lastTurnEdgeAtMs,
               !phase.isActiveRunning {
                continue
            }
            builtActive.append(makeActivity(rec, liveRuntime: liveRuntime, phase: phase, isIdle: false))
        }

        locallySeenAt = locallySeenAt.filter { now.timeIntervalSince($0.value) < Self.completedMaxAge }

        builtActive.sort { lhs, rhs in
            let l = Self.rank(lhs.phase), r = Self.rank(rhs.phase)
            if l != r { return l < r }
            if lhs.lastModifiedAt != rhs.lastModifiedAt { return lhs.lastModifiedAt > rhs.lastModifiedAt }
            return lhs.id < rhs.id
        }

        let didChangeItems = (builtActive != items)
        if didChangeItems { items = builtActive }

        let running = builtActive.filter { $0.phase == .running || $0.phase == .backgroundTask }.count
        let waiting = builtActive.filter { $0.phase == .waitingForUser }.count
        let completed = builtActive.filter { $0.phase.isCompleted }.count
        if running != runningCount { runningCount = running }
        if waiting != waitingCount { waitingCount = waiting }
        if completed != completedCount { completedCount = completed }

        if didChangeItems {
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    private static func rank(_ phase: ChatPhase) -> Int {
        switch phase {
        case .waitingForUser: return 0
        case .completed:      return 1
        case .running:        return 2
        case .backgroundTask: return 3
        }
    }

    private func resolvePhase(
        _ rec: MergedClaudeRecord,
        liveRuntime: ClaudeCodeRuntime.LiveSessionSnapshot?,
        now: Date,
        holdSeconds: Int
    ) -> ChatPhase? {
        if let liveRuntime {
            if liveRuntime.isWaitingForUser {
                return .waitingForUser
            }
            if liveRuntime.isRunningTurn {
                return .running
            }
            if let err = liveRuntime.errorText, !err.isEmpty {
                let edge = liveRuntime.finishedTurnAt ?? liveRuntime.lastActivityAt
                let seenLocally = (locallySeenAt[rec.chatId].map { $0 >= edge }) ?? false
                if !seenLocally && now.timeIntervalSince(edge) < Self.completedMaxAge {
                    return .completed(finishedAt: edge)
                }
            }
            if let finished = liveRuntime.finishedTurnAt {
                let seenLocally = (locallySeenAt[rec.chatId].map { $0 >= finished }) ?? false
                let age = now.timeIntervalSince(finished)
                if !seenLocally && age <= Self.completedMaxAge && (holdSeconds <= 0 || age <= Double(holdSeconds)) {
                    return .completed(finishedAt: finished)
                }
            }
        }

        // Reattach reconciliation: a session closed out after a HUD restart still owes its
        // completion, and nothing else in this function can see a transcript-only finish.
        if let reconciled = reconciledCompletionEdge(for: rec.chatId) {
            let seenLocally = (locallySeenAt[rec.chatId].map { $0 >= reconciled }) ?? false
            if !seenLocally && now.timeIntervalSince(reconciled) <= Self.completedMaxAge {
                return .completed(finishedAt: reconciled)
            }
        }

        let liveStatus = (rec.liveProcessStatus ?? "").lowercased()
        let lastActivity = rec.lastModifiedAt
        let edge = Date(timeIntervalSince1970: rec.lastTurnEdgeAtMs / 1000.0)
        let focusedAfterEdge = rec.lastTurnEdgeAtMs > 0 && rec.lastFocusedAtMs >= rec.lastTurnEdgeAtMs
        let seenLocally = (locallySeenAt[rec.chatId].map { $0 >= edge }) ?? false
        let supersededByNewerTurn = rec.lastTurnEdgeAtMs > 0 && lastActivity > edge.addingTimeInterval(5.0)

        if Self.isWaitingStatus(liveStatus) {
            return .waitingForUser
        }
        if AGYDerive.interruptWaitingApplies(
            interrupted: rec.interruptedAwaitingPerson,
            focusedAfterEdge: focusedAfterEdge,
            seenLocally: seenLocally,
            supersededByNewerTurn: supersededByNewerTurn,
            lastActivityAgeSeconds: now.timeIntervalSince(lastActivity),
            waitingMaxAge: Self.waitingMaxAge
        ) {
            return .waitingForUser
        }
        if liveStatus == "busy" || liveStatus.contains("run") || liveStatus.contains("work") {
            return .running
        }
        if liveStatus.isEmpty {
            if rec.turnOpenAtMs != nil && now.timeIntervalSince(lastActivity) < Self.staleTurnAge {
                return .running
            }
        } else if rec.turnOpenAtMs != nil && liveStatus != "idle" {
            return .running
        }

        // Terminal sessions, phone sessions the HUD lost the child of, and any turn a Stop hook
        // sent back for another pass have no Desktop record and no live runtime, so nothing above
        // ever calls them running: the chat sat in Recent looking finished while it was mid-answer.
        // The transcript still tells the truth, it keeps growing past the last reply, so trust it
        // for as long as records keep landing.
        if rec.transcriptTurnOpenAtMs != nil, liveStatus != "idle",
           now.timeIntervalSince(lastActivity) < Self.transcriptTurnStaleAge {
            return .running
        }

        let category = (rec.summaryCategory ?? "").lowercased()
        if category == "blocked" || category.contains("need") || category.contains("wait") {
            if !focusedAfterEdge && !seenLocally && !supersededByNewerTurn
                && rec.lastTurnEdgeAtMs > 0 && now.timeIntervalSince(edge) < 12 * 3600 {
                return .waitingForUser
            }
            return nil
        }

        // A scheduled run cut off before its first visible reply has nothing to report: it would
        // only render as a green "Turn finished" card with an empty body, and sit there for a day.
        if Self.isSilentTurn(rec) { return nil }

        // Only surface Desktop/Runtime unread completions (historical terminal JSONLs without focus tracking stay in Recent)
        guard rec.desktopLocalId != nil || liveRuntime?.finishedTurnAt != nil else { return nil }
        guard rec.lastTurnEdgeAtMs > 0, rec.stepCount > 0 || rec.summaryCategory != nil else { return nil }
        if focusedAfterEdge || seenLocally { return nil }
        let age = now.timeIntervalSince(edge)
        if age > Self.completedMaxAge { return nil }
        if holdSeconds > 0 && age > Double(holdSeconds) { return nil }
        return .completed(finishedAt: edge)
    }

    /// A parsed transcript with zero assistant text and no Desktop wrap-up: the turn was stopped,
    /// denied or killed before it answered. Nothing to show, so it must not pose as a completion.
    static func isSilentTurn(_ rec: MergedClaudeRecord) -> Bool {
        guard rec.transcriptPath != nil, !rec.producedVisibleOutput else { return false }
        let summary = (rec.summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let action = (rec.actionNeededText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty && action.isEmpty
    }

    private static func isWaitingStatus(_ s: String) -> Bool {
        AGYDerive.claudeLiveStatusIsWaiting(s)
    }

    private var cachedProjectMetaByCwd: [String: (at: Date, projectId: String, projectName: String, isAutomation: Bool)] = [:]
    private var cachedIdleChatsAll: (at: Date, activeIds: Set<String>, countKey: Int, items: [(chat: ChatActivity, isAutomation: Bool)])?

    private func resolveProjectMeta(for rec: MergedClaudeRecord) -> (projectId: String, projectName: String, isAutomation: Bool) {
        let now = Date()
        if let hit = cachedProjectMetaByCwd[rec.cwd], now.timeIntervalSince(hit.at) < 20.0 {
            return (
                projectId: hit.projectId,
                projectName: hit.projectName,
                isAutomation: rec.isAutomation || hit.isAutomation
            )
        }
        let matched = AntigravityMonitor.shared.matchProjectForWorkspacePath(rec.cwd)
        cachedProjectMetaByCwd[rec.cwd] = (
            at: now,
            projectId: matched.projectId,
            projectName: matched.projectName,
            isAutomation: matched.isAutomation
        )
        return (
            projectId: matched.projectId,
            projectName: matched.projectName,
            isAutomation: rec.isAutomation || matched.isAutomation
        )
    }

    private func makeActivity(
        _ rec: MergedClaudeRecord,
        liveRuntime: ClaudeCodeRuntime.LiveSessionSnapshot?,
        phase: ChatPhase,
        isIdle: Bool,
        precomputedProj: (projectId: String, projectName: String, isAutomation: Bool)? = nil
    ) -> ChatActivity {
        let proj = precomputedProj ?? resolveProjectMeta(for: rec)
        let title = rec.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Claude Code session"
            : rec.title.trimmingCharacters(in: .whitespacesAndNewlines)

        let needsAction = (liveRuntime?.pendingSummaryText ?? rec.actionNeededText ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (rec.summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // A session closed out by reattach reconciliation carries its note here, so a turn that was
        // cut off says so instead of posing as a clean completion.
        let runtimeErr = liveRuntime?.errorText ?? reconciledNote(for: rec.chatId)

        let action: String
        let icon: String
        let silent = Self.isSilentTurn(rec)
        if isIdle {
            if !detail.isEmpty {
                action = detail
            } else {
                action = silent ? "Stopped before it answered" : "Idle"
            }
            icon = silent ? "xmark.circle" : "chevron.left.forwardslash.chevron.right"
        } else {
            switch phase {
            case .running, .backgroundTask:
                action = liveRuntime?.currentAction ?? rec.transcriptActionHint ?? "Working..."
                icon = "sparkles"
            case .waitingForUser:
                action = needsAction.isEmpty ? "Needs your input" : needsAction
                icon = "exclamationmark.bubble.fill"
            case .completed:
                if let runtimeErr, !runtimeErr.isEmpty {
                    action = runtimeErr
                    icon = "exclamationmark.triangle.fill"
                } else {
                    if !detail.isEmpty {
                        action = detail
                        icon = "checkmark.circle.fill"
                    } else {
                        action = silent ? "Stopped before it answered" : "Turn finished"
                        icon = silent ? "xmark.circle.fill" : "checkmark.circle.fill"
                    }
                }
            }
        }

        var chat = ChatActivity(
            id: rec.chatId,
            title: title,
            projectName: proj.projectName,
            projectId: proj.projectId,
            workspacePath: rec.cwd.isEmpty ? nil : rec.cwd,
            stepCount: max(rec.stepCount, 1),
            activeSubagents: liveRuntime?.activeSubagents ?? 0,
            currentAction: action,
            actionIcon: icon,
            phase: phase,
            startedAt: rec.startedAt,
            lastModifiedAt: rec.lastModifiedAt,
            appDataDir: rec.transcriptPath ?? ""
        )
        chat.runtimeSource = .claudeCode
        chat.isAutomation = proj.isAutomation
        chat.isPinned = pinnedIds.contains(rec.chatId)
        chat.colorTag = AntigravityMonitor.shared.colorTag(for: rec.chatId)
        chat.isDone = AntigravityMonitor.shared.isChatDone(for: rec.chatId)
        chat.errorText = runtimeErr
        if phase == .waitingForUser {
            if !needsAction.isEmpty {
                chat.pendingQuestionText = needsAction
            }
            if let firstQ = liveRuntime?.pendingQuestions.first,
               let opts = firstQ["options"] as? [String],
               !opts.isEmpty {
                chat.pendingQuestionOptions = opts
                if let qText = firstQ["question"] as? String, !qText.isEmpty {
                    chat.pendingQuestionText = qText
                }
            }
        }
        if !detail.isEmpty {
            chat.summaryText = detail
        }
        if !needsAction.isEmpty {
            chat.actionNeededText = needsAction
        }
        return chat
    }

    // MARK: - Unified Feed Queries (Used by AntigravityMonitor & WatchBridgeServer)

    func fetchIdleChats(includeAutomations: Bool = true) -> [(chat: ChatActivity, isAutomation: Bool)] {
        let activeIds = Set(items.map(\.id))
        let now = Date()
        let countKey = indexedByChatId.count ^ (archivedIds.count << 8) ^ (deletedIds.count << 16) ^ (pinnedIds.count << 20)

        let allItems: [(chat: ChatActivity, isAutomation: Bool)]
        if let cached = cachedIdleChatsAll,
           now.timeIntervalSince(cached.at) < 1.5,
           cached.activeIds == activeIds,
           cached.countKey == countKey {
            allItems = cached.items.map { entry in
                var updated = entry.chat
                updated.isPinned = pinnedIds.contains(updated.id)
                updated.colorTag = AntigravityMonitor.shared.colorTag(for: updated.id)
                updated.isDone = AntigravityMonitor.shared.isChatDone(for: updated.id)
                return (updated, entry.isAutomation)
            }
        } else {
            let liveMap = ClaudeCodeRuntime.shared.liveSnapshots()
            var out: [(chat: ChatActivity, isAutomation: Bool)] = []
            out.reserveCapacity(indexedByChatId.count)

            for rec in indexedByChatId.values {
                if activeIds.contains(rec.chatId) || deletedIds.contains(rec.chatId) || isRecordArchived(rec) {
                    continue
                }
                // Hide empty 0-step unstarted placeholders from feeds unless pinned
                if (rec.cwd.contains("/Claude/scratch-workspaces/") || rec.transcriptPath == nil) && rec.stepCount == 0 && !pinnedIds.contains(rec.chatId) {
                    continue
                }
                let proj = resolveProjectMeta(for: rec)
                let chat = makeActivity(
                    rec,
                    liveRuntime: liveMap[rec.rawSessionId],
                    phase: .completed(finishedAt: rec.lastModifiedAt),
                    isIdle: true,
                    precomputedProj: proj
                )
                out.append((chat, proj.isAutomation))
            }
            out.sort { $0.chat.lastModifiedAt > $1.chat.lastModifiedAt }
            cachedIdleChatsAll = (at: now, activeIds: activeIds, countKey: countKey, items: out)
            allItems = out
        }

        if includeAutomations {
            return allItems
        }
        return allItems.filter { entry in
            if entry.isAutomation { return false }
            let chat = entry.chat
            if chat.isPinned || (chat.colorTag?.isEmpty == false) {
                return true
            }
            if chat.currentAction == "Stopped before it answered" {
                return false
            }
            if chat.stepCount <= 1,
               let sum = chat.summaryText,
               sum.hasPrefix("There's an issue with the selected model") {
                return false
            }
            return true
        }
    }

    func fetchArchivedChats() -> [ChatActivity] {
        let liveMap = ClaudeCodeRuntime.shared.liveSnapshots()
        var out: [ChatActivity] = []
        for rec in indexedByChatId.values where !deletedIds.contains(rec.chatId) && isRecordArchived(rec) {
            var chat = makeActivity(
                rec,
                liveRuntime: liveMap[rec.rawSessionId],
                phase: .completed(finishedAt: rec.lastModifiedAt),
                isIdle: true
            )
            chat.currentAction = "Archived"
            chat.actionIcon = "archivebox"
            out.append(chat)
        }
        out.sort { $0.lastModifiedAt > $1.lastModifiedAt }
        return out
    }

    func fetchChatById(_ chatId: String) -> (chat: ChatActivity, isIdle: Bool)? {
        let canonicalId: String
        let raw = Self.rawSessionId(chatId)
        if raw.hasPrefix("local_"), let mapped = desktopLocalToChatId[raw] {
            canonicalId = mapped
        } else {
            canonicalId = Self.makeChatId(raw)
        }
        guard !deletedIds.contains(canonicalId) else { return nil }
        if let active = items.first(where: { $0.id == canonicalId }) {
            return (active, false)
        }
        guard let rec = indexedByChatId[canonicalId] else { return nil }
        let liveSnap = ClaudeCodeRuntime.shared.snapshot(forRawSessionId: rec.rawSessionId)
        let chat = makeActivity(
            rec,
            liveRuntime: liveSnap,
            phase: .completed(finishedAt: rec.lastModifiedAt),
            isIdle: true
        )
        return (chat, true)
    }

    func isAutomationChat(_ chatId: String) -> Bool {
        guard let rec = indexedByChatId[Self.makeChatId(Self.rawSessionId(chatId))] else { return false }
        return resolveProjectMeta(for: rec).isAutomation
    }

    func workspacePath(for chatId: String) -> String? {
        let cid = Self.makeChatId(Self.rawSessionId(chatId))
        if let rec = indexedByChatId[cid], !rec.cwd.isEmpty {
            return rec.cwd
        }
        let raw = Self.rawSessionId(chatId)
        if let snap = ClaudeCodeRuntime.shared.snapshot(forRawSessionId: raw), !snap.cwd.isEmpty {
            return snap.cwd
        }
        return nil
    }

    func analyticsSourceRows() -> [(id: String, title: String, projectName: String, projectId: String, stepCount: Int, lastModified: Date, transcriptPath: String)] {
        var rows: [(String, String, String, String, Int, Date, String)] = []
        for rec in indexedByChatId.values where !deletedIds.contains(rec.chatId) {
            guard let path = rec.transcriptPath, !path.isEmpty else { continue }
            let proj = resolveProjectMeta(for: rec)
            rows.append((
                rec.chatId,
                rec.title,
                proj.projectName,
                proj.projectId,
                rec.stepCount,
                rec.lastModifiedAt,
                path
            ))
        }
        return rows
    }

    // MARK: - Full Transcript Stream Reader (`GET /api/chat/cc:<id>/messages`)

    func readChatStreamState(chatId: String, limit: Int = 14) -> (
        messages: [[String: Any]],
        liveThinking: String,
        liveTools: [String],
        queuedMessages: [[String: Any]],
        pendingQuestions: [[String: Any]],
        agentError: [String: Any]?
    ) {
        let raw = Self.rawSessionId(chatId)
        let canonicalId = (raw.hasPrefix("local_") ? desktopLocalToChatId[raw] : nil) ?? Self.makeChatId(raw)
        let rec = indexedByChatId[canonicalId]
        let resolvedRaw = rec?.rawSessionId ?? raw
        let liveSnap = ClaudeCodeRuntime.shared.snapshot(forRawSessionId: resolvedRaw)

        var parsedMessages: [[String: Any]] = []
        if let path = rec?.transcriptPath ?? reader.locateTranscriptPath(sessionId: resolvedRaw) {
            parsedMessages = ClaudeCodeSessionReader.readMessagesFromTranscript(
                path: path,
                chatId: canonicalId,
                cwd: rec?.cwd ?? liveSnap?.cwd ?? "",
                limit: max(1, min(limit, 80))
            )
        }

        if let liveSnap {
            for opt in liveSnap.optimisticMessages {
                let optText = (opt["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let alreadyInTail = parsedMessages.suffix(3).contains { m in
                    (m["role"] as? String) == "user"
                        && ((m["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == optText)
                }
                if !alreadyInTail {
                    parsedMessages.append(opt)
                }
            }
            if !liveSnap.streamingAssistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let stamp = iso.string(from: liveSnap.lastActivityAt)
                let streaming = liveSnap.streamingAssistantText
                let segment = AGYAssistantTurn(
                    segment: streaming,
                    timestamp: stamp,
                    isNote: AGYAssistantTurn.streamingLooksLikeNote(streaming)
                )
                // The block being written belongs to the bubble of the turn in progress
                var live: [String: Any] = ["role": "assistant"]
                var turn = segment
                if let last = parsedMessages.last, (last["role"] as? String) == "assistant" {
                    var current = AGYAssistantTurn(bridgeMessage: last)
                    if current.absorb(segment) {
                        live = last
                        turn = current
                        parsedMessages.removeLast()
                    }
                }
                live["text"] = turn.fullText
                live["timestamp"] = stamp
                live.merge(turn.bridgeFields()) { _, new in new }
                parsedMessages.append(live)
            }
        }

        if parsedMessages.count > limit {
            parsedMessages = Array(parsedMessages.suffix(limit))
        }

        let queued: [[String: Any]] = (liveSnap?.queuedMessages ?? []).map {
            ["text": $0.text, "timestamp": $0.timestamp]
        }
        var errDict: [String: Any]? = nil
        if let err = liveSnap?.errorText, !err.isEmpty {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            errDict = [
                "title": "Claude Code error",
                "message": err,
                "timestamp": iso.string(from: liveSnap?.lastActivityAt ?? Date())
            ]
        } else {
            let isWorkingNow = (liveSnap?.isRunningTurn == true)
                || items.contains(where: { $0.id == canonicalId && ($0.phase == .running || $0.phase == .backgroundTask) })
            let pendingQs = liveSnap?.pendingQuestions ?? []
            if let unanswered = AGYDerive.unansweredIdleTurnError(
                isRunningNow: isWorkingNow,
                isWithinRetryGrace: false,
                hasPendingQuestions: !pendingQs.isEmpty || (liveSnap?.isWaitingForUser == true),
                hasQueuedMessages: !queued.isEmpty,
                hasExistingError: false,
                lastMessageRole: parsedMessages.last?["role"] as? String,
                lastMessageTimestamp: (parsedMessages.last?["timestamp"] as? String) ?? "",
                fallbackModifiedAt: rec?.lastModifiedAt,
                now: Date()
            ) {
                errDict = [
                    "title": unanswered.title,
                    "message": unanswered.message,
                    "timestamp": unanswered.timestamp
                ]
            }
        }

        return (
            messages: parsedMessages,
            liveThinking: liveSnap?.liveThinking ?? "",
            liveTools: liveSnap?.liveTools ?? [],
            queuedMessages: queued,
            pendingQuestions: liveSnap?.pendingQuestions ?? [],
            agentError: errDict
        )
    }

    // MARK: - Live Runtime Actions (Models, Commands, Create, Send, Answer, Stop, Handoff)

    func fetchAvailableModels(forceRefresh: Bool = false) async -> (
        ok: Bool,
        currentModel: String,
        models: [[String: Any]],
        permissionMode: String,
        error: String?
    ) {
        let snap = await ClaudeCodeRuntime.shared.fetchCatalog(forceRefresh: forceRefresh)
        let settings = HUDSettings.shared
        let currentLabel = ClaudeCodeRuntime.formatCurrentModelLabel(
            modelSlug: settings.claudeSelectedModel,
            effort: settings.claudeSelectedEffort,
            catalog: snap.models
        )

        var options: [[String: Any]] = []
        for m in snap.models {
            if m.supportsEffort && !m.supportedEffortLevels.isEmpty {
                for eff in m.supportedEffortLevels {
                    let dispEff = ClaudeCodeRuntime.displayEffort(eff)
                    options.append([
                        "id": "\(m.value) (\(dispEff))",
                        "name": m.displayName,
                        "effort": dispEff,
                        "badge": "Claude"
                    ])
                }
            } else {
                options.append([
                    "id": m.value,
                    "name": m.displayName,
                    "badge": "Claude"
                ])
            }
        }
        return (true, currentLabel, options, settings.claudePermissionMode, nil)
    }

    func selectModel(_ spec: String, permissionMode: String? = nil) async -> (ok: Bool, currentModel: String?, error: String?) {
        let snap = ClaudeCodeRuntime.shared.cachedCatalogSnapshot()
        let parsed = ClaudeCodeRuntime.parseModelSelection(spec, catalog: snap.models)
        let settings = HUDSettings.shared
        settings.claudeSelectedModel = parsed.modelSlug
        if let eff = parsed.effort {
            settings.claudeSelectedEffort = eff
        }
        if let mode = permissionMode?.trimmingCharacters(in: .whitespacesAndNewlines), !mode.isEmpty {
            settings.claudePermissionMode = ClaudeCodeRuntime.canonicalPermissionMode(mode)
        }
        ClaudeCodeRuntime.shared.applyLiveModelPreferences(
            modelSlug: settings.claudeSelectedModel,
            effort: settings.claudeSelectedEffort,
            permissionMode: permissionMode.map { ClaudeCodeRuntime.canonicalPermissionMode($0) }
        )
        let label = ClaudeCodeRuntime.formatCurrentModelLabel(
            modelSlug: settings.claudeSelectedModel,
            effort: settings.claudeSelectedEffort,
            catalog: snap.models
        )
        return (true, label, nil)
    }

    func fetchSlashCommands(projectId: String? = nil) -> [[String: Any]] {
        let snap = ClaudeCodeRuntime.shared.cachedCatalogSnapshot()
        var out: [[String: Any]] = []
        var seen = Set<String>()
        for cmd in snap.commands where !seen.contains(cmd.name) {
            seen.insert(cmd.name)
            out.append([
                "id": "cc_cmd:\(cmd.name)",
                "name": cmd.name,
                "description": cmd.description,
                "category": cmd.category,
                "source": cmd.source,
                "icon": cmd.icon
            ])
        }

        // Also scan `<workspace>/.claude/commands/*.md` if a project is selected
        if let projectId, !projectId.isEmpty {
            let cwd = AntigravityMonitor.shared.resolveWorkspaceDirectory(forProjectId: projectId)
            let cmdDir = "\(cwd)/.claude/commands"
            if let files = try? FileManager.default.contentsOfDirectory(atPath: cmdDir) {
                for file in files.sorted() where file.hasSuffix(".md") {
                    let name = (file as NSString).deletingPathExtension
                    guard !name.isEmpty, !seen.contains(name) else { continue }
                    seen.insert(name)
                    out.append([
                        "id": "cc_cmd:\(name)",
                        "name": name,
                        "description": "Project Claude command (\(name))",
                        "category": "command",
                        "source": "project",
                        "icon": "terminal"
                    ])
                }
            }
        }
        return out
    }

    func createChatInProject(
        projectId: String,
        text: String,
        model: String? = nil,
        permissionMode: String? = nil,
        attachmentPaths: [String] = []
    ) async -> (ok: Bool, chatId: String?, error: String?) {
        let cwd = AntigravityMonitor.shared.resolveWorkspaceDirectory(forProjectId: projectId)
        let settings = HUDSettings.shared
        let catalog = ClaudeCodeRuntime.shared.cachedCatalogSnapshot().models

        var modelSlug = settings.claudeSelectedModel
        var effort = settings.claudeSelectedEffort
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = ClaudeCodeRuntime.parseModelSelection(model, catalog: catalog)
            modelSlug = parsed.modelSlug
            if let parsedEff = parsed.effort { effort = parsedEff }
        }
        let mode = (permissionMode?.isEmpty == false) ? permissionMode! : settings.claudePermissionMode

        let res = await ClaudeCodeRuntime.shared.createAndSend(
            cwd: cwd,
            text: text,
            modelSlug: modelSlug,
            effort: effort,
            permissionMode: mode,
            attachmentPaths: attachmentPaths
        )
        guard res.ok, let rawId = res.rawSessionId else {
            return (false, nil, res.error ?? "Failed to create Claude Code session")
        }
        let cid = Self.makeChatId(rawId)
        triggerImmediateRefresh()
        return (true, cid, nil)
    }

    func sendMessageToConversation(
        chatId: String,
        projectId: String,
        text: String,
        model: String? = nil,
        forceSend: Bool? = nil,
        attachmentPaths: [String] = []
    ) async -> (ok: Bool, error: String?) {
        let rawInput = Self.rawSessionId(chatId)
        let canonicalId = (rawInput.hasPrefix("local_") ? desktopLocalToChatId[rawInput] : nil) ?? Self.makeChatId(rawInput)
        let rec = indexedByChatId[canonicalId]
        let resolvedRaw = rec?.rawSessionId ?? rawInput

        // Cannot `--resume` a `local_...` session that has no CLI UUID yet; start fresh in its cwd
        if resolvedRaw.hasPrefix("local_") {
            let cwd = rec?.cwd.isEmpty == false
                ? rec!.cwd
                : AntigravityMonitor.shared.resolveWorkspaceDirectory(forProjectId: projectId)
            let created = await ClaudeCodeRuntime.shared.createAndSend(
                cwd: cwd,
                text: text,
                modelSlug: HUDSettings.shared.claudeSelectedModel,
                effort: HUDSettings.shared.claudeSelectedEffort,
                permissionMode: HUDSettings.shared.claudePermissionMode,
                attachmentPaths: attachmentPaths
            )
            triggerImmediateRefresh()
            return (created.ok, created.error)
        }

        let cwd = (rec?.cwd.isEmpty == false)
            ? rec!.cwd
            : AntigravityMonitor.shared.resolveWorkspaceDirectory(forProjectId: projectId)
        let settings = HUDSettings.shared
        let catalog = ClaudeCodeRuntime.shared.cachedCatalogSnapshot().models
        var modelSlug = settings.claudeSelectedModel
        var effort = settings.claudeSelectedEffort
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = ClaudeCodeRuntime.parseModelSelection(model, catalog: catalog)
            modelSlug = parsed.modelSlug
            if let parsedEff = parsed.effort { effort = parsedEff }
        }

        if AntigravityMonitor.shared.isChatDone(for: canonicalId) {
            _ = AntigravityMonitor.shared.setChatDone(conversationId: canonicalId, done: false)
        }

        let res = await ClaudeCodeRuntime.shared.sendToSession(
            rawSessionId: resolvedRaw,
            cwd: cwd,
            text: text,
            modelSlug: modelSlug,
            effort: effort,
            permissionMode: settings.claudePermissionMode,
            forceSend: forceSend == true,
            attachmentPaths: attachmentPaths
        )
        triggerImmediateRefresh()
        return res
    }

    func answerPendingQuestion(
        chatId: String,
        answers: [AntigravityMonitor.QuestionAnswerItem],
        action: String
    ) -> (ok: Bool, error: String?) {
        let raw = Self.rawSessionId(chatId)
        let canonical = (raw.hasPrefix("local_") ? desktopLocalToChatId[raw] : nil) ?? Self.makeChatId(raw)
        let resolvedRaw = indexedByChatId[canonical]?.rawSessionId ?? raw
        return ClaudeCodeRuntime.shared.answerPending(rawSessionId: resolvedRaw, answers: answers, action: action)
    }

    func stopConversation(chatId: String) -> (ok: Bool, error: String?) {
        let raw = Self.rawSessionId(chatId)
        let canonical = (raw.hasPrefix("local_") ? desktopLocalToChatId[raw] : nil) ?? Self.makeChatId(raw)
        let resolvedRaw = indexedByChatId[canonical]?.rawSessionId ?? raw
        return ClaudeCodeRuntime.shared.stopSession(rawSessionId: resolvedRaw)
    }

    func cancelQueuedMessage(chatId: String, text: String) -> (ok: Bool, error: String?) {
        let raw = Self.rawSessionId(chatId)
        return ClaudeCodeRuntime.shared.cancelQueued(rawSessionId: raw, text: text)
    }

    func sendQueuedMessageNow(chatId: String, text: String) -> (ok: Bool, error: String?) {
        let raw = Self.rawSessionId(chatId)
        return ClaudeCodeRuntime.shared.sendQueuedNow(rawSessionId: raw, text: text)
    }

    // MARK: - Pin, Archive, Delete, Seen & Mac Desktop Actions

    func setChatPinned(chatId: String, pinned: Bool?) -> Bool {
        let cid = Self.makeChatId(Self.rawSessionId(chatId))
        let next = pinned ?? !pinnedIds.contains(cid)
        if next {
            pinnedIds.insert(cid)
        } else {
            pinnedIds.remove(cid)
        }
        UserDefaults.standard.set(Array(pinnedIds), forKey: Self.pinnedDefaultsKey)
        if let idx = items.firstIndex(where: { $0.id == cid }) {
            items[idx].isPinned = next
        }
        WatchBridgeServer.shared.broadcastStatusUpdate()
        return next
    }

    func performChatAction(chatId: String, action: String) -> (ok: Bool, error: String?) {
        let cid = Self.makeChatId(Self.rawSessionId(chatId))
        switch action.lowercased() {
        case "archive":
            archivedIds.insert(cid)
            unarchivedOverrideIds.remove(cid)
            UserDefaults.standard.set(Array(archivedIds), forKey: Self.archivedDefaultsKey)
            UserDefaults.standard.set(Array(unarchivedOverrideIds), forKey: Self.unarchivedOverridesKey)
            items.removeAll { $0.id == cid }
            recount()
            WatchBridgeServer.shared.broadcastStatusUpdate()
            return (true, nil)
        case "unarchive":
            archivedIds.remove(cid)
            unarchivedOverrideIds.insert(cid)
            UserDefaults.standard.set(Array(archivedIds), forKey: Self.archivedDefaultsKey)
            UserDefaults.standard.set(Array(unarchivedOverrideIds), forKey: Self.unarchivedOverridesKey)
            triggerImmediateRefresh()
            WatchBridgeServer.shared.broadcastStatusUpdate()
            return (true, nil)
        case "delete":
            deletedIds.insert(cid)
            pinnedIds.remove(cid)
            UserDefaults.standard.set(Array(deletedIds), forKey: Self.deletedDefaultsKey)
            UserDefaults.standard.set(Array(pinnedIds), forKey: Self.pinnedDefaultsKey)
            ClaudeCodeRuntime.shared.closeAndRemove(rawSessionId: Self.rawSessionId(cid))
            items.removeAll { $0.id == cid }
            recount()
            WatchBridgeServer.shared.broadcastStatusUpdate()
            return (true, nil)
        default:
            return (false, "Unsupported action: \(action)")
        }
    }

    func applyExternalColorOrDoneChange(chatId: String) {
        let cid = Self.makeChatId(Self.rawSessionId(chatId))
        let nextColor = AntigravityMonitor.shared.colorTag(for: cid)
        let nextDone = AntigravityMonitor.shared.isChatDone(for: cid)
        if let idx = items.firstIndex(where: { $0.id == cid }) {
            items[idx].colorTag = nextColor
            items[idx].isDone = nextDone
        }
        cachedIdleChatsAll = nil
    }

    @discardableResult
    func markCompletedAsSeen(_ chatId: String) -> Bool {
        let cid = Self.makeChatId(Self.rawSessionId(chatId))
        locallySeenAt[cid] = Date()
        noteReconciledCompletionSeen(cid)
        if let idx = items.firstIndex(where: { $0.id == cid }) {
            let liveWaiting = ClaudeCodeRuntime.shared.snapshot(forRawSessionId: Self.rawSessionId(cid))?.isWaitingForUser == true
            if items[idx].phase.isCompleted || (items[idx].phase == .waitingForUser && !liveWaiting) {
                items.remove(at: idx)
                cachedIdleChatsAll = nil
                recount()
                WatchBridgeServer.shared.broadcastStatusUpdate()
                return true
            }
        }
        return false
    }

    func activateConversation(_ chat: ChatActivity) {
        let cid = Self.makeChatId(Self.rawSessionId(chat.id))
        locallySeenAt[cid] = Date()
        noteReconciledCompletionSeen(cid)
        if let rec = indexedByChatId[cid], let localId = rec.desktopLocalId {
            openSession(id: localId)
        } else if chat.id.hasPrefix("local_") {
            openSession(id: chat.id)
        } else {
            // Open session in Terminal via `claude --resume <id>` or bring Claude Desktop forward
            openInTerminalOrClaudeDesktop(rawSessionId: Self.rawSessionId(cid), cwd: chat.workspacePath)
        }
        scheduleRescan()
    }

    private func openInTerminalOrClaudeDesktop(rawSessionId: String, cwd: String?) {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleId).first {
            app.activate()
            return
        }
        guard let bin = ClaudeCodeRuntime.findClaudeExecutable() else { return }
        let dir = (cwd?.isEmpty == false) ? cwd! : FileManager.default.homeDirectoryForCurrentUser.path
        let escapedDir = dir.replacingOccurrences(of: "'", with: "'\\''")
        let escapedBin = bin.replacingOccurrences(of: "'", with: "'\\''")
        let escapedId = rawSessionId.replacingOccurrences(of: "'", with: "")
        let cmd = "cd '\(escapedDir)' && '\(escapedBin)' --resume '\(escapedId)'"
        let appleScript = """
        tell application "Terminal"
            activate
            do script "\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))"
        end tell
        """
        if let script = NSAppleScript(source: appleScript) {
            var err: NSDictionary?
            script.executeAndReturnError(&err)
            // Without NSAppleEventsUsageDescription macOS refuses the event outright and never
            // shows the Automation prompt, so clicking a chat used to do nothing at all, forever,
            // with the reason discarded here. The key is in Info.plist now; say it out loud if it
            // still fails, because the fix is a checkbox in System Settings the user has to find.
            if let err {
                let code = err[NSAppleScript.errorNumber] as? Int ?? 0
                let detail = err[NSAppleScript.errorMessage] as? String ?? "unknown error"
                NSLog("[AGY] Could not open Terminal for a Claude Code session (%d): %@", code, detail)
                if code == -1743 {
                    NSLog("[AGY] Allow Antigravity HUD under System Settings > Privacy & Security > Automation.")
                }
            }
        }
    }

    func openSession(id: String) {
        var comps = URLComponents()
        comps.scheme = "claude"
        comps.host = "code"
        comps.path = "/continue"
        comps.queryItems = [URLQueryItem(name: "session", value: id)]
        guard let url = comps.url else { return }
        NSWorkspace.shared.open(url)
    }

    @discardableResult
    func openNewSession(prompt: String? = nil, projectId: String = "") -> (ok: Bool, error: String?) {
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, ClaudeCodeRuntime.findClaudeExecutable() != nil {
            Task {
                _ = await self.createChatInProject(projectId: projectId, text: trimmed)
            }
            return (true, nil)
        }
        var comps = URLComponents()
        comps.scheme = "claude"
        comps.host = "code"
        comps.path = "/new"
        if !trimmed.isEmpty {
            comps.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        }
        guard let url = comps.url else { return (false, "Could not build Claude link") }
        guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
            return (false, "Claude Code CLI and Claude Desktop are not installed")
        }
        let ok = NSWorkspace.shared.open(url)
        return ok ? (true, nil) : (false, "Claude did not open the link")
    }

    func dismissChat(_ id: String) {
        let cid = Self.makeChatId(Self.rawSessionId(id))
        guard let chat = items.first(where: { $0.id == cid || $0.id == id }) else { return }
        let edgeMs: Double
        if case .completed(let finishedAt) = chat.phase {
            edgeMs = finishedAt.timeIntervalSince1970 * 1000
        } else {
            edgeMs = chat.lastModifiedAt.timeIntervalSince1970 * 1000
        }
        dismissedEdges[cid] = edgeMs
        persistDismissed()
        noteReconciledCompletionSeen(cid)
        items.removeAll { $0.id == cid || $0.id == id }
        recount()
        WatchBridgeServer.shared.broadcastStatusUpdate()
    }

    @discardableResult
    func clearAllCompleted() -> Int {
        let done = items.filter { $0.phase.isCompleted }
        guard !done.isEmpty else { return 0 }
        let now = Date()
        for chat in done { locallySeenAt[chat.id] = now }
        items.removeAll { $0.phase.isCompleted }
        recount()
        WatchBridgeServer.shared.broadcastStatusUpdate()
        return done.count
    }

    @discardableResult
    func cycle(_ category: AntigravityMonitor.QuickStatusCategory) -> Bool {
        let key: String
        let candidates: [ChatActivity]
        switch category {
        case .running:
            key = "running"
            candidates = items.filter { $0.phase == .running || $0.phase == .backgroundTask }
        case .waiting:
            key = "waiting"
            candidates = items.filter { $0.phase == .waitingForUser }
        case .completed:
            key = "completed"
            candidates = items.filter { $0.phase.isCompleted }
        }
        guard !candidates.isEmpty else { return false }
        let chosen: ChatActivity
        if let prev = lastStatusCycleIdByPhase[key], let idx = candidates.firstIndex(where: { $0.id == prev }) {
            chosen = candidates[(idx + 1) % candidates.count]
        } else {
            chosen = candidates[0]
        }
        lastStatusCycleIdByPhase[key] = chosen.id
        activateConversation(chosen)
        return true
    }

    func bringClaudeToFront() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleId).first {
            app.activate()
        }
    }

    private func recount() {
        runningCount = items.filter { $0.phase == .running || $0.phase == .backgroundTask }.count
        waitingCount = items.filter { $0.phase == .waitingForUser }.count
        completedCount = items.filter { $0.phase.isCompleted }.count
    }

    private func scheduleRescan() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.scan() }
    }

    private func persistDismissed() {
        UserDefaults.standard.set(dismissedEdges, forKey: Self.dismissedDefaultsKey)
    }

    // MARK: - Detached Session Reattach & State Reconciliation
    //
    // Sessions spawned by `ClaudeSessionSupervisor` keep running when the HUD exits or crashes.
    // On the next launch `ClaudeCodeRuntime.reattachDetachedSessions()` either re-adopts them or
    // closes them out, and hands the result here. A closed-out session still owes the person its
    // completion, so it is remembered until it is read: transcript-only records are otherwise
    // invisible to `resolvePhase` and the reply would only exist inside the JSONL file.

    private static let reconciledCompletionsKey = "claudeCodeReconciledCompletionsV1"
    private static let reconciledNotesKey = "claudeCodeReconciledNotesV1"

    private var reconciledCompletions: [String: Double] = [:]
    private var reconciledNotes: [String: String] = [:]
    private var didLoadReconciled = false

    private func ensureReconciledLoaded() {
        guard !didLoadReconciled else { return }
        didLoadReconciled = true
        let defaults = UserDefaults.standard
        if let saved = defaults.dictionary(forKey: Self.reconciledCompletionsKey) as? [String: Double] {
            reconciledCompletions = saved
        }
        if let notes = defaults.dictionary(forKey: Self.reconciledNotesKey) as? [String: String] {
            reconciledNotes = notes
        }
        pruneReconciledCompletions()
    }

    private func pruneReconciledCompletions() {
        let cutoff = Date().timeIntervalSince1970 - Self.completedMaxAge
        let kept = reconciledCompletions.filter { $0.value >= cutoff }
        if kept.count != reconciledCompletions.count {
            reconciledCompletions = kept
            reconciledNotes = reconciledNotes.filter { kept[$0.key] != nil }
            persistReconciled()
        }
    }

    private func persistReconciled() {
        let defaults = UserDefaults.standard
        defaults.set(reconciledCompletions, forKey: Self.reconciledCompletionsKey)
        defaults.set(reconciledNotes, forKey: Self.reconciledNotesKey)
    }

    /// Finished edge recorded for a session that was closed out after a HUD restart, if still unread.
    func reconciledCompletionEdge(for chatId: String) -> Date? {
        ensureReconciledLoaded()
        guard let epoch = reconciledCompletions[chatId] else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }

    func reconciledNote(for chatId: String) -> String? {
        ensureReconciledLoaded()
        let note = (reconciledNotes[chatId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? nil : note
    }

    /// Drops a reconciled completion once the person has actually seen it.
    func noteReconciledCompletionSeen(_ chatId: String) {
        ensureReconciledLoaded()
        guard reconciledCompletions[chatId] != nil else { return }
        reconciledCompletions.removeValue(forKey: chatId)
        reconciledNotes.removeValue(forKey: chatId)
        persistReconciled()
    }

    /// Applies the outcome of a reattach pass and pushes the result straight to the phone.
    func applyReattachReport(_ report: ClaudeCodeRuntime.ReattachReport) {
        ensureReconciledLoaded()
        var changed = false
        for closed in report.closedOut {
            let cid = Self.makeChatId(closed.rawSessionId)
            guard !deletedIds.contains(cid) else { continue }
            let edge = closed.finishedAt.timeIntervalSince1970
            if (reconciledCompletions[cid] ?? 0) >= edge { continue }
            reconciledCompletions[cid] = edge
            if let note = closed.errorText, !note.isEmpty {
                reconciledNotes[cid] = note
            } else {
                reconciledNotes.removeValue(forKey: cid)
            }
            changed = true
        }
        if changed {
            pruneReconciledCompletions()
            persistReconciled()
        }
        if changed || !report.revivedSessionIds.isEmpty {
            triggerImmediateRefresh()
        }
    }
}

private extension ChatPhase {
    var isActiveRunning: Bool {
        self == .running || self == .backgroundTask
    }
}

// MARK: - Background Disk Reader (`~/.claude/projects` + `claude-code-sessions` + `~/.claude/sessions`)

final class ClaudeCodeSessionReader: @unchecked Sendable {
    struct Record {
        let sessionId: String
        let cliSessionId: String?
        let title: String
        let cwd: String
        let isArchived: Bool
        let isScheduledAutomation: Bool
        let lastFocusedAt: Double
        let lastActivityAt: Double
        let lastTurnEdgeAt: Double
        let turnOpenAt: Double?
        let completedTurns: Int
        let interruptedAwaitingPerson: Bool
        let summaryCategory: String?
        let summaryDetail: String?
        let summaryNeedsAction: String?
        let wrapUpDescription: String?
    }

    struct TranscriptSummary {
        let sessionId: String
        let path: String
        let title: String
        let cwd: String
        let isAutomation: Bool
        /// The opening prompt was written by a program (Agent SDK, `claude -p`), not typed by the
        /// person: scheduler runs, deferred-task executors, dispatcher jobs. See `looksAgentLaunched`.
        let isAgentLaunched: Bool
        let stepCount: Int
        let startedAt: Date
        let lastModifiedAt: Date
        let summaryText: String?
        let actionNeededText: String?
        /// `false` when the whole transcript holds tool calls only: a run that was cut off
        /// (guard denial, stop, crash) before it ever wrote a word back.
        let producedVisibleOutput: Bool
        /// When the still-unanswered stretch began: the transcript kept recording work after the
        /// last assistant reply, so a turn is open. `nil` once the newest record is that reply.
        let turnOpenedAt: Date?
        /// What the newest tool call was doing, so a running chat says more than "Working...".
        let currentActionHint: String?
    }

    struct LiveProcess {
        let pid: Int32
        let hostSessionId: String
        let status: String
        let name: String
    }

    struct Snapshot {
        var rootExists: Bool
        var transcriptsRootExists: Bool
        var records: [Record]
        var transcripts: [TranscriptSummary]
        var liveByHostId: [String: LiveProcess]
    }

    private let fm = FileManager.default
    private let recordsRoot: String
    private let liveRoot: String
    private let transcriptsRoot: String
    private var recordCache: [String: (mtime: Date, size: Int, record: Record?)] = [:]
    private var transcriptCache: [String: (mtime: Date, size: Int64, summary: TranscriptSummary?)] = [:]
    private var sessionIdToPath: [String: String] = [:]
    private var cachedSearchIndex: [String: ChatSearchClaudeEntry]?
    private var lastSearchIndexUptime: TimeInterval = -1_000.0
    private let lock = NSLock()

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        recordsRoot = "\(home)/Library/Application Support/Claude/claude-code-sessions"
        liveRoot = "\(home)/.claude/sessions"
        transcriptsRoot = "\(home)/.claude/projects"
    }

    func locateTranscriptPath(sessionId: String) -> String? {
        lock.lock()
        let cached = sessionIdToPath[sessionId]
        lock.unlock()
        if let cached, fm.fileExists(atPath: cached) {
            return cached
        }
        guard let projectDirs = try? fm.contentsOfDirectory(atPath: transcriptsRoot) else { return nil }
        for dir in projectDirs where !dir.hasPrefix(".") {
            let candidate = "\(transcriptsRoot)/\(dir)/\(sessionId).jsonl"
            if fm.fileExists(atPath: candidate) {
                lock.lock()
                sessionIdToPath[sessionId] = candidate
                lock.unlock()
                return candidate
            }
        }
        return nil
    }

    /// Session index for chat search: title, cwd and outcome callouts for every
    /// `~/.claude/projects/<slug>/*.jsonl` transcript. Reuses the same `transcriptCache` the HUD
    /// poll fills, so a repeat query costs one `stat` per file and no reparsing, and refreshes at
    /// most every 10 seconds. Never call this on `@MainActor`.
    func chatSearchEntries() -> [String: ChatSearchClaudeEntry] {
        lock.lock()
        defer { lock.unlock() }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if (nowUptime - lastSearchIndexUptime) < 10.0, let cached = cachedSearchIndex {
            return cached
        }
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: transcriptsRoot, isDirectory: &isDir) && isDir.boolValue
        guard exists else { return [:] }
        var out: [String: ChatSearchClaudeEntry] = [:]
        for summary in readTranscripts() {
            out[summary.sessionId] = ChatSearchClaudeEntry(
                sessionId: summary.sessionId,
                title: summary.title,
                cwd: summary.cwd,
                summaryText: summary.summaryText ?? "",
                actionText: summary.actionNeededText ?? "",
                lastModifiedAt: summary.lastModifiedAt
            )
        }
        cachedSearchIndex = out
        lastSearchIndexUptime = nowUptime
        return out
    }

    func readSnapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        var isDir: ObjCBool = false
        let rootExists = fm.fileExists(atPath: recordsRoot, isDirectory: &isDir) && isDir.boolValue
        var isTrDir: ObjCBool = false
        let trExists = fm.fileExists(atPath: transcriptsRoot, isDirectory: &isTrDir) && isTrDir.boolValue
        return Snapshot(
            rootExists: rootExists,
            transcriptsRootExists: trExists,
            records: rootExists ? readRecords() : [],
            transcripts: trExists ? readTranscripts() : [],
            liveByHostId: readLiveProcesses()
        )
    }

    private func readTranscripts() -> [TranscriptSummary] {
        var paths: [(path: String, dirSlug: String, sessionId: String)] = []
        for dirSlug in (try? fm.contentsOfDirectory(atPath: transcriptsRoot)) ?? [] where !dirSlug.hasPrefix(".") {
            let fullDir = "\(transcriptsRoot)/\(dirSlug)"
            for file in (try? fm.contentsOfDirectory(atPath: fullDir)) ?? [] where file.hasSuffix(".jsonl") {
                let stem = (file as NSString).deletingPathExtension
                guard !stem.isEmpty else { continue }
                paths.append(("\(fullDir)/\(file)", dirSlug, stem))
            }
        }

        var out: [TranscriptSummary] = []
        var seen = Set<String>()
        for entry in paths {
            seen.insert(entry.path)
            sessionIdToPath[entry.sessionId] = entry.path
            guard let attrs = try? fm.attributesOfItem(atPath: entry.path),
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if size < 16 { continue }
            if let cached = transcriptCache[entry.path], cached.mtime == mtime, cached.size == size {
                if let s = cached.summary { out.append(s) }
                continue
            }
            let parsed = parseTranscriptSummary(
                path: entry.path,
                dirSlug: entry.dirSlug,
                sessionId: entry.sessionId,
                mtime: mtime,
                fileSize: size
            )
            transcriptCache[entry.path] = (mtime, size, parsed)
            if let parsed { out.append(parsed) }
        }
        transcriptCache = transcriptCache.filter { seen.contains($0.key) }
        return out
    }

    private func parseTranscriptSummary(
        path: String,
        dirSlug: String,
        sessionId: String,
        mtime: Date,
        fileSize: Int64
    ) -> TranscriptSummary? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }

        let headLimit = Int(min(fileSize, 32_768))
        let headData = (try? fh.read(upToCount: headLimit)) ?? Data()
        let headStr = String(decoding: headData, as: UTF8.self)

        var tailStr = ""
        if fileSize > 32_768 {
            let tailStart = UInt64(max(0, fileSize - 49_152))
            try? fh.seek(toOffset: tailStart)
            if let rawTail = try? fh.readToEnd(), !rawTail.isEmpty {
                if let nl = rawTail.firstIndex(of: 0x0A) {
                    tailStr = String(decoding: rawTail[rawTail.index(after: nl)...], as: UTF8.self)
                } else {
                    tailStr = String(decoding: rawTail, as: UTF8.self)
                }
            }
        }

        // Check sibling `<sessionId>/custom-title.json` if present
        let siblingTitlePath = ((path as NSString).deletingPathExtension) + "/custom-title.json"
        var customTitle: String? = nil
        if let ctData = fm.contents(atPath: siblingTitlePath),
           let ctObj = try? JSONSerialization.jsonObject(with: ctData) as? [String: Any],
           let ct = (ctObj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ct.isEmpty {
            customTitle = ct
        }

        var cwd = ""
        var firstUserTitle: String? = nil
        var fallbackAttachmentTitle: String? = nil
        var aiTitle: String? = nil
        var isAutomation = dirSlug.contains("claude-sidecars") || dirSlug.contains("scheduled-tasks")
        var isAgentLaunched = false
        var classifiedOpeningPrompt = false
        var startedAt: Date? = nil
        var lastTurnAt: Date? = nil
        var stepCount = 0
        var lastAssistantText: String? = nil
        var hasRealConversationTurn = false
        // Turn-in-flight tracking: a turn is open while records keep landing after the newest
        // assistant reply. `openedAt` marks where that unanswered stretch starts.
        var lastReplyAt: Date? = nil
        var lastPromptAt: Date? = nil
        var lastInterruptAt: Date? = nil
        var lastToolName: String? = nil

        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        func parseTs(_ raw: Any?) -> Date? {
            if let s = raw as? String {
                return isoFrac.date(from: s) ?? isoBasic.date(from: s)
            }
            if let n = raw as? NSNumber {
                let d = n.doubleValue
                return Date(timeIntervalSince1970: d > 1e12 ? d / 1000.0 : d)
            }
            return nil
        }

        func isPlaceholderAttachmentTitle(_ title: String) -> Bool {
            let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "inspect the attached file."
                || lower == "inspect the attached file"
                || lower == "inspect attached file"
                || (lower.hasPrefix("[") && lower.contains("image") && lower.hasSuffix("attached]"))
        }

        func inspectLines(_ lines: [String], isTail: Bool) {
            for line in lines where !line.isEmpty && line.first == "{" {
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if cwd.isEmpty, let c = obj["cwd"] as? String, !c.isEmpty {
                    cwd = c
                }
                if let ts = parseTs(obj["timestamp"]) {
                    if startedAt == nil, !isTail {
                        startedAt = ts
                    }
                    // Quitting the HUD tears down every live `claude` child, and each one appends a
                    // trailing `last-prompt` marker on its way out. That rewrites the file's mtime
                    // without adding a turn, which used to float months-old chats back to the top of
                    // the phone feed. Rank on the newest timestamped record instead, clamped to the
                    // mtime in `AGYDerive.transcriptRankingTimestamp`.
                    if ts > (lastTurnAt ?? .distantPast) {
                        lastTurnAt = ts
                    }
                }
                let type = (obj["type"] as? String) ?? ""
                if type == "custom-title",
                   let ct = (obj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !ct.isEmpty {
                    customTitle = ct
                } else if type == "ai-title",
                          let at = (obj["aiTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !at.isEmpty {
                    aiTitle = at
                } else if type == "user" {
                    // Only the record that opens the session names its spawner. A background shell
                    // finishing reports back as a `task-notification` user turn mid-conversation, and
                    // a scheduled run can relay text into a chat the person is holding; treating those
                    // as proof of an automation retagged live human chats, which then dropped out of
                    // the phone's Recent feed and looked finished with no reply in sight.
                    let opensSession = !isTail && !((obj["parentUuid"] as? String)?.isEmpty == false)
                    if opensSession {
                        if (obj["promptSource"] as? String) == "system" {
                            isAutomation = true
                        }
                        if let origin = obj["origin"] as? [String: Any] {
                            let kind = (origin["kind"] as? String) ?? ""
                            let subkind = (origin["subkind"] as? String) ?? ""
                            let fireReason = (origin["fireReason"] as? String) ?? ""
                            if kind == "task-notification" || subkind == "scheduled-trigger" || fireReason == "scheduled" {
                                isAutomation = true
                            }
                        }
                    }
                    let harnessAuthored = Self.isHarnessAuthoredUserRecord(obj)
                    let userRecordAt = parseTs(obj["timestamp"])
                    if let ts = userRecordAt, ts > (lastPromptAt ?? .distantPast) {
                        // Every user record reopens the turn, the person's and the harness's alike:
                        // a Stop hook that sends the answer back for another pass is still work.
                        lastPromptAt = ts
                    }
                    if let msg = obj["message"] {
                        let rawContent = (msg as? [String: Any])?["content"]
                        if let str = rawContent as? String, str.hasPrefix("[Request interrupted by user"),
                           let ts = userRecordAt, ts > (lastInterruptAt ?? .distantPast) {
                            lastInterruptAt = ts
                        }
                        if opensSession {
                            if let str = rawContent as? String, str.contains("<scheduled-task ") {
                                isAutomation = true
                            } else if let blocks = rawContent as? [[String: Any]],
                                      blocks.contains(where: { ($0["text"] as? String)?.contains("<scheduled-task ") == true }) {
                                isAutomation = true
                            }
                        }
                        if let clean = Self.extractCleanUserText(from: msg), !harnessAuthored {
                            hasRealConversationTurn = true
                            let candidateTitle = ClaudeCodeRuntime.deriveShortTitle(from: clean)
                            if firstUserTitle == nil {
                                if isPlaceholderAttachmentTitle(candidateTitle) {
                                    if fallbackAttachmentTitle == nil {
                                        fallbackAttachmentTitle = candidateTitle
                                    }
                                } else {
                                    firstUserTitle = candidateTitle
                                }
                            }
                            // Only the opening prompt tells us who started the session; later turns
                            // may be the person steering an automation or an automation relaying text.
                            if !classifiedOpeningPrompt, !isTail, (obj["isMeta"] as? Bool) != true {
                                classifiedOpeningPrompt = true
                                isAgentLaunched = Self.looksAgentLaunched(record: obj, text: clean)
                            }
                        }
                    }
                } else if type == "assistant" {
                    hasRealConversationTurn = true
                    stepCount += 1
                    if let msg = obj["message"] as? [String: Any] {
                        if let txt = Self.extractAssistantVisibleText(from: msg), !txt.isEmpty {
                            lastAssistantText = txt
                            if let ts = parseTs(obj["timestamp"]), ts > (lastReplyAt ?? .distantPast) {
                                lastReplyAt = ts
                            }
                        }
                        if let blocks = msg["content"] as? [[String: Any]] {
                            for b in blocks where (b["type"] as? String) == "tool_use" {
                                if let name = b["name"] as? String, !name.isEmpty {
                                    lastToolName = name
                                }
                            }
                        }
                    }
                }
            }
        }

        let headLines = headStr.components(separatedBy: "\n")
        inspectLines(headLines, isTail: false)

        // Photo-first sessions embed a 200 KB..1.5 MB base64 JPEG on the opening `user` JSONL line,
        // which overflows the 32 KB fast-head slice and leaves the session titled "Claude Code session".
        // Read forward up to 2 MB once (cached by mtime+size) when the 32 KB head held an incomplete opening turn.
        if !classifiedOpeningPrompt && firstUserTitle == nil && fileSize > Int64(headLimit) {
            let lastNewlineOffset: UInt64 = {
                if let lastNL = headData.lastIndex(of: 0x0A) {
                    return UInt64(headData.distance(from: headData.startIndex, to: lastNL) + 1)
                }
                return 0
            }()
            let extendedCap = Int(min(fileSize, 2_097_152)) - Int(lastNewlineOffset)
            if extendedCap > 0 {
                try? fh.seek(toOffset: lastNewlineOffset)
                if let extData = try? fh.read(upToCount: extendedCap), !extData.isEmpty {
                    let extSlice: Data
                    if Int64(Int(lastNewlineOffset) + extData.count) < fileSize,
                       let lastNL = extData.lastIndex(of: 0x0A) {
                        extSlice = extData[..<lastNL]
                    } else {
                        extSlice = extData
                    }
                    let extStr = String(decoding: extSlice, as: UTF8.self)
                    inspectLines(extStr.components(separatedBy: "\n"), isTail: false)
                }
            }
        }

        if !tailStr.isEmpty {
            let tailLines = tailStr.components(separatedBy: "\n")
            inspectLines(tailLines, isTail: true)
        }

        guard hasRealConversationTurn else { return nil }
        if cwd.isEmpty {
            cwd = Self.inferPathFromSlug(dirSlug)
        }

        let cleanAiTitle: String? = {
            guard let at = aiTitle, !isPlaceholderAttachmentTitle(at) else { return nil }
            return at
        }()
        // Claude Code's own `ai-title` record rescues sessions whose opening message is an image or a
        // synthetic command, which otherwise fall through to the generic placeholder.
        let resolvedTitle = customTitle ?? firstUserTitle ?? cleanAiTitle ?? fallbackAttachmentTitle ?? aiTitle ?? "Claude Code session"
        let (tldr, actionNeeded) = Self.extractOutcomeCallouts(from: lastAssistantText)

        // A turn is still open while the transcript keeps recording work past the newest reply:
        // a prompt with no answer yet, tool calls after the last paragraph, a Stop hook pushing the
        // answer back for another pass. When the newest record *is* that reply, the turn is done.
        let turnOpenedAt: Date? = {
            guard let newest = lastTurnAt else { return nil }
            if let reply = lastReplyAt, newest.timeIntervalSince(reply) <= 1.0 { return nil }
            // The person pressed stop: the silence that follows is not work in progress.
            if let stopped = lastInterruptAt, newest.timeIntervalSince(stopped) <= 1.0 { return nil }
            return lastPromptAt ?? lastReplyAt ?? startedAt ?? newest
        }()

        return TranscriptSummary(
            sessionId: sessionId,
            path: path,
            title: resolvedTitle,
            cwd: cwd,
            isAutomation: isAutomation,
            isAgentLaunched: isAgentLaunched,
            stepCount: max(stepCount, 1),
            startedAt: startedAt ?? mtime,
            lastModifiedAt: AGYDerive.transcriptRankingTimestamp(newestRecordAt: lastTurnAt, fileModifiedAt: mtime),
            summaryText: tldr,
            actionNeededText: actionNeeded,
            producedVisibleOutput: !(lastAssistantText ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            turnOpenedAt: turnOpenedAt,
            currentActionHint: turnOpenedAt == nil ? nil : Self.actionHint(forTool: lastToolName)
        )
    }

    /// Turns the newest tool call into the one line a running chat shows on the phone, so a chat the
    /// HUD never spawned still says what it is busy with instead of a bare "Working...".
    static func actionHint(forTool name: String?) -> String? {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasPrefix("mcp__") {
            let parts = raw.components(separatedBy: "__")
            if parts.count >= 3 { return "Calling \(parts[1])/\(parts[2])..." }
            return "Calling an MCP tool..."
        }
        switch raw {
        case "Bash", "BashOutput", "KillShell": return "Running a command..."
        case "Edit", "Write", "NotebookEdit": return "Editing files..."
        case "Read", "Grep", "Glob", "ListMcpResourcesTool", "ReadMcpResourceTool": return "Reading the code..."
        case "WebFetch", "WebSearch": return "Reading the web..."
        case "Agent", "Task", "Workflow": return "Delegating to a subagent..."
        case "TodoWrite", "ExitPlanMode", "EnterPlanMode": return "Planning the work..."
        case "AskUserQuestion": return "Waiting for your reply"
        default: return "Running \(raw)..."
        }
    }

    /// Distinguishes sessions a program opened (scheduled runs, Lifelog deferred-task executors,
    /// dispatcher jobs spawned through the Agent SDK or `claude -p`) from sessions the person opened.
    /// The rule itself lives in `AGYDerive.looksAgentLaunched` so it can be tested from fixtures.
    static func looksAgentLaunched(record obj: [String: Any], text: String) -> Bool {
        AGYDerive.looksAgentLaunched(record: obj, text: text)
    }

    private static func inferPathFromSlug(_ slug: String) -> String {
        if slug.contains("Claude-scratch-workspaces") {
            return "/Claude/scratch-workspaces/inferred"
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let homeSlug = home.replacingOccurrences(of: "/", with: "-")
        if slug.hasPrefix(homeSlug + "-") {
            let remainder = String(slug.dropFirst(homeSlug.count + 1))
            if remainder.hasPrefix("Projects-") {
                let projName = String(remainder.dropFirst("Projects-".count))
                let candidate = "\(home)/Projects/\(projName)"
                if FileManager.default.fileExists(atPath: candidate) {
                    return candidate
                }
            }
        }
        return ""
    }

    /// `true` when the harness wrote this `user` record rather than the person: Stop-hook feedback
    /// pushed back into the turn, a compaction continuation, a skill preamble, the `[Image: ...]`
    /// note that rides along a photo. Rendering those as the person's own bubble made the phone show
    /// a wall of machine text as Kirill's last message, with no sign the agent was still answering.
    static func isHarnessAuthoredUserRecord(_ obj: [String: Any]) -> Bool {
        if (obj["isMeta"] as? Bool) == true { return true }
        if (obj["hookText"] as? Bool) == true { return true }
        if (obj["isCompactSummary"] as? Bool) == true { return true }
        if (obj["isVisibleInTranscriptOnly"] as? Bool) == true { return true }
        return false
    }

    static func isSyntheticUserString(_ text: String) -> Bool {
        AGYDerive.isSyntheticUserString(text)
    }

    static func extractCleanUserText(from messageObj: Any) -> String? {
        AGYDerive.extractCleanUserText(from: messageObj)
    }

    static func extractAssistantVisibleText(from msg: [String: Any]) -> String? {
        AGYDerive.extractAssistantVisibleText(from: msg)
    }

    static func extractOutcomeCallouts(from markdown: String?) -> (summary: String?, action: String?) {
        AGYDerive.extractOutcomeCallouts(from: markdown)
    }

    // MARK: - Visible-Message Tail Scanner

    /// Byte markers that let the tail scanner skip multi-megabyte tool-call and tool-result
    /// lines without ever handing them to `JSONSerialization`.
    private static let markerTextBlock = Data("\"type\":\"text\"".utf8)
    private static let markerImageBlock = Data("\"type\":\"image\"".utf8)
    private static let markerToolResult = Data("\"type\":\"tool_result\"".utf8)
    private static let markerToolUse = Data("\"type\":\"tool_use\"".utf8)
    private static let markerStringContent = Data("\"content\":\"".utf8)

    private struct TailMessage {
        var role: String
        /// The person's text sits in `turn.answer`; only assistant turns ever carry notes.
        var turn: AGYAssistantTurn
        var timestamp: String
        var media: [[String: Any]]
        var offset: UInt64
    }

    private static let tailHintLock = NSLock()
    /// `transcript path -> byte offset known to still hold a full window of visible turns`,
    /// so repeat polls of a huge session start close to the answer instead of at EOF.
    private static var tailScanHints: [String: (offset: UInt64, touchedAt: Date)] = [:]

    private static func cachedTailHint(for path: String, fileSize: UInt64) -> UInt64? {
        tailHintLock.lock()
        defer { tailHintLock.unlock() }
        guard let hint = tailScanHints[path], hint.offset < fileSize else { return nil }
        tailScanHints[path] = (hint.offset, Date())
        return hint.offset
    }

    private static func storeTailHint(_ offset: UInt64, for path: String) {
        tailHintLock.lock()
        defer { tailHintLock.unlock() }
        tailScanHints[path] = (offset, Date())
        if tailScanHints.count > 64 {
            let stale = tailScanHints.sorted { $0.value.touchedAt < $1.value.touchedAt }.prefix(24)
            for (key, _) in stale { tailScanHints.removeValue(forKey: key) }
        }
    }

    private static func lineMayHoldVisibleText(_ line: Data) -> Bool {
        if line.range(of: markerTextBlock) != nil || line.range(of: markerImageBlock) != nil {
            return true
        }
        if line.range(of: markerToolResult) != nil || line.range(of: markerToolUse) != nil {
            return false
        }
        return line.range(of: markerStringContent) != nil
    }

    private static func parseTranscriptChunk(
        _ chunk: Data,
        baseOffset: UInt64,
        chatId: String,
        cwd: String,
        isoNow: String
    ) -> [TailMessage] {
        var out: [TailMessage] = []
        let base = chunk.startIndex
        var cursor = base

        while cursor < chunk.endIndex {
            let lineEnd = chunk[cursor...].firstIndex(of: 0x0A) ?? chunk.endIndex
            let line = chunk[cursor..<lineEnd]
            let lineOffset = baseOffset + UInt64(cursor - base)
            cursor = lineEnd < chunk.endIndex ? chunk.index(after: lineEnd) : chunk.endIndex

            guard line.first == 0x7B else { continue }
            let lineData = Data(line)
            guard lineMayHoldVisibleText(lineData),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            // Skip nested subagent sidechain turns so main timeline stays crisp
            if (obj["parent_tool_use_id"] as? String) != nil || (obj["isSidechain"] as? Bool) == true {
                continue
            }
            let type = (obj["type"] as? String) ?? ""
            let ts = (obj["timestamp"] as? String) ?? isoNow

            if type == "user", let msg = obj["message"] {
                // Hook feedback, compaction continuations and skill preambles are the harness
                // talking to the model. Shown as a chat bubble they read as Kirill's own last
                // message, which is what made a working chat look stalled on his phone.
                if isHarnessAuthoredUserRecord(obj) { continue }
                guard let clean = extractCleanUserText(from: msg), !clean.isEmpty else { continue }
                out.append(TailMessage(
                    role: "user",
                    turn: AGYAssistantTurn(answer: clean),
                    timestamp: ts,
                    media: extractMediaAttachments(fromText: clean, messageObj: msg, chatId: chatId, cwd: cwd),
                    offset: lineOffset
                ))
            } else if type == "assistant", let msg = obj["message"] as? [String: Any] {
                guard let visible = extractAssistantVisibleText(from: msg), !visible.isEmpty else { continue }
                let segment = AGYAssistantTurn(
                    segment: visible,
                    timestamp: ts,
                    isNote: AGYAssistantTurn.isWorkingNote(message: msg)
                )
                // Coalesce the segments of one multi-tool turn into a single bubble
                if var last = out.last, last.role == "assistant", last.turn.absorb(segment) {
                    last.timestamp = ts
                    let media = extractMediaAttachments(fromText: last.turn.fullText, messageObj: msg, chatId: chatId, cwd: cwd)
                    if !media.isEmpty {
                        last.media = media
                    }
                    out[out.count - 1] = last
                } else {
                    out.append(TailMessage(
                        role: "assistant",
                        turn: segment,
                        timestamp: ts,
                        media: extractMediaAttachments(fromText: visible, messageObj: msg, chatId: chatId, cwd: cwd),
                        offset: lineOffset
                    ))
                }
            }
        }
        return out
    }

    /// Reads the last `limit` *visible* chat turns from a Claude Code transcript.
    ///
    /// Transcripts interleave a handful of visible turns with multi-megabyte tool results, so a
    /// fixed byte tail routinely contains zero messages (a 23 MB session can need 20 MB of
    /// backtracking for 14 turns). The scanner walks backwards in growing chunks and byte-filters
    /// tool noise before parsing, so the phone sees the same history the Mac does.
    static func readMessagesFromTranscript(
        path: String,
        chatId: String,
        cwd: String,
        limit: Int
    ) -> [[String: Any]] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }

        let fileSize = (try? fh.seekToEnd()) ?? 0
        guard fileSize > 0 else { return [] }

        let wanted = max(1, limit)
        let isoNow = ISO8601DateFormatter().string(from: Date())
        let maxChunk: UInt64 = 16 * 1024 * 1024
        let maxScanBytes: UInt64 = 64 * 1024 * 1024

        var chunkSize: UInt64 = 1024 * 1024
        if let hint = cachedTailHint(for: path, fileSize: fileSize) {
            chunkSize = max(chunkSize, min(fileSize - hint, maxChunk))
        }

        var scanEnd = fileSize
        var scannedBytes: UInt64 = 0
        var collected: [TailMessage] = []

        while scanEnd > 0 && scannedBytes < maxScanBytes {
            let start = scanEnd > chunkSize ? scanEnd - chunkSize : 0
            guard (try? fh.seek(toOffset: start)) != nil,
                  let raw = try? fh.read(upToCount: Int(scanEnd - start)),
                  !raw.isEmpty else { break }
            scannedBytes += UInt64(raw.count)

            var alignedStart = start
            var slice = raw
            if start > 0 {
                // Drop the half line we seeked into; the next (earlier) chunk re-reads it whole.
                guard let newline = raw.firstIndex(of: 0x0A) else {
                    scanEnd = start
                    chunkSize = min(chunkSize * 4, maxChunk)
                    continue
                }
                let next = raw.index(after: newline)
                alignedStart = start + UInt64(next - raw.startIndex)
                slice = raw[next...]
            }

            var chunkMessages = parseTranscriptChunk(
                slice,
                baseOffset: alignedStart,
                chatId: chatId,
                cwd: cwd,
                isoNow: isoNow
            )
            // An assistant turn split across the chunk seam stays one bubble
            if var merged = chunkMessages.last, let head = collected.first,
               merged.role == "assistant", head.role == "assistant",
               merged.turn.absorb(head.turn) {
                merged.timestamp = head.timestamp
                if !head.media.isEmpty {
                    merged.media = head.media
                }
                collected[0] = merged
                chunkMessages.removeLast()
            }
            collected.insert(contentsOf: chunkMessages, at: 0)

            scanEnd = alignedStart
            if collected.count >= wanted || start == 0 { break }
            chunkSize = min(chunkSize * 4, maxChunk)
        }

        if collected.count > wanted {
            storeTailHint(collected[collected.count - wanted - 1].offset, for: path)
            collected = Array(collected.suffix(wanted))
        } else if let first = collected.first {
            storeTailHint(first.offset, for: path)
        }

        return collected.map { msg in
            var dict: [String: Any] = [
                "role": msg.role,
                "text": msg.turn.fullText,
                "timestamp": msg.timestamp
            ]
            dict.merge(msg.turn.bridgeFields()) { _, new in new }
            if !msg.media.isEmpty {
                dict["media"] = msg.media
            }
            return dict
        }
    }

    private static func extractMediaAttachments(
        fromText text: String,
        messageObj: Any,
        chatId: String,
        cwd: String
    ) -> [[String: Any]] {
        var candidates: [String] = []
        if let dict = messageObj as? [String: Any],
           let blocks = dict["content"] as? [[String: Any]] {
            for b in blocks {
                if let src = (b["path"] as? String) ?? ((b["source"] as? [String: Any])?["path"] as? String), !src.isEmpty {
                    candidates.append(src)
                }
            }
        }

        if !text.isEmpty {
            let pattern = #"(?:!\[[^\]]*\]\(([^)\n]+)\)|\[[^\]]+\]\((file://[^)\n]+)\)|((?:/Users/|~/Library/Caches/AntigravityHUD/uploads/)[^\s)\]`"'<>]+\.(?:png|jpg|jpeg|webp|gif|heic|heif)))"#
            if let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let ns = text as NSString
                for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    for g in 1...3 where m.range(at: g).location != NSNotFound {
                        candidates.append(ns.substring(with: m.range(at: g)))
                    }
                }
            }
        }

        guard !candidates.isEmpty else { return [] }
        let fm = FileManager.default
        var allowedQueryChars = CharacterSet.urlQueryAllowed
        allowedQueryChars.remove(charactersIn: "&+=#?")
        let encodedChatId = chatId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatId

        var out: [[String: Any]] = []
        var seen = Set<String>()
        for raw in candidates {
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hashIdx = cleaned.firstIndex(of: "#") {
                cleaned = String(cleaned[..<hashIdx])
            }
            if cleaned.hasPrefix("http://") || cleaned.hasPrefix("https://") { continue }
            if cleaned.hasPrefix("file://") {
                cleaned = URL(string: cleaned)?.path
                    ?? (String(cleaned.dropFirst(7)).removingPercentEncoding ?? String(cleaned.dropFirst(7)))
            } else if cleaned.hasPrefix("~/") {
                cleaned = (cleaned as NSString).expandingTildeInPath
            } else if !cleaned.hasPrefix("/") && !cwd.isEmpty {
                cleaned = (cwd as NSString).appendingPathComponent(cleaned)
            }
            if let unescaped = cleaned.removingPercentEncoding, unescaped.hasPrefix("/") && fm.fileExists(atPath: unescaped) {
                cleaned = unescaped
            }
            guard cleaned.hasPrefix("/"), !seen.contains(cleaned) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: cleaned, isDirectory: &isDir), !isDir.boolValue else { continue }
            let mime: String = {
                switch (cleaned as NSString).pathExtension.lowercased() {
                case "png": return "image/png"
                case "jpg", "jpeg": return "image/jpeg"
                case "webp": return "image/webp"
                case "gif": return "image/gif"
                case "heic", "heif": return "image/heic"
                case "bmp": return "image/bmp"
                case "tiff", "tif": return "image/tiff"
                case "svg": return "image/svg+xml"
                default: return ""
                }
            }()
            guard mime.hasPrefix("image/") else { continue }
            seen.insert(cleaned)
            let encodedPath = cleaned.addingPercentEncoding(withAllowedCharacters: allowedQueryChars) ?? cleaned
            out.append([
                "name": (cleaned as NSString).lastPathComponent,
                "mimeType": mime,
                "url": "/api/chat/\(encodedChatId)/media?path=\(encodedPath)"
            ])
            if out.count >= 12 { break }
        }
        return out
    }

    // MARK: - Claude Desktop `local_*.json` & `~/.claude/sessions` Readers

    private func readRecords() -> [Record] {
        var paths: [String] = []
        for account in (try? fm.contentsOfDirectory(atPath: recordsRoot)) ?? [] where !account.hasPrefix(".") {
            let accountDir = "\(recordsRoot)/\(account)"
            for org in (try? fm.contentsOfDirectory(atPath: accountDir)) ?? [] where !org.hasPrefix(".") {
                let orgDir = "\(accountDir)/\(org)"
                for file in (try? fm.contentsOfDirectory(atPath: orgDir)) ?? []
                    where file.hasPrefix("local_") && file.hasSuffix(".json") {
                    paths.append("\(orgDir)/\(file)")
                }
            }
        }

        var out: [Record] = []
        var seen = Set<String>()
        for path in paths {
            seen.insert(path)
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            if let cached = recordCache[path], cached.mtime == mtime, cached.size == size {
                if let r = cached.record { out.append(r) }
                continue
            }
            let rec = parseRecord(path: path)
            recordCache[path] = (mtime, size, rec)
            if let rec { out.append(rec) }
        }
        recordCache = recordCache.filter { seen.contains($0.key) }
        return out
    }

    private func parseRecord(path: String) -> Record? {
        guard let data = fm.contents(atPath: path),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sessionId = obj["sessionId"] as? String, sessionId.hasPrefix("local_") else { return nil }
        let summary = obj["postTurnSummary"] as? [String: Any]
        let wrap = obj["turnWrapUp"] as? [String: Any]
        // Lesson #47: `JSONSerialization` returns `NSNumber(false)` for a JSON `false`, so a
        // presence check pinned finished chats in orange `waitingForUser` forever.
        let isInterrupted = AGYDerive.decodeJSONBool(obj["interruptedAwaitingPerson"])
        let cliId = (obj["cliSessionId"] as? String) ?? (obj["lastAssistantCliSessionId"] as? String)
        let schedId = (obj["scheduledTaskId"] as? String) ?? ""
        return Record(
            sessionId: sessionId,
            cliSessionId: cliId,
            title: obj["title"] as? String ?? "",
            cwd: (obj["originCwd"] as? String) ?? (obj["cwd"] as? String) ?? "",
            isArchived: obj["isArchived"] as? Bool ?? false,
            isScheduledAutomation: !schedId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            lastFocusedAt: Self.num(obj["lastFocusedAt"]) ?? 0,
            lastActivityAt: Self.num(obj["lastActivityAt"]) ?? 0,
            lastTurnEdgeAt: Self.num(obj["lastTurnEdgeAt"]) ?? 0,
            turnOpenAt: Self.num(obj["turnOpenAt"]),
            completedTurns: Int(Self.num(obj["completedTurns"]) ?? 0),
            interruptedAwaitingPerson: isInterrupted,
            summaryCategory: summary?["status_category"] as? String,
            summaryDetail: summary?["status_detail"] as? String,
            summaryNeedsAction: summary?["needs_action"] as? String,
            wrapUpDescription: wrap?["description"] as? String
        )
    }

    private func readLiveProcesses() -> [String: LiveProcess] {
        var out: [String: LiveProcess] = [:]
        for file in (try? fm.contentsOfDirectory(atPath: liveRoot)) ?? [] where file.hasSuffix(".json") {
            guard let data = fm.contents(atPath: "\(liveRoot)/\(file)"),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let host = obj["hostSessionId"] as? String, !host.isEmpty,
                  let pidNum = Self.num(obj["pid"]) else { continue }
            let pid = Int32(pidNum)
            guard Self.isProcessAlive(pid) else { continue }
            out[host] = LiveProcess(
                pid: pid,
                hostSessionId: host,
                status: obj["status"] as? String ?? "",
                name: obj["name"] as? String ?? ""
            )
        }
        return out
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        return nil
    }
}

// MARK: - Native Claude Code Scheduled Automation Runner (Migrated from Legacy Pod)

@MainActor
final class ClaudeAutomationScheduler {
    static let shared = ClaudeAutomationScheduler()

    struct ScheduleSpec: Codable, Equatable {
        var type: String // "daily" | "interval" | "manual"
        var hour: Int?
        var minute: Int?
        var weekdays: [Int]? // JS 0=Sun..6=Sat
        var everyMinutes: Int?
    }

    struct AutomationEntry: Codable, Identifiable {
        var id: String
        var name: String
        var cwd: String
        var prompt: String
        var schedule: ScheduleSpec
        var enabled: Bool
        var model: String?
        var effort: String?
        var permissionMode: String?
        var createdAtMs: Double
        var lastRunAtMs: Double?
        var nextRunAtMs: Double?
        var lastSessionId: String?
        var runCount: Int
    }

    private var entries: [AutomationEntry] = []
    private var tickTimer: Timer?
    private var isTicking = false
    private var startingIds: Set<String> = []

    private let storeURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("claude_automations.json")
    }()

    private static let migratedDefaultsKey = "claudeCodeMigratedPodAutomationsV1"
    private static let monthShort = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private init() {
        loadFromDisk()
        importFromLegacyPodOnceIfNeeded()
    }

    func start() {
        guard tickTimer == nil else { return }
        // Organic non-round interval (31.7s) with zero idle polling overhead
        let timer = Timer(timeInterval: 31.7, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        timer.tolerance = 4.0
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_200_000_000)
            await self.tick()
        }
    }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([AutomationEntry].self, from: data) else {
            return
        }
        entries = decoded
    }

    private func saveToDisk() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(entries) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    private func importFromLegacyPodOnceIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.migratedDefaultsKey) else { return }
        defaults.set(true, forKey: Self.migratedDefaultsKey)

        let podStateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pod/state.json")
        guard let data = try? Data(contentsOf: podStateURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawAutos = root["automations"] as? [[String: Any]],
              !rawAutos.isEmpty else {
            return
        }

        var projectPathById: [String: String] = [:]
        if let rawProjects = root["projects"] as? [[String: Any]] {
            for p in rawProjects {
                if let pid = p["id"] as? String, let path = p["path"] as? String, !path.isEmpty {
                    projectPathById[pid] = path
                }
            }
        }

        let existingIds = Set(entries.map(\.id))
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        var importedCount = 0

        for raw in rawAutos {
            guard let id = raw["id"] as? String, !id.isEmpty, !existingIds.contains(id),
                  let name = raw["name"] as? String,
                  let prompt = raw["prompt"] as? String, !prompt.isEmpty,
                  let schedDict = raw["schedule"] as? [String: Any] else { continue }

            let pid = (raw["projectId"] as? String) ?? ""
            let cwd = projectPathById[pid] ?? FileManager.default.homeDirectoryForCurrentUser.path
            let schedType = (schedDict["type"] as? String) ?? "daily"
            let sched = ScheduleSpec(
                type: schedType,
                hour: (schedDict["hour"] as? NSNumber)?.intValue,
                minute: (schedDict["minute"] as? NSNumber)?.intValue,
                weekdays: (schedDict["weekdays"] as? [NSNumber])?.map(\.intValue),
                everyMinutes: (schedDict["everyMinutes"] as? NSNumber)?.intValue
            )
            let enabled = (raw["enabled"] as? Bool) ?? true
            let lastRunMs = (raw["lastRunAt"] as? NSNumber)?.doubleValue
            let rawNextMs = (raw["nextRunAt"] as? NSNumber)?.doubleValue
            let nextMs = rawNextMs ?? (enabled ? Self.computeNextRunAtMs(schedule: sched, enabled: enabled, lastRunAtMs: lastRunMs, nowMs: nowMs) : nil)

            let entry = AutomationEntry(
                id: id,
                name: name,
                cwd: cwd,
                prompt: prompt,
                schedule: sched,
                enabled: enabled,
                model: raw["model"] as? String,
                effort: raw["effort"] as? String,
                permissionMode: (raw["permissionMode"] as? String) ?? "bypassPermissions",
                createdAtMs: (raw["createdAt"] as? NSNumber)?.doubleValue ?? nowMs,
                lastRunAtMs: lastRunMs,
                nextRunAtMs: nextMs,
                lastSessionId: nil,
                runCount: (raw["runCount"] as? NSNumber)?.intValue ?? 0
            )
            entries.append(entry)
            importedCount += 1
        }

        if importedCount > 0 {
            saveToDisk()
        }
    }

    private func tick() async {
        guard !isTicking else { return }
        guard ClaudeCodeRuntime.findClaudeExecutable() != nil else { return }
        isTicking = true
        defer { isTicking = false }

        let orderedIds = entries
            .sorted { ($0.nextRunAtMs ?? .infinity) < ($1.nextRunAtMs ?? .infinity) }
            .map(\.id)

        for entryId in orderedIds {
            guard let idx = entries.firstIndex(where: { $0.id == entryId }) else { continue }
            var auto = entries[idx]
            guard auto.enabled, auto.schedule.type != "manual", !startingIds.contains(auto.id) else { continue }

            let nowMs = Date().timeIntervalSince1970 * 1000.0
            guard let nextMs = auto.nextRunAtMs else {
                auto.nextRunAtMs = Self.computeNextRunAtMs(schedule: auto.schedule, enabled: true, lastRunAtMs: auto.lastRunAtMs, nowMs: nowMs)
                entries[idx] = auto
                saveToDisk()
                continue
            }
            guard nextMs <= nowMs else { continue }

            // Skip slot if previous run is still actively executing
            if let prevRawId = auto.lastSessionId,
               let snap = ClaudeCodeRuntime.shared.snapshot(forRawSessionId: prevRawId),
               (snap.isRunningTurn || snap.isWaitingForUser) {
                auto.nextRunAtMs = Self.nextSlotAfterMs(schedule: auto.schedule, afterMs: nowMs)
                entries[idx] = auto
                saveToDisk()
                continue
            }

            startingIds.insert(auto.id)
            let runTitle = Self.formatRunTitle(name: auto.name, nowMs: nowMs)
            let res = await ClaudeCodeRuntime.shared.createAndSend(
                cwd: auto.cwd,
                text: auto.prompt,
                modelSlug: (auto.model?.isEmpty == false) ? auto.model! : "default",
                effort: (auto.effort?.isEmpty == false) ? auto.effort! : "high",
                permissionMode: (auto.permissionMode?.isEmpty == false) ? auto.permissionMode! : "bypassPermissions",
                titleOverride: runTitle
            )
            startingIds.remove(auto.id)

            let postMs = Date().timeIntervalSince1970 * 1000.0
            if let currentIdx = entries.firstIndex(where: { $0.id == entryId }) {
                if res.ok {
                    entries[currentIdx].lastRunAtMs = postMs
                    entries[currentIdx].lastSessionId = res.rawSessionId
                    entries[currentIdx].runCount += 1
                    entries[currentIdx].nextRunAtMs = Self.computeNextRunAtMs(
                        schedule: entries[currentIdx].schedule,
                        enabled: entries[currentIdx].enabled,
                        lastRunAtMs: postMs,
                        nowMs: postMs
                    )
                } else {
                    entries[currentIdx].nextRunAtMs = entries[currentIdx].enabled
                        ? Self.nextSlotAfterMs(schedule: entries[currentIdx].schedule, afterMs: postMs)
                        : nil
                }
                saveToDisk()
            }
        }
    }

    static func nextSlotAfterMs(schedule: ScheduleSpec, afterMs: Double) -> Double? {
        if schedule.type == "manual" { return nil }
        if schedule.type == "interval" {
            let mins = max(1, schedule.everyMinutes ?? 60)
            return afterMs + Double(mins) * 60_000.0
        }
        let hour = max(0, min(23, schedule.hour ?? 9))
        let minute = max(0, min(59, schedule.minute ?? 0))
        let allowedDays = Set(schedule.weekdays ?? [0, 1, 2, 3, 4, 5, 6])
        guard !allowedDays.isEmpty else { return nil }

        let cal = Calendar.current
        let baseDate = Date(timeIntervalSince1970: afterMs / 1000.0)
        let startOfToday = cal.startOfDay(for: baseDate)

        for offset in 0...8 {
            guard let dayDate = cal.date(byAdding: .day, value: offset, to: startOfToday),
                  let noonDate = cal.date(bySettingHour: 12, minute: 0, second: 0, of: dayDate) else {
                continue
            }
            let jsWeekday = cal.component(.weekday, from: noonDate) - 1 // 0=Sun..6=Sat
            guard allowedDays.contains(jsWeekday),
                  let candidate = cal.date(bySettingHour: hour, minute: minute, second: 0, of: dayDate) else {
                continue
            }
            let candMs = candidate.timeIntervalSince1970 * 1000.0
            if candMs > afterMs {
                return candMs
            }
        }
        return nil
    }

    static func computeNextRunAtMs(schedule: ScheduleSpec, enabled: Bool, lastRunAtMs: Double?, nowMs: Double) -> Double? {
        guard enabled else { return nil }
        if schedule.type == "interval" {
            return nextSlotAfterMs(schedule: schedule, afterMs: lastRunAtMs ?? nowMs)
        }
        return nextSlotAfterMs(schedule: schedule, afterMs: nowMs)
    }

    static func formatRunTitle(name: String, nowMs: Double) -> String {
        let cal = Calendar.current
        let d = Date(timeIntervalSince1970: nowMs / 1000.0)
        let mIdx = max(1, min(12, cal.component(.month, from: d))) - 1
        let day = cal.component(.day, from: d)
        let hr = cal.component(.hour, from: d)
        let min = cal.component(.minute, from: d)
        return String(format: "%@, %@ %d %02d:%02d", name, monthShort[mIdx], day, hr, min)
    }
}

// MARK: - Chat Search (`~/.claude/projects` Transcripts + Subagent Logs)

extension ClaudeCodeMonitor {

    /// Packages the nonisolated transcript reader plus a snapshot of locally deleted ids into one
    /// `Sendable` closure, so `WatchBridgeServer` can run the whole JSONL scan inside a detached
    /// task and never touch `@MainActor` while reading files (LESSONS_LEARNED sections 34 and 49).
    ///
    /// Message text comes back through `ClaudeCodeSessionReader`'s own extractors, so search sees
    /// exactly what the chat view renders instead of a second, divergent JSONL parser.
    @MainActor
    func chatSearchRunner() -> @Sendable (ChatSearchRequest, Date) -> ChatSearchOutcome {
        let transcriptReader: ClaudeCodeSessionReader = self.reader
        let excluded: Set<String> = self.deletedIds
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let root = "\(home)/.claude/projects"
        return { request, now in
            let entries = transcriptReader.chatSearchEntries()
            let context = ChatSearchClaudeContext(
                transcriptsRoot: root,
                entries: entries,
                excludedIds: excluded
            )
            return ChatSearchEngine.scanClaudeCode(
                request: request,
                context: context,
                now: now,
                extractUserText: { ClaudeCodeSessionReader.extractCleanUserText(from: $0) },
                extractAssistantText: { ClaudeCodeSessionReader.extractAssistantVisibleText(from: $0) }
            )
        }
    }
}
