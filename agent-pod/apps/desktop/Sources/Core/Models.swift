import Foundation

// The parts of packages/protocol/src/index.ts this app reads. Decoding is lenient on purpose:
// the protocol only grows, so unknown fields are ignored and missing optional ones get defaults.

enum SessionPhase: String, Sendable, Equatable {
    case idle
    case running
    case waiting
    case completed
    case error
}

extension SessionPhase: Decodable {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        // A phase added later must not break the menu bar; treat it as nothing to report.
        self = SessionPhase(rawValue: raw) ?? .idle
    }
}

struct PodSession: Sendable, Equatable, Decodable {
    let id: String
    let projectId: String
    let title: String
    let phase: SessionPhase
    let pendingRequestCount: Int
    let lastAnswerPreview: String?
    let lastError: String?
    let activity: String?
    let archived: Bool
    let updatedAt: Double

    init(
        id: String,
        projectId: String,
        title: String,
        phase: SessionPhase,
        pendingRequestCount: Int = 0,
        lastAnswerPreview: String? = nil,
        lastError: String? = nil,
        activity: String? = nil,
        archived: Bool = false,
        updatedAt: Double = 0
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.phase = phase
        self.pendingRequestCount = pendingRequestCount
        self.lastAnswerPreview = lastAnswerPreview
        self.lastError = lastError
        self.activity = activity
        self.archived = archived
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectId, title, phase, pendingRequestCount, lastAnswerPreview, lastError, activity, archived, updatedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        projectId = try values.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        phase = try values.decodeIfPresent(SessionPhase.self, forKey: .phase) ?? .idle
        pendingRequestCount = try values.decodeIfPresent(Int.self, forKey: .pendingRequestCount) ?? 0
        lastAnswerPreview = try values.decodeIfPresent(String.self, forKey: .lastAnswerPreview)
        lastError = try values.decodeIfPresent(String.self, forKey: .lastError)
        activity = try values.decodeIfPresent(String.self, forKey: .activity)
        archived = try values.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        updatedAt = try values.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
    }
}

struct PodProject: Sendable, Equatable, Decodable {
    let id: String
    let name: String
}

/// One request that blocks a session on the user. Only the fields useful for a short preview.
struct PodRequest: Sendable, Equatable, Decodable {
    struct Question: Sendable, Equatable, Decodable {
        let question: String?
    }

    let sessionId: String
    let kind: String
    let summary: String?
    let toolName: String?
    let questions: [Question]?

    init(sessionId: String, kind: String, summary: String? = nil, toolName: String? = nil, questions: [Question]? = nil) {
        self.sessionId = sessionId
        self.kind = kind
        self.summary = summary
        self.toolName = toolName
        self.questions = questions
    }

    /// One line describing what the agent is asking for.
    var preview: String? {
        switch kind {
        case "permission":
            if let summary = TextShaper.clean(summary) { return summary }
            if let tool = TextShaper.clean(toolName) { return "Permission needed for \(tool)" }
            return "Permission needed"
        case "question":
            return TextShaper.clean(questions?.first?.question) ?? "The agent has a question"
        case "plan":
            return "A plan is ready for review"
        default:
            return nil
        }
    }
}

/// The notification switches from the daemon settings. Everything defaults to on.
struct PodSettings: Sendable, Equatable, Decodable {
    struct NotifyOn: Sendable, Equatable, Decodable {
        var waiting = true
        var completed = true
        var error = true

        init(waiting: Bool = true, completed: Bool = true, error: Bool = true) {
            self.waiting = waiting
            self.completed = completed
            self.error = error
        }

        private enum CodingKeys: String, CodingKey {
            case waiting, completed, error
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            waiting = try values.decodeIfPresent(Bool.self, forKey: .waiting) ?? true
            completed = try values.decodeIfPresent(Bool.self, forKey: .completed) ?? true
            error = try values.decodeIfPresent(Bool.self, forKey: .error) ?? true
        }
    }

    var desktopNotifications = true
    var notifyOn = NotifyOn()

    init(desktopNotifications: Bool = true, notifyOn: NotifyOn = NotifyOn()) {
        self.desktopNotifications = desktopNotifications
        self.notifyOn = notifyOn
    }

    private enum CodingKeys: String, CodingKey {
        case desktopNotifications, notifyOn
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        desktopNotifications = try values.decodeIfPresent(Bool.self, forKey: .desktopNotifications) ?? true
        notifyOn = try values.decodeIfPresent(NotifyOn.self, forKey: .notifyOn) ?? NotifyOn()
    }
}

struct Snapshot: Sendable, Equatable, Decodable {
    var sessions: [PodSession]
    var projects: [PodProject]
    var requests: [PodRequest]
    var settings: PodSettings

    init(sessions: [PodSession] = [], projects: [PodProject] = [], requests: [PodRequest] = [], settings: PodSettings = PodSettings()) {
        self.sessions = sessions
        self.projects = projects
        self.requests = requests
        self.settings = settings
    }

    private enum CodingKeys: String, CodingKey {
        case sessions, projects, requests, settings
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try values.decode([PodSession].self, forKey: .sessions)
        projects = try values.decodeIfPresent([PodProject].self, forKey: .projects) ?? []
        // Previews are a nicety: a request shape this build does not know must not fail the poll.
        requests = (try? values.decodeIfPresent([PodRequest].self, forKey: .requests)) ?? []
        settings = (try? values.decodeIfPresent(PodSettings.self, forKey: .settings)) ?? PodSettings()
    }
}

struct PingResponse: Sendable, Equatable, Decodable {
    let ok: Bool
    let name: String
    let podVersion: String?
    let protocolVersion: Int?
}

struct PairingInfo: Sendable, Equatable, Decodable {
    struct Link: Sendable, Equatable, Decodable {
        let kind: String
        let url: String
    }

    let links: [Link]

    /// The first link a phone can open. The daemon lists them best first, and "local" only
    /// works on this Mac. The link carries the token, so it must never be logged.
    var bestRemoteLink: String? {
        for link in links where link.kind != "local" {
            guard let components = URLComponents(string: link.url),
                  let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = components.host?.lowercased(), !host.isEmpty,
                  !PairingInfo.localHosts.contains(host)
            else { continue }
            return link.url
        }
        return nil
    }

    private static let localHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
}

/// Small text helpers shared by the menu and the notifications.
enum TextShaper {
    /// Collapses whitespace and returns nil for empty text.
    static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    /// Cleans the text and cuts it to at most `limit` characters, ending in three dots when cut.
    static func shorten(_ text: String?, limit: Int) -> String? {
        guard let cleaned = clean(text) else { return nil }
        guard cleaned.count > limit, limit > 3 else { return cleaned }
        let cut = cleaned.prefix(limit - 3)
        return cut.trimmingCharacters(in: .whitespaces) + "..."
    }
}
