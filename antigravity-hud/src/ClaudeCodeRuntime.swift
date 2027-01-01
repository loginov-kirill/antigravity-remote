import Foundation
import AppKit
import Darwin

// MARK: - Live Official Claude Code CLI (`stream-json` + `stdio` Control Protocol) Runtime

/// Zero-dependency native Swift driver for the installed `claude` CLI on macOS.
///
/// Speaks the exact official Claude Agent SDK NDJSON `stream-json` + `--permission-prompt-tool stdio`
/// protocol directly to `claude`, keeping 100% of the user's real Claude Code harness:
/// - `CLAUDE.md` files (`--setting-sources user,project,local`)
/// - User subscription OAuth login (`Claude Max` / `Pro` / `Team`)
/// - Installed skills, slash commands, hooks, and MCP servers
/// - Live model catalog (`Default`, `Opus`, `Fable`, `Sonnet`, `Haiku`) and effort levels
/// - Interactive `can_use_tool` permission prompts, `AskUserQuestion`, and `ExitPlanMode` approvals
final class ClaudeCodeRuntime: @unchecked Sendable {
    static let shared = ClaudeCodeRuntime()

    struct CatalogModel: Codable, Equatable {
        let value: String
        let displayName: String
        let description: String
        let resolvedModel: String?
        let supportsEffort: Bool
        let supportedEffortLevels: [String]
    }

    struct CatalogCommand: Codable, Equatable {
        let name: String
        let description: String
        let category: String
        let source: String
        let icon: String
    }

    struct RateLimitWindowSnapshot: Codable, Equatable {
        let windowKey: String
        let utilization: Double
        let resetsAtEpochSec: Double?
    }

    struct AccountSnapshot: Codable, Equatable {
        let subscriptionType: String?
        let organization: String?
        let apiProvider: String?
        var status: String?
        var fiveHour: RateLimitWindowSnapshot?
        var sevenDay: RateLimitWindowSnapshot?
        var updatedAtEpochSec: Double
    }

    struct CatalogSnapshot: Codable {
        var models: [CatalogModel]
        var commands: [CatalogCommand]
        var account: AccountSnapshot?
        var fetchedAtEpochSec: Double
    }

    struct QueuedPromptItem: Equatable {
        let id: String
        let text: String
        let attachmentPaths: [String]
        let timestamp: String
    }

    struct PendingToolControl {
        enum Kind {
            case permission
            case question
            case plan
        }
        let requestId: String
        let kind: Kind
        let toolUseId: String
        let toolName: String
        let input: [String: Any]
        let rawSuggestions: [[String: Any]]
        let suggestionLabels: [String]
        let pendingQuestions: [[String: Any]]
        let summaryText: String

        var questionId: String {
            AGYDerive.claudeQuestionId(requestId: requestId, toolUseId: toolUseId)
        }
    }

    struct LiveSessionSnapshot {
        let rawSessionId: String
        let cwd: String
        var titleHint: String
        var isRunningTurn: Bool
        var isWaitingForUser: Bool
        var currentAction: String
        var liveThinking: String
        var liveTools: [String]
        var activeSubagents: Int
        var streamingAssistantText: String
        var optimisticMessages: [[String: Any]]
        var queuedMessages: [QueuedPromptItem]
        var pendingQuestions: [[String: Any]]
        var pendingSummaryText: String?
        var errorText: String?
        var startedAt: Date
        var lastActivityAt: Date
        var finishedTurnAt: Date?
        /// When the pending question was asked. Set for chats that Pod owns.
        var waitingSince: Date? = nil
    }

    private let lock = NSLock()
    /// Guarded by `lock`. True from launch until every detached session was looked at once.
    private var isReattaching = false
    private var sessions: [String: LiveProcessBox] = [:]
    private var catalogCache: CatalogSnapshot?
    private var isProbingCatalog = false
    private var idleReapTimer: DispatchSourceTimer?

    /// Idle warm `claude` processes are closed after 15 minutes of inactivity to keep RAM near 0.
    private static let idleProcessTTL: TimeInterval = 15 * 60

    private let catalogCacheURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("claude_catalog_cache.json")
    }()

    static let fallbackModels: [CatalogModel] = [
        CatalogModel(
            value: "default",
            displayName: "Default",
            description: "Recommended Claude Code model",
            resolvedModel: nil,
            supportsEffort: true,
            supportedEffortLevels: ["low", "medium", "high", "xhigh", "max"]
        ),
        CatalogModel(
            value: "claude-fable-5-1[1m]",
            displayName: "Fable",
            description: "Most capable for your hardest and longest-running tasks",
            resolvedModel: "claude-fable-5-1",
            supportsEffort: true,
            supportedEffortLevels: ["low", "medium", "high", "xhigh", "max"]
        ),
        CatalogModel(
            value: "opus[1m]",
            displayName: "Opus (1M)",
            description: "Opus with 1M context for complex tasks",
            resolvedModel: "claude-opus-5[1m]",
            supportsEffort: true,
            supportedEffortLevels: ["low", "medium", "high", "xhigh", "max"]
        ),
        CatalogModel(
            value: "sonnet",
            displayName: "Sonnet",
            description: "Balanced and efficient for routine tasks",
            resolvedModel: "claude-sonnet-5",
            supportsEffort: true,
            supportedEffortLevels: ["low", "medium", "high", "xhigh", "max"]
        ),
        CatalogModel(
            value: "haiku",
            displayName: "Haiku",
            description: "Fastest for quick answers",
            resolvedModel: nil,
            supportsEffort: false,
            supportedEffortLevels: []
        )
    ]

    static let fallbackCommands: [CatalogCommand] = [
        CatalogCommand(name: "compact", description: "Compact conversation history to free context window.", category: "command", source: "builtin", icon: "arrow.down.right.and.arrow.up.left"),
        CatalogCommand(name: "review", description: "Review recent code changes and git diff.", category: "command", source: "builtin", icon: "magnifyingglass"),
        CatalogCommand(name: "init", description: "Initialize CLAUDE.md project instructions.", category: "command", source: "builtin", icon: "doc.badge.plus"),
        CatalogCommand(name: "plan", description: "Draft an implementation plan before editing files.", category: "command", source: "builtin", icon: "list.bullet.rectangle")
    ]

    private init() {
        if let data = try? Data(contentsOf: catalogCacheURL),
           let decoded = try? JSONDecoder().decode(CatalogSnapshot.self, from: data) {
            catalogCache = decoded
        }
        startIdleReaper()
    }

    // MARK: - Executable & Environment Discovery

    static func findClaudeExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        let candidates = [
            ProcessInfo.processInfo.environment["CLAUDE_PATH"] ?? "",
            "\(home)/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "/usr/bin/claude"
        ]
        for path in candidates where !path.isEmpty && fm.isExecutableFile(atPath: path) {
            return path
        }
        // Fallback: check Claude Desktop's bundled CLI binary if standalone CLI is absent
        let desktopDir = "\(home)/Library/Application Support/Claude/claude-code-fixed"
        if let entries = try? fm.contentsOfDirectory(atPath: desktopDir) {
            for sub in entries.sorted().reversed() {
                let candidate = "\(desktopDir)/\(sub)/claude.app/Contents/MacOS/claude"
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func buildChildEnvironment() -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        // Strip nested-session guards so child `claude` processes never refuse to launch
        env.removeValue(forKey: "CLAUDECODE")
        env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
        env.removeValue(forKey: "CLAUDE_CODE_SSE_PORT")

        let requiredPaths = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged: [String] = []
        var seen = Set<String>()
        for p in requiredPaths + existing where !p.isEmpty && !seen.contains(p) {
            seen.insert(p)
            merged.append(p)
        }
        env["PATH"] = merged.joined(separator: ":")
        env["HOME"] = home
        return env
    }

    // MARK: - Model & Effort Formatting

    // Effort and permission-mode canonicalization lives in `DerivationCore.swift` (`AGYDerive`),
    // which the test runner compiles on its own. Lesson #47: a mobile effort tap sends
    // "<modelId> <effort>", so these names are parsed on every live model change.

    static func canonicalEffort(_ raw: String?) -> String {
        AGYDerive.canonicalEffort(raw)
    }

    static func displayEffort(_ raw: String) -> String {
        AGYDerive.displayEffort(raw)
    }

    static func canonicalPermissionMode(_ raw: String?) -> String {
        AGYDerive.canonicalPermissionMode(raw)
    }


    static func formatCurrentModelLabel(modelSlug: String, effort: String, catalog: [CatalogModel]) -> String {
        let trimmed = modelSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = catalog.first(where: {
            $0.value.caseInsensitiveCompare(trimmed) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame
        })
        let baseName: String = {
            let lowerSlug = (matched?.value ?? trimmed).lowercased()
            let lowerResolved = (matched?.resolvedModel ?? "").lowercased()
            if lowerSlug.isEmpty || lowerSlug == "default" {
                if lowerResolved.contains("fable") { return "Fable" }
                if lowerResolved.contains("opus") { return "Opus 1M" }
                if lowerResolved.contains("sonnet") { return "Sonnet" }
                return "Opus 1M"
            }
            if lowerSlug.contains("fable") { return "Fable" }
            if lowerSlug.contains("opus") { return "Opus 1M" }
            if lowerSlug.contains("sonnet") { return "Sonnet" }
            if lowerSlug.contains("haiku") { return "Haiku" }
            return matched?.displayName ?? trimmed
        }()
        let supportsEff = matched?.supportsEffort ?? (trimmed.lowercased() != "haiku")
        if supportsEff && !effort.isEmpty {
            return "\(baseName) (\(displayEffort(effort)))"
        }
        return baseName
    }

    static func parseModelSelection(_ spec: String, catalog: [CatalogModel]) -> (modelSlug: String, effort: String?) {
        var working = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return ("default", nil) }

        // Lesson #47: mobile sends "<modelId> <effort>" (e.g. "opus[1m] max"), while the HUD's own
        // labels read "Opus 1M (High)" or "Opus 1M · High". All three shapes are parsed in
        // `AGYDerive.splitEffortSuffix`, which the test runner covers directly.
        let split = AGYDerive.splitEffortSuffix(working)
        working = split.base
        let parsedEffort: String? = split.effort

        let lower = working.lowercased()
        if let exact = catalog.first(where: {
            $0.value.lowercased() == lower || $0.displayName.lowercased() == lower
        }) {
            return (exact.value, exact.supportsEffort ? parsedEffort : nil)
        }
        if lower.contains("fable") {
            let slug = catalog.first(where: { $0.value.lowercased().contains("fable") })?.value ?? "claude-fable-5-1[1m]"
            return (slug, parsedEffort)
        }
        if lower.contains("opus") {
            let slug = catalog.first(where: { $0.value.lowercased().contains("opus") })?.value ?? "opus[1m]"
            return (slug, parsedEffort)
        }
        if lower.contains("sonnet") {
            let slug = catalog.first(where: { $0.value.lowercased().contains("sonnet") })?.value ?? "sonnet"
            return (slug, parsedEffort)
        }
        if lower.contains("haiku") {
            let slug = catalog.first(where: { $0.value.lowercased().contains("haiku") })?.value ?? "haiku"
            return (slug, nil)
        }
        if lower == "default" || lower.hasPrefix("default ") {
            return ("default", parsedEffort)
        }
        return (working, parsedEffort)
    }

    // MARK: - Live Catalog Probe (`initialize` Handshake)

    func cachedCatalogSnapshot() -> CatalogSnapshot {
        lock.lock()
        let snap = catalogCache
        lock.unlock()
        if let snap, !snap.models.isEmpty {
            return snap
        }
        return CatalogSnapshot(
            models: Self.fallbackModels,
            commands: Self.fallbackCommands,
            account: nil,
            fetchedAtEpochSec: 0
        )
    }

    func fetchCatalog(forceRefresh: Bool = false) async -> CatalogSnapshot {
        let now = Date().timeIntervalSince1970
        let earlyReturn: CatalogSnapshot? = lock.withLock {
            let existing = catalogCache
            let probing = isProbingCatalog
            if !forceRefresh, let existing, !existing.models.isEmpty, (now - existing.fetchedAtEpochSec) < 900 {
                return existing
            }
            if probing, let existing {
                return existing
            }
            isProbingCatalog = true
            return nil
        }
        if let earlyReturn {
            return earlyReturn
        }

        defer {
            lock.withLock {
                isProbingCatalog = false
            }
        }

        guard let bin = Self.findClaudeExecutable() else {
            return cachedCatalogSnapshot()
        }

        let probed = await Task.detached(priority: .utility) { () -> CatalogSnapshot? in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = ["--output-format", "stream-json", "--verbose", "--input-format", "stream-json"]
            proc.environment = Self.buildChildEnvironment()
            proc.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = Pipe()

            do {
                try proc.run()
            } catch {
                return nil
            }
            defer {
                if proc.isRunning { proc.terminate() }
            }

            let initReq: [String: Any] = [
                "request_id": "probe_init_1",
                "type": "control_request",
                "request": ["subtype": "initialize"]
            ]
            if let reqData = try? JSONSerialization.data(withJSONObject: initReq),
               var line = String(data: reqData, encoding: .utf8) {
                line.append("\n")
                try? inPipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
            }

            let deadline = Date().addingTimeInterval(4.5)
            let fh = outPipe.fileHandleForReading
            var buffer = Data()

            while Date() < deadline {
                let chunk = fh.availableData
                if chunk.isEmpty {
                    if !proc.isRunning { break }
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    continue
                }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    guard !lineData.isEmpty,
                          let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          (obj["type"] as? String) == "control_response",
                          let respWrap = obj["response"] as? [String: Any],
                          let payload = respWrap["response"] as? [String: Any] else {
                        continue
                    }

                    var parsedModels: [CatalogModel] = []
                    if let rawModels = payload["models"] as? [[String: Any]] {
                        for rm in rawModels {
                            let val = (rm["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            guard !val.isEmpty else { continue }
                            let disp = (rm["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? val
                            let desc = (rm["description"] as? String) ?? ""
                            let resolved = rm["resolvedModel"] as? String
                            let supEff = (rm["supportsEffort"] as? Bool) ?? false
                            let effs = (rm["supportedEffortLevels"] as? [String]) ?? (supEff ? ["low", "medium", "high", "xhigh", "max"] : [])
                            parsedModels.append(
                                CatalogModel(
                                    value: val,
                                    displayName: disp,
                                    description: desc,
                                    resolvedModel: resolved,
                                    supportsEffort: supEff,
                                    supportedEffortLevels: effs
                                )
                            )
                        }
                    }

                    var parsedCommands: [CatalogCommand] = []
                    var seenCmd = Set<String>()
                    if let rawCmds = payload["commands"] as? [[String: Any]] {
                        for rc in rawCmds {
                            let name = ((rc["name"] as? String) ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            guard !name.isEmpty, !seenCmd.contains(name) else { continue }
                            seenCmd.insert(name)
                            let desc = (rc["description"] as? String) ?? ""
                            let isMcp = name.hasPrefix("mcp__")
                            let isBuiltin = (rc["builtin"] as? Bool) == true
                            let source = isMcp ? "mcp" : (isBuiltin ? "builtin" : "skill")
                            let category = isBuiltin ? "command" : "skill"
                            let icon = isMcp ? "puzzlepiece.extension" : (isBuiltin ? "command" : "sparkles")
                            parsedCommands.append(
                                CatalogCommand(
                                    name: name,
                                    description: desc,
                                    category: category,
                                    source: source,
                                    icon: icon
                                )
                            )
                        }
                    }

                    // Always ensure core built-in slash commands (/compact, /plan, /review, /init) remain available
                    var mergedCommands: [CatalogCommand] = []
                    for builtin in Self.fallbackCommands where !seenCmd.contains(builtin.name) {
                        seenCmd.insert(builtin.name)
                        mergedCommands.append(builtin)
                    }
                    mergedCommands.append(contentsOf: parsedCommands)

                    var acctSnap: AccountSnapshot? = nil
                    if let acct = payload["account"] as? [String: Any] {
                        acctSnap = AccountSnapshot(
                            subscriptionType: acct["subscriptionType"] as? String,
                            organization: acct["organization"] as? String,
                            apiProvider: acct["apiProvider"] as? String,
                            status: "allowed",
                            fiveHour: nil,
                            sevenDay: nil,
                            updatedAtEpochSec: Date().timeIntervalSince1970
                        )
                    }

                    return CatalogSnapshot(
                        models: parsedModels.isEmpty ? Self.fallbackModels : parsedModels,
                        commands: mergedCommands.isEmpty ? Self.fallbackCommands : mergedCommands,
                        account: acctSnap,
                        fetchedAtEpochSec: Date().timeIntervalSince1970
                    )
                }
            }
            return nil
        }.value

        if let probedSnap = probed {
            let saved: CatalogSnapshot = lock.withLock {
                var fresh = probedSnap
                if let prevAcct = catalogCache?.account {
                    if var acct = fresh.account {
                        acct.fiveHour = acct.fiveHour ?? prevAcct.fiveHour
                        acct.sevenDay = acct.sevenDay ?? prevAcct.sevenDay
                        acct.status = acct.status ?? prevAcct.status
                        fresh.account = acct
                    } else {
                        fresh.account = prevAcct
                    }
                }
                catalogCache = fresh
                return fresh
            }
            saveCatalogCache(saved)
            return saved
        }

        return cachedCatalogSnapshot()
    }

    private func saveCatalogCache(_ snapshot: CatalogSnapshot) {
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: catalogCacheURL, options: .atomic)
        }
    }

    fileprivate func recordRateLimitEvent(_ rawInfo: [String: Any]) {
        let status = (rawInfo["status"] as? String) ?? "allowed"
        let windows = (rawInfo["unifiedWindows"] as? [String: Any]) ?? [:]

        func parseWindow(_ key: String, _ raw: Any?) -> RateLimitWindowSnapshot? {
            guard let dict = raw as? [String: Any] else { return nil }
            let utilNum = (dict["utilization"] as? NSNumber)?.doubleValue
            guard let u = utilNum, u >= 0 else { return nil }
            let frac = min(1.0, u > 1.0 ? u / 100.0 : u)
            var resetSec = (dict["resetsAt"] as? NSNumber)?.doubleValue
            if let r = resetSec, r > 1e12 {
                resetSec = r / 1000.0
            }
            return RateLimitWindowSnapshot(windowKey: key, utilization: frac, resetsAtEpochSec: resetSec)
        }

        let fiveH = parseWindow("5h", windows["five_hour"])
        let sevenD = parseWindow("7d", windows["seven_day"])

        var toPersist: CatalogSnapshot?
        lock.lock()
        var current = catalogCache ?? CatalogSnapshot(
            models: Self.fallbackModels,
            commands: Self.fallbackCommands,
            account: nil,
            fetchedAtEpochSec: 0
        )
        var acct = current.account ?? AccountSnapshot(
            subscriptionType: "Claude Code",
            organization: nil,
            apiProvider: "firstParty",
            status: status,
            fiveHour: nil,
            sevenDay: nil,
            updatedAtEpochSec: Date().timeIntervalSince1970
        )
        acct.status = status
        if let fiveH { acct.fiveHour = fiveH }
        if let sevenD { acct.sevenDay = sevenD }
        acct.updatedAtEpochSec = Date().timeIntervalSince1970
        current.account = acct
        catalogCache = current
        toPersist = current
        lock.unlock()

        if let toPersist {
            saveCatalogCache(toPersist)
        }
    }

    // MARK: - Live Session Snapshots & Lifecycle

    func liveSnapshots() -> [String: LiveSessionSnapshot] {
        lock.lock()
        let boxes = Array(sessions.values)
        lock.unlock()
        var out: [String: LiveSessionSnapshot] = [:]
        for box in boxes {
            out[box.rawSessionId] = box.snapshot()
        }
        return out
    }

    func snapshot(forRawSessionId rawId: String) -> LiveSessionSnapshot? {
        lock.lock()
        let box = sessions[rawId]
        lock.unlock()
        return box?.snapshot()
    }

    /// True while a `claude` process this HUD supervises is attached to the session, even when it
    /// sits idle between turns. `snapshot` alone also answers for sessions that already ended.
    func hasLiveProcess(rawSessionId: String) -> Bool {
        lock.lock()
        let box = sessions[rawSessionId]
        lock.unlock()
        return box?.isProcessAlive ?? false
    }

    func createAndSend(
        cwd: String,
        text: String,
        modelSlug: String,
        effort: String,
        permissionMode: String,
        attachmentPaths: [String] = [],
        titleOverride: String? = nil
    ) async -> (ok: Bool, rawSessionId: String?, error: String?) {
        guard let bin = Self.findClaudeExecutable() else {
            return (false, nil, "Claude Code CLI is not installed on this Mac")
        }
        let sessionUuid = UUID().uuidString.lowercased()
        let cleanTitleOverride = titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let box = LiveProcessBox(
            rawSessionId: sessionUuid,
            cwd: cwd,
            executablePath: bin,
            isResume: false,
            modelSlug: modelSlug,
            effort: effort,
            permissionMode: permissionMode,
            titleHint: (cleanTitleOverride?.isEmpty == false) ? cleanTitleOverride! : Self.deriveShortTitle(from: text)
        )
        lock.withLock {
            sessions[sessionUuid] = box
        }

        let started = box.startIfNeeded()
        guard started.ok else {
            _ = lock.withLock { sessions.removeValue(forKey: sessionUuid) }
            return (false, nil, started.error ?? "Failed to launch Claude Code")
        }

        box.enqueueOrSendUserPrompt(text: text, attachmentPaths: attachmentPaths, forceNow: false)
        notifyMonitorChanged()
        return (true, sessionUuid, nil)
    }

    func sendToSession(
        rawSessionId: String,
        cwd: String,
        text: String,
        modelSlug: String,
        effort: String,
        permissionMode: String,
        forceSend: Bool,
        attachmentPaths: [String] = []
    ) async -> (ok: Bool, error: String?) {
        guard let bin = Self.findClaudeExecutable() else {
            return (false, "Claude Code CLI is not installed on this Mac")
        }
        await waitForReattach()

        var recycledIdleBox: LiveProcessBox? = nil
        let activeBox: LiveProcessBox = lock.withLock {
            if let existing = sessions[rawSessionId], existing.isProcessAlive {
                if existing.canRecycleForEffortChange(targetEffort: effort) {
                    sessions.removeValue(forKey: rawSessionId)
                    recycledIdleBox = existing
                } else {
                    return existing
                }
            } else {
                sessions.removeValue(forKey: rawSessionId)
            }
            let resumed = LiveProcessBox(
                rawSessionId: rawSessionId,
                cwd: cwd,
                executablePath: bin,
                isResume: true,
                modelSlug: modelSlug,
                effort: effort,
                permissionMode: permissionMode,
                titleHint: Self.deriveShortTitle(from: text)
            )
            sessions[rawSessionId] = resumed
            return resumed
        }
        recycledIdleBox?.shutdown()

        let started = activeBox.startIfNeeded()
        guard started.ok else {
            _ = lock.withLock { sessions.removeValue(forKey: rawSessionId) }
            return (false, started.error ?? "Failed to resume Claude Code session")
        }

        if let modelOverride = modelSlug.isEmpty ? nil : modelSlug {
            activeBox.setModelLive(modelOverride)
        }
        if !permissionMode.isEmpty {
            activeBox.setPermissionModeLive(permissionMode)
        }
        activeBox.enqueueOrSendUserPrompt(text: text, attachmentPaths: attachmentPaths, forceNow: forceSend)
        notifyMonitorChanged()
        return (true, nil)
    }

    func answerPending(
        rawSessionId: String,
        answers: [AntigravityMonitor.QuestionAnswerItem],
        action: String,
        questionId: String? = nil
    ) -> AGYDerive.QuestionAnswerResult {
        lock.lock()
        let box = sessions[rawSessionId]
        lock.unlock()
        guard let box else {
            if let refusal = AGYDerive.refusalForAnswer(requestedId: questionId, pendingId: nil) {
                return .refused(refusal)
            }
            return .init(ok: false, error: "No active permission or question is waiting in this Claude Code session")
        }
        let res = box.answerPendingControl(answers: answers, action: action, questionId: questionId)
        notifyMonitorChanged()
        return res
    }

    func stopSession(rawSessionId: String) -> (ok: Bool, error: String?) {
        lock.lock()
        let box = sessions[rawSessionId]
        lock.unlock()
        guard let box else {
            return (true, nil)
        }
        box.interruptTurn()
        notifyMonitorChanged()
        return (true, nil)
    }

    func cancelQueued(rawSessionId: String, text: String) -> (ok: Bool, error: String?) {
        lock.lock()
        let box = sessions[rawSessionId]
        lock.unlock()
        guard let box else { return (false, "No queued message found") }
        let removed = box.removeQueuedMessage(matchingText: text)
        notifyMonitorChanged()
        return removed ? (true, nil) : (false, "Queued message already dispatched")
    }

    func sendQueuedNow(rawSessionId: String, text: String) -> (ok: Bool, error: String?) {
        lock.lock()
        let box = sessions[rawSessionId]
        lock.unlock()
        guard let box else { return (false, "Session is not active") }
        let ok = box.promoteQueuedMessageNow(matchingText: text)
        notifyMonitorChanged()
        return ok ? (true, nil) : (false, "Queued message not found")
    }

    func applyLiveModelPreferences(modelSlug: String, effort: String? = nil, permissionMode: String?) {
        var toRecycle: [LiveProcessBox] = []
        var liveBoxes: [LiveProcessBox] = []
        lock.lock()
        for (sid, box) in Array(sessions) {
            guard box.isProcessAlive else { continue }
            if let effort, !effort.isEmpty, box.canRecycleForEffortChange(targetEffort: effort) {
                sessions.removeValue(forKey: sid)
                toRecycle.append(box)
            } else {
                liveBoxes.append(box)
            }
        }
        lock.unlock()

        for box in toRecycle {
            box.shutdown()
        }
        for box in liveBoxes {
            box.setModelLive(modelSlug)
            if let effort, !effort.isEmpty {
                box.setPendingEffortForNextRestart(effort)
            }
            if let permissionMode, !permissionMode.isEmpty {
                box.setPermissionModeLive(permissionMode)
            }
        }
    }

    // MARK: - Reattaching Detached Sessions After A HUD Restart

    /// One session that was closed out because its `claude` process did not survive.
    struct ClosedOutSession {
        let rawSessionId: String
        let cwd: String
        let titleHint: String
        let finishedAt: Date
        let wasCutOffMidTurn: Bool
        let errorText: String?
    }

    struct ReattachReport {
        var revivedSessionIds: [String] = []
        var closedOut: [ClosedOutSession] = []
    }

    /// Rediscovers every `claude` session that outlived the previous HUD process and re-presents it.
    /// Live sessions are re-adopted with their exact turn state; dead ones are closed out honestly
    /// and their state directory is removed so they can never come back as a ghost "running" chat.
    func reattachDetachedSessions() {
        lock.withLock { isReattaching = true }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let report = self.performReattach()
            self.lock.withLock { self.isReattaching = false }
            guard !report.revivedSessionIds.isEmpty || !report.closedOut.isEmpty else { return }
            Task { @MainActor in
                ClaudeCodeMonitor.shared.applyReattachReport(report)
            }
        }
    }

    /// A message that lands while sessions are being re-adopted would find a reserved slot with no
    /// process behind it, take the session for dead and replace it.
    private func waitForReattach() async {
        let deadline = Date().addingTimeInterval(10)
        while lock.withLock({ isReattaching }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func performReattach() -> ReattachReport {
        let supervisor = ClaudeSessionSupervisor.shared
        supervisor.resumeTerminations()
        supervisor.pruneUnreadableDirectories()
        var report = ReattachReport()
        for meta in supervisor.loadAllMeta() {
            // Reserve the slot before touching the process, so a message arriving from the phone in
            // the same moment cannot spawn a second process for this session id.
            let box = Self.makeBox(from: meta)
            let reserved: Bool = lock.withLock {
                if sessions[meta.sessionId] != nil { return false }
                sessions[meta.sessionId] = box
                return true
            }
            guard reserved else { continue }
            box.restoreIdentity(from: meta)
            if let handle = supervisor.attach(meta: meta) {
                box.adoptDetached(handle: handle, meta: meta)
                report.revivedSessionIds.append(meta.sessionId)
                continue
            }
            if supervisor.hasPipes(sessionId: meta.sessionId), ClaudeSessionSupervisor.recordedProcess(meta) != .gone {
                // Still working, and only reopening its pipe failed. Leave it and its record alone.
                NSLog("[AGY] Could not reattach Claude session %@ (pid %d), keeping its record", meta.sessionId, meta.pid)
                _ = lock.withLock { sessions.removeValue(forKey: meta.sessionId) }
                continue
            }
            report.closedOut.append(closeOutDeadSession(meta: meta, box: box, supervisor: supervisor))
        }
        return report
    }

    private func closeOutDeadSession(
        meta: ClaudeSessionSupervisor.SessionMeta,
        box: LiveProcessBox,
        supervisor: ClaudeSessionSupervisor
    ) -> ClosedOutSession {
        let outcome = supervisor.readFinalOutcome(sessionId: meta.sessionId)
        let finishedAt = outcome.lastLineAt ?? Date(timeIntervalSince1970: meta.updatedAtEpochSec)
        var closingError: String? = outcome.errorText
        if closingError == nil && outcome.wasInterruptedMidTurn {
            closingError = "Stopped before it finished. The transcript holds everything it wrote."
        }
        box.markClosedOut(finishedAt: finishedAt, closingError: closingError)
        // Usually the process is gone and this only clears its directory. One that still runs without
        // its pipe can never be spoken to again, so it is ended rather than forgotten.
        supervisor.terminate(meta)
        return ClosedOutSession(
            rawSessionId: meta.sessionId,
            cwd: meta.cwd,
            titleHint: meta.titleHint,
            finishedAt: finishedAt,
            wasCutOffMidTurn: outcome.wasInterruptedMidTurn,
            errorText: closingError
        )
    }

    private static func makeBox(from meta: ClaudeSessionSupervisor.SessionMeta) -> LiveProcessBox {
        LiveProcessBox(
            rawSessionId: meta.sessionId,
            cwd: meta.cwd,
            executablePath: meta.executablePath,
            isResume: true,
            modelSlug: meta.modelSlug,
            effort: meta.effort,
            permissionMode: meta.permissionMode,
            titleHint: meta.titleHint.isEmpty ? "Claude Code session" : meta.titleHint
        )
    }

    func closeAndRemove(rawSessionId: String) {
        lock.lock()
        let box = sessions.removeValue(forKey: rawSessionId)
        lock.unlock()
        box?.shutdown()
    }

    private func startIdleReaper() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in
            self?.reapIdleProcesses()
        }
        timer.resume()
        idleReapTimer = timer
    }

    private func reapIdleProcesses() {
        let now = Date()
        var toShutdown: [LiveProcessBox] = []
        lock.lock()
        for (id, box) in sessions {
            let snap = box.snapshot()
            if !box.isProcessAlive {
                if !snap.isRunningTurn && !snap.isWaitingForUser && now.timeIntervalSince(snap.lastActivityAt) > 120 {
                    sessions.removeValue(forKey: id)
                }
            } else if !snap.isRunningTurn && !snap.isWaitingForUser && snap.queuedMessages.isEmpty
                        && now.timeIntervalSince(snap.lastActivityAt) > Self.idleProcessTTL {
                sessions.removeValue(forKey: id)
                toShutdown.append(box)
            }
        }
        lock.unlock()
        for box in toShutdown {
            box.shutdown()
        }
    }

    fileprivate func notifyMonitorChanged() {
        Task { @MainActor in
            ClaudeCodeMonitor.shared.triggerImmediateRefresh()
        }
    }

    static func deriveShortTitle(from prompt: String) -> String {
        AGYDerive.deriveShortTitle(from: prompt)
    }
}

// MARK: - Per-Session Live Process Controller

private final class LiveProcessBox: @unchecked Sendable {
    let rawSessionId: String
    let cwd: String
    let executablePath: String
    let isResume: Bool

    private let stateLock = NSLock()
    /// Every frame for this session goes through here, in order. Delivery waits for `claude` to read,
    /// so it must never run on the caller: that is the main actor for Stop and for approvals.
    private let writeQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.ClaudeWrite", qos: .userInitiated)
    /// Set once a frame was cut short. The stream is unusable after that.
    private var writeBroken = false
    private var detached: ClaudeSessionSupervisor.Handle?
    private var childPid: Int32 = 0
    private var childStartedAtSec: Double = 0
    private var isStarted = false
    private var isClosed = false
    private var isReplaying = false
    private var replayAnsweredIds = Set<String>()
    private var reqCounter: Int = 0

    private var modelSlug: String
    private var effort: String
    private var pendingRestartEffort: String? = nil
    private var permissionMode: String
    private var titleHint: String

    private var isRunningTurn = false
    private var currentAction = "Working..."
    private var liveThinking = ""
    private var liveTools: [String] = []
    private var activeSubagentToolIds = Set<String>()
    private var streamingAssistantText = ""
    private var optimisticMessages: [[String: Any]] = []
    private var queuedPrompts: [ClaudeCodeRuntime.QueuedPromptItem] = []
    /// Prompts restored from `meta.json` on reattach, merged back once the stdout replay finishes.
    private var restoredQueue: [ClaudeCodeRuntime.QueuedPromptItem] = []
    private var pendingControl: ClaudeCodeRuntime.PendingToolControl? = nil
    private var errorText: String? = nil
    private var interruptRequestedAt: Date? = nil
    private var forcedPrompt: ClaudeCodeRuntime.QueuedPromptItem? = nil
    private var startedAt = Date()
    private var lastActivityAt = Date()
    private var finishedTurnAt: Date? = nil
    private var lastBroadcastAt: TimeInterval = 0

    private static let inlineImageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    private static let maxInlineImageBytes = 5 * 1024 * 1024

    init(
        rawSessionId: String,
        cwd: String,
        executablePath: String,
        isResume: Bool,
        modelSlug: String,
        effort: String,
        permissionMode: String,
        titleHint: String
    ) {
        self.rawSessionId = rawSessionId
        self.cwd = cwd
        self.executablePath = executablePath
        self.isResume = isResume
        self.modelSlug = modelSlug
        self.effort = effort
        self.permissionMode = permissionMode
        self.titleHint = titleHint
    }

    var isProcessAlive: Bool {
        stateLock.lock()
        let closed = isClosed
        let pid = childPid
        stateLock.unlock()
        guard !closed, pid > 0 else { return false }
        return ClaudeSessionSupervisor.isAlive(pid: pid)
    }

    /// The pid of the detached `claude` process, for diagnostics and the restart guard.
    var detachedPid: Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return childPid
    }

    func snapshot() -> ClaudeCodeRuntime.LiveSessionSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ClaudeCodeRuntime.LiveSessionSnapshot(
            rawSessionId: rawSessionId,
            cwd: cwd,
            titleHint: titleHint,
            isRunningTurn: isRunningTurn,
            isWaitingForUser: pendingControl != nil,
            currentAction: currentAction,
            liveThinking: liveThinking,
            liveTools: liveTools,
            activeSubagents: activeSubagentToolIds.count,
            streamingAssistantText: streamingAssistantText,
            optimisticMessages: optimisticMessages,
            queuedMessages: (forcedPrompt.map { [$0] } ?? []) + queuedPrompts,
            pendingQuestions: AGYDerive.attachQuestionId(
                pendingControl?.questionId,
                to: pendingControl?.pendingQuestions ?? []
            ),
            pendingSummaryText: pendingControl?.summaryText,
            errorText: errorText,
            startedAt: startedAt,
            lastActivityAt: lastActivityAt,
            finishedTurnAt: finishedTurnAt
        )
    }

    func canRecycleForEffortChange(targetEffort: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        // Lesson #47: `claude`'s `control_request` has no `set_effort` subtype, so the only way to
        // change effort is to recycle an idle warm process. Never recycle a busy one.
        guard AGYDerive.effortChangeRequiresRestart(current: effort, target: targetEffort) else { return false }
        return !isRunningTurn && pendingControl == nil && queuedPrompts.isEmpty && forcedPrompt == nil
    }

    func setPendingEffortForNextRestart(_ targetEffort: String) {
        let canonical = ClaudeCodeRuntime.canonicalEffort(targetEffort)
        stateLock.lock()
        defer { stateLock.unlock() }
        if AGYDerive.effortChangeRequiresRestart(current: effort, target: targetEffort) {
            pendingRestartEffort = canonical
        } else {
            pendingRestartEffort = nil
        }
    }

    /// Builds the exact `claude` argument vector for this session's model, effort and permission mode.
    private func buildArguments() -> [String] {
        var args: [String] = [
            "--output-format", "stream-json",
            "--verbose",
            "--input-format", "stream-json",
            "--include-partial-messages",
            "--forward-subagent-text",
            "--permission-prompt-tool", "stdio",
            "--setting-sources", "user,project,local",
            "--allow-dangerously-skip-permissions"
        ]
        let cleanMode = ClaudeCodeRuntime.canonicalPermissionMode(permissionMode)
        args += ["--permission-mode", cleanMode]
        if !modelSlug.isEmpty && modelSlug != "default" {
            args += ["--model", modelSlug]
        }
        if !effort.isEmpty && modelSlug.lowercased() != "haiku" {
            args += ["--effort", ClaudeCodeRuntime.canonicalEffort(effort)]
        }
        if isResume {
            args += ["--resume", rawSessionId]
        } else {
            args += ["--session-id", rawSessionId]
        }
        return args
    }

    private func resolveWorkingDirectory() -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !cwd.isEmpty, cwd.contains("/Claude/scratch-workspaces/"), !fm.fileExists(atPath: cwd) {
            try? fm.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue {
            return cwd
        }
        return fm.homeDirectoryForCurrentUser.path
    }

    /// Snapshot of this session's identity for `meta.json`, so a fresh HUD can find it again.
    private func currentMeta() -> ClaudeSessionSupervisor.SessionMeta {
        stateLock.lock()
        defer { stateLock.unlock() }
        return metaWhileLocked()
    }

    private func metaWhileLocked() -> ClaudeSessionSupervisor.SessionMeta {
        let queued: [ClaudeSessionSupervisor.QueuedPromptRecord] = queuedPrompts.map { item in
            ClaudeSessionSupervisor.QueuedPromptRecord(
                id: item.id,
                text: item.text,
                attachmentPaths: item.attachmentPaths,
                timestamp: item.timestamp
            )
        }
        return ClaudeSessionSupervisor.SessionMeta(
            version: ClaudeSessionSupervisor.metaVersion,
            sessionId: rawSessionId,
            pid: childPid,
            processStartedAtSec: childStartedAtSec,
            cwd: cwd,
            executablePath: executablePath,
            modelSlug: modelSlug,
            effort: effort,
            permissionMode: permissionMode,
            titleHint: titleHint,
            startedAtEpochSec: startedAt.timeIntervalSince1970,
            updatedAtEpochSec: Date().timeIntervalSince1970,
            queuedPrompts: queued
        )
    }

    /// Rewrites `meta.json` so a HUD restart never loses the prompt queue or the live model choice.
    fileprivate func persistMetaSnapshot() {
        stateLock.lock()
        let pid = childPid
        let closed = isClosed
        let replaying = isReplaying
        stateLock.unlock()
        guard pid > 0, !closed, !replaying else { return }
        ClaudeSessionSupervisor.shared.persist(currentMeta())
    }

    func startIfNeeded() -> (ok: Bool, error: String?) {
        stateLock.lock()
        if isStarted, childPid > 0, !isClosed, ClaudeSessionSupervisor.isAlive(pid: childPid) {
            stateLock.unlock()
            return (true, nil)
        }
        isStarted = true
        isClosed = false
        stateLock.unlock()

        let args = buildArguments()
        let workDir = resolveWorkingDirectory()
        let handle: ClaudeSessionSupervisor.Handle
        do {
            handle = try ClaudeSessionSupervisor.shared.spawn(
                sessionId: rawSessionId,
                executablePath: executablePath,
                arguments: args,
                environment: ClaudeCodeRuntime.buildChildEnvironment(),
                cwd: workDir
            )
        } catch {
            stateLock.lock()
            isStarted = false
            stateLock.unlock()
            return (false, String(describing: error))
        }

        stateLock.lock()
        detached = handle
        childPid = handle.pid
        childStartedAtSec = handle.processStartedAtSec
        stateLock.unlock()

        ClaudeSessionSupervisor.shared.persist(currentMeta())
        sendControlRequest(request: ["subtype": "initialize"])
        startDetachedReader(handle: handle, replayUpTo: 0)
        return (true, nil)
    }

    /// Re-adopts a `claude` process that outlived the previous HUD: the stdout stream is replayed
    /// to rebuild exact turn state (running, queued, waiting on a permission prompt) and then tailed.
    func adoptDetached(handle: ClaudeSessionSupervisor.Handle, meta: ClaudeSessionSupervisor.SessionMeta) {
        let replayBoundary = Self.fileSize(atPath: handle.stdoutPath)
        stateLock.lock()
        isStarted = true
        isClosed = false
        detached = handle
        childPid = handle.pid
        childStartedAtSec = handle.processStartedAtSec
        isReplaying = replayBoundary > 0
        replayAnsweredIds = ClaudeSessionSupervisor.shared.answeredRequestIds(sessionId: rawSessionId)
        restoredQueue = meta.queuedPrompts.map { record in
            ClaudeCodeRuntime.QueuedPromptItem(
                id: record.id,
                text: record.text,
                attachmentPaths: record.attachmentPaths,
                timestamp: record.timestamp
            )
        }
        stateLock.unlock()
        startDetachedReader(handle: handle, replayUpTo: replayBoundary)
    }

    static func fileSize(atPath path: String) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[FileAttributeKey.size] as? NSNumber else { return 0 }
        return size.uint64Value
    }

    /// Closes out a session that did not survive, so its turn is reported honestly instead of
    /// hanging on the phone as a silent "running" chat forever.
    func markClosedOut(finishedAt: Date, closingError: String?) {
        stateLock.lock()
        isStarted = true
        isClosed = true
        isRunningTurn = false
        pendingControl = nil
        childPid = 0
        detached = nil
        finishedTurnAt = finishedAt
        lastActivityAt = finishedAt
        errorText = closingError
        currentAction = closingError ?? "Turn finished"
        stateLock.unlock()
    }

    /// Restores the identity of a session recovered from disk, so the phone sees the same card.
    func restoreIdentity(from meta: ClaudeSessionSupervisor.SessionMeta) {
        stateLock.lock()
        startedAt = Date(timeIntervalSince1970: meta.startedAtEpochSec)
        lastActivityAt = Date(timeIntervalSince1970: max(meta.updatedAtEpochSec, meta.startedAtEpochSec))
        if !meta.titleHint.isEmpty {
            titleHint = meta.titleHint
        }
        stateLock.unlock()
    }

    private func nextRequestId() -> String {
        stateLock.lock()
        reqCounter += 1
        let n = reqCounter
        stateLock.unlock()
        return "agy_cc_\(n)"
    }

    private func writeJSONLine(_ obj: [String: Any], completion: (() -> Void)? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              var str = String(data: data, encoding: .utf8) else {
            completion?()
            return
        }
        str.append("\n")
        let bytes = Data(str.utf8)
        writeQueue.async {
            self.deliver(bytes)
            completion?()
        }
    }

    /// Runs on `writeQueue`, which is also where `shutdown` closes the descriptor, so the number can
    /// not be reused by another file while a frame is still being written.
    private func deliver(_ bytes: Data) {
        stateLock.lock()
        let fd = detached?.stdinFD ?? -1
        let pid = childPid
        let usable = !isClosed && !writeBroken && pid > 0
        stateLock.unlock()
        guard usable, fd >= 0, ClaudeSessionSupervisor.isAlive(pid: pid) else { return }

        let delivered = ClaudeSessionSupervisor.shared.write(fd: fd, bytes: bytes) {
            self.isOpen && ClaudeSessionSupervisor.isAlive(pid: pid)
        }
        guard !delivered else { return }

        stateLock.lock()
        // Closed or exited on its own: that path reports the outcome.
        guard !isClosed, ClaudeSessionSupervisor.isAlive(pid: pid) else {
            stateLock.unlock()
            return
        }
        writeBroken = true
        errorText = "Claude Code did not take the message. Send it again."
        currentAction = errorText ?? ""
        let meta = metaWhileLocked()
        stateLock.unlock()
        // The reader sees the exit and closes the turn with the error above.
        ClaudeSessionSupervisor.shared.terminate(meta)
        ClaudeCodeRuntime.shared.notifyMonitorChanged()
    }

    private var isOpen: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !isClosed
    }

    private func sendControlRequest(request: [String: Any]) {
        let frame: [String: Any] = [
            "request_id": nextRequestId(),
            "type": "control_request",
            "request": request
        ]
        writeJSONLine(frame)
    }

    func setModelLive(_ nextModelSlug: String) {
        let clean = nextModelSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.lock()
        let changed = (clean != modelSlug)
        modelSlug = clean
        stateLock.unlock()
        if changed {
            sendControlRequest(request: [
                "subtype": "set_model",
                "model": clean == "default" ? NSNull() : clean
            ])
            persistMetaSnapshot()
        }
    }

    func setPermissionModeLive(_ mode: String) {
        let clean = ClaudeCodeRuntime.canonicalPermissionMode(mode)
        guard !clean.isEmpty else { return }
        stateLock.lock()
        let changed = (clean != permissionMode)
        permissionMode = clean
        stateLock.unlock()
        if changed {
            sendControlRequest(request: [
                "subtype": "set_permission_mode",
                "mode": clean
            ])
            persistMetaSnapshot()
        }
    }

    func enqueueOrSendUserPrompt(text: String, attachmentPaths: [String], forceNow: Bool) {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let nowIso = iso.string(from: Date())

        stateLock.lock()
        let busy = isRunningTurn
        if busy && !forceNow {
            queuedPrompts.append(
                ClaudeCodeRuntime.QueuedPromptItem(
                    id: UUID().uuidString,
                    text: text,
                    attachmentPaths: attachmentPaths,
                    timestamp: nowIso
                )
            )
            lastActivityAt = Date()
            stateLock.unlock()
            persistMetaSnapshot()
            return
        }
        stateLock.unlock()

        if busy && forceNow {
            // The turn is still mid tool call. Interrupt it and hold this prompt until the aborted
            // turn's `result` frame lands: a user frame written into the abort window is dropped.
            let item = ClaudeCodeRuntime.QueuedPromptItem(
                id: UUID().uuidString,
                text: text,
                attachmentPaths: attachmentPaths,
                timestamp: nowIso
            )
            stateLock.lock()
            guard isRunningTurn else {
                // The turn finished between the busy check and here, so just send it.
                stateLock.unlock()
                dispatchUserTurnNow(text: text, attachmentPaths: attachmentPaths, timestampIso: nowIso)
                return
            }
            forcedPrompt = item
            lastActivityAt = Date()
            stateLock.unlock()
            interruptTurn(keepQueue: true)
            scheduleForcedPromptWatchdog(id: item.id)
            return
        }
        dispatchUserTurnNow(text: text, attachmentPaths: attachmentPaths, timestampIso: nowIso)
    }

    /// An `interrupt` is normally answered with a terminal `result` frame in well under a second.
    /// If that frame never arrives the held prompt still goes out instead of being stranded.
    private func scheduleForcedPromptWatchdog(id: String) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            guard let held = self.forcedPrompt, held.id == id, !self.isClosed else {
                self.stateLock.unlock()
                return
            }
            self.forcedPrompt = nil
            self.interruptRequestedAt = nil
            self.stateLock.unlock()
            self.dispatchUserTurnNow(
                text: held.text,
                attachmentPaths: held.attachmentPaths,
                timestampIso: held.timestamp
            )
            ClaudeCodeRuntime.shared.notifyMonitorChanged()
        }
    }

    private func dispatchUserTurnNow(text: String, attachmentPaths: [String], timestampIso: String) {
        stateLock.lock()
        isRunningTurn = true
        errorText = nil
        interruptRequestedAt = nil
        finishedTurnAt = nil
        currentAction = "Thinking..."
        liveThinking = ""
        liveTools = []
        streamingAssistantText = ""
        lastActivityAt = Date()
        if titleHint == "Claude Code session" && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            titleHint = ClaudeCodeRuntime.deriveShortTitle(from: text)
        }
        var mediaList: [[String: Any]] = []
        for path in attachmentPaths {
            let ext = (path as NSString).pathExtension.lowercased()
            let mime = Self.mimeType(forExt: ext)
            let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
            mediaList.append([
                "name": (path as NSString).lastPathComponent,
                "mimeType": mime,
                "url": "/api/chat/cc:\(rawSessionId)/media?path=\(encodedPath)"
            ])
        }
        var optMsg: [String: Any] = [
            "role": "user",
            "text": text,
            "timestamp": timestampIso
        ]
        if !mediaList.isEmpty {
            optMsg["media"] = mediaList
        }
        optimisticMessages.append(optMsg)
        if optimisticMessages.count > 6 {
            optimisticMessages.removeFirst(optimisticMessages.count - 6)
        }
        stateLock.unlock()

        let contentPayload = Self.buildMessageContent(text: text, attachmentPaths: attachmentPaths)
        let frame: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": contentPayload
            ]
        ]
        // `claude` has the frame before the queue is rewritten on disk: a crash in this window
        // duplicates a prompt at worst, while the other order would silently lose one.
        writeJSONLine(frame) { self.persistMetaSnapshot() }
    }

    /// `[ede_diagnostic]` / `[session_crash]` entries are CLI-internal telemetry. The official
    /// stream adapter strips them from `errors[]`, so they must never surface as a chat error card.
    private static func isInternalDiagnostic(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("[ede_diagnostic]") || trimmed.hasPrefix("[session_crash]")
    }

    private static func mimeType(forExt ext: String) -> String {
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }

    private static func buildMessageContent(text: String, attachmentPaths: [String]) -> Any {
        guard !attachmentPaths.isEmpty else { return text }
        var blocks: [[String: Any]] = []
        var fileRefs: [String] = []

        for path in attachmentPaths {
            let ext = (path as NSString).pathExtension.lowercased()
            if inlineImageExts.contains(ext),
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               !data.isEmpty,
               data.count <= maxInlineImageBytes {
                blocks.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": mimeType(forExt: ext),
                        "data": data.base64EncodedString()
                    ]
                ])
            } else {
                fileRefs.append("Attached file: \(path)")
            }
        }

        var combinedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fileRefs.isEmpty {
            let refsJoined = fileRefs.joined(separator: "\n")
            combinedText = combinedText.isEmpty ? refsJoined : "\(combinedText)\n\n\(refsJoined)"
        }
        if !combinedText.isEmpty {
            blocks.append([
                "type": "text",
                "text": combinedText
            ])
        }
        return blocks.isEmpty ? text : blocks
    }

    func removeQueuedMessage(matchingText text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.lock()
        var removed = false
        if let idx = queuedPrompts.firstIndex(where: {
            trimmed.isEmpty || $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }) {
            queuedPrompts.remove(at: idx)
            removed = true
        }
        stateLock.unlock()
        if removed {
            persistMetaSnapshot()
        }
        return removed
    }

    func promoteQueuedMessageNow(matchingText text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.lock()
        guard let idx = queuedPrompts.firstIndex(where: {
            trimmed.isEmpty || $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }) else {
            stateLock.unlock()
            return false
        }
        let item = queuedPrompts.remove(at: idx)
        let busy = isRunningTurn
        if busy { forcedPrompt = item }
        stateLock.unlock()
        persistMetaSnapshot()

        guard busy else {
            dispatchUserTurnNow(text: item.text, attachmentPaths: item.attachmentPaths, timestampIso: item.timestamp)
            return true
        }
        interruptTurn(keepQueue: true)
        scheduleForcedPromptWatchdog(id: item.id)
        return true
    }

    func interruptTurn(keepQueue: Bool = true) {
        stateLock.lock()
        let pending = pendingControl
        pendingControl = nil
        interruptRequestedAt = Date()
        if !keepQueue {
            queuedPrompts.removeAll()
            forcedPrompt = nil
        }
        currentAction = "Stopping..."
        stateLock.unlock()
        if !keepQueue {
            persistMetaSnapshot()
        }

        if let pending {
            ClaudeSessionSupervisor.shared.markAnswered(sessionId: rawSessionId, requestId: pending.requestId)
            sendControlSuccess(
                requestId: pending.requestId,
                payload: [
                    "behavior": "deny",
                    "message": "Interrupted by user.",
                    "toolUseID": pending.toolUseId
                ]
            )
        }
        sendControlRequest(request: ["subtype": "interrupt"])
    }

    /// Ends the session on purpose (idle reap, effort recycle, explicit close) and clears its state
    /// directory, so a reattach on the next HUD launch can never resurrect it as a ghost chat.
    func shutdown() {
        stateLock.lock()
        let meta = metaWhileLocked()
        isClosed = true
        isRunningTurn = false
        pendingControl = nil
        let fd = detached?.stdinFD ?? -1
        childPid = 0
        detached = nil
        stateLock.unlock()

        if fd >= 0 {
            writeQueue.async { close(fd) }
        }
        ClaudeSessionSupervisor.shared.terminate(meta)
    }

    deinit {
        // The box can be dropped without a shutdown (the idle reaper drops boxes whose process is
        // already gone), so the FIFO descriptor is closed here rather than leaked.
        if let fd = detached?.stdinFD, fd >= 0 {
            close(fd)
        }
    }

    // MARK: - Answering `can_use_tool` / `AskUserQuestion` / `ExitPlanMode`

    func answerPendingControl(
        answers: [AntigravityMonitor.QuestionAnswerItem],
        action: String,
        questionId: String? = nil
    ) -> AGYDerive.QuestionAnswerResult {
        stateLock.lock()
        // Checked under the same lock that clears `pendingControl`, so two taps can never both win.
        if let refusal = AGYDerive.refusalForAnswer(requestedId: questionId, pendingId: pendingControl?.questionId) {
            stateLock.unlock()
            return .refused(refusal)
        }
        guard let pending = pendingControl else {
            stateLock.unlock()
            return .init(ok: false, error: "No pending request in this Claude Code session")
        }
        pendingControl = nil
        currentAction = "Working..."
        lastActivityAt = Date()
        stateLock.unlock()
        ClaudeSessionSupervisor.shared.markAnswered(sessionId: rawSessionId, requestId: pending.requestId)

        let isSkip = (action.lowercased() == "skip") || (answers.first?.skip == true)

        switch pending.kind {
        case .question:
            if isSkip {
                sendControlSuccess(
                    requestId: pending.requestId,
                    payload: [
                        "behavior": "deny",
                        "message": "The user skipped this question. Continue with reasonable defaults.",
                        "toolUseID": pending.toolUseId,
                        "decisionClassification": "user_reject"
                    ]
                )
                return .init(ok: true, error: nil)
            }
            var answersMap: [String: String] = [:]
            for (idx, qDict) in pending.pendingQuestions.enumerated() {
                let qText = (qDict["question"] as? String) ?? "Question \(idx + 1)"
                let opts = (qDict["options"] as? [String]) ?? []
                let ans = idx < answers.count ? answers[idx] : answers.first
                var picked: [String] = []
                for optIdx in (ans?.optionIndices ?? []) where optIdx >= 0 && optIdx < opts.count {
                    // Strip description suffix after " · " so Claude gets the clean option label
                    let rawOpt = opts[optIdx]
                    let cleanLabel = rawOpt.components(separatedBy: " · ").first ?? rawOpt
                    picked.append(cleanLabel)
                }
                let writeIn = (ans?.writeIn ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !writeIn.isEmpty {
                    picked.append(writeIn)
                }
                if !picked.isEmpty {
                    answersMap[qText] = picked.joined(separator: ", ")
                }
            }
            var updatedInput = pending.input
            updatedInput["answers"] = answersMap
            sendControlSuccess(
                requestId: pending.requestId,
                payload: [
                    "behavior": "allow",
                    "updatedInput": updatedInput,
                    "toolUseID": pending.toolUseId,
                    "decisionClassification": "user_temporary"
                ]
            )
            return .init(ok: true, error: nil)

        case .plan:
            let first = answers.first
            let writeIn = (first?.writeIn ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosenIdx = first?.optionIndices.first ?? (writeIn.isEmpty ? 0 : 2)
            if isSkip || chosenIdx == 2 || (!writeIn.isEmpty && first?.optionIndices.isEmpty == true) {
                let msg = writeIn.isEmpty
                    ? "The user did not approve the plan yet. Stay in plan mode and ask what should change."
                    : "The user requested changes to the plan: \(writeIn)"
                sendControlSuccess(
                    requestId: pending.requestId,
                    payload: [
                        "behavior": "deny",
                        "message": msg,
                        "toolUseID": pending.toolUseId,
                        "decisionClassification": "user_reject"
                    ]
                )
            } else {
                let targetMode = (chosenIdx == 1) ? "acceptEdits" : "auto"
                sendControlSuccess(
                    requestId: pending.requestId,
                    payload: [
                        "behavior": "allow",
                        "updatedInput": pending.input,
                        "toolUseID": pending.toolUseId,
                        "decisionClassification": "user_temporary",
                        "updatedPermissions": [
                            ["type": "setMode", "mode": targetMode, "destination": "session"]
                        ]
                    ]
                )
            }
            return .init(ok: true, error: nil)

        case .permission:
            let first = answers.first
            let writeIn = (first?.writeIn ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let totalOpts = 1 + pending.rawSuggestions.count + 1 // [Allow once, ...suggestions..., Deny]
            let denyIndex = totalOpts - 1
            let chosenIdx = first?.optionIndices.first ?? (writeIn.isEmpty ? 0 : denyIndex)

            if isSkip || chosenIdx == denyIndex {
                let msg = writeIn.isEmpty ? "The user denied this tool action." : writeIn
                sendControlSuccess(
                    requestId: pending.requestId,
                    payload: [
                        "behavior": "deny",
                        "message": msg,
                        "toolUseID": pending.toolUseId,
                        "decisionClassification": "user_reject"
                    ]
                )
            } else if chosenIdx >= 1 && (chosenIdx - 1) < pending.rawSuggestions.count {
                let suggestion = pending.rawSuggestions[chosenIdx - 1]
                sendControlSuccess(
                    requestId: pending.requestId,
                    payload: [
                        "behavior": "allow",
                        "updatedInput": pending.input,
                        "toolUseID": pending.toolUseId,
                        "decisionClassification": "user_permanent",
                        "updatedPermissions": [suggestion]
                    ]
                )
            } else {
                sendControlSuccess(
                    requestId: pending.requestId,
                    payload: [
                        "behavior": "allow",
                        "updatedInput": pending.input,
                        "toolUseID": pending.toolUseId,
                        "decisionClassification": "user_temporary"
                    ]
                )
            }
            return .init(ok: true, error: nil)
        }
    }

    private func sendControlSuccess(requestId: String, payload: [String: Any]) {
        let frame: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestId,
                "response": payload
            ]
        ]
        writeJSONLine(frame)
    }

    // MARK: - Stdout Stream Reader

    /// Tails the session's append-only `stdout.ndjson`. Bytes already on disk (`replayUpTo`) are
    /// replayed silently to rebuild state after a HUD restart, then the stream continues live.
    private func startDetachedReader(handle: ClaudeSessionSupervisor.Handle, replayUpTo: UInt64) {
        let stdoutPath = handle.stdoutPath
        let stderrPath = handle.stderrPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let fh = FileHandle(forReadingAtPath: stdoutPath) else {
                self?.finishReplayIfNeeded()
                return
            }
            defer { try? fh.close() }
            var buffer = Data()
            var consumed: UInt64 = 0
            var sawFinalDrain = false
            var idleTicks = 0

            while true {
                guard let box = self else { return }
                let chunk = (try? fh.read(upToCount: 1 << 16)) ?? Data()
                if chunk.isEmpty {
                    if box.isProcessAlive {
                        box.finishReplayIfNeeded()
                        // Tailing a file means polling, so an idle session backs off instead of
                        // waking 50 times a second: a streaming turn never reaches the long sleeps.
                        idleTicks += 1
                        Thread.sleep(forTimeInterval: Self.readBackoffSeconds(idleTicks: idleTicks))
                        continue
                    }
                    if sawFinalDrain { break }
                    // The process is gone: take one more pass so the terminal `result` frame that
                    // landed between the last read and the exit is never dropped.
                    sawFinalDrain = true
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                sawFinalDrain = false
                idleTicks = 0
                consumed += UInt64(chunk.count)
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    guard !lineData.isEmpty else { continue }
                    box.handleStdoutLine(lineData)
                }
                if replayUpTo > 0 && consumed >= replayUpTo {
                    box.finishReplayIfNeeded()
                }
            }

            guard let box = self else { return }
            box.finishReplayIfNeeded()
            let errStr = Self.tailText(atPath: stderrPath, maxBytes: 4096)
            box.handleProcessExit(pid: handle.pid, status: box.isClosedNow ? 0 : 1, stderr: errStr)
        }
    }

    /// Leaves replay mode once the pre-existing bytes are parsed, restoring the persisted queue.
    private func finishReplayIfNeeded() {
        stateLock.lock()
        guard isReplaying else {
            stateLock.unlock()
            return
        }
        isReplaying = false
        if !restoredQueue.isEmpty {
            let restored = restoredQueue
            restoredQueue = []
            queuedPrompts.append(contentsOf: restored)
        }
        let shouldDispatch = !isRunningTurn && pendingControl == nil && !queuedPrompts.isEmpty
        var next: ClaudeCodeRuntime.QueuedPromptItem? = nil
        if shouldDispatch {
            next = queuedPrompts.removeFirst()
        }
        stateLock.unlock()

        if let next {
            dispatchUserTurnNow(
                text: next.text,
                attachmentPaths: next.attachmentPaths,
                timestampIso: next.timestamp
            )
        }
        persistMetaSnapshot()
        ClaudeCodeRuntime.shared.notifyMonitorChanged()
    }

    /// 20 ms while the stream is warm, then 100 ms, then 250 ms once the session has been quiet
    /// for a few seconds. A `claude` turn writes constantly, so streaming stays at 20 ms.
    private static func readBackoffSeconds(idleTicks: Int) -> TimeInterval {
        if idleTicks <= 25 { return 0.02 }
        if idleTicks <= 75 { return 0.1 }
        return 0.25
    }

    private static func tailText(atPath path: String, maxBytes: Int) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        guard size > 0 else { return "" }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        let data = (try? fh.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The stream itself says whether a turn is running. After a HUD restart nobody here sent the
    /// prompt, and Claude starts turns of its own when a background task reports back, so without
    /// this a working session looks idle and gets recycled or reaped. `result` clears the flag.
    private func markTurnRunningLocked(frameType: String, isSubagent: Bool) {
        guard !isClosed, !isRunningTurn,
              AGYDerive.claudeFrameMeansTurnRunning(type: frameType, isSubagent: isSubagent) else { return }
        isRunningTurn = true
        finishedTurnAt = nil
        errorText = nil
    }

    private var isClosedNow: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosed
    }

    private func handleStdoutLine(_ lineData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = obj["type"] as? String else { return }

        var shouldNotifyImmediate = false

        switch type {
        case "stream_event":
            let isSubagent = (obj["parent_tool_use_id"] as? String) != nil
            if !isSubagent, let event = obj["event"] as? [String: Any], let evType = event["type"] as? String {
                stateLock.lock()
                markTurnRunningLocked(frameType: type, isSubagent: false)
                lastActivityAt = Date()
                if evType == "content_block_start", let cb = event["content_block"] as? [String: Any] {
                    let cbType = (cb["type"] as? String) ?? ""
                    if cbType == "thinking" {
                        currentAction = "Thinking..."
                    } else if cbType == "text" {
                        currentAction = "Writing..."
                    } else if cbType.hasSuffix("tool_use"), let name = cb["name"] as? String {
                        currentAction = Self.humanToolLabel(toolName: name, input: nil, cwd: cwd)
                    }
                } else if evType == "content_block_delta", let delta = event["delta"] as? [String: Any] {
                    let dType = (delta["type"] as? String) ?? ""
                    if dType == "text_delta", let txt = delta["text"] as? String, !txt.isEmpty {
                        streamingAssistantText += txt
                        currentAction = "Writing..."
                    } else if dType == "thinking_delta", let th = delta["thinking"] as? String, !th.isEmpty {
                        liveThinking += th
                        if liveThinking.count > 6000 {
                            liveThinking = String(liveThinking.suffix(6000))
                        }
                        currentAction = "Thinking..."
                    }
                }
                stateLock.unlock()
            }

        case "assistant":
            let parentToolId = obj["parent_tool_use_id"] as? String
            if let msg = obj["message"] as? [String: Any],
               let blocks = msg["content"] as? [[String: Any]] {
                stateLock.lock()
                markTurnRunningLocked(frameType: type, isSubagent: parentToolId != nil)
                lastActivityAt = Date()
                // Disk JSONL now holds the committed assistant block; clear optimistic user echo
                optimisticMessages.removeAll()
                for block in blocks {
                    let bType = (block["type"] as? String) ?? ""
                    if bType == "tool_use" {
                        let name = (block["name"] as? String) ?? "Tool"
                        let toolId = (block["id"] as? String) ?? ""
                        let input = block["input"] as? [String: Any]
                        let summary = Self.humanToolLabel(toolName: name, input: input, cwd: cwd)
                        if name == "Agent" || name == "Task" {
                            if !toolId.isEmpty { activeSubagentToolIds.insert(toolId) }
                        }
                        if parentToolId == nil {
                            currentAction = summary
                        }
                        if !liveTools.contains(summary) {
                            liveTools.append(summary)
                            if liveTools.count > 8 { liveTools.removeFirst(liveTools.count - 8) }
                        }
                        shouldNotifyImmediate = true
                    } else if bType == "text", parentToolId == nil, let txt = block["text"] as? String, !txt.isEmpty {
                        streamingAssistantText = ""
                    }
                }
                stateLock.unlock()
            }

        case "user":
            if let msg = obj["message"] as? [String: Any],
               let blocks = msg["content"] as? [[String: Any]] {
                stateLock.lock()
                for block in blocks where (block["type"] as? String) == "tool_result" {
                    if let toolUseId = block["tool_use_id"] as? String {
                        activeSubagentToolIds.remove(toolUseId)
                    }
                }
                stateLock.unlock()
            }

        case "control_request":
            guard let reqId = obj["request_id"] as? String,
                  let req = obj["request"] as? [String: Any],
                  (req["subtype"] as? String) == "can_use_tool" else { break }
            let built = Self.buildPendingControl(requestId: reqId, req: req, cwd: cwd)
            stateLock.lock()
            if isReplaying && replayAnsweredIds.contains(reqId) {
                // The previous HUD already answered this prompt before it went away, so replaying
                // it would ask the person a second time for a tool call that is long done.
                stateLock.unlock()
                break
            }
            pendingControl = built
            currentAction = built.summaryText
            lastActivityAt = Date()
            stateLock.unlock()
            shouldNotifyImmediate = true

        case "control_cancel_request":
            if let cancelId = obj["request_id"] as? String {
                stateLock.lock()
                if pendingControl?.requestId == cancelId {
                    pendingControl = nil
                }
                stateLock.unlock()
                shouldNotifyImmediate = true
            }

        case "rate_limit_event":
            let info = (obj["rate_limit_info"] as? [String: Any]) ?? obj
            ClaudeCodeRuntime.shared.recordRateLimitEvent(info)

        case "result":
            let isErr = (obj["is_error"] as? Bool) == true
            let subtype = (obj["subtype"] as? String) ?? ""
            var errMsg: String? = nil
            if isErr || subtype.hasPrefix("error") {
                let rawErrors = (obj["errors"] as? [String]) ?? []
                let visibleErrors = rawErrors.filter { !Self.isInternalDiagnostic($0) }
                if let resTxt = obj["result"] as? String, !resTxt.isEmpty {
                    errMsg = resTxt
                } else if !visibleErrors.isEmpty {
                    errMsg = visibleErrors.joined(separator: "; ")
                } else if rawErrors.isEmpty {
                    errMsg = "Claude Code reported an error (\(subtype))"
                }
            }

            var nextQueued: ClaudeCodeRuntime.QueuedPromptItem? = nil
            var shouldRecycleAfterTurn = false
            stateLock.lock()
            pendingControl = nil
            activeSubagentToolIds.removeAll()
            streamingAssistantText = ""
            liveThinking = ""
            liveTools = []
            optimisticMessages.removeAll()
            lastActivityAt = Date()
            let userStopped = interruptRequestedAt != nil
            interruptRequestedAt = nil
            if userStopped {
                // The turn was aborted on purpose, so the abort report is not a failure to show.
                errMsg = nil
            }
            if let held = forcedPrompt {
                forcedPrompt = nil
                nextQueued = held
            } else if !queuedPrompts.isEmpty && errMsg == nil {
                nextQueued = queuedPrompts.removeFirst()
            } else {
                isRunningTurn = false
                errorText = errMsg
                finishedTurnAt = Date()
                currentAction = errMsg ?? (userStopped ? "Stopped by you" : "Turn finished")
                if pendingRestartEffort != nil {
                    pendingRestartEffort = nil
                    shouldRecycleAfterTurn = true
                }
            }
            stateLock.unlock()

            if let nextQueued {
                dispatchUserTurnNow(
                    text: nextQueued.text,
                    attachmentPaths: nextQueued.attachmentPaths,
                    timestampIso: nextQueued.timestamp
                )
            } else if shouldRecycleAfterTurn {
                shutdown()
            }
            shouldNotifyImmediate = true

        default:
            break
        }

        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let replaying = isReplaying
        let shouldFire = shouldNotifyImmediate || (now - lastBroadcastAt >= 0.35)
        if shouldFire { lastBroadcastAt = now }
        stateLock.unlock()

        // A replay is rebuilding history, not producing news: broadcasting every historical frame
        // would flood the phone with a chat that looks like it is re-running the whole turn.
        if shouldFire && !replaying {
            ClaudeCodeRuntime.shared.notifyMonitorChanged()
        }
    }

    private func handleProcessExit(pid: Int32, status: Int32, stderr: String) {
        stateLock.lock()
        let wasRunning = isRunningTurn
        isRunningTurn = false
        pendingControl = nil
        interruptRequestedAt = nil
        if let stranded = forcedPrompt {
            forcedPrompt = nil
            queuedPrompts.insert(stranded, at: 0)
        }
        activeSubagentToolIds.removeAll()
        streamingAssistantText = ""
        if wasRunning && status != 0 && !isClosed && errorText == nil {
            let tail = stderr.isEmpty ? "Claude Code exited with status \(status)" : String(stderr.suffix(280))
            errorText = tail
            currentAction = tail
        }
        finishedTurnAt = Date()
        stateLock.unlock()
        // The outcome of this session has been reported from here, so its state directory must not
        // be reconciled a second time on the next HUD launch.
        ClaudeSessionSupervisor.shared.discard(sessionId: rawSessionId, pid: pid)
        ClaudeCodeRuntime.shared.notifyMonitorChanged()
    }

    // MARK: - Human-Readable Tool & Permission Formatting

    static func humanToolLabel(toolName: String, input: [String: Any]?, cwd: String) -> String {
        func relPath(_ raw: String?) -> String {
            guard let raw, !raw.isEmpty else { return "" }
            if !cwd.isEmpty && raw.hasPrefix(cwd + "/") {
                return String(raw.dropFirst(cwd.count + 1))
            }
            return (raw as NSString).lastPathComponent
        }

        switch toolName {
        case "Bash":
            if let desc = input?["description"] as? String, !desc.isEmpty {
                return "Bash: \(String(desc.prefix(64)))"
            }
            if let cmd = input?["command"] as? String, !cmd.isEmpty {
                let firstLine = cmd.components(separatedBy: .newlines).first ?? cmd
                return "Bash: \(String(firstLine.prefix(56)))"
            }
            return "Running command"
        case "Read":
            let p = relPath(input?["file_path"] as? String)
            return p.isEmpty ? "Reading file" : "Read \(p)"
        case "Edit", "MultiEdit":
            let p = relPath(input?["file_path"] as? String)
            return p.isEmpty ? "Editing file" : "Edit \(p)"
        case "Write":
            let p = relPath(input?["file_path"] as? String)
            return p.isEmpty ? "Writing file" : "Write \(p)"
        case "Grep":
            let pat = (input?["pattern"] as? String) ?? ""
            return pat.isEmpty ? "Searching code" : "Grep \(String(pat.prefix(36)))"
        case "Glob":
            let pat = (input?["pattern"] as? String) ?? ""
            return pat.isEmpty ? "Finding files" : "Glob \(String(pat.prefix(36)))"
        case "Agent", "Task":
            let desc = (input?["description"] as? String) ?? ""
            return desc.isEmpty ? "Running subagent" : "Subagent: \(String(desc.prefix(48)))"
        case "WebSearch":
            let q = (input?["query"] as? String) ?? ""
            return q.isEmpty ? "Searching web" : "Search: \(String(q.prefix(44)))"
        case "WebFetch":
            return "Fetching web page"
        default:
            if toolName.hasPrefix("mcp__") {
                let parts = toolName.dropFirst(5).components(separatedBy: "__")
                return parts.joined(separator: ": ")
            }
            return toolName
        }
    }

    private static func describePermissionSuggestion(_ suggestion: [String: Any]) -> String {
        let type = (suggestion["type"] as? String) ?? ""
        let dest = (suggestion["destination"] as? String) ?? ""
        let scopeSuffix: String = {
            switch dest {
            case "session", "cliArg": return " for this session"
            case "localSettings", "projectSettings": return " in this project"
            case "userSettings": return " across all projects"
            default: return ""
            }
        }()
        if type == "setMode", let mode = suggestion["mode"] as? String {
            return "Switch to \(mode) mode\(scopeSuffix)"
        }
        if type == "addDirectories", let dirs = suggestion["directories"] as? [String], !dirs.isEmpty {
            return "Allow directory access\(scopeSuffix)"
        }
        if let rules = suggestion["rules"] as? [[String: Any]], let first = rules.first {
            let tName = (first["toolName"] as? String) ?? "tool"
            let content = (first["ruleContent"] as? String) ?? ""
            let label = content.isEmpty ? tName : "\(tName) (\(String(content.prefix(36))))"
            return "Always allow \(label)\(scopeSuffix)"
        }
        return "Always allow\(scopeSuffix)"
    }

    private static func buildPendingControl(
        requestId: String,
        req: [String: Any],
        cwd: String
    ) -> ClaudeCodeRuntime.PendingToolControl {
        let toolName = (req["tool_name"] as? String) ?? "Tool"
        let toolUseId = (req["tool_use_id"] as? String) ?? requestId
        let input = (req["input"] as? [String: Any]) ?? [:]

        if toolName == "AskUserQuestion", let rawQs = input["questions"] as? [[String: Any]], !rawQs.isEmpty {
            var pqList: [[String: Any]] = []
            for (idx, q) in rawQs.enumerated() {
                let qText = (q["question"] as? String) ?? "Question"
                let multi = (q["multiSelect"] as? Bool) == true
                let rawOpts = (q["options"] as? [[String: Any]]) ?? []
                let optLabels: [String] = rawOpts.compactMap { o in
                    let lbl = ((o["label"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !lbl.isEmpty else { return nil }
                    let desc = ((o["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return desc.isEmpty ? lbl : "\(lbl) · \(desc)"
                }
                pqList.append([
                    "index": idx,
                    "question": qText,
                    "isMultiSelect": multi,
                    "options": optLabels
                ])
            }
            let firstQuestion = (pqList.first?["question"] as? String) ?? "Question from Claude Code"
            return ClaudeCodeRuntime.PendingToolControl(
                requestId: requestId,
                kind: .question,
                toolUseId: toolUseId,
                toolName: toolName,
                input: input,
                rawSuggestions: [],
                suggestionLabels: [],
                pendingQuestions: pqList,
                summaryText: firstQuestion
            )
        }

        if toolName == "ExitPlanMode" {
            let planText = ((input["plan"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = planText.isEmpty
                ? "Claude Code finished drafting a plan. Approve to start execution?"
                : "Approve plan?\n\n\(String(planText.prefix(900)))"
            let pq: [String: Any] = [
                "index": 0,
                "question": preview,
                "isMultiSelect": false,
                "options": [
                    "Approve plan (Auto mode)",
                    "Approve plan (Accept file edits)",
                    "Request changes"
                ]
            ]
            return ClaudeCodeRuntime.PendingToolControl(
                requestId: requestId,
                kind: .plan,
                toolUseId: toolUseId,
                toolName: toolName,
                input: input,
                rawSuggestions: [],
                suggestionLabels: [],
                pendingQuestions: [pq],
                summaryText: "Plan ready for approval"
            )
        }

        let summary = humanToolLabel(toolName: toolName, input: input, cwd: cwd)
        let reason = (req["decision_reason"] as? String)
            ?? (req["blocked_path"] as? String).map { "Needs access to \($0)" }
            ?? ""
        let rawSuggestions = ((req["permission_suggestions"] as? [[String: Any]]) ?? []).prefix(3)
        let suggArray = Array(rawSuggestions)
        let suggLabels = suggArray.map { describePermissionSuggestion($0) }

        var options = ["Allow once"]
        options.append(contentsOf: suggLabels)
        options.append("Deny")

        let questionPrompt = reason.isEmpty
            ? "Allow Claude Code to run \(summary)?"
            : "Allow Claude Code to run \(summary)? (\(reason))"

        let pq: [String: Any] = [
            "index": 0,
            "question": questionPrompt,
            "isMultiSelect": false,
            "options": options
        ]
        return ClaudeCodeRuntime.PendingToolControl(
            requestId: requestId,
            kind: .permission,
            toolUseId: toolUseId,
            toolName: toolName,
            input: input,
            rawSuggestions: suggArray,
            suggestionLabels: suggLabels,
            pendingQuestions: [pq],
            summaryText: "Permission needed: \(summary)"
        )
    }
}
