import Foundation

enum AgentEngine: String, CaseIterable, Codable, Identifiable, Hashable {
    case antigravity = "antigravity"
    case claudeCode = "claude_code"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .claudeCode:  return "Claude Code"
        }
    }

    var shortLabel: String {
        switch self {
        case .antigravity: return "AGY"
        case .claudeCode:  return "Claude"
        }
    }

    var opposite: AgentEngine {
        self == .claudeCode ? .antigravity : .claudeCode
    }

    /// Accent used by the engine badge on iPhone, Watch and the chat headers.
    var badgeRGB: (r: Double, g: Double, b: Double) {
        switch self {
        case .antigravity: return (0.28, 0.68, 1.0)
        case .claudeCode:  return (0.94, 0.58, 0.38)
        }
    }

    static func from(_ raw: String?, chatId: String? = nil) -> AgentEngine {
        if let cid = chatId, cid.hasPrefix("cc:") {
            return .claudeCode
        }
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned == "claude_code" || cleaned == "claude" || cleaned == "claudecode" {
            return .claudeCode
        }
        return .antigravity
    }
}

enum ChatColorTag: String, CaseIterable, Codable, Identifiable, Hashable {
    case red
    case orange
    case yellow
    case green
    case blue
    case purple
    case pink

    var id: String { rawValue }

    var label: String {
        switch self {
        case .red:    return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green:  return "Green"
        case .blue:   return "Blue"
        case .purple: return "Purple"
        case .pink:   return "Pink"
        }
    }

    var rgb: (r: Double, g: Double, b: Double) {
        switch self {
        case .red:    return (0.937, 0.267, 0.267)
        case .orange: return (0.976, 0.451, 0.086)
        case .yellow: return (0.918, 0.702, 0.031)
        case .green:  return (0.133, 0.773, 0.369)
        case .blue:   return (0.231, 0.510, 0.965)
        case .purple: return (0.659, 0.333, 0.969)
        case .pink:   return (0.925, 0.282, 0.600)
        }
    }

    static func from(_ raw: String?) -> ChatColorTag? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return ChatColorTag(rawValue: trimmed)
    }
}

struct PhoneOpenChatRequest: Codable, Equatable {
    let seq: Int64
    let chatId: String
    let projectId: String?
    let title: String?
    let category: String?
    let badge: String?
    let tsMs: Int64?
}

/// One Antigravity Desktop client on the Mac (one signed-in account).
///
/// Clients share projects and chat logs, and the Mac routes every action to whichever client
/// already has the chat open, so the phone never has to pick one. This is status only: it shows
/// which accounts are live and lets a stopped client be woken remotely.
struct DesktopClientInfo: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let label: String
    let color: String?
    let account: String?
    let isPrimary: Bool?
    let isRunning: Bool?
    let isFrontmost: Bool?
    let devToolsPort: Int?
    let sharesChats: Bool?

    var accountLabel: String {
        let trimmed = (account ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Not signed in" : trimmed
    }
}

struct WatchStatusResponse: Codable {
    let ok: Bool
    let seq: Int64?
    let hostName: String
    let timestamp: String
    let activeCount: Int
    let runningCount: Int?
    let waitingCount: Int
    let completedCount: Int
    let localPortsCount: Int?
    let activeDevTunnelsCount: Int?
    let tunnelURL: String?
    let tailscaleURL: String?
    let runtimeRole: String?
    let runtimeMode: String?
    let isCloudRuntime: Bool?
    let cloudFallbackURL: String?
    let unavailableMacTools: [String]?
    let claudeCodeAvailable: Bool?
    let defaultEngine: String?
    let claudeCurrentModel: String?
    let claudePermissionMode: String?
    let chats: [WatchChatItem]
    let recentChats: [WatchChatItem]
    let todayChats: [WatchChatItem]?
    let pinnedChats: [WatchChatItem]?
    let labeledChats: [WatchChatItem]?
    let recentChatsTotal: Int?
    let antigravityRecentChatsTotal: Int?
    let claudeRecentChatsTotal: Int?
    let archivedChatsTotal: Int?
    let projects: [WatchProjectGroup]?
    let clients: [DesktopClientInfo]?
    let chatColors: [String: String]?
    let chatDone: [String: Bool]?
    let walkTalkActive: Bool?
    let walkTalkSeq: Int64?
    let phoneOpenRequest: PhoneOpenChatRequest?

    var reportsCloudRuntime: Bool {
        if isCloudRuntime == true { return true }
        if runtimeRole?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "cloud" {
            return true
        }
        let mode = (runtimeMode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mode.contains("cloud") || mode.contains("linux") || mode.contains("hetzner") {
            return true
        }
        return false
    }
}

struct RecentChatsPageResponse: Codable {
    let ok: Bool
    let chats: [WatchChatItem]
    let total: Int
    let offset: Int
    let limit: Int
    let hasMore: Bool
}

struct WatchProjectGroup: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let projectId: String
    let isAutomation: Bool
    let activeCount: Int
    let totalCount: Int?
    let chats: [WatchChatItem]

    var displayTotalCount: Int { totalCount ?? chats.count }

    enum CodingKeys: String, CodingKey {
        case id, name, projectId, isAutomation, activeCount, totalCount, chats
    }

    init(
        id: String,
        name: String,
        projectId: String,
        isAutomation: Bool = false,
        activeCount: Int,
        totalCount: Int?,
        chats: [WatchChatItem]
    ) {
        self.id = id
        self.name = name
        self.projectId = projectId
        self.isAutomation = isAutomation
        self.activeCount = activeCount
        self.totalCount = totalCount
        self.chats = chats
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = try c.decodeIfPresent(String.self, forKey: .name) ?? "Global"
        let decodedPid = try c.decodeIfPresent(String.self, forKey: .projectId) ?? decodedName
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? decodedPid
        self.name = decodedName
        self.projectId = decodedPid
        self.isAutomation = try c.decodeIfPresent(Bool.self, forKey: .isAutomation) ?? false
        self.chats = try c.decodeIfPresent([WatchChatItem].self, forKey: .chats) ?? []
        self.activeCount = try c.decodeIfPresent(Int.self, forKey: .activeCount) ?? self.chats.filter(\.isLiveActive).count
        self.totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount)
    }

    func replacingChats(
        _ nextChats: [WatchChatItem],
        activeCount nextActiveCount: Int,
        totalCount nextTotalCount: Int?
    ) -> WatchProjectGroup {
        WatchProjectGroup(
            id: id,
            name: name,
            projectId: projectId,
            isAutomation: isAutomation,
            activeCount: nextActiveCount,
            totalCount: nextTotalCount,
            chats: nextChats
        )
    }
}

struct WatchChatItem: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let projectName: String
    let projectId: String
    let stepCount: Int
    let activeSubagents: Int
    let currentAction: String
    let actionIcon: String
    let phase: String // "running", "waitingForUser", "backgroundTask", "completed", "idle"
    let startedAt: String
    let lastModifiedAt: String
    let pendingQuestionText: String?
    let errorText: String?
    let summaryText: String?
    let actionNeededText: String?
    let isPinned: Bool?
    let colorTag: String?
    let isDone: Bool?
    let engine: String?
    let questionId: String?
    let pendingQuestionOptions: [String]?
    let pendingQuestionSingleChoice: Bool?

    enum CodingKeys: String, CodingKey {
        case id, title, projectName, projectId, stepCount, activeSubagents
        case currentAction, actionIcon, phase, startedAt, lastModifiedAt
        case pendingQuestionText, errorText, summaryText, actionNeededText
        case isPinned, colorTag, isDone, engine
        case questionId, pendingQuestionOptions, pendingQuestionSingleChoice
    }

    init(
        id: String,
        title: String,
        projectName: String,
        projectId: String,
        stepCount: Int,
        activeSubagents: Int,
        currentAction: String,
        actionIcon: String,
        phase: String,
        startedAt: String,
        lastModifiedAt: String,
        pendingQuestionText: String?,
        errorText: String? = nil,
        summaryText: String? = nil,
        actionNeededText: String? = nil,
        isPinned: Bool? = nil,
        colorTag: String? = nil,
        isDone: Bool? = nil,
        engine: String? = nil,
        questionId: String? = nil,
        pendingQuestionOptions: [String]? = nil,
        pendingQuestionSingleChoice: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.projectId = projectId
        self.stepCount = stepCount
        self.activeSubagents = activeSubagents
        self.currentAction = currentAction
        self.actionIcon = actionIcon
        self.phase = phase
        self.startedAt = startedAt
        self.lastModifiedAt = lastModifiedAt
        self.pendingQuestionText = pendingQuestionText
        self.errorText = errorText
        self.summaryText = summaryText
        self.actionNeededText = actionNeededText
        self.isPinned = isPinned
        self.colorTag = colorTag
        self.isDone = isDone
        self.engine = engine ?? (id.hasPrefix("cc:") ? "claude_code" : "antigravity")
        self.questionId = questionId
        self.pendingQuestionOptions = pendingQuestionOptions
        self.pendingQuestionSingleChoice = pendingQuestionSingleChoice
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try c.decode(String.self, forKey: .id)
        self.id = decodedId
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Chat"
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "Global"
        self.projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        self.stepCount = try c.decodeIfPresent(Int.self, forKey: .stepCount) ?? 0
        self.activeSubagents = try c.decodeIfPresent(Int.self, forKey: .activeSubagents) ?? 0
        self.currentAction = try c.decodeIfPresent(String.self, forKey: .currentAction) ?? ""
        self.actionIcon = try c.decodeIfPresent(String.self, forKey: .actionIcon) ?? "bubble.left"
        self.phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "idle"
        self.startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        self.lastModifiedAt = try c.decodeIfPresent(String.self, forKey: .lastModifiedAt) ?? ""
        self.pendingQuestionText = try c.decodeIfPresent(String.self, forKey: .pendingQuestionText)
        self.errorText = try c.decodeIfPresent(String.self, forKey: .errorText)
        self.summaryText = try c.decodeIfPresent(String.self, forKey: .summaryText)
        self.actionNeededText = try c.decodeIfPresent(String.self, forKey: .actionNeededText)
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned)
        self.colorTag = try c.decodeIfPresent(String.self, forKey: .colorTag)
        self.isDone = try c.decodeIfPresent(Bool.self, forKey: .isDone)
        self.engine = try c.decodeIfPresent(String.self, forKey: .engine)
            ?? (decodedId.hasPrefix("cc:") ? "claude_code" : "antigravity")
        self.questionId = try c.decodeIfPresent(String.self, forKey: .questionId)
        self.pendingQuestionOptions = try c.decodeIfPresent([String].self, forKey: .pendingQuestionOptions)
        self.pendingQuestionSingleChoice = try c.decodeIfPresent(Bool.self, forKey: .pendingQuestionSingleChoice)
    }

    /// The question as this row shows it. Every answer sent from here names it.
    var shownQuestion: QuestionApproval.ShownQuestion {
        QuestionApproval.ShownQuestion(
            questionId: questionId,
            options: pendingQuestionOptions ?? [],
            isSingleChoice: pendingQuestionSingleChoice ?? false
        )
    }

    var pinned: Bool { isPinned ?? false }
    var done: Bool { isDone ?? false }
    var resolvedEngine: AgentEngine { AgentEngine.from(engine, chatId: id) }
    var isClaudeCode: Bool { resolvedEngine == .claudeCode }
    var resolvedColorTag: ChatColorTag? { ChatColorTag.from(colorTag) }
    var hasError: Bool {
        guard let errorText else { return false }
        return !errorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var displaySummary: String? {
        if let raw = summaryText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw != "Idle",
           raw != "Response ready",
           raw != "Archived" {
            let cleaned = ChatOutcomeFormatter.humanizeOutcomeText(raw)
            return cleaned.isEmpty ? raw : cleaned
        }
        if (phase == "completed" || phase == "idle"),
           !hasError {
            let fallback = currentAction.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallback.isEmpty,
               fallback != "Idle",
               fallback != "Response ready",
               fallback != "Archived",
               fallback != "Done ✓" {
                let cleaned = ChatOutcomeFormatter.humanizeOutcomeText(fallback)
                return cleaned.isEmpty ? fallback : cleaned
            }
        }
        return nil
    }
    var displayActionNeeded: String? {
        guard let raw = actionNeededText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let cleaned = ChatOutcomeFormatter.humanizeOutcomeText(raw)
        return cleaned.isEmpty ? raw : cleaned
    }
    var isWaiting: Bool { phase == "waitingForUser" }
    var isRunning: Bool { phase == "running" }
    var isBackgroundTask: Bool { phase == "backgroundTask" }
    var isWorking: Bool { isRunning || isBackgroundTask }
    var isLiveActive: Bool { isRunning || isWaiting || isBackgroundTask }
    var isCompleted: Bool { phase == "completed" }
    var isIdle: Bool { phase == "idle" }

    func withPinned(_ pinned: Bool) -> WatchChatItem {
        WatchChatItem(
            id: id,
            title: title,
            projectName: projectName,
            projectId: projectId,
            stepCount: stepCount,
            activeSubagents: activeSubagents,
            currentAction: currentAction,
            actionIcon: actionIcon,
            phase: phase,
            startedAt: startedAt,
            lastModifiedAt: lastModifiedAt,
            pendingQuestionText: pendingQuestionText,
            errorText: errorText,
            summaryText: summaryText,
            actionNeededText: actionNeededText,
            isPinned: pinned,
            colorTag: colorTag,
            isDone: isDone,
            engine: engine,
            questionId: questionId,
            pendingQuestionOptions: pendingQuestionOptions,
            pendingQuestionSingleChoice: pendingQuestionSingleChoice
        )
    }

    func withColorTag(_ nextColor: String?) -> WatchChatItem {
        WatchChatItem(
            id: id,
            title: title,
            projectName: projectName,
            projectId: projectId,
            stepCount: stepCount,
            activeSubagents: activeSubagents,
            currentAction: currentAction,
            actionIcon: actionIcon,
            phase: phase,
            startedAt: startedAt,
            lastModifiedAt: lastModifiedAt,
            pendingQuestionText: pendingQuestionText,
            errorText: errorText,
            summaryText: summaryText,
            actionNeededText: actionNeededText,
            isPinned: isPinned,
            colorTag: ChatColorTag.from(nextColor)?.rawValue,
            isDone: isDone,
            engine: engine,
            questionId: questionId,
            pendingQuestionOptions: pendingQuestionOptions,
            pendingQuestionSingleChoice: pendingQuestionSingleChoice
        )
    }

    func withDone(_ nextDone: Bool) -> WatchChatItem {
        WatchChatItem(
            id: id,
            title: title,
            projectName: projectName,
            projectId: projectId,
            stepCount: stepCount,
            activeSubagents: activeSubagents,
            currentAction: currentAction,
            actionIcon: actionIcon,
            phase: phase,
            startedAt: startedAt,
            lastModifiedAt: lastModifiedAt,
            pendingQuestionText: pendingQuestionText,
            errorText: errorText,
            summaryText: summaryText,
            actionNeededText: actionNeededText,
            isPinned: isPinned,
            colorTag: colorTag,
            isDone: nextDone,
            engine: engine,
            questionId: questionId,
            pendingQuestionOptions: pendingQuestionOptions,
            pendingQuestionSingleChoice: pendingQuestionSingleChoice
        )
    }

    func withRetrying() -> WatchChatItem {
        WatchChatItem(
            id: id,
            title: title,
            projectName: projectName,
            projectId: projectId,
            stepCount: stepCount,
            activeSubagents: activeSubagents,
            currentAction: "Retrying...",
            actionIcon: "arrow.clockwise",
            phase: "running",
            startedAt: startedAt,
            lastModifiedAt: lastModifiedAt,
            pendingQuestionText: nil,
            errorText: nil,
            summaryText: nil,
            actionNeededText: nil,
            isPinned: isPinned,
            colorTag: colorTag,
            isDone: isDone,
            engine: engine
        )
    }

    var phaseLabel: String {
        if hasError {
            return "Agent terminated due to error"
        }
        switch phase {
        case "waitingForUser": return "Waiting for reply"
        case "running":        return currentAction.isEmpty ? "Working..." : currentAction
        case "backgroundTask": return currentAction.isEmpty ? "Background task" : currentAction
        case "completed":      return "Done ✓"
        default:               return "Recent"
        }
    }
}

enum ChatOutcomeFormatter {
    private static let tldrPrefixes: [String] = [
        "tl;dr", "tldr", "итог", "суть", "коротко", "bottom line", "summary"
    ]

    private static let actionPrefixes: [String] = [
        "от тебя", "что нужно от тебя", "нужно от тебя",
        "action needed", "need from you", "needed from you", "your action", "action"
    ]

    private static let emptyActionPhrases: Set<String> = [
        "none", "nothing", "nothing needed", "no action", "no action needed", "n/a", "-",
        "ничего", "ничего не нужно", "ничего не требуется", "нет"
    ]

    static func parsePrefixedCallout(_ rawLine: String, prefixes: [String], filterEmptyAction: Bool) -> String? {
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
                if emptyActionPhrases.contains(norm)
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

    private static let rawFilesystemPathRegex = try? NSRegularExpression(
        pattern: #"(?:/Users/[^\s,;)\]`"']+|~/[^\s,;)\]`"']+)"#
    )
    private static let leadingCodeFilesRegex = try? NSRegularExpression(
        pattern: #"^(?:в|во|in)\s+(?:файлах?\s+|files?\s+)?(?:\[`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)`?\]\([^)]+\)|`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)(?:#L\d+(?:-L?\d+)?)?`?)(?:\s*(?:,|и|and)\s*(?:\[`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)`?\]\([^)]+\)|`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace|md)(?:#L\d+(?:-L?\d+)?)?`?))*\s+(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let midSentenceSourceFileRegex = try? NSRegularExpression(
        pattern: #"\s+(?:в|во|in)\s+(?:файле\s+|file\s+)?(?:\[`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|plist|xcodeproj|xcworkspace)`?\]\([^)]+\)|`?[\w.-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|plist|xcodeproj|xcworkspace)(?:#L\d+(?:-L?\d+)?)?`?)(?=[,;:.\s]|$)"#,
        options: [.caseInsensitive]
    )
    private static let parenBlockRegex = try? NSRegularExpression(pattern: #"\(([^()]{1,160})\)"#)
    private static let parenSplitRegex = try? NSRegularExpression(pattern: #",\s+"#)
    private static let noiseCodeFileSegRegex = try? NSRegularExpression(
        pattern: #"^(?:\[`?[\w./~-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace)`?\]\([^)]+\)|[\w./~-]+\.(?:swift|py|ts|tsx|js|mjs|cjs|rs|go|java|kt|c|cc|cpp|h|hpp|sql|jsonl|json|yaml|yml|toml|plist|sh|zsh|xcodeproj|xcworkspace)(?:#L\d+(?:-L?\d+)?)?|(?:SKILL|GEMINI|AGENTS|LESSONS_LEARNED)\.md)$"#,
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

    static func humanizeOutcomeText(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var s = input
            .replacingOccurrences(of: "\\$", with: "$")
            .replacingOccurrences(of: "\\+", with: "+")
            .replacingOccurrences(of: "\\_", with: "_")

        if (s.contains("/Users/") || s.contains("~/")), !s.contains("](file://"), let pathRe = rawFilesystemPathRegex {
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

        if s.contains("("), !s.contains("]("), let parenRe = parenBlockRegex {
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

        return s
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseTLDRLine(_ rawLine: String) -> String? {
        guard let parsed = parsePrefixedCallout(rawLine, prefixes: tldrPrefixes, filterEmptyAction: false) else {
            return nil
        }
        let cleaned = humanizeOutcomeText(parsed)
        return cleaned.isEmpty ? parsed : cleaned
    }

    static func parseActionLine(_ rawLine: String) -> String? {
        guard let parsed = parsePrefixedCallout(rawLine, prefixes: actionPrefixes, filterEmptyAction: true) else {
            return nil
        }
        let cleaned = humanizeOutcomeText(parsed)
        return cleaned.isEmpty ? parsed : cleaned
    }

    static func containsExplicitTLDR(_ markdown: String) -> Bool {
        for line in markdown.components(separatedBy: "\n").prefix(12) {
            if parseTLDRLine(line) != nil {
                return true
            }
        }
        return false
    }
}

struct WatchMessageMedia: Codable, Identifiable, Equatable, Hashable {
    let name: String
    let mimeType: String
    let url: String

    var id: String { url }
    var isImage: Bool { mimeType.lowercased().hasPrefix("image/") }

    enum CodingKeys: String, CodingKey {
        case name, mimeType, url
    }

    init(name: String, mimeType: String, url: String) {
        self.name = name
        self.mimeType = mimeType
        self.url = url
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Attachment"
        self.mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "application/octet-stream"
    }
}

/// A line the agent wrote on the way to a tool call: progress, not the reply.
struct WatchWorkNote: Codable, Equatable {
    let text: String
    let timestamp: String
}

struct WatchMessage: Codable, Identifiable, Equatable {
    var id: String { "\(timestamp)-\(role)-\(text.prefix(20))-\(media?.first?.url ?? "")" }
    let role: String // "user" | "assistant"
    /// What was actually said. For a turn that is still working this is empty and `notes` is not.
    let text: String
    let timestamp: String
    let media: [WatchMessageMedia]?
    let notes: [WatchWorkNote]

    var isUser: Bool { role == "user" }
    var attachments: [WatchMessageMedia] { media ?? [] }
    var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Stays the same while the turn grows, unlike `id`, which follows the newest line.
    var workLogId: String { notes.first?.timestamp ?? id }

    enum CodingKeys: String, CodingKey {
        case role, text, timestamp, media, notes, answer
    }

    init(role: String, text: String, timestamp: String, media: [WatchMessageMedia]? = nil, notes: [WatchWorkNote] = []) {
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.media = media
        self.notes = notes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.role = try c.decodeIfPresent(String.self, forKey: .role) ?? "assistant"
        self.timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp) ?? ""
        self.media = try c.decodeIfPresent([WatchMessageMedia].self, forKey: .media)
        self.notes = try c.decodeIfPresent([WatchWorkNote].self, forKey: .notes) ?? []
        // `text` carries notes and reply glued together for older builds; `answer` is the reply.
        let whole = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        let answer = try c.decodeIfPresent(String.self, forKey: .answer)
        self.text = notes.isEmpty ? whole : (answer ?? whole)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encode(text, forKey: .text)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encodeIfPresent(media, forKey: .media)
        if !notes.isEmpty {
            try c.encode(notes, forKey: .notes)
            try c.encode(text, forKey: .answer)
        }
    }
}

struct QueuedMessage: Codable, Identifiable, Equatable {
    var id: String { "\(timestamp)-\(text.prefix(24))" }
    let text: String
    let timestamp: String
}

struct PendingQuestion: Codable, Identifiable, Equatable, Hashable {
    let index: Int
    let question: String
    let isMultiSelect: Bool
    let options: [String]
    /// Shared by every entry of one prompt. Absent when the bridge is older than the app.
    var questionId: String? = nil

    var id: Int { index }
}

struct QuestionAnswerPayload: Codable {
    let optionIndices: [Int]
    let writeIn: String
    let skip: Bool
}

struct AgentErrorInfo: Codable, Equatable, Hashable {
    let title: String
    let message: String
    let stepIndex: Int?
    let timestamp: String?

    enum CodingKeys: String, CodingKey {
        case title, message, stepIndex, timestamp
    }

    init(title: String = "Agent terminated due to error", message: String, stepIndex: Int? = nil, timestamp: String? = nil) {
        self.title = title
        self.message = message
        self.stepIndex = stepIndex
        self.timestamp = timestamp
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Agent terminated due to error"
        self.message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        self.stepIndex = try c.decodeIfPresent(Int.self, forKey: .stepIndex)
        self.timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp)
    }
}

struct MessagesResponse: Codable {
    let ok: Bool
    let chatId: String
    let messages: [WatchMessage]
    let liveThinking: String?
    let liveTools: [String]?
    let queuedMessages: [QueuedMessage]?
    let pendingQuestions: [PendingQuestion]?
    let agentError: AgentErrorInfo?
    let chat: WatchChatItem?
}

struct SendResponse: Codable {
    let ok: Bool
    let chatId: String?
    let engine: String?
    let text: String?
    let transcribedOnly: Bool?
    let pinned: Bool?
    let color: String?
    let done: Bool?
    let error: String?
    let code: String?
}

struct AGYSelectableListItem: Codable, Identifiable, Equatable, Hashable {
    let key: String
    let messageId: String
    let blockId: Int
    let marker: String
    let indentLevel: Int
    let rawMarkdown: String
    let plainText: String

    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, messageId, blockId, marker, indentLevel, rawMarkdown, plainText
    }

    init(
        key: String,
        messageId: String,
        blockId: Int,
        marker: String,
        indentLevel: Int,
        rawMarkdown: String,
        plainText: String
    ) {
        self.key = key
        self.messageId = messageId
        self.blockId = blockId
        self.marker = marker
        self.indentLevel = indentLevel
        self.rawMarkdown = rawMarkdown
        self.plainText = plainText
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.key = try c.decode(String.self, forKey: .key)
        self.messageId = try c.decodeIfPresent(String.self, forKey: .messageId) ?? ""
        self.blockId = try c.decodeIfPresent(Int.self, forKey: .blockId) ?? 0
        self.marker = try c.decodeIfPresent(String.self, forKey: .marker) ?? "•"
        self.indentLevel = try c.decodeIfPresent(Int.self, forKey: .indentLevel) ?? 0
        self.rawMarkdown = try c.decodeIfPresent(String.self, forKey: .rawMarkdown) ?? ""
        self.plainText = try c.decodeIfPresent(String.self, forKey: .plainText) ?? self.rawMarkdown
    }
}

struct DiscoveredMac: Identifiable, Equatable {
    let id: String
    let name: String
    let endpoint: String
}

struct WatchModelOption: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let effort: String?
    let badge: String?

    var displayLabel: String {
        if let effort, !effort.isEmpty {
            return "\(name) · \(effort)"
        }
        return name
    }
}

struct ModelsResponse: Codable {
    let ok: Bool
    let engine: String?
    let currentModel: String?
    let permissionMode: String?
    let models: [WatchModelOption]?
    let claudeAvailable: Bool?
    let claudeCurrentModel: String?
    let claudePermissionMode: String?
    let claudeModels: [WatchModelOption]?
    let error: String?
}

struct SelectModelResponse: Codable {
    let ok: Bool
    let engine: String?
    let defaultEngine: String?
    let currentModel: String?
    let permissionMode: String?
    let error: String?
}

struct WatchSlashCommand: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let description: String
    let category: String?
    let source: String?
    let icon: String?

    var sfSymbolName: String {
        if let icon, !icon.isEmpty { return icon }
        switch category {
        case "command": return "command"
        case "workflow": return "arrow.triangle.branch"
        default: return "chevron.left.forwardslash.chevron.right"
        }
    }

    static let defaultBuiltIns: [WatchSlashCommand] = [
        WatchSlashCommand(id: "cmd:goal", name: "goal", description: "Run until the specified goal is completely finished.", category: "command", source: "", icon: "timer"),
        WatchSlashCommand(id: "cmd:compact", name: "compact", description: "Compact the conversation now (summarize history to free up context).", category: "command", source: "", icon: "arrow.down.right.and.arrow.up.left"),
        WatchSlashCommand(id: "cmd:schedule", name: "schedule", description: "Run an instruction on a recurring schedule or as a one-time timer.", category: "command", source: "", icon: "clock"),
        WatchSlashCommand(id: "cmd:browser", name: "browser", description: "Invoke a browser agent for web tasks.", category: "command", source: "", icon: "globe"),
        WatchSlashCommand(id: "cmd:plan", name: "plan", description: "Plan carefully before executing a task.", category: "command", source: "", icon: "list.bullet.rectangle"),
        WatchSlashCommand(id: "cmd:grill-me", name: "grill-me", description: "Interview me to align on a plan.", category: "command", source: "", icon: "bubble.left.and.text.bubble.right"),
        WatchSlashCommand(id: "cmd:teamwork-preview", name: "teamwork-preview", description: "Invoke a team of agents to autonomously tackle a project.", category: "command", source: "", icon: "person.3"),
        WatchSlashCommand(id: "cmd:learn", name: "learn", description: "Reflect on recent successes or corrections to capture reusable rules.", category: "command", source: "", icon: "lightbulb"),
        WatchSlashCommand(id: "cmd:boost", name: "boost", description: "Deep thinking, strategic planning, and rigorous verification.", category: "command", source: "", icon: "bolt.fill")
    ]

    static let defaultClaudeBuiltIns: [WatchSlashCommand] = [
        WatchSlashCommand(id: "cc:compact", name: "compact", description: "Compact conversation history to save context window.", category: "command", source: "claude", icon: "arrow.down.right.and.arrow.up.left"),
        WatchSlashCommand(id: "cc:review", name: "review", description: "Review code changes and highlight potential bugs.", category: "command", source: "claude", icon: "magnifyingglass"),
        WatchSlashCommand(id: "cc:security-review", name: "security-review", description: "Audit modified code for security vulnerabilities.", category: "command", source: "claude", icon: "lock.shield"),
        WatchSlashCommand(id: "cc:init", name: "init", description: "Initialize or refresh CLAUDE.md project instructions.", category: "command", source: "claude", icon: "doc.badge.gearshape"),
        WatchSlashCommand(id: "cc:pr-comments", name: "pr-comments", description: "Inspect and address pull request review comments.", category: "command", source: "claude", icon: "bubble.left.and.bubble.right")
    ]
}

struct SlashCommandsResponse: Codable {
    let ok: Bool
    let engine: String?
    let commands: [WatchSlashCommand]?
    let claudeCommands: [WatchSlashCommand]?
    let error: String?
}

struct ChatArtifactItem: Codable, Identifiable, Equatable, Hashable {
    let name: String
    let size: Int
    let modifiedAt: String
    var id: String { name }
}

struct ChatArtifactsResponse: Codable {
    let ok: Bool
    let chatId: String?
    let artifacts: [ChatArtifactItem]?
    let error: String?
}

struct ChatArtifactContentResponse: Codable {
    let ok: Bool
    let chatId: String?
    let name: String?
    let content: String?
    let error: String?
}

struct GitDiffFileItem: Codable, Identifiable, Equatable, Hashable {
    let status: String
    let path: String
    var id: String { "\(status):\(path)" }
}

struct ChatGitDiffResponse: Codable {
    let ok: Bool
    let branch: String?
    let workspacePath: String?
    let files: [GitDiffFileItem]?
    let stat: String?
    let diff: String?
    let error: String?
}

struct AccountInfo: Codable, Equatable {
    let name: String
    let email: String
    let planName: String?
    let teamsTier: String?
    let tierName: String?
    let tierDescription: String?
    let avatarBase64: String?
    let availablePromptCredits: Int?
    let monthlyPromptCredits: Int?
    let availableFlowCredits: Int?
    let monthlyFlowCredits: Int?
    let features: [String]?
}

struct ModelQuotaItem: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let efforts: [String]?
    let remainingFraction: Double
    let remainingPercent: Int
    let resetTime: String?
    let tagTitle: String?
    let tagDescription: String?
    let isRecommended: Bool?
}

struct QuotaBucketItem: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let displayName: String?
    let window: String
    let remainingFraction: Double
    let remainingPercent: Int
    let resetTime: String?
    let description: String?
}

struct QuotaGroupItem: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let description: String?
    let buckets: [QuotaBucketItem]
}

struct AccountStatusResponse: Codable, Equatable {
    let ok: Bool
    let account: AccountInfo?
    let modelQuotas: [ModelQuotaItem]?
    let quotaGroups: [QuotaGroupItem]?
    let quotaSummaryDescription: String?
    let fetchedAt: String?
    let error: String?
}

struct LocalPortItem: Codable, Identifiable, Equatable, Hashable {
    var id: Int { port }
    let port: Int
    let pid: Int
    let processName: String
    let displayName: String
    let commandLine: String
    let workingDirectory: String?
    let projectName: String?
    let bindAddress: String
    let isSystem: Bool
    let localURL: String
    let tunnelURL: String?
    let isTunnelStarting: Bool?

    var hasActiveTunnel: Bool {
        if let tunnelURL, !tunnelURL.isEmpty { return true }
        return false
    }
}

struct LocalPortsResponse: Codable {
    let ok: Bool
    let ports: [LocalPortItem]?
    let devCount: Int?
    let totalCount: Int?
    let activeTunnelCount: Int?
    let timestamp: String?
    let error: String?
}

// MARK: - Analytics Models

struct AnalyticsProjectStat: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let newChats: Int
    let activeChats: Int
    let totalMessages: Int
    let userMessages: Int
    let assistantMessages: Int
    let toolSteps: Int
    let totalTokens: Int64
    let sharePercent: Double
}

struct AnalyticsTodaySummary: Codable, Equatable {
    let date: String
    let newChats: Int
    let activeChats: Int
    let totalMessages: Int
    let userMessages: Int
    let assistantMessages: Int
    let agentTurns: Int?
    let toolSteps: Int
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheReadTokens: Int64
    let deltaChatsVsYesterday: Int
    let deltaMessagesVsYesterday: Int
    let deltaUserMessagesVsYesterday: Int?
    let deltaAssistantMessagesVsYesterday: Int?
    let projects: [AnalyticsProjectStat]
}

struct AnalyticsPeriodSummary: Codable, Equatable {
    let newChats: Int
    let activeChats: Int
    let totalMessages: Int
    let userMessages: Int
    let assistantMessages: Int
    let agentTurns: Int?
    let toolSteps: Int
    let inputTokens: Int64
    let outputTokens: Int64
    let cacheReadTokens: Int64
    let avgMessagesPerDay: Double
    let avgUserMessagesPerDay: Double?
    let avgAssistantMessagesPerDay: Double?
    let avgChatsPerDay: Double
    let avgMessagesPerChat: Double
    let avgUserMessagesPerChat: Double?
    let avgAssistantMessagesPerChat: Double?
    let agentToUserRatio: Double?
    let activeDays: Int
}

struct AnalyticsAllTimeSummary: Codable, Equatable {
    let totalChats: Int
    let totalProjects: Int
    let totalSteps: Int
    let totalUserMessages: Int?
    let totalAssistantMessages: Int?
    let totalMessages: Int?
    let totalAgentTurns: Int?
    let totalTokens: Int64?
    let trackedDays: Int?
    let currentStreakDays: Int
    let longestStreakDays: Int
    let peakHour: Int
    let peakHourHasData: Bool?
    let busiestWeekday: String
    let busiestWeekdayHasData: Bool?
}

struct AnalyticsDayBucket: Codable, Identifiable, Equatable, Hashable {
    var id: String { date }
    let date: String
    let weekday: String
    let dayLabel: String
    let newChats: Int
    let activeChats: Int
    let userMessages: Int
    let assistantMessages: Int
    let totalMessages: Int
    let agentTurns: Int?
    let toolSteps: Int
    let totalTokens: Int64
}

struct AnalyticsWeekdayBucket: Codable, Identifiable, Equatable, Hashable {
    var id: Int { weekdayIndex }
    let weekdayIndex: Int
    let label: String
    let avgMessages: Double
    let totalMessages: Int
    let userMessages: Int?
    let assistantMessages: Int?
    let newChats: Int

    var resolvedUserMessages: Int { userMessages ?? 0 }
    var resolvedAssistantMessages: Int { assistantMessages ?? max(0, totalMessages - resolvedUserMessages) }
}

struct AnalyticsHourBucket: Codable, Identifiable, Equatable, Hashable {
    var id: Int { hour }
    let hour: Int
    let messages: Int
    let userMessages: Int?
    let assistantMessages: Int?

    var resolvedUserMessages: Int { userMessages ?? 0 }
    var resolvedAssistantMessages: Int { assistantMessages ?? max(0, messages - resolvedUserMessages) }
}

struct AnalyticsTopChat: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let projectName: String
    let messages: Int
    let userMessages: Int
    let assistantMessages: Int?
    let steps: Int
    let lastModifiedAt: String

    var resolvedAssistantMessages: Int { assistantMessages ?? max(0, messages - userMessages) }
}

struct AnalyticsStorageInfo: Codable, Equatable {
    let persistedOnMac: Bool
    let dbPath: String?
    let dbSizeBytes: Int64?
    let trackedConversations: Int?
    let trackedDays: Int?
    let lastSyncedAt: String?
    let isDegraded: Bool?
    let warning: String?
}

struct AnalyticsResponse: Codable, Equatable {
    let ok: Bool
    let generatedAt: String
    let rangeDays: Int
    let today: AnalyticsTodaySummary
    let period: AnalyticsPeriodSummary
    let allTime: AnalyticsAllTimeSummary
    let daily: [AnalyticsDayBucket]
    let weekdayDistribution: [AnalyticsWeekdayBucket]
    let hourlyDistribution: [AnalyticsHourBucket]
    let projects: [AnalyticsProjectStat]
    let topChats: [AnalyticsTopChat]
    let storage: AnalyticsStorageInfo?
}
