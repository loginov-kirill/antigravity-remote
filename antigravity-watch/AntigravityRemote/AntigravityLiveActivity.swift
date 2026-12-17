import Foundation
import ActivityKit

/// Shared ActivityAttributes for iPhone Live Activities (Lock Screen + Dynamic Island).
/// Included in both AntigravityRemote and AntigravityWidgets targets.
public struct AntigravityActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var activeCount: Int
        public var waitingCount: Int
        public var primaryChatId: String
        public var primaryProjectId: String
        public var primaryProject: String
        public var primaryTitle: String
        public var currentAction: String
        public var phase: String // "running", "waitingForUser", "backgroundTask", "completed"
        public var stepCount: Int
        public var activeSubagents: Int

        public init(
            activeCount: Int,
            waitingCount: Int,
            primaryChatId: String,
            primaryProjectId: String = "",
            primaryProject: String,
            primaryTitle: String,
            currentAction: String,
            phase: String,
            stepCount: Int,
            activeSubagents: Int = 0
        ) {
            self.activeCount = activeCount
            self.waitingCount = waitingCount
            self.primaryChatId = primaryChatId
            self.primaryProjectId = primaryProjectId
            self.primaryProject = primaryProject
            self.primaryTitle = primaryTitle
            self.currentAction = currentAction
            self.phase = phase
            self.stepCount = stepCount
            self.activeSubagents = activeSubagents
        }

        private enum CodingKeys: String, CodingKey {
            case activeCount, waitingCount, primaryChatId, primaryProjectId, primaryProject, primaryTitle, currentAction, phase, stepCount, activeSubagents
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.activeCount = try c.decode(Int.self, forKey: .activeCount)
            self.waitingCount = try c.decode(Int.self, forKey: .waitingCount)
            self.primaryChatId = try c.decode(String.self, forKey: .primaryChatId)
            self.primaryProjectId = try c.decodeIfPresent(String.self, forKey: .primaryProjectId) ?? ""
            self.primaryProject = try c.decode(String.self, forKey: .primaryProject)
            self.primaryTitle = try c.decode(String.self, forKey: .primaryTitle)
            self.currentAction = try c.decode(String.self, forKey: .currentAction)
            self.phase = try c.decode(String.self, forKey: .phase)
            self.stepCount = try c.decode(Int.self, forKey: .stepCount)
            self.activeSubagents = try c.decodeIfPresent(Int.self, forKey: .activeSubagents) ?? 0
        }
    }

    public var hostName: String

    public init(hostName: String) {
        self.hostName = hostName
    }
}

#if !WIDGET_EXTENSION
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private init() {}

    private var lastState: AntigravityActivityAttributes.ContentState?
    private var observedTokenActivityIds: Set<String> = []
    private var lastUploadedPushToken: String = ""

    private func observePushTokensIfNeeded(for activity: Activity<AntigravityActivityAttributes>) {
        guard !observedTokenActivityIds.contains(activity.id) else { return }
        observedTokenActivityIds.insert(activity.id)
        Task { [weak self] in
            for await tokenData in activity.pushTokenUpdates {
                let hex = tokenData.map { String(format: "%02x", $0) }.joined()
                guard !hex.isEmpty else { continue }
                await MainActor.run {
                    guard let self, self.lastUploadedPushToken != hex else { return }
                    self.lastUploadedPushToken = hex
                    iOSBridgeClient.shared.registerLiveActivityPushToken(hex)
                }
            }
        }
    }

    func sync(activeChats: [WatchChatItem], hostName: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let relevant = activeChats.filter(\.isLiveActive)
        guard let primary = relevant.first(where: { $0.isWaiting })
            ?? relevant.first(where: { $0.isRunning })
            ?? relevant.first else {
            endAll()
            return
        }

        let state = AntigravityActivityAttributes.ContentState(
            activeCount: relevant.count,
            waitingCount: relevant.filter(\.isWaiting).count,
            primaryChatId: primary.id,
            primaryProjectId: primary.projectId,
            primaryProject: primary.projectName.isEmpty ? "Antigravity" : primary.projectName,
            primaryTitle: primary.title,
            currentAction: primary.isWaiting
                ? ((primary.pendingQuestionText?.isEmpty == false) ? primary.pendingQuestionText! : "Waiting for input")
                : (primary.currentAction.isEmpty ? (primary.isBackgroundTask ? "Background task" : "Working...") : primary.currentAction),
            phase: primary.phase,
            stepCount: primary.stepCount,
            activeSubagents: primary.activeSubagents
        )

        if state == lastState, let existing = Activity<AntigravityActivityAttributes>.activities.first {
            observePushTokensIfNeeded(for: existing)
            return
        }
        lastState = state

        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        if let existing = Activity<AntigravityActivityAttributes>.activities.first {
            observePushTokensIfNeeded(for: existing)
            Task {
                await existing.update(content)
            }
        } else {
            let attrs = AntigravityActivityAttributes(hostName: hostName)
            // Request APNs push-to-update token when provisioned; fall back cleanly to local updates on Personal Team signing
            if let created = (try? Activity<AntigravityActivityAttributes>.request(
                attributes: attrs,
                content: content,
                pushType: .token
            )) ?? (try? Activity<AntigravityActivityAttributes>.request(
                attributes: attrs,
                content: content,
                pushType: nil
            )) {
                observePushTokensIfNeeded(for: created)
            }
        }
    }

    func endAll() {
        lastState = nil
        observedTokenActivityIds.removeAll()
        for activity in Activity<AntigravityActivityAttributes>.activities {
            Task {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
#endif
