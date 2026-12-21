import Foundation
import AppKit
import Darwin

/// Read-only monitor for Claude desktop "Code" sessions.
///
/// Data sources (never written to):
/// - `~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_*.json`:
///   one record per desktop Code session (title, cwd, archive flag, focus/activity times,
///   `turnOpenAt` while a turn runs, and the post-turn summary with its status category).
/// - `~/.claude/sessions/<pid>.json`: one file per live Claude Code process, with its
///   `status` (`busy`, `idle`, ...) and the desktop `hostSessionId` it belongs to.
///
/// Navigation goes through the Claude desktop URL scheme:
/// - `claude://code/continue?session=local_...` opens a session,
/// - `claude://code/new?q=...` opens a new session with the prompt filled in.
@MainActor
final class ClaudeCodeMonitor: ObservableObject {
    static let shared = ClaudeCodeMonitor()

    @Published private(set) var items: [ChatActivity] = []
    @Published private(set) var runningCount: Int = 0
    @Published private(set) var waitingCount: Int = 0
    @Published private(set) var completedCount: Int = 0
    @Published private(set) var isAvailable: Bool = false

    var activeCount: Int { runningCount + waitingCount }

    private static let claudeBundleId = "com.anthropic.claudefordesktop"
    private static let dismissedDefaultsKey = "claudeCodeDismissedEdgesV1"

    /// Waiting sessions older than this are treated as abandoned and hidden.
    private static let waitingMaxAge: TimeInterval = 48 * 3600
    /// Unseen finished sessions stay in the strip for at most this long.
    private static let completedMaxAge: TimeInterval = 24 * 3600
    /// A `turnOpenAt` without any activity for this long is treated as a dead turn.
    private static let staleTurnAge: TimeInterval = 30 * 60

    private var pollTimer: Timer?
    private let ioQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.ClaudeCodeMonitor", qos: .utility)
    private var isScanning = false
    /// sessionId -> lastTurnEdgeAt (ms) at the moment the user dismissed the card.
    private var dismissedEdges: [String: Double] = [:]
    /// sessionId -> time the user opened it from the HUD (hides "completed" until Claude records focus).
    private var locallySeenAt: [String: Date] = [:]
    private var lastStatusCycleIdByPhase: [String: String] = [:]

    private nonisolated let reader = ClaudeCodeSessionReader()

    private init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.dismissedDefaultsKey) as? [String: Double] {
            dismissedEdges = saved
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard pollTimer == nil else { return }
        scan()
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
        timer.tolerance = 0.4
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Scanning

    private func scan() {
        guard !isScanning else { return }
        isScanning = true
        let reader = self.reader
        ioQueue.async { [weak self] in
            let snapshot = reader.readSnapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanning = false
                self.apply(snapshot)
            }
        }
    }

    private func apply(_ snapshot: ClaudeCodeSessionReader.Snapshot) {
        isAvailable = snapshot.rootExists
        let now = Date()
        let holdSeconds = HUDSettings.shared.completionHoldSeconds
        var built: [ChatActivity] = []

        for rec in snapshot.records where !rec.isArchived {
            let live = snapshot.liveByHostId[rec.sessionId]
            guard let phase = resolvePhase(rec, live: live, now: now, holdSeconds: holdSeconds) else { continue }
            if let dismissedEdge = dismissedEdges[rec.sessionId], dismissedEdge >= rec.lastTurnEdgeAt, !phase.isActiveRunning {
                continue
            }
            built.append(makeActivity(rec, live: live, phase: phase))
        }

        // Forget dismissals that no longer match any session state
        let knownIds = Set(snapshot.records.map(\.sessionId))
        let prunedDismissed = dismissedEdges.filter { knownIds.contains($0.key) }
        if prunedDismissed.count != dismissedEdges.count {
            dismissedEdges = prunedDismissed
            persistDismissed()
        }
        locallySeenAt = locallySeenAt.filter { now.timeIntervalSince($0.value) < Self.completedMaxAge }

        built.sort { lhs, rhs in
            let l = Self.rank(lhs.phase), r = Self.rank(rhs.phase)
            if l != r { return l < r }
            if lhs.lastModifiedAt != rhs.lastModifiedAt { return lhs.lastModifiedAt > rhs.lastModifiedAt }
            return lhs.id < rhs.id
        }

        if built != items { items = built }
        let running = built.filter { $0.phase == .running || $0.phase == .backgroundTask }.count
        let waiting = built.filter { $0.phase == .waitingForUser }.count
        let completed = built.filter { $0.phase.isCompleted }.count
        if running != runningCount { runningCount = running }
        if waiting != waitingCount { waitingCount = waiting }
        if completed != completedCount { completedCount = completed }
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
        _ rec: ClaudeCodeSessionReader.Record,
        live: ClaudeCodeSessionReader.LiveProcess?,
        now: Date,
        holdSeconds: Int
    ) -> ChatPhase? {
        let liveStatus = live?.status.lowercased() ?? ""
        let lastActivity = Date(timeIntervalSince1970: rec.lastActivityAt / 1000)
        let edge = Date(timeIntervalSince1970: rec.lastTurnEdgeAt / 1000)

        if Self.isWaitingStatus(liveStatus) || rec.interruptedAwaitingPerson {
            return .waitingForUser
        }
        if liveStatus == "busy" || liveStatus.contains("run") || liveStatus.contains("work") {
            return .running
        }
        if live == nil || liveStatus.isEmpty {
            // No live process file: fall back to the desktop record's open-turn marker
            if rec.turnOpenAt != nil && now.timeIntervalSince(lastActivity) < Self.staleTurnAge {
                return .running
            }
        } else if rec.turnOpenAt != nil && liveStatus != "idle" {
            return .running
        }

        let category = rec.summaryCategory?.lowercased() ?? ""
        if category == "blocked" || category.contains("need") || category.contains("wait") {
            if now.timeIntervalSince(lastActivity) < Self.waitingMaxAge {
                return .waitingForUser
            }
            return nil
        }

        // Finished turn the user has not looked at yet
        guard rec.lastTurnEdgeAt > 0, rec.completedTurns > 0 || rec.summaryCategory != nil else { return nil }
        let focusedAfterEdge = rec.lastFocusedAt >= rec.lastTurnEdgeAt
        let seenLocally = (locallySeenAt[rec.sessionId].map { $0 >= edge }) ?? false
        if focusedAfterEdge || seenLocally { return nil }
        let age = now.timeIntervalSince(edge)
        if age > Self.completedMaxAge { return nil }
        if holdSeconds > 0 && age > Double(holdSeconds) { return nil }
        return .completed(finishedAt: edge)
    }

    private static func isWaitingStatus(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.contains("wait") || s.contains("input") || s.contains("permission")
            || s.contains("approval") || s.contains("blocked") || s.contains("ask")
    }

    private func makeActivity(
        _ rec: ClaudeCodeSessionReader.Record,
        live: ClaudeCodeSessionReader.LiveProcess?,
        phase: ChatPhase
    ) -> ChatActivity {
        let title: String = {
            let t = rec.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
            if let n = live?.name, !n.isEmpty { return n }
            return "Claude Code session"
        }()
        let projectName = Self.projectName(for: rec.cwd)
        let needsAction = rec.summaryNeedsAction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = (rec.summaryDetail ?? rec.wrapUpDescription ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let action: String
        let icon: String
        switch phase {
        case .running, .backgroundTask:
            action = "Working..."
            icon = "sparkles"
        case .waitingForUser:
            action = needsAction.isEmpty ? "Needs your input" : needsAction
            icon = "exclamationmark.bubble.fill"
        case .completed:
            action = detail.isEmpty ? "Turn finished" : detail
            icon = "checkmark.circle.fill"
        }

        var chat = ChatActivity(
            id: rec.sessionId,
            title: title,
            projectName: projectName,
            projectId: rec.cwd,
            workspacePath: rec.cwd,
            stepCount: rec.completedTurns,
            activeSubagents: 0,
            currentAction: action,
            actionIcon: icon,
            phase: phase,
            startedAt: rec.turnOpenAt.map { Date(timeIntervalSince1970: $0 / 1000) },
            lastModifiedAt: Date(timeIntervalSince1970: rec.lastActivityAt / 1000),
            appDataDir: ""
        )
        chat.runtimeSource = .claudeCode
        if phase == .waitingForUser, !needsAction.isEmpty {
            chat.pendingQuestionText = needsAction
        }
        if phase.isCompleted {
            chat.summaryText = detail.isEmpty ? nil : detail
            chat.actionNeededText = needsAction.isEmpty ? nil : needsAction
        }
        return chat
    }

    private static func projectName(for cwd: String) -> String {
        if cwd.contains("/Claude/scratch-workspaces/") { return "Scratch" }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? "Claude Code" : name
    }

    // MARK: - Actions

    /// Opens the session in the Claude desktop app.
    func activateConversation(_ chat: ChatActivity) {
        locallySeenAt[chat.id] = Date()
        openSession(id: chat.id)
        scheduleRescan()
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

    /// Opens a new Claude Code session, with `prompt` filled in when given.
    @discardableResult
    func openNewSession(prompt: String? = nil) -> (ok: Bool, error: String?) {
        var comps = URLComponents()
        comps.scheme = "claude"
        comps.host = "code"
        comps.path = "/new"
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            comps.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        }
        guard let url = comps.url else { return (false, "Could not build Claude link") }
        guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
            return (false, "Claude desktop app is not installed")
        }
        let ok = NSWorkspace.shared.open(url)
        return ok ? (true, nil) : (false, "Claude did not open the link")
    }

    /// Hides the card until the session's next turn edge.
    func dismissChat(_ id: String) {
        guard let chat = items.first(where: { $0.id == id }) else { return }
        let edgeMs: Double
        if case .completed(let finishedAt) = chat.phase {
            edgeMs = finishedAt.timeIntervalSince1970 * 1000
        } else {
            edgeMs = chat.lastModifiedAt.timeIntervalSince1970 * 1000
        }
        dismissedEdges[id] = edgeMs
        persistDismissed()
        items.removeAll { $0.id == id }
        recount()
    }

    @discardableResult
    func clearAllCompleted() -> Int {
        let done = items.filter { $0.phase.isCompleted }
        let now = Date()
        for chat in done { locallySeenAt[chat.id] = now }
        items.removeAll { $0.phase.isCompleted }
        recount()
        return done.count
    }

    /// Cycles through sessions of one status category and opens the next one.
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.scan() }
    }

    private func persistDismissed() {
        UserDefaults.standard.set(dismissedEdges, forKey: Self.dismissedDefaultsKey)
    }
}

private extension ChatPhase {
    var isActiveRunning: Bool {
        self == .running || self == .backgroundTask
    }
}

// MARK: - Disk Reader (background queue only)

final class ClaudeCodeSessionReader: @unchecked Sendable {
    struct Record {
        let sessionId: String
        let title: String
        let cwd: String
        let isArchived: Bool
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

    struct LiveProcess {
        let pid: Int32
        let hostSessionId: String
        let status: String
        let name: String
    }

    struct Snapshot {
        var rootExists: Bool
        var records: [Record]
        var liveByHostId: [String: LiveProcess]
    }

    private let fm = FileManager.default
    private let recordsRoot: String
    private let liveRoot: String
    private var recordCache: [String: (mtime: Date, size: Int, record: Record?)] = [:]
    private let lock = NSLock()

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        recordsRoot = "\(home)/Library/Application Support/Claude/claude-code-sessions"
        liveRoot = "\(home)/.claude/sessions"
    }

    func readSnapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        var isDir: ObjCBool = false
        let rootExists = fm.fileExists(atPath: recordsRoot, isDirectory: &isDir) && isDir.boolValue
        return Snapshot(
            rootExists: rootExists,
            records: rootExists ? readRecords() : [],
            liveByHostId: readLiveProcesses()
        )
    }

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
        let interrupted = obj["interruptedAwaitingPerson"]
        return Record(
            sessionId: sessionId,
            title: obj["title"] as? String ?? "",
            cwd: (obj["originCwd"] as? String) ?? (obj["cwd"] as? String) ?? "",
            isArchived: obj["isArchived"] as? Bool ?? false,
            lastFocusedAt: Self.num(obj["lastFocusedAt"]) ?? 0,
            lastActivityAt: Self.num(obj["lastActivityAt"]) ?? 0,
            lastTurnEdgeAt: Self.num(obj["lastTurnEdgeAt"]) ?? 0,
            turnOpenAt: Self.num(obj["turnOpenAt"]),
            completedTurns: Int(Self.num(obj["completedTurns"]) ?? 0),
            interruptedAwaitingPerson: interrupted != nil && !(interrupted is NSNull),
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
