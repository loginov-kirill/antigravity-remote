import Foundation

/// Why a session wants the user's attention.
enum AttentionKind: String, Sendable, Equatable {
    case waiting
    case failed
    case finished
}

/// One row of the menu bar list.
struct SessionRow: Sendable, Equatable {
    let id: String
    let title: String
    let projectName: String
    let detail: String?
}

/// What the menu bar item and the status widget show.
struct AttentionSummary: Sendable, Equatable {
    var waiting: [SessionRow] = []
    var failed: [SessionRow] = []
    var finished: [SessionRow] = []
    /// Sessions working right now. They want nothing, so the menu bar item only counts them.
    var running: [SessionRow] = []

    var runningCount: Int { running.count }

    /// Nothing in here wants the user. Running sessions do not.
    var isEmpty: Bool { waiting.isEmpty && failed.isEmpty && finished.isEmpty }
}

/// A change worth a notification.
struct SessionEvent: Sendable, Equatable {
    let kind: AttentionKind
    let sessionId: String
    let projectId: String
    let projectName: String
    let sessionTitle: String
    let preview: String?
}

struct TrackerUpdate: Sendable, Equatable {
    /// Sessions that just started to need attention.
    var events: [SessionEvent] = []
    /// Sessions that no longer need attention, so a delivered notification can be withdrawn.
    var cleared: [String] = []
}

/// Compares each snapshot with the previous one and reports what changed.
struct SessionTracker: Sendable {
    /// Phase of every session seen so far. Nil until the first snapshot arrives.
    private var known: [String: SessionPhase]?

    init() {}

    /// The first snapshot only sets the baseline, so nothing is reported for sessions that were
    /// already waiting, finished or failed when the app started.
    mutating func ingest(_ snapshot: Snapshot) -> TrackerUpdate {
        var update = TrackerUpdate()
        let previous = known
        var current: [String: SessionPhase] = [:]
        let projects = SessionTracker.projectNames(snapshot)

        for session in snapshot.sessions {
            current[session.id] = session.phase
            guard let previous else { continue }
            let before = previous[session.id]
            let kind = session.archived
                ? nil
                : SessionTracker.transition(from: before, to: session.phase, known: before != nil)
            guard let kind else {
                // No new notification replaces the old one, so withdraw it when it is stale.
                if let before, SessionTracker.needsAttention(before), before != session.phase {
                    update.cleared.append(session.id)
                }
                continue
            }
            update.events.append(
                SessionEvent(
                    kind: kind,
                    sessionId: session.id,
                    projectId: session.projectId,
                    projectName: projects[session.projectId] ?? "",
                    sessionTitle: SessionTracker.displayTitle(session),
                    preview: SessionTracker.preview(for: session, kind: kind, requests: snapshot.requests)
                )
            )
        }

        if let previous {
            for (id, phase) in previous where current[id] == nil && SessionTracker.needsAttention(phase) {
                update.cleared.append(id)
            }
        }
        known = current
        return update
    }

    /// Decides whether a phase change is worth a notification.
    /// `known` is false for a session that appeared after the baseline was taken.
    static func transition(from before: SessionPhase?, to now: SessionPhase, known: Bool) -> AttentionKind? {
        switch now {
        case .waiting:
            return before == .waiting ? nil : .waiting
        case .error:
            return before == .error ? nil : .failed
        case .completed:
            // A turn has to be in progress to finish. Polling can miss the short "running" step
            // between an answered request and the end of the turn, and it can miss the whole
            // run of a session created a moment ago.
            if before == .running || before == .waiting { return .finished }
            return known ? nil : .finished
        case .idle, .running:
            return nil
        }
    }

    static func needsAttention(_ phase: SessionPhase) -> Bool {
        phase == .waiting || phase == .error || phase == .completed
    }

    /// Builds the menu bar lists: waiting, then failed, then finished, most recent first.
    static func summarize(_ snapshot: Snapshot) -> AttentionSummary {
        var summary = AttentionSummary()
        let projects = projectNames(snapshot)
        let sessions = snapshot.sessions
            .filter { !$0.archived }
            .sorted { lhs, rhs in
                lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : lhs.id < rhs.id
            }
        for session in sessions {
            func row(detail: String?) -> SessionRow {
                SessionRow(
                    id: session.id,
                    title: displayTitle(session),
                    projectName: projects[session.projectId] ?? "",
                    detail: detail
                )
            }
            func row(kind: AttentionKind) -> SessionRow {
                row(detail: preview(for: session, kind: kind, requests: snapshot.requests))
            }
            switch session.phase {
            case .waiting: summary.waiting.append(row(kind: .waiting))
            case .error: summary.failed.append(row(kind: .failed))
            case .completed: summary.finished.append(row(kind: .finished))
            // A running session says what it is doing, and that is the line worth showing.
            case .running: summary.running.append(row(detail: TextShaper.shorten(session.activity, limit: 140)))
            case .idle: break
            }
        }
        return summary
    }

    static func displayTitle(_ session: PodSession) -> String {
        TextShaper.shorten(session.title, limit: 80) ?? "Untitled session"
    }

    static func preview(for session: PodSession, kind: AttentionKind, requests: [PodRequest]) -> String? {
        let text: String?
        switch kind {
        case .waiting:
            text = requests.first(where: { $0.sessionId == session.id })?.preview ?? session.activity
        case .failed:
            text = session.lastError
        case .finished:
            text = session.lastAnswerPreview
        }
        return TextShaper.shorten(text, limit: 140)
    }

    private static func projectNames(_ snapshot: Snapshot) -> [String: String] {
        var names: [String: String] = [:]
        for project in snapshot.projects {
            names[project.id] = TextShaper.shorten(project.name, limit: 40) ?? ""
        }
        return names
    }
}

/// Wording and filtering of notifications, kept apart from the system framework so it can be tested.
enum NotificationText {
    static func status(_ kind: AttentionKind) -> String {
        switch kind {
        case .waiting: return "Waiting for you"
        case .failed: return "Failed"
        case .finished: return "Finished"
        }
    }

    /// Status first, then the project.
    static func title(for event: SessionEvent) -> String {
        event.projectName.isEmpty ? status(event.kind) : "\(status(event.kind)) in \(event.projectName)"
    }

    /// The session title, then a short preview on its own line.
    static func body(for event: SessionEvent) -> String {
        guard let preview = event.preview, !preview.isEmpty else { return event.sessionTitle }
        return "\(event.sessionTitle)\n\(preview)"
    }

    /// Honors the notification switches in the daemon settings.
    static func isEnabled(_ kind: AttentionKind, settings: PodSettings) -> Bool {
        guard settings.desktopNotifications else { return false }
        switch kind {
        case .waiting: return settings.notifyOn.waiting
        case .failed: return settings.notifyOn.error
        case .finished: return settings.notifyOn.completed
        }
    }

    static func identifier(forSession id: String) -> String {
        "pod.session.\(id)"
    }
}
