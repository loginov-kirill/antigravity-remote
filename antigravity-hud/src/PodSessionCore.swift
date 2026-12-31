import Foundation

// MARK: - Pod Session Rules (Foundation only, covered by `make test`)
//
// Pod owns Claude Code chats. This file holds every decision the HUD makes about them: what Pod says
// a chat is doing, who may write to it, and how an answer from the phone reads in Pod's protocol
// (`agent-pod/packages/protocol/src/index.ts`). `PodLive.swift` does the listening and the sending.

// MARK: - Who writes to a chat

/// What is known about Pod at the moment somebody replies.
enum PodReach: Equatable {
    /// Forwarding is switched off, or Pod was never set up on this Mac.
    case notUsed
    case unreachable
    /// The phase of the chat, or `nil` when Pod does not have it.
    case reachable(PodPhase?)
}

enum PodRoute: Equatable {
    case pod
    /// The HUD's own runtime, as before Pod.
    case hud
    /// Some process still has the conversation open and nobody here can talk to it.
    case refuse
}

enum PodOwnership {
    /// A conversation has one writer. Two `claude` processes on one session id both append to the same
    /// transcript and neither sees the turns of the other.
    /// - Parameters:
    ///   - hudIsLive: a `claude` process of the HUD is attached to the session.
    ///   - otherProcessIsLive: any other `claude` process has it open. Read from disk, so asked last.
    static func route(
        reach: PodReach,
        hudIsLive: Bool,
        otherProcessIsLive: @autoclosure () -> Bool
    ) -> PodRoute {
        switch reach {
        case .notUsed, .reachable(nil):
            return .hud
        case .reachable(let phase?):
            if phase.isLive { return .pod }
            return hudIsLive ? .hud : .pod
        case .unreachable:
            if hudIsLive { return .hud }
            return otherProcessIsLive() ? .refuse : .hud
        }
    }

    /// The pid named by one `~/.claude/sessions/<pid>.json` marker of this session, busy or not.
    /// `lastSeen` is when the process last wrote it: a process that started later only reuses the pid.
    static func owner(inSessionMarker data: Data, claudeSessionId: String) -> (pid: Int32, lastSeen: Date)? {
        guard let marker = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              !claudeSessionId.isEmpty, (marker["sessionId"] as? String) == claudeSessionId,
              let pid = (marker["pid"] as? NSNumber)?.int32Value, pid > 0,
              let stamp = PodSession.date(marker["updatedAt"]) ?? PodSession.date(marker["startedAt"]) else { return nil }
        return (pid, stamp)
    }
}

// MARK: - What Pod says about a chat

enum PodPhase: String {
    case idle, running, waiting, completed, error

    var isLive: Bool { self == .running || self == .waiting }
}

struct PodQueuedMessage: Equatable {
    let id: String
    let text: String
    let createdAt: Date
}

struct PodSession: Equatable {
    let id: String
    let claudeSessionId: String
    let workspaceId: String
    let title: String
    let phase: PodPhase
    let activity: String
    let subagentCount: Int
    let isArchived: Bool
    let isAutomation: Bool
    let queue: [PodQueuedMessage]
    let lastError: String?
    let completedAt: Date?
    let lastStartedAt: Date?
    let updatedAt: Date

    /// `nil` for sessions of another engine and for chats Claude Code has not named yet.
    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, PodLinkCore.isSessionId(id),
              ((raw["engine"] as? String) ?? "claude") == "claude",
              let claudeId = raw["claudeSessionId"] as? String, !claudeId.isEmpty,
              let phase = (raw["phase"] as? String).flatMap(PodPhase.init(rawValue:)) else { return nil }
        self.id = id
        claudeSessionId = claudeId
        workspaceId = (raw["workspaceId"] as? String) ?? ""
        title = (raw["title"] as? String) ?? ""
        self.phase = phase
        activity = (raw["activity"] as? String) ?? ""
        subagentCount = (raw["subagentCount"] as? NSNumber)?.intValue ?? 0
        isArchived = (raw["archived"] as? Bool) ?? false
        isAutomation = (raw["origin"] as? String) == "automation"
        queue = ((raw["queue"] as? [[String: Any]]) ?? []).compactMap { entry in
            guard let id = entry["id"] as? String, PodLinkCore.isSessionId(id) else { return nil }
            return PodQueuedMessage(
                id: id,
                text: (entry["text"] as? String) ?? "",
                createdAt: Self.date(entry["createdAt"]) ?? .distantPast
            )
        }
        lastError = raw["lastError"] as? String
        completedAt = Self.date(raw["completedAt"])
        lastStartedAt = Self.date(raw["lastStartedAt"])
        updatedAt = Self.date(raw["updatedAt"]) ?? .distantPast
    }

    static func date(_ raw: Any?) -> Date? {
        guard let ms = (raw as? NSNumber)?.doubleValue, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// Queued messages are found by their text, because that is all the phone sends back.
    func queued(matching text: String) -> PodQueuedMessage? {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return queue.first {
            wanted.isEmpty || $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == wanted
        }
    }
}

// MARK: - What Pod waits for

struct PodRequest: Equatable {
    enum Kind: Equatable {
        /// The ids of the "always allow" options, in the order they are offered.
        case permission(suggestionIds: [String])
        case question
        case plan
    }

    struct Prompt: Equatable {
        /// The exact text, which is also the key of its answer.
        let text: String
        /// What the answer carries, one per option.
        let labels: [String]
        /// What the person sees, one per option.
        let options: [String]
        let isMultiSelect: Bool
    }

    let id: String
    let sessionId: String
    let createdAt: Date
    let kind: Kind
    let prompts: [Prompt]
    let summaryText: String

    /// Stays the same for as long as Pod holds the request, also across a HUD restart.
    var questionId: String { "pod:\(id)" }

    /// Worded like the prompts of the HUD's own runtime: the phone recognizes a plan and an approval
    /// by these texts.
    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, PodLinkCore.isSessionId(id),
              let sessionId = raw["sessionId"] as? String else { return nil }
        self.id = id
        self.sessionId = sessionId
        createdAt = PodSession.date(raw["createdAt"]) ?? .distantPast

        switch raw["kind"] as? String {
        case "question":
            let questions = (raw["questions"] as? [[String: Any]]) ?? []
            guard !questions.isEmpty else { return nil }
            kind = .question
            prompts = questions.map { question in
                var labels: [String] = []
                var options: [String] = []
                for option in (question["options"] as? [[String: Any]]) ?? [] {
                    let label = (option["label"] as? String) ?? ""
                    let shown = label.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !shown.isEmpty else { continue }
                    let detail = ((option["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    labels.append(label)
                    options.append(detail.isEmpty ? shown : "\(shown) · \(detail)")
                }
                return Prompt(
                    text: (question["question"] as? String) ?? "",
                    labels: labels,
                    options: options,
                    isMultiSelect: (question["multiSelect"] as? Bool) == true
                )
            }
            summaryText = prompts[0].text.isEmpty ? "Question from Claude Code" : prompts[0].text
        case "plan":
            let plan = ((raw["plan"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let options = ["Approve plan (Auto mode)", "Approve plan (Accept file edits)", "Request changes"]
            kind = .plan
            prompts = [Prompt(
                text: plan.isEmpty
                    ? "Claude Code finished drafting a plan. Approve to start execution?"
                    : "Approve plan?\n\n\(plan.prefix(900))",
                labels: options,
                options: options,
                isMultiSelect: false
            )]
            summaryText = "Plan ready for approval"
        case "permission":
            let suggestions = ((raw["suggestions"] as? [[String: Any]]) ?? []).prefix(3).compactMap { entry -> (id: String, label: String)? in
                guard let id = entry["id"] as? String, let label = entry["label"] as? String else { return nil }
                return (id, label)
            }
            let summary = [raw["summary"], raw["toolName"]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? "a tool"
            let reason = ((raw["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let options = ["Allow once"] + suggestions.map(\.label) + ["Deny"]
            kind = .permission(suggestionIds: suggestions.map(\.id))
            prompts = [Prompt(
                text: "Allow Claude Code to run \(summary)?" + (reason.isEmpty ? "" : " (\(reason))"),
                labels: options,
                options: options,
                isMultiSelect: false
            )]
            summaryText = "Permission needed: \(summary)"
        default:
            return nil
        }
    }

    /// The shape the bridge sends to the phone as `pendingQuestions`.
    var bridgeQuestions: [[String: Any]] {
        prompts.enumerated().map { index, prompt in
            [
                "index": index,
                "question": prompt.text,
                "isMultiSelect": prompt.isMultiSelect,
                "options": prompt.options,
                "questionId": questionId
            ]
        }
    }
}

// MARK: - Answering

/// One answer from the phone, the Watch, the notch or voice.
struct PodAnswer: Equatable {
    var optionIndices: [Int] = []
    var writeIn: String = ""
    var skip: Bool = false
}

/// The body of `POST /api/sessions/:id/requests/:requestId`.
enum PodRequestResponse: Equatable {
    case permission(allow: Bool, suggestionId: String?, message: String?)
    case question([String: String])
    case questionSkipped
    case plan(permissionMode: String?, feedback: String?)

    /// `nil` when nothing was picked. An empty answer must never read as option 0, which is a yes.
    static func make(for request: PodRequest, answers: [PodAnswer], action: String) -> PodRequestResponse? {
        let first = answers.first ?? PodAnswer()
        let isSkip = action.lowercased() == "skip" || first.skip
        let writeIn = first.writeIn.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = writeIn.isEmpty ? nil : writeIn

        switch request.kind {
        case .question:
            if isSkip { return .questionSkipped }
            var out: [String: String] = [:]
            for (prompt, answer) in zip(request.prompts, answers) {
                guard answer.optionIndices.allSatisfy(prompt.labels.indices.contains) else { return nil }
                var picked = answer.optionIndices.map { prompt.labels[$0] }
                let typed = answer.writeIn.trimmingCharacters(in: .whitespacesAndNewlines)
                if !typed.isEmpty { picked.append(typed) }
                if !picked.isEmpty { out[prompt.text] = picked.joined(separator: ", ") }
            }
            return out.isEmpty ? nil : .question(out)

        case .plan:
            if isSkip { return .plan(permissionMode: nil, feedback: note) }
            switch first.optionIndices.first {
            case 0: return .plan(permissionMode: "auto", feedback: nil)
            case 1: return .plan(permissionMode: "acceptEdits", feedback: nil)
            case 2: return .plan(permissionMode: nil, feedback: note)
            case nil: return note.map { .plan(permissionMode: nil, feedback: $0) }
            default: return nil
            }

        case .permission(let suggestionIds):
            if isSkip { return .permission(allow: false, suggestionId: nil, message: note) }
            guard let index = first.optionIndices.first else {
                return note.map { .permission(allow: false, suggestionId: nil, message: $0) }
            }
            if index == 0 { return .permission(allow: true, suggestionId: nil, message: nil) }
            if suggestionIds.indices.contains(index - 1) {
                return .permission(allow: true, suggestionId: suggestionIds[index - 1], message: nil)
            }
            return index == suggestionIds.count + 1 ? .permission(allow: false, suggestionId: nil, message: note) : nil
        }
    }

    var body: [String: Any] {
        switch self {
        case .permission(let allow, let suggestionId, let message):
            var out: [String: Any] = ["kind": "permission", "decision": allow ? "allow" : "deny"]
            if let suggestionId { out["acceptSuggestionIds"] = [suggestionId] }
            if let message { out["message"] = message }
            return out
        case .question(let answers):
            return ["kind": "question", "answers": answers]
        case .questionSkipped:
            return ["kind": "question", "answers": [String: String](), "skipped": true]
        case .plan(let mode, let feedback):
            var out: [String: Any] = ["kind": "plan", "decision": mode == nil ? "reject" : "approve"]
            if let mode { out["permissionMode"] = mode }
            if let feedback { out["feedback"] = feedback }
            return out
        }
    }
}

// MARK: - The HUD's copy of Pod's chats

/// Follows Pod's chats from one snapshot plus the events after it (`/ws/events`). Lean on purpose:
/// projects, terminals, transcripts and Antigravity sessions are dropped while reading.
struct PodMirror {
    enum Change: Int, Comparable {
        case none
        /// An activity line or a title. The next regular scan is soon enough.
        case detail
        /// A phase, a request or the queue: somebody may be waiting to see it.
        case status

        static func < (a: Change, b: Change) -> Bool { a.rawValue < b.rawValue }
    }

    private var sessions: [String: PodSession] = [:]
    private var requests: [String: PodRequest] = [:]
    private var workspacePaths: [String: String] = [:]
    /// When a chat was seen changing its phase, for the ends Pod does not stamp itself.
    private var phaseSeenAt: [String: Date] = [:]
    private var podIdByClaudeId: [String: String] = [:]

    var claudeSessionIds: Dictionary<String, String>.Keys { podIdByClaudeId.keys }

    func session(claudeSessionId: String) -> PodSession? {
        podIdByClaudeId[claudeSessionId].flatMap { sessions[$0] }
    }

    /// Oldest first, so the question on screen stays the same while others queue up behind it.
    func openRequests(of session: PodSession) -> [PodRequest] {
        requests.values
            .filter { $0.sessionId == session.id }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    func workspacePath(of session: PodSession) -> String {
        workspacePaths[session.workspaceId] ?? ""
    }

    /// Takes the body of `GET /api/state`, or the snapshot inside the `hello` frame.
    @discardableResult
    mutating func load(snapshot: [String: Any], now: Date = Date()) -> Bool {
        guard let rawSessions = snapshot["sessions"] as? [[String: Any]] else { return false }
        let before = sessions
        sessions = [:]
        for session in rawSessions.compactMap(PodSession.init) {
            sessions[session.id] = session
            if let old = before[session.id], old.phase != session.phase { phaseSeenAt[session.id] = now }
        }
        phaseSeenAt = phaseSeenAt.filter { sessions[$0.key] != nil }
        requests = [:]
        for request in ((snapshot["requests"] as? [[String: Any]]) ?? []).compactMap(PodRequest.init) {
            requests[request.id] = request
        }
        workspacePaths = [:]
        for workspace in (snapshot["workspaces"] as? [[String: Any]]) ?? [] { noteWorkspace(workspace) }
        reindex()
        return true
    }

    /// One frame of `/ws/events`. `nil` when it is not one.
    mutating func apply(frame data: Data, now: Date = Date()) -> (change: Change, isHello: Bool)? {
        guard let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = frame["event"] as? [String: Any],
              let type = event["type"] as? String else { return nil }
        switch type {
        case "hello":
            guard let snapshot = event["snapshot"] as? [String: Any], load(snapshot: snapshot, now: now) else { return nil }
            return (.status, true)
        case "session.upsert":
            guard let raw = event["session"] as? [String: Any], let id = raw["id"] as? String else { return (.none, false) }
            return (replace(id, with: PodSession(raw), now: now), false)
        case "session.remove":
            guard let id = event["id"] as? String else { return (.none, false) }
            return (replace(id, with: nil, now: now), false)
        case "request.open":
            guard let request = (event["request"] as? [String: Any]).flatMap(PodRequest.init) else { return (.none, false) }
            requests[request.id] = request
            return (sessions[request.sessionId] == nil ? .none : .status, false)
        case "request.close":
            guard let id = event["id"] as? String, let closed = requests.removeValue(forKey: id) else { return (.none, false) }
            return (sessions[closed.sessionId] == nil ? .none : .status, false)
        case "workspace.upsert":
            if let workspace = event["workspace"] as? [String: Any] { noteWorkspace(workspace) }
            return (.none, false)
        default:
            return (.none, false)
        }
    }

    private mutating func noteWorkspace(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, let path = raw["path"] as? String else { return }
        workspacePaths[id] = path
    }

    private mutating func replace(_ id: String, with next: PodSession?, now: Date) -> Change {
        let old = sessions[id]
        guard old != next else { return .none }
        sessions[id] = next
        if let old, let next, old.phase != next.phase { phaseSeenAt[id] = now }
        if next == nil { phaseSeenAt[id] = nil }
        if old?.claudeSessionId != next?.claudeSessionId || old?.isArchived != next?.isArchived
            || old?.phase.isLive != next?.phase.isLive {
            reindex()
        }
        return old?.phase == next?.phase && old?.queue == next?.queue && old?.isArchived == next?.isArchived ? .detail : .status
    }

    /// An import can list one conversation twice. The live copy is the writer, then the one in use.
    private mutating func reindex() {
        func rank(_ s: PodSession) -> Int { (s.phase.isLive ? 2 : 0) + (s.isArchived ? 0 : 1) }
        podIdByClaudeId = [:]
        for session in sessions.values {
            if let id = podIdByClaudeId[session.claudeSessionId], let other = sessions[id],
               (rank(other), other.id) >= (rank(session), session.id) { continue }
            podIdByClaudeId[session.claudeSessionId] = session.id
        }
    }
}

// MARK: - Showing a Pod chat in the HUD

/// Pod's phase in the terms of the HUD's lists.
struct PodDisplay: Equatable {
    var isRunning = false
    var isWaiting = false
    /// When the last turn ended, set only while Pod counts the result as unread or failed.
    var finishedAt: Date?
    var errorText: String?

    /// Nothing to show among the active chats.
    var isQuiet: Bool { !isRunning && !isWaiting && finishedAt == nil }
}

extension PodMirror {
    func display(of session: PodSession) -> PodDisplay {
        switch session.phase {
        case .running: return PodDisplay(isRunning: true)
        case .waiting: return PodDisplay(isWaiting: true)
        case .completed where !session.isArchived:
            return PodDisplay(finishedAt: session.completedAt ?? session.updatedAt)
        case .error where !session.isArchived:
            let error = (session.lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return PodDisplay(finishedAt: failedAt(session), errorText: error.isEmpty ? "The last turn failed" : error)
        case .idle, .completed, .error: return PodDisplay()
        }
    }

    /// A turn cut off by a daemon restart has no end time of its own, only the one of the turn before.
    private func failedAt(_ session: PodSession) -> Date {
        let started = session.lastStartedAt ?? .distantPast
        if let completed = session.completedAt, completed >= started { return completed }
        return phaseSeenAt[session.id] ?? session.lastStartedAt ?? session.updatedAt
    }

    /// Whether the transcript kept growing after Pod's last word on the chat: somebody continued it in
    /// Terminal or Claude Desktop, and only the transcript can tell how that goes.
    static func transcriptMovedOn(session: PodSession, transcriptModifiedAt: Date) -> Bool {
        !session.phase.isLive
            && transcriptModifiedAt.timeIntervalSince(max(session.updatedAt, session.completedAt ?? .distantPast)) > 15
    }
}

// MARK: - Sending

/// What came of a request that went to Pod.
struct PodForwardOutcome: Equatable {
    var ok: Bool
    var error: String?
    /// One of `AGYDerive.QuestionRefusal`, when nothing was touched because the question is gone.
    var code: String?
    /// No confirmation came back. The message may be in the chat, so nobody may send it again unasked.
    var mayHaveArrived = false

    static let done = PodForwardOutcome(ok: true)

    static func failed(_ error: String) -> PodForwardOutcome { .init(ok: false, error: error) }

    static let unconfirmed = PodForwardOutcome(
        ok: false,
        error: "The cockpit did not confirm in time. It may have received this, check the chat before sending it again.",
        mayHaveArrived: true
    )

    static let nothingWaiting = PodForwardOutcome.failed("No permission or question is waiting in this chat")

    static let busyElsewhere = PodForwardOutcome.failed(
        "The cockpit is not answering and another Claude Code process still has this chat open, nothing was sent"
    )

    static func refused(_ refusal: AGYDerive.QuestionRefusal) -> PodForwardOutcome {
        .init(ok: false, error: refusal.message, code: refusal.rawValue)
    }

    var asAnswer: AGYDerive.QuestionAnswerResult {
        .init(
            ok: ok,
            error: error,
            code: code,
            mayHaveArrived: mayHaveArrived,
            questionWasOpen: !ok && self != .nothingWaiting
        )
    }
}

enum PodTransport {
    /// Errors raised before a connection exists. Everything else, a timeout above all, leaves open
    /// whether the request arrived.
    static func provesNothingWasSent(_ code: URLError.Code) -> Bool {
        switch code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed,
             .badURL, .unsupportedURL, .appTransportSecurityRequiresSecureConnection:
            return true
        default:
            return false
        }
    }

    /// The daemon's error format: `{"error": {"code": ..., "message": ...}}`.
    static func errorMessage(from body: Data) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let message = ((object?["error"] as? [String: Any])?["message"] as? String) ?? ""
        return message.isEmpty ? nil : String(message.prefix(400))
    }

    /// Pause before the next attempt to listen, after this many failures in a row.
    static func retryDelay(afterFailures count: Int) -> TimeInterval {
        min(30, pow(2, Double(min(max(count, 0), 5))))
    }

    static func messageBody(text: String, force: Bool, attachments: [[String: Any]]) -> [String: Any] {
        var body: [String: Any] = ["text": text]
        if !attachments.isEmpty { body["attachments"] = attachments }
        // Without it Pod queues the message while a turn runs, which is what the HUD does too.
        if force { body["delivery"] = "now" }
        return body
    }

    static let maxAttachments = 20
    /// The daemon takes 48 MB per request, and base64 adds a third.
    static let maxAttachmentBytes = 30 * 1024 * 1024

    /// Which files travel inside the message. The rest is named by path, like the HUD does it: Pod runs
    /// on the same Mac and Claude Code can read them there.
    static func splitAttachments(_ files: [(path: String, size: Int)]) -> (inline: [String], byPath: [String]) {
        var budget = maxAttachmentBytes
        var out: (inline: [String], byPath: [String]) = ([], [])
        for file in files {
            if file.size > 0, file.size <= budget, out.inline.count < maxAttachments {
                budget -= file.size
                out.inline.append(file.path)
            } else {
                out.byPath.append(file.path)
            }
        }
        return out
    }

    static func attachment(path: String, data: Data) -> [String: Any] {
        let name = (path as NSString).lastPathComponent
        let mediaType: String
        switch (name as NSString).pathExtension.lowercased() {
        case "png": mediaType = "image/png"
        case "jpg", "jpeg": mediaType = "image/jpeg"
        case "gif": mediaType = "image/gif"
        case "webp": mediaType = "image/webp"
        case "pdf": mediaType = "application/pdf"
        default: mediaType = "application/octet-stream"
        }
        return [
            "kind": mediaType.hasPrefix("image/") ? "image" : "file",
            "name": String(name.suffix(200)),
            "mediaType": mediaType,
            "data": data.base64EncodedString(),
            "size": data.count
        ]
    }

    static func text(_ text: String, namingFiles paths: [String]) -> String {
        guard !paths.isEmpty else { return text }
        let lines = paths.map { "Attached file: \($0)" }.joined(separator: "\n")
        return text.isEmpty ? lines : "\(text)\n\n\(lines)"
    }
}
