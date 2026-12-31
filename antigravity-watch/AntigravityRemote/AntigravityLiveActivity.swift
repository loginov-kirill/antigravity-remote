import Foundation
import ActivityKit
import AppIntents
import WidgetKit

/// Shared ActivityAttributes for iPhone Live Activities (Lock Screen, Dynamic Island & Apple Watch Smart Stack).
/// Included in both AntigravityRemote and AntigravityWidgets targets.
public struct AntigravityActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var activeCount: Int
        public var runningCount: Int
        public var waitingCount: Int
        public var completedCount: Int
        public var primaryChatId: String
        public var primaryProjectId: String
        public var primaryProject: String
        public var primaryTitle: String
        public var currentAction: String
        public var phase: String // "running", "waitingForUser", "backgroundTask", "completed"
        public var stepCount: Int
        public var activeSubagents: Int
        public var focusedCategoryIndex: Int
        public var focusedCategoryTotal: Int
        /// Set only when one tap may answer the question on screen (see `QuestionApproval`).
        public var approveQuestionId: String?

        public init(
            activeCount: Int,
            runningCount: Int? = nil,
            waitingCount: Int,
            completedCount: Int = 0,
            primaryChatId: String,
            primaryProjectId: String = "",
            primaryProject: String,
            primaryTitle: String,
            currentAction: String,
            phase: String,
            stepCount: Int,
            activeSubagents: Int = 0,
            focusedCategoryIndex: Int = 1,
            focusedCategoryTotal: Int = 1,
            approveQuestionId: String? = nil
        ) {
            self.activeCount = activeCount
            self.runningCount = runningCount ?? max(0, activeCount - waitingCount)
            self.waitingCount = waitingCount
            self.completedCount = completedCount
            self.primaryChatId = primaryChatId
            self.primaryProjectId = primaryProjectId
            self.primaryProject = primaryProject
            self.primaryTitle = primaryTitle
            self.currentAction = currentAction
            self.phase = phase
            self.stepCount = stepCount
            self.activeSubagents = activeSubagents
            self.focusedCategoryIndex = focusedCategoryIndex
            self.focusedCategoryTotal = focusedCategoryTotal
            self.approveQuestionId = approveQuestionId
        }

        private enum CodingKeys: String, CodingKey {
            case activeCount, runningCount, waitingCount, completedCount
            case primaryChatId, primaryProjectId, primaryProject, primaryTitle
            case currentAction, phase, stepCount, activeSubagents
            case focusedCategoryIndex, focusedCategoryTotal, approveQuestionId
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let decodedActive = try c.decode(Int.self, forKey: .activeCount)
            let decodedWaiting = try c.decode(Int.self, forKey: .waitingCount)
            self.activeCount = decodedActive
            self.waitingCount = decodedWaiting
            self.runningCount = try c.decodeIfPresent(Int.self, forKey: .runningCount) ?? max(0, decodedActive - decodedWaiting)
            self.completedCount = try c.decodeIfPresent(Int.self, forKey: .completedCount) ?? 0
            self.primaryChatId = try c.decode(String.self, forKey: .primaryChatId)
            self.primaryProjectId = try c.decodeIfPresent(String.self, forKey: .primaryProjectId) ?? ""
            self.primaryProject = try c.decode(String.self, forKey: .primaryProject)
            self.primaryTitle = try c.decode(String.self, forKey: .primaryTitle)
            self.currentAction = try c.decode(String.self, forKey: .currentAction)
            self.phase = try c.decode(String.self, forKey: .phase)
            self.stepCount = try c.decode(Int.self, forKey: .stepCount)
            self.activeSubagents = try c.decodeIfPresent(Int.self, forKey: .activeSubagents) ?? 0
            self.focusedCategoryIndex = try c.decodeIfPresent(Int.self, forKey: .focusedCategoryIndex) ?? 1
            self.focusedCategoryTotal = try c.decodeIfPresent(Int.self, forKey: .focusedCategoryTotal) ?? 1
            self.approveQuestionId = try c.decodeIfPresent(String.self, forKey: .approveQuestionId)
        }
    }

    public var hostName: String

    public init(hostName: String) {
        self.hostName = hostName
    }
}

public enum AntigravityLiveActivityStateBuilder {
    public static func makeContentState(
        from snapshot: SharedWidgetSnapshot,
        focusedOverride: (chat: SharedChatSummary, index: Int, total: Int)? = nil
    ) -> AntigravityActivityAttributes.ContentState? {
        let relevant = snapshot.activeChats.filter { $0.isWaiting || $0.isCompleted || $0.isWorking }
        guard !relevant.isEmpty else { return nil }

        let resolved: (chat: SharedChatSummary, index: Int, total: Int)
        if let focusedOverride, relevant.contains(where: { $0.id == focusedOverride.chat.id }) {
            resolved = focusedOverride
        } else if let fromCycle = SharedBridgeStore.resolveFocusedChat(in: snapshot) {
            resolved = (fromCycle.chat, fromCycle.index, fromCycle.total)
        } else {
            let fallback = relevant[0]
            resolved = (fallback, 1, 1)
        }

        let primary = resolved.chat
        let running = relevant.filter(\.isWorking).count
        let waiting = relevant.filter(\.isWaiting).count
        let completed = relevant.filter(\.isCompleted).count

        let actionText: String
        if primary.isWaiting {
            actionText = (primary.pendingQuestionText?.isEmpty == false) ? primary.pendingQuestionText! : "Waiting for input"
        } else if primary.isCompleted {
            actionText = primary.currentAction.isEmpty ? "Done ✓" : primary.currentAction
        } else {
            actionText = primary.currentAction.isEmpty ? (primary.isBackgroundTask ? "Background task" : "Working...") : primary.currentAction
        }

        return AntigravityActivityAttributes.ContentState(
            activeCount: running + waiting,
            runningCount: running,
            waitingCount: waiting,
            completedCount: completed,
            primaryChatId: primary.id,
            primaryProjectId: primary.projectId,
            primaryProject: primary.projectName.isEmpty ? "Antigravity" : primary.projectName,
            primaryTitle: primary.title,
            currentAction: actionText,
            phase: primary.phase,
            stepCount: primary.stepCount,
            activeSubagents: primary.activeSubagents,
            focusedCategoryIndex: resolved.index,
            focusedCategoryTotal: resolved.total,
            approveQuestionId: primary.isWaiting ? primary.approveQuestionId : nil
        )
    }
}

// MARK: - Apple Watch Smart Stack & Lock Screen 3-Status Counter Intents (MacBook Parity)

@available(iOS 17.0, *)
struct CycleStatusChatLiveActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Open Status Chat"
    static var description = IntentDescription("Opens and cycles running, waiting, or completed chats directly from the status counter.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @Parameter(title: "Status Category")
    var category: String

    init() {
        self.category = "running"
    }

    init(category: String) {
        self.category = category
    }

    func perform() async throws -> some IntentResult {
        let cat = StatusCounterCategory.from(category)
        #if !WIDGET_EXTENSION
        await iOSBridgeClient.shared.cycleStatusCategoryFromWatch(category: cat)
        #else
        var snap = SharedBridgeStore.loadSnapshot()
        let isStale = snap.map { Date().timeIntervalSince($0.updatedAt) > 2.5 } ?? true
        if snap == nil || isStale || (snap?.candidates(for: cat).isEmpty ?? true) {
            if let fresh = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() {
                snap = fresh
            }
        }
        if let snap {
            let cycled = SharedBridgeStore.cycleNextChat(in: snap, category: cat)
                ?? SharedBridgeStore.resolveFocusedChat(in: snap).map { ($0.chat, $0.index, $0.total) }
            if let cycled {
                if let nextState = AntigravityLiveActivityStateBuilder.makeContentState(from: snap, focusedOverride: cycled) {
                    let staleInterval: TimeInterval = (nextState.runningCount + nextState.waitingCount) > 0 ? 120 : 300
                    let content = ActivityContent(state: nextState, staleDate: Date().addingTimeInterval(staleInterval))
                    for activity in Activity<AntigravityActivityAttributes>.activities {
                        await activity.update(content)
                    }
                } else {
                    for activity in Activity<AntigravityActivityAttributes>.activities {
                        await activity.end(nil, dismissalPolicy: .immediate)
                    }
                }
                let badge = cycled.total > 1 ? "\(cycled.index)/\(cycled.total)" : ""
                _ = await SharedBridgeAPI.requestOpenChatOnPhone(
                    chatId: cycled.chat.id,
                    projectId: cycled.chat.projectId,
                    title: cycled.chat.title,
                    category: cat.rawValue,
                    badge: badge
                )
            } else {
                for activity in Activity<AntigravityActivityAttributes>.activities {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        WidgetCenter.shared.reloadAllTimelines()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct OpenFocusedChatLiveActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Open Focused Chat"
    static var description = IntentDescription("Opens the currently highlighted chat.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @Parameter(title: "Chat ID")
    var chatId: String

    init() {
        self.chatId = ""
    }

    init(chatId: String) {
        self.chatId = chatId
    }

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await iOSBridgeClient.shared.openFocusedChatFromWatch(explicitChatId: chatId)
        #else
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        var snap = SharedBridgeStore.loadSnapshot()
        if snap == nil || (snap.map { Date().timeIntervalSince($0.updatedAt) > 2.5 } ?? true) {
            if let fresh = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() {
                snap = fresh
            }
        }
        if let snap {
            if let nextState = AntigravityLiveActivityStateBuilder.makeContentState(from: snap) {
                let staleInterval: TimeInterval = (nextState.runningCount + nextState.waitingCount) > 0 ? 120 : 300
                let content = ActivityContent(state: nextState, staleDate: Date().addingTimeInterval(staleInterval))
                for activity in Activity<AntigravityActivityAttributes>.activities {
                    await activity.update(content)
                }
            }
            let matched = snap.activeChats.first(where: { $0.id == cleanId })
                ?? SharedBridgeStore.resolveFocusedChat(in: snap)?.chat
            if let matched {
                _ = await SharedBridgeAPI.requestOpenChatOnPhone(
                    chatId: matched.id,
                    projectId: matched.projectId,
                    title: matched.title
                )
            }
        } else if !cleanId.isEmpty {
            _ = await SharedBridgeAPI.requestOpenChatOnPhone(chatId: cleanId)
        }
        #endif
        return .result()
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

        let relevant = activeChats.filter { $0.isLiveActive || $0.isCompleted }
        guard !relevant.isEmpty else {
            endAll()
            return
        }

        let runningChats = relevant.filter(\.isWorking)
        let waitingChats = relevant.filter(\.isWaiting)
        let completedChats = relevant.filter(\.isCompleted)

        let cycleState = SharedBridgeStore.loadCycleState()
        let primary: WatchChatItem
        if !cycleState.focusedChatId.isEmpty,
           let focused = relevant.first(where: { $0.id == cycleState.focusedChatId }) {
            primary = focused
        } else {
            primary = waitingChats.first
                ?? completedChats.first
                ?? relevant.first(where: { $0.isRunning })
                ?? relevant[0]
        }

        let categoryPool: [WatchChatItem]
        if primary.isWaiting {
            categoryPool = waitingChats
        } else if primary.isCompleted {
            categoryPool = completedChats
        } else {
            categoryPool = runningChats
        }
        let catIndex = (categoryPool.firstIndex(where: { $0.id == primary.id }) ?? 0) + 1
        let catTotal = max(1, categoryPool.count)

        let resolvedAction: String
        if primary.isWaiting {
            resolvedAction = (primary.pendingQuestionText?.isEmpty == false) ? primary.pendingQuestionText! : "Waiting for input"
        } else if primary.isCompleted {
            resolvedAction = primary.displaySummary ?? (primary.currentAction.isEmpty ? "Done ✓" : primary.currentAction)
        } else {
            resolvedAction = primary.currentAction.isEmpty ? (primary.isBackgroundTask ? "Background task" : "Working...") : primary.currentAction
        }

        let state = AntigravityActivityAttributes.ContentState(
            activeCount: runningChats.count + waitingChats.count,
            runningCount: runningChats.count,
            waitingCount: waitingChats.count,
            completedCount: completedChats.count,
            primaryChatId: primary.id,
            primaryProjectId: primary.projectId,
            primaryProject: primary.projectName.isEmpty ? "Antigravity" : primary.projectName,
            primaryTitle: primary.title,
            currentAction: resolvedAction,
            phase: primary.phase,
            stepCount: primary.stepCount,
            activeSubagents: primary.activeSubagents,
            focusedCategoryIndex: catIndex,
            focusedCategoryTotal: catTotal,
            approveQuestionId: primary.isWaiting ? primary.shownQuestion.approveQuestionId : nil
        )

        let staleInterval: TimeInterval = (runningChats.isEmpty && waitingChats.isEmpty) ? 300 : 120
        if state == lastState, let existing = Activity<AntigravityActivityAttributes>.activities.first {
            observePushTokensIfNeeded(for: existing)
            return
        }
        lastState = state

        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(staleInterval))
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

    func syncFromWidgetSnapshot(_ snapshot: SharedWidgetSnapshot) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let state = AntigravityLiveActivityStateBuilder.makeContentState(from: snapshot) else {
            endAll()
            return
        }
        if state == lastState, let existing = Activity<AntigravityActivityAttributes>.activities.first {
            observePushTokensIfNeeded(for: existing)
            return
        }
        lastState = state
        let staleInterval: TimeInterval = (state.runningCount + state.waitingCount) > 0 ? 120 : 300
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(staleInterval))
        if let existing = Activity<AntigravityActivityAttributes>.activities.first {
            observePushTokensIfNeeded(for: existing)
            Task {
                await existing.update(content)
            }
        } else {
            let attrs = AntigravityActivityAttributes(hostName: snapshot.hostName)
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
