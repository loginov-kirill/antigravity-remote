import WidgetKit
import SwiftUI
import AppIntents
import ActivityKit
import UserNotifications

// MARK: - Live Activity Sync Helper (for Interactive Widget & Dynamic Island Buttons)

private func syncLiveActivitiesFromWidget(snapshot: SharedWidgetSnapshot?) async {
    let activities = Activity<AntigravityActivityAttributes>.activities
    guard !activities.isEmpty else { return }

    guard let snapshot else { return }
    guard let state = AntigravityLiveActivityStateBuilder.makeContentState(from: snapshot) else {
        for activity in activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return
    }
    let staleInterval: TimeInterval = (state.runningCount + state.waitingCount) > 0 ? 120 : 300
    let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(staleInterval))
    for activity in activities {
        await activity.update(content)
    }
}

// MARK: - Interactive Widget AppIntents (Run directly from Home Screen & Lock Screen)

@available(iOS 17.0, *)
struct RefreshWidgetsIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh Agent Status"
    static var description = IntentDescription("Fetches the latest agent status and model quotas.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        let snap = await SharedBridgeAPI.fetchStatusAndSaveSnapshot()
        await syncLiveActivitiesFromWidget(snapshot: snap)
        _ = await SharedBridgeAPI.fetchAccountQuotasAndSave()
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

@available(iOS 17.0, *)
struct RefreshQuotasWidgetIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh Model Quotas"
    static var description = IntentDescription("Refreshes your Antigravity model quotas.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        _ = await SharedBridgeAPI.fetchAccountQuotasAndSave()
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

@available(iOS 17.0, *)
struct ApproveWidgetChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Approve Agent Prompt"
    static var description = IntentDescription("Approves a waiting agent prompt directly from the widget.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @Parameter(title: "Chat ID")
    var chatId: String

    @Parameter(title: "Project ID")
    var projectId: String

    /// Empty for a button drawn by an app version that did not know about question ids.
    @Parameter(title: "Question ID", default: "")
    var questionId: String

    init() {
        self.chatId = ""
        self.projectId = ""
        self.questionId = ""
    }

    init(chatId: String, projectId: String, questionId: String) {
        self.chatId = chatId
        self.projectId = projectId
        self.questionId = questionId
    }

    init(chat: SharedChatSummary) {
        self.init(chatId: chat.id, projectId: chat.projectId, questionId: chat.approveQuestionId ?? "")
    }

    func perform() async throws -> some IntentResult {
        guard !chatId.isEmpty else { return .result() }
        if let questionId = QuestionApproval.cleanId(questionId) {
            let onCloud = SharedBridgeAPI.showsCloudQuestions
            let outcome = await SharedBridgeAPI.approveOrAnswerQuestion(
                chatId: chatId,
                projectId: projectId,
                questionId: questionId
            )
            if let message = QuestionApproval.message(for: outcome, action: .approve, onCloud: onCloud) {
                await notifyNotApproved(message)
            }
        } else {
            await notifyNotApproved(QuestionApproval.openChatMessage)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        let snap = await SharedBridgeAPI.fetchStatusAndSaveSnapshot()
        await syncLiveActivitiesFromWidget(snapshot: snap)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }

    /// A widget button cannot open the app or show an alert, so the reason arrives as a local
    /// notification that leads to the chat.
    private func notifyNotApproved(_ message: String) async {
        let content = UNMutableNotificationContent()
        content.title = "Not approved"
        content.body = message
        content.sound = .default
        content.targetContentIdentifier = chatId
        content.userInfo = [
            "chatId": chatId,
            "projectId": projectId,
            "deepLink": makeWidgetChatDeepLinkURL(chatId: chatId, projectId: projectId).absoluteString,
            "type": "answer-failed"
        ]
        let request = UNNotificationRequest(identifier: "agy-answer-\(chatId)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

/// Where a waiting chat leads when one tap cannot answer its question.
private func widgetAnswerURL(_ chat: SharedChatSummary) -> URL {
    makeWidgetChatDeepLinkURL(
        chatId: chat.id,
        title: chat.title,
        projectName: chat.projectName,
        projectId: chat.projectId,
        phase: chat.phase
    )
}

@available(iOS 17.0, *)
struct StopWidgetChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Agent Generation"
    static var description = IntentDescription("Stops an active agent directly from the widget.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @Parameter(title: "Chat ID")
    var chatId: String

    @Parameter(title: "Project ID")
    var projectId: String

    init() {
        self.chatId = ""
        self.projectId = ""
    }

    init(chatId: String, projectId: String) {
        self.chatId = chatId
        self.projectId = projectId
    }

    func perform() async throws -> some IntentResult {
        guard !chatId.isEmpty else { return .result() }
        _ = await SharedBridgeAPI.stopChat(chatId: chatId, projectId: projectId)
        try? await Task.sleep(nanoseconds: 450_000_000)
        let snap = await SharedBridgeAPI.fetchStatusAndSaveSnapshot()
        await syncLiveActivitiesFromWidget(snapshot: snap)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

// MARK: - Shared Theme & Helpers for Home Screen Widgets

private enum WidgetTheme {
    static let bg = Color(red: 0.055, green: 0.059, blue: 0.071)
    static let surface = Color(red: 0.105, green: 0.114, blue: 0.137)
    static let surfaceElevated = Color(red: 0.140, green: 0.152, blue: 0.180)
    static let border = Color.white.opacity(0.09)
    static let textPrimary = Color(red: 0.93, green: 0.94, blue: 0.96)
    static let textSecondary = Color(red: 0.58, green: 0.60, blue: 0.66)
    static let textMuted = Color(red: 0.44, green: 0.46, blue: 0.52)
    static let accent = Color(red: 0.28, green: 0.68, blue: 1.0)
    static let green = Color(red: 0.24, green: 0.84, blue: 0.54)
    static let orange = Color(red: 1.0, green: 0.62, blue: 0.20)
    static let red = Color(red: 1.0, green: 0.38, blue: 0.38)
}

private func widgetPhaseColor(_ phase: String) -> Color {
    switch phase {
    case "waitingForUser": return WidgetTheme.orange
    case "running":        return WidgetTheme.accent
    case "completed":      return WidgetTheme.green
    case "backgroundTask": return Color.purple
    default:               return WidgetTheme.textMuted
    }
}

private func widgetQuotaColor(_ fraction: Double) -> Color {
    if fraction >= 0.5 { return WidgetTheme.green }
    if fraction >= 0.2 { return WidgetTheme.orange }
    return WidgetTheme.red
}

private func widgetNewChatURL(projectId: String?) -> URL {
    if let projectId, !projectId.isEmpty,
       let encoded = projectId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
       let url = URL(string: "antigravity-remote://new-chat?projectId=\(encoded)") {
        return url
    }
    return URL(string: "antigravity-remote://new-chat")!
}

private func formatWidgetResetShort(_ isoString: String?) -> String? {
    guard let isoString, !isoString.isEmpty else { return nil }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var date = iso.date(from: isoString)
    if date == nil {
        iso.formatOptions = [.withInternetDateTime]
        date = iso.date(from: isoString)
    }
    guard let resetDate = date else { return nil }
    let remaining = Int(resetDate.timeIntervalSinceNow)
    if remaining <= 0 { return "soon" }
    let hours = remaining / 3600
    let mins = (remaining % 3600) / 60
    if hours > 0 { return "\(hours)h \(mins)m" }
    return "\(max(1, mins))m"
}

// MARK: - Dashboard Timeline Provider

struct AntigravityDashboardEntry: TimelineEntry {
    let date: Date
    let snapshot: SharedWidgetSnapshot
    let isConfigured: Bool
}

struct AntigravityDashboardProvider: TimelineProvider {
    func placeholder(in context: Context) -> AntigravityDashboardEntry {
        AntigravityDashboardEntry(date: Date(), snapshot: .placeholder, isConfigured: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (AntigravityDashboardEntry) -> Void) {
        if context.isPreview {
            completion(AntigravityDashboardEntry(date: Date(), snapshot: .placeholder, isConfigured: true))
            return
        }
        let creds = SharedBridgeStore.loadCredentials()
        let cached = SharedBridgeStore.loadSnapshot() ?? .placeholder
        completion(AntigravityDashboardEntry(date: Date(), snapshot: cached, isConfigured: creds.isConfigured))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AntigravityDashboardEntry>) -> Void) {
        Task {
            let creds = SharedBridgeStore.loadCredentials()
            var snap = SharedBridgeStore.loadSnapshot()
            if creds.isConfigured {
                if let live = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() {
                    snap = live
                    await syncLiveActivitiesFromWidget(snapshot: live)
                }
            }
            let finalSnap = snap ?? SharedWidgetSnapshot(isConnected: false)
            let entry = AntigravityDashboardEntry(date: Date(), snapshot: finalSnap, isConfigured: creds.isConfigured)
            let isBusy = (finalSnap.effectiveRunningCount + finalSnap.effectiveWaitingCount) > 0
            let intervalSeconds: TimeInterval = isBusy ? 60 : 240
            let nextUpdate = Date().addingTimeInterval(intervalSeconds)
            completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
        }
    }
}

// MARK: - Interactive Home Screen Dashboard Widget (Small / Medium / Large, Extra Large on iPad)

struct AntigravityDashboardWidget: Widget {
    static let kind: String = "com.solotounicorn.AntigravityRemote.DashboardWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: AntigravityDashboardProvider()) { entry in
            AntigravityDashboardWidgetView(entry: entry)
        }
        .configurationDisplayName("Agents Dashboard")
        .description("Monitor active agents, approve or stop tasks, open Live Previews, and launch project chats from your Home Screen.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
    }
}

private struct AntigravityDashboardWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: AntigravityDashboardEntry

    private var displayChats: [SharedChatSummary] {
        let active = entry.snapshot.activeChats
        if !active.isEmpty { return active }
        return entry.snapshot.recentChats
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            case .systemExtraLarge:
                extraLargeView
            default:
                mediumView
            }
        }
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [WidgetTheme.bg, Color(red: 0.08, green: 0.09, blue: 0.115)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: Small Dashboard

    private var smallView: some View {
        let primary = displayChats.first
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Circle()
                    .fill(entry.snapshot.isConnected ? (entry.snapshot.isCloudFallback ? WidgetTheme.accent : WidgetTheme.green) : WidgetTheme.textMuted)
                    .frame(width: 6, height: 6)
                Text(entry.snapshot.isCloudFallback ? "Cloud" : "Agents")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(WidgetTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Button(intent: RefreshWidgetsIntent()) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(WidgetTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(WidgetTheme.surfaceElevated)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            if !entry.isConfigured {
                Spacer(minLength: 0)
                Text("Connect Mac")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WidgetTheme.textPrimary)
                Text("Open app & scan QR")
                    .font(.system(size: 10.5))
                    .foregroundStyle(WidgetTheme.textSecondary)
                Spacer(minLength: 0)
            } else if let primary {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(widgetPhaseColor(primary.phase))
                            .frame(width: 5.5, height: 5.5)
                        Text(primary.projectName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(widgetPhaseColor(primary.phase))
                            .lineLimit(1)
                        if primary.activeSubagents > 0 {
                            Text("+\(primary.activeSubagents)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.purple)
                        }
                        if entry.snapshot.activeCount > 1 {
                            Text("· \(entry.snapshot.activeCount) live")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(WidgetTheme.textSecondary)
                        }
                    }

                    Text(primary.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WidgetTheme.textPrimary)
                        .lineLimit(2)

                    if !primary.currentAction.isEmpty {
                        Text(primary.currentAction)
                            .font(.system(size: 10))
                            .foregroundStyle(WidgetTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)

                if primary.isWaiting, primary.approveQuestionId == nil {
                    Link(destination: widgetAnswerURL(primary)) {
                        Label("Answer", systemImage: "arrow.uturn.left")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(WidgetTheme.orange)
                            .clipShape(Capsule())
                    }
                } else if primary.isWaiting {
                    Button(intent: ApproveWidgetChatIntent(chat: primary)) {
                        Label("Approve", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(WidgetTheme.orange)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else if primary.isWorking {
                    Button(intent: StopWidgetChatIntent(chatId: primary.id, projectId: primary.projectId)) {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(WidgetTheme.red.opacity(0.85))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Link(destination: widgetNewChatURL(projectId: nil)) {
                        Label("New Chat", systemImage: "square.and.pencil")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(WidgetTheme.accent)
                            .clipShape(Capsule())
                    }
                }
            } else {
                Spacer(minLength: 0)
                Text("All idle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WidgetTheme.textPrimary)
                if entry.snapshot.localPortsCount > 0 {
                    Text("\(entry.snapshot.localPortsCount) local ports open")
                        .font(.system(size: 10.5))
                        .foregroundStyle(WidgetTheme.green)
                } else {
                    Text(entry.snapshot.hostName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(WidgetTheme.textSecondary)
                }
                Spacer(minLength: 0)
                Link(destination: widgetNewChatURL(projectId: nil)) {
                    Label("New Chat", systemImage: "square.and.pencil")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(WidgetTheme.accent)
                        .clipShape(Capsule())
                }
            }
        }
        .widgetURL(
            primary.map {
                makeWidgetChatDeepLinkURL(
                    chatId: $0.id,
                    title: $0.title,
                    projectName: $0.projectName,
                    projectId: $0.projectId,
                    phase: $0.phase
                )
            } ?? URL(string: "antigravity-remote://home")
        )
    }

    // MARK: Medium Dashboard

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 7) {
            dashboardHeaderBar

            if !entry.isConfigured {
                unconfiguredPlaceholder
            } else if displayChats.isEmpty {
                quickProjectsEmptyState(maxProjects: 3)
            } else {
                VStack(spacing: 5) {
                    ForEach(displayChats.prefix(2)) { chat in
                        interactiveChatRow(chat)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .widgetURL(URL(string: "antigravity-remote://home"))
    }

    // MARK: Large Dashboard

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 8) {
            dashboardHeaderBar

            if !entry.isConfigured {
                unconfiguredPlaceholder
            } else {
                if displayChats.isEmpty {
                    noActiveAgentsRow
                } else {
                    VStack(spacing: 6) {
                        ForEach(displayChats.prefix(4)) { chat in
                            interactiveChatRow(chat)
                        }
                    }
                }

                Spacer(minLength: 2)

                quickLaunchStrip(maxProjects: 3)
            }
        }
        .widgetURL(URL(string: "antigravity-remote://home"))
    }

    // MARK: Extra Large Dashboard (iPad)

    /// Two columns, chats that wait for an answer first.
    private var extraLargeView: some View {
        let chats = DashboardChatOrder.pick(
            active: entry.snapshot.activeChats,
            recent: entry.snapshot.recentChats,
            limit: 8,
            isWaiting: \.isWaiting,
            isWorking: \.isWorking
        )
        return VStack(alignment: .leading, spacing: 8) {
            dashboardHeaderBar

            if !entry.isConfigured {
                unconfiguredPlaceholder
                Spacer(minLength: 0)
            } else if chats.isEmpty {
                noActiveAgentsRow
                Spacer(minLength: 2)
                quickLaunchStrip(maxProjects: 5)
            } else {
                // The widget is shorter on a small iPad, so a row that does not fit is left out.
                ViewThatFits(in: .vertical) {
                    if chats.count > 6 {
                        extraLargeChats(chats, showsLaunchStrip: true)
                        extraLargeChats(chats, showsLaunchStrip: false)
                    }
                    extraLargeChats(Array(chats.prefix(6)), showsLaunchStrip: true)
                    extraLargeChats(Array(chats.prefix(6)), showsLaunchStrip: false)
                    extraLargeChats(Array(chats.prefix(4)), showsLaunchStrip: true)
                }
            }
        }
        .widgetURL(URL(string: "antigravity-remote://home"))
    }

    private func extraLargeChats(_ chats: [SharedChatSummary], showsLaunchStrip: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(horizontalSpacing: 8, verticalSpacing: 6) {
                ForEach(Array(stride(from: 0, to: chats.count, by: 2)), id: \.self) { index in
                    GridRow {
                        interactiveChatRow(chats[index])
                        if index + 1 < chats.count {
                            interactiveChatRow(chats[index + 1])
                        } else {
                            Color.clear.gridCellUnsizedAxes(.vertical)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if showsLaunchStrip {
                quickLaunchStrip(maxProjects: 5)
            }
        }
    }

    // MARK: Shared Subviews

    private var noActiveAgentsRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13))
                .foregroundStyle(WidgetTheme.textMuted)
            Text("No active agents. Start a new chat below.")
                .font(.system(size: 12))
                .foregroundStyle(WidgetTheme.textSecondary)
        }
        .padding(.vertical, 12)
    }

    /// Starts a new chat in one of the first projects.
    private func quickLaunchStrip(maxProjects: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("QUICK LAUNCH")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(WidgetTheme.textMuted)
                .tracking(0.6)

            let quickProjs = Array(entry.snapshot.projects.filter { $0.name != "Global" }.prefix(maxProjects))
            HStack(spacing: 6) {
                Link(destination: widgetNewChatURL(projectId: "outside-of-project")) {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(WidgetTheme.accent)
                        Text("Global")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(WidgetTheme.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity)
                    .background(WidgetTheme.accent.opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(WidgetTheme.accent.opacity(0.32), lineWidth: 0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }

                ForEach(quickProjs) { proj in
                    Link(destination: widgetNewChatURL(projectId: proj.projectId.isEmpty ? proj.name : proj.projectId)) {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(proj.activeCount > 0 ? WidgetTheme.accent : WidgetTheme.textSecondary)
                            Text(proj.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WidgetTheme.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(WidgetTheme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(WidgetTheme.border, lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                }
            }
        }
    }

    private var dashboardHeaderBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(entry.snapshot.isConnected ? (entry.snapshot.isCloudFallback ? WidgetTheme.accent : WidgetTheme.green) : WidgetTheme.textMuted)
                .frame(width: 6.5, height: 6.5)

            Text(entry.snapshot.isCloudFallback ? "Cloud · \(entry.snapshot.hostName)" : entry.snapshot.hostName)
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(WidgetTheme.textPrimary)
                .lineLimit(1)

            if entry.snapshot.waitingCount > 0 {
                Text("\(entry.snapshot.waitingCount) waiting")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(WidgetTheme.orange)
                    .clipShape(Capsule())
            } else if entry.snapshot.activeCount > 0 {
                Text("\(entry.snapshot.activeCount) active")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(WidgetTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(WidgetTheme.accent.opacity(0.18))
                    .clipShape(Capsule())
            }

            Spacer(minLength: 4)

            if entry.snapshot.localPortsCount > 0 {
                Link(destination: URL(string: "antigravity-remote://previews")!) {
                    HStack(spacing: 3) {
                        Image(systemName: "network")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("\(entry.snapshot.localPortsCount)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(WidgetTheme.green)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 4)
                    .background(WidgetTheme.green.opacity(0.15))
                    .clipShape(Capsule())
                }
            }

            Button(intent: RefreshWidgetsIntent()) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(WidgetTheme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(WidgetTheme.surfaceElevated)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Link(destination: widgetNewChatURL(projectId: nil)) {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                    Text("New")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(WidgetTheme.accent)
                .clipShape(Capsule())
            }
        }
    }

    private func interactiveChatRow(_ chat: SharedChatSummary) -> some View {
        HStack(spacing: 8) {
            Link(
                destination: makeWidgetChatDeepLinkURL(
                    chatId: chat.id,
                    title: chat.title,
                    projectName: chat.projectName,
                    projectId: chat.projectId,
                    phase: chat.phase
                )
            ) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(widgetPhaseColor(chat.phase))
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text(chat.projectName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(widgetPhaseColor(chat.phase))
                                .lineLimit(1)
                            if chat.stepCount > 0 {
                                Text("· step \(chat.stepCount)")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(WidgetTheme.textMuted)
                            }
                            if chat.activeSubagents > 0 {
                                Text("+\(chat.activeSubagents)")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(Color.purple)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.18))
                                    .clipShape(Capsule())
                            }
                        }

                        Text(chat.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WidgetTheme.textPrimary)
                            .lineLimit(1)

                        let sub = chat.isWaiting
                            ? ((chat.pendingQuestionText?.isEmpty == false) ? chat.pendingQuestionText! : "Waiting for input")
                            : chat.currentAction
                        if !sub.isEmpty {
                            Text(sub)
                                .font(.system(size: 10))
                                .foregroundStyle(WidgetTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }

            if chat.isWaiting, chat.approveQuestionId == nil {
                Link(destination: widgetAnswerURL(chat)) {
                    Text("Answer")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(WidgetTheme.orange)
                        .clipShape(Capsule())
                }
            } else if chat.isWaiting {
                Button(intent: ApproveWidgetChatIntent(chat: chat)) {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("Approve")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(WidgetTheme.orange)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if chat.isWorking {
                Button(intent: StopWidgetChatIntent(chatId: chat.id, projectId: chat.projectId)) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(WidgetTheme.red.opacity(0.82))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(WidgetTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(chat.isWaiting ? WidgetTheme.orange.opacity(0.42) : WidgetTheme.border, lineWidth: 0.9)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func quickProjectsEmptyState(maxProjects: Int) -> some View {
        let projs = Array(entry.snapshot.projects.filter { $0.name != "Global" }.prefix(maxProjects))
        return VStack(alignment: .leading, spacing: 6) {
            Text("All agents idle · Quick start in project")
                .font(.system(size: 11))
                .foregroundStyle(WidgetTheme.textSecondary)
            HStack(spacing: 6) {
                ForEach(projs) { proj in
                    Link(destination: widgetNewChatURL(projectId: proj.projectId.isEmpty ? proj.name : proj.projectId)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(WidgetTheme.accent)
                            Text(proj.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WidgetTheme.textPrimary)
                                .lineLimit(1)
                            Text("\(proj.totalCount) chats")
                                .font(.system(size: 9.5))
                                .foregroundStyle(WidgetTheme.textMuted)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WidgetTheme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(WidgetTheme.border, lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
    }

    private var unconfiguredPlaceholder: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Not connected to Mac")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WidgetTheme.textPrimary)
            Text("Open \(ProductName.display) and scan the pairing QR code from your Mac.")
                .font(.system(size: 11))
                .foregroundStyle(WidgetTheme.textSecondary)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Model Quotas Timeline Provider & Widget (Small / Medium)

struct AntigravityQuotasProvider: TimelineProvider {
    func placeholder(in context: Context) -> AntigravityDashboardEntry {
        AntigravityDashboardEntry(date: Date(), snapshot: .placeholder, isConfigured: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (AntigravityDashboardEntry) -> Void) {
        if context.isPreview {
            completion(AntigravityDashboardEntry(date: Date(), snapshot: .placeholder, isConfigured: true))
            return
        }
        let creds = SharedBridgeStore.loadCredentials()
        let cached = SharedBridgeStore.loadSnapshot() ?? .placeholder
        completion(AntigravityDashboardEntry(date: Date(), snapshot: cached, isConfigured: creds.isConfigured))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AntigravityDashboardEntry>) -> Void) {
        Task {
            let creds = SharedBridgeStore.loadCredentials()
            var snap = SharedBridgeStore.loadSnapshot()
            if creds.isConfigured {
                if let liveStatus = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() {
                    snap = liveStatus
                    await syncLiveActivitiesFromWidget(snapshot: liveStatus)
                }
                if let live = await SharedBridgeAPI.fetchAccountQuotasAndSave() {
                    snap = live
                }
            }
            let finalSnap = snap ?? SharedWidgetSnapshot(isConnected: false)
            let entry = AntigravityDashboardEntry(date: Date(), snapshot: finalSnap, isConfigured: creds.isConfigured)
            let nextUpdate = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
            completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
        }
    }
}

struct AntigravityQuotasWidget: Widget {
    static let kind: String = "com.solotounicorn.AntigravityRemote.QuotasWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: AntigravityQuotasProvider()) { entry in
            AntigravityQuotasWidgetView(entry: entry)
        }
        .configurationDisplayName("Model Quotas")
        .description("Track remaining Antigravity model quotas (Neon, Hydrogen, Carbon) and reset times.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct AntigravityQuotasWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: AntigravityDashboardEntry

    private var quotas: [SharedModelQuota] {
        entry.snapshot.modelQuotas
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallQuotasView
            default:
                mediumQuotasView
            }
        }
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [WidgetTheme.bg, Color(red: 0.08, green: 0.09, blue: 0.115)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .environment(\.colorScheme, .dark)
        .widgetURL(URL(string: "antigravity-remote://home"))
    }

    private var smallQuotasView: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WidgetTheme.accent)
                Text("Quotas")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(WidgetTheme.textPrimary)
                Spacer()
                Button(intent: RefreshQuotasWidgetIntent()) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(WidgetTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(WidgetTheme.surfaceElevated)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            if quotas.isEmpty {
                Spacer(minLength: 0)
                Text("No quota data")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(WidgetTheme.textSecondary)
                Text("Open Settings in app to sync")
                    .font(.system(size: 10))
                    .foregroundStyle(WidgetTheme.textMuted)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 7) {
                    ForEach(quotas.prefix(3)) { q in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(q.shortName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(WidgetTheme.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(q.remainingPercent)%")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(widgetQuotaColor(q.remainingFraction))
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.1))
                                    Capsule()
                                        .fill(widgetQuotaColor(q.remainingFraction))
                                        .frame(width: max(4, geo.size.width * CGFloat(max(0, min(1, q.remainingFraction)))))
                                }
                            }
                            .frame(height: 5)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var mediumQuotasView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(WidgetTheme.accent)
                Text("Model Quotas")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(WidgetTheme.textPrimary)
                if let tier = entry.snapshot.accountTier, !tier.isEmpty {
                    Text(tier)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(WidgetTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(WidgetTheme.accent.opacity(0.16))
                        .clipShape(Capsule())
                }
                Spacer()
                Button(intent: RefreshQuotasWidgetIntent()) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(WidgetTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(WidgetTheme.surfaceElevated)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            if quotas.isEmpty {
                Spacer(minLength: 0)
                Text("Open \(ProductName.display) Settings to load your account quotas, then tap Refresh.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WidgetTheme.textSecondary)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 7) {
                    ForEach(quotas.prefix(4)) { q in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(q.shortName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(WidgetTheme.textPrimary)
                                    .lineLimit(1)
                                if let reset = formatWidgetResetShort(q.resetTime) {
                                    Text("· resets in \(reset)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(WidgetTheme.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text("\(q.remainingPercent)%")
                                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(widgetQuotaColor(q.remainingFraction))
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.1))
                                    Capsule()
                                        .fill(widgetQuotaColor(q.remainingFraction))
                                        .frame(width: max(4, geo.size.width * CGFloat(max(0, min(1, q.remainingFraction)))))
                                }
                            }
                            .frame(height: 5.5)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}
