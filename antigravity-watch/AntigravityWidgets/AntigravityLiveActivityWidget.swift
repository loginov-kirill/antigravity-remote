import WidgetKit
import SwiftUI
import ActivityKit
import AppIntents

@main
enum AntigravityWidgetsEntry {
    static func main() {
        if #available(iOS 18.0, *) {
            AntigravityWidgetsBundle18.main()
        } else {
            AntigravityWidgetsBundle17.main()
        }
    }
}

@available(iOS 18.0, *)
struct AntigravityWidgetsBundle18: WidgetBundle {
    var body: some Widget {
        AntigravityLiveActivityWidget()
        AntigravityDashboardWidget()
        AntigravityQuotasWidget()
        AntigravityLockScreenWidget()
        NewChatControlWidget()
        WalkAndTalkControlWidget()
        SmartActionControlWidget()
    }
}

struct AntigravityWidgetsBundle17: WidgetBundle {
    var body: some Widget {
        AntigravityLegacyLiveActivityWidget()
        AntigravityDashboardWidget()
        AntigravityQuotasWidget()
        AntigravityLockScreenWidget()
    }
}

struct AntigravityQuickEntry: TimelineEntry {
    let date: Date
}

struct AntigravityQuickProvider: TimelineProvider {
    func placeholder(in context: Context) -> AntigravityQuickEntry {
        AntigravityQuickEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (AntigravityQuickEntry) -> Void) {
        completion(AntigravityQuickEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AntigravityQuickEntry>) -> Void) {
        let entry = AntigravityQuickEntry(date: Date())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct AntigravityLockScreenWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 20, weight: .semibold))
            }
            .widgetURL(URL(string: "antigravity-remote://new-chat"))
            .containerBackground(for: .widget) { Color.clear }
        case .accessoryRectangular:
            HStack(spacing: 8) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 18, weight: .bold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(ProductName.display)
                        .font(.caption.weight(.bold))
                        .lineLimit(1)
                    Text("New Chat")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .widgetURL(URL(string: "antigravity-remote://new-chat"))
            .containerBackground(for: .widget) { Color.clear }
        default:
            EmptyView()
        }
    }
}

struct AntigravityLockScreenWidget: Widget {
    static let kind: String = "com.solotounicorn.AntigravityRemote.LockScreenNewChat"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: AntigravityQuickProvider()) { _ in
            AntigravityLockScreenWidgetView()
        }
        .configurationDisplayName("New Chat")
        .description("Quickly open \(ProductName.display) to start a new chat from the Lock Screen.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

@available(iOS 18.0, *)
struct OpenNewChatControlIntent: AppIntent {
    static var title: LocalizedStringResource = "New Chat"
    static var description = IntentDescription("Opens the app directly to the New Chat screen.")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "antigravity-remote://new-chat")!))
    }
}

@available(iOS 18.0, *)
struct NewChatControlWidget: ControlWidget {
    static let kind: String = "com.solotounicorn.AntigravityRemote.NewChatControl"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenNewChatControlIntent()) {
                Label("New Chat", systemImage: "square.and.pencil")
            }
        }
        .displayName("New Chat")
        .description("Open \(ProductName.display) to start a new chat.")
    }
}

@available(iOS 18.0, *)
struct OpenWalkAndTalkControlIntent: AppIntent {
    static var title: LocalizedStringResource = "Walk & Talk"
    static var description = IntentDescription("Opens the AirPods Walk-and-Talk multi-idea voice channel.")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "antigravity-remote://walk-and-talk")!))
    }
}

@available(iOS 18.0, *)
struct WalkAndTalkControlWidget: ControlWidget {
    static let kind: String = "com.solotounicorn.AntigravityRemote.WalkAndTalkControl"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenWalkAndTalkControlIntent()) {
                Label("Walk & Talk", systemImage: "airpodspro")
            }
        }
        .displayName("Walk & Talk")
        .description("Start the hands-free AirPods multi-idea voice dispatcher.")
    }
}

@available(iOS 18.0, *)
struct OpenSmartActionControlIntent: AppIntent {
    static var title: LocalizedStringResource = "Smart Action"
    static var description = IntentDescription("Opens the waiting agent chat, active Walk & Talk session, or instant new chat.")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "antigravity-remote://smart-action")!))
    }
}

@available(iOS 18.0, *)
struct SmartActionControlWidget: ControlWidget {
    static let kind: String = "com.solotounicorn.AntigravityRemote.SmartActionControl"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenSmartActionControlIntent()) {
                Label("Smart Action", systemImage: "bolt.sparkles.fill")
            }
        }
        .displayName("Smart Action")
        .description("Context-aware router: jumps to waiting agent approval, Walk & Talk, or New Chat.")
    }
}

func makeWidgetChatDeepLinkURL(
    chatId: String,
    title: String? = nil,
    projectName: String? = nil,
    projectId: String? = nil,
    phase: String? = nil
) -> URL {
    let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanId.isEmpty else {
        return URL(string: "antigravity-remote://home")!
    }
    var comps = URLComponents()
    comps.scheme = "antigravity-remote"
    comps.host = "chat"
    comps.path = "/\(cleanId)"
    var items: [URLQueryItem] = []
    if let title, !title.isEmpty {
        items.append(URLQueryItem(name: "title", value: title))
    }
    if let projectName, !projectName.isEmpty {
        items.append(URLQueryItem(name: "project", value: projectName))
    }
    if let projectId, !projectId.isEmpty {
        items.append(URLQueryItem(name: "projectId", value: projectId))
    }
    if let phase, !phase.isEmpty {
        items.append(URLQueryItem(name: "phase", value: phase))
    }
    if !items.isEmpty {
        comps.queryItems = items
    }
    return comps.url ?? URL(string: "antigravity-remote://home")!
}

private enum LiveActivityStatusPalette {
    static let running = Color(red: 0.25, green: 0.62, blue: 1.0)
    static let waiting = Color(red: 1.0, green: 0.60, blue: 0.08)
    static let completed = Color(red: 0.19, green: 0.82, blue: 0.35)

    static func color(forPhase phase: String) -> Color {
        switch phase {
        case "waitingForUser": return waiting
        case "completed": return completed
        default: return running
        }
    }

    static func symbol(forPhase phase: String) -> String {
        switch phase {
        case "waitingForUser": return "exclamationmark.bubble.fill"
        case "completed": return "checkmark.circle.fill"
        default: return "sparkles"
        }
    }
}

@available(iOS 18.0, *)
private struct AntigravityLiveActivityAdaptiveBannerView: View {
    @Environment(\.activityFamily) private var activityFamily
    let context: ActivityViewContext<AntigravityActivityAttributes>

    var body: some View {
        switch activityFamily {
        case .small:
            AntigravityWatchSmartStackLiveActivityView(context: context)
        default:
            AntigravityPhoneLockScreenLiveActivityView(context: context)
        }
    }
}

/// Custom Apple Watch Smart Stack Live Activity matching the MacBook 3-Status Counter Strip
/// (Blue running · Orange waiting · Green completed). Tapping any digit opens/cycles that status's chats on iPhone.
private struct AntigravityWatchSmartStackLiveActivityView: View {
    let context: ActivityViewContext<AntigravityActivityAttributes>

    private var focusedCategory: String {
        switch context.state.phase {
        case "waitingForUser": return "waiting"
        case "completed": return "completed"
        default: return "running"
        }
    }

    private var accent: Color {
        LiveActivityStatusPalette.color(forPhase: context.state.phase)
    }

    private var chatDeepLink: URL {
        makeWidgetChatDeepLinkURL(
            chatId: context.state.primaryChatId,
            title: context.state.primaryTitle,
            projectName: context.state.primaryProject,
            projectId: context.state.primaryProjectId,
            phase: context.state.phase
        )
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                watchStatusCounterButton(
                    category: "running",
                    count: context.state.runningCount,
                    color: LiveActivityStatusPalette.running,
                    isFocused: focusedCategory == "running" && context.state.runningCount > 0
                )
                watchStatusCounterButton(
                    category: "waiting",
                    count: context.state.waitingCount,
                    color: LiveActivityStatusPalette.waiting,
                    isFocused: focusedCategory == "waiting" && context.state.waitingCount > 0
                )
                watchStatusCounterButton(
                    category: "completed",
                    count: context.state.completedCount,
                    color: LiveActivityStatusPalette.completed,
                    isFocused: focusedCategory == "completed" && context.state.completedCount > 0
                )
            }

            Button(intent: OpenFocusedChatLiveActivityIntent(chatId: context.state.primaryChatId)) {
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(accent)
                        .frame(width: 5.5, height: 5.5)

                    if context.state.focusedCategoryTotal > 1 {
                        Text("\(context.state.focusedCategoryIndex)/\(context.state.focusedCategoryTotal)")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(accent)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(accent.opacity(0.20))
                            .clipShape(Capsule())
                    }

                    Text("\(context.state.primaryProject) · \(context.state.primaryTitle)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(context.isStale ? 0.65 : 0.92))
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if context.isStale {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 23, maxHeight: 23, alignment: .leading)
                .background(Color.white.opacity(0.08))
                .clipShape(Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .activityBackgroundTint(Color(red: 0.07, green: 0.08, blue: 0.10))
        .activitySystemActionForegroundColor(accent)
        .widgetURL(chatDeepLink)
    }

    private func watchStatusCounterButton(
        category: String,
        count: Int,
        color: Color,
        isFocused: Bool
    ) -> some View {
        let isActive = count > 0
        return Button(intent: CycleStatusChatLiveActivityIntent(category: category)) {
            HStack(spacing: 5) {
                ZStack {
                    if isActive {
                        Circle()
                            .stroke(color.opacity(0.38), lineWidth: 1.5)
                            .frame(width: 10.5, height: 10.5)
                    }
                    Circle()
                        .fill(isActive ? color : color.opacity(0.35))
                        .frame(width: 6.5, height: 6.5)
                }
                .frame(width: 11, height: 11)

                Text("\(count)")
                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.38))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isActive ? color.opacity(isFocused ? 0.28 : 0.16) : Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isActive ? color.opacity(isFocused ? 0.85 : 0.42) : Color.white.opacity(0.09),
                        lineWidth: isFocused ? 1.25 : 0.85
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension AntigravityActivityAttributes.ContentState {
    /// `nil` hides Approve and leaves Reply, which opens the chat.
    var approveIntent: ApproveWidgetChatIntent? {
        guard phase == "waitingForUser", let questionId = QuestionApproval.cleanId(approveQuestionId) else { return nil }
        return ApproveWidgetChatIntent(chatId: primaryChatId, projectId: primaryProjectId, questionId: questionId)
    }
}

private struct AntigravityPhoneLockScreenLiveActivityView: View {
    let context: ActivityViewContext<AntigravityActivityAttributes>

    var body: some View {
        let isWaiting = context.state.phase == "waitingForUser"
        let isCompleted = context.state.phase == "completed"
        let accent = LiveActivityStatusPalette.color(forPhase: context.state.phase)
        let chatDeepLink = makeWidgetChatDeepLinkURL(
            chatId: context.state.primaryChatId,
            title: context.state.primaryTitle,
            projectName: context.state.primaryProject,
            projectId: context.state.primaryProjectId,
            phase: context.state.phase
        )

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: LiveActivityStatusPalette.symbol(forPhase: context.state.phase))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accent)
                Text(context.state.primaryProject)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if context.state.focusedCategoryTotal > 1 {
                    Text("\(context.state.focusedCategoryIndex)/\(context.state.focusedCategoryTotal)")
                        .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(0.18))
                        .clipShape(Capsule())
                }
                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    phoneCounterPill(
                        category: "running",
                        count: context.state.runningCount,
                        color: LiveActivityStatusPalette.running
                    )
                    phoneCounterPill(
                        category: "waiting",
                        count: context.state.waitingCount,
                        color: LiveActivityStatusPalette.waiting
                    )
                    phoneCounterPill(
                        category: "completed",
                        count: context.state.completedCount,
                        color: LiveActivityStatusPalette.completed
                    )
                }
            }

            Text(context.state.primaryTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(1)

            HStack(spacing: 6) {
                Text(context.state.currentAction)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                Spacer()
                if context.state.activeSubagents > 0 {
                    Text("+\(context.state.activeSubagents)")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.purple)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.18))
                        .clipShape(Capsule())
                }
                if context.state.stepCount > 0 {
                    Text("step \(context.state.stepCount)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }

            HStack(spacing: 8) {
                if let approveIntent = context.state.approveIntent {
                    Button(intent: approveIntent) {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text("Approve")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.orange)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else if !isWaiting && !isCompleted {
                    Button(intent: StopWidgetChatIntent(chatId: context.state.primaryChatId, projectId: context.state.primaryProjectId)) {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text("Stop")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.red.opacity(0.75))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Link(destination: chatDeepLink) {
                    HStack(spacing: 5) {
                        Image(systemName: isWaiting ? "arrow.uturn.left" : "bubble.left.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(isWaiting ? "Reply" : "Open Chat")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(isCompleted ? .black : .white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(isCompleted ? LiveActivityStatusPalette.completed : Color.white.opacity(0.14))
                    .clipShape(Capsule())
                }

                Link(destination: URL(string: "antigravity-remote://new-chat")!) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 34, height: 28)
                        .background(accent)
                        .clipShape(Capsule())
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .activityBackgroundTint(Color(red: 0.08, green: 0.09, blue: 0.11))
        .activitySystemActionForegroundColor(accent)
        .widgetURL(chatDeepLink)
    }

    private func phoneCounterPill(category: String, count: Int, color: Color) -> some View {
        let isActive = count > 0
        return Button(intent: CycleStatusChatLiveActivityIntent(category: category)) {
            HStack(spacing: 3.5) {
                Circle()
                    .fill(isActive ? color : color.opacity(0.35))
                    .frame(width: 5.5, height: 5.5)
                Text("\(count)")
                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isActive ? .white : .white.opacity(0.4))
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(isActive ? color.opacity(0.20) : Color.white.opacity(0.06))
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? color.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 0.75)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

@available(iOS 18.0, *)
struct AntigravityLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        AntigravityLiveActivityConfigurationFactory.make(useAdaptiveWatchFamily: true)
            .supplementalActivityFamilies([.small])
    }
}

struct AntigravityLegacyLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        AntigravityLiveActivityConfigurationFactory.make(useAdaptiveWatchFamily: false)
    }
}

private enum AntigravityLiveActivityConfigurationFactory {
    static func make(useAdaptiveWatchFamily: Bool) -> some WidgetConfiguration {
        ActivityConfiguration(for: AntigravityActivityAttributes.self) { context in
            if #available(iOS 18.0, *), useAdaptiveWatchFamily {
                AntigravityLiveActivityAdaptiveBannerView(context: context)
            } else {
                AntigravityPhoneLockScreenLiveActivityView(context: context)
            }
        } dynamicIsland: { context in
            let isWaiting = context.state.phase == "waitingForUser"
            let isCompleted = context.state.phase == "completed"
            let accent = LiveActivityStatusPalette.color(forPhase: context.state.phase)
            let islandChatDeepLink = makeWidgetChatDeepLinkURL(
                chatId: context.state.primaryChatId,
                title: context.state.primaryTitle,
                projectName: context.state.primaryProject,
                projectId: context.state.primaryProjectId,
                phase: context.state.phase
            )

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 5) {
                        Image(systemName: LiveActivityStatusPalette.symbol(forPhase: context.state.phase))
                            .foregroundStyle(accent)
                        Text(context.state.primaryProject)
                            .font(.caption.weight(.bold))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 5) {
                        HStack(spacing: 2.5) {
                            Circle().fill(LiveActivityStatusPalette.running).frame(width: 5, height: 5)
                            Text("\(context.state.runningCount)").font(.caption2.weight(.bold).monospacedDigit())
                        }
                        HStack(spacing: 2.5) {
                            Circle().fill(LiveActivityStatusPalette.waiting).frame(width: 5, height: 5)
                            Text("\(context.state.waitingCount)").font(.caption2.weight(.bold).monospacedDigit())
                        }
                        HStack(spacing: 2.5) {
                            Circle().fill(LiveActivityStatusPalette.completed).frame(width: 5, height: 5)
                            Text("\(context.state.completedCount)").font(.caption2.weight(.bold).monospacedDigit())
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(context.state.primaryTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(context.state.currentAction)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            if let approveIntent = context.state.approveIntent {
                                Button(intent: approveIntent) {
                                    Label("Approve", systemImage: "checkmark.circle.fill")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.orange)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            } else if !isWaiting && !isCompleted {
                                Button(intent: StopWidgetChatIntent(chatId: context.state.primaryChatId, projectId: context.state.primaryProjectId)) {
                                    Label("Stop", systemImage: "stop.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.red.opacity(0.78))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            Link(destination: islandChatDeepLink) {
                                Label(isWaiting ? "Reply" : "Open", systemImage: isWaiting ? "arrow.uturn.left" : "bubble.left.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isCompleted ? .black : .white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(isCompleted ? LiveActivityStatusPalette.completed : Color.white.opacity(0.16))
                                    .clipShape(Capsule())
                            }
                            Link(destination: URL(string: "antigravity-remote://new-chat")!) {
                                Image(systemName: "square.and.pencil")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(accent)
                                    .clipShape(Capsule())
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: LiveActivityStatusPalette.symbol(forPhase: context.state.phase))
                    .foregroundStyle(accent)
            } compactTrailing: {
                let displayCount = isWaiting
                    ? context.state.waitingCount
                    : (isCompleted ? context.state.completedCount : context.state.runningCount)
                Text("\(max(1, displayCount))")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
            } minimal: {
                Image(systemName: LiveActivityStatusPalette.symbol(forPhase: context.state.phase))
                    .foregroundStyle(accent)
            }
            .widgetURL(islandChatDeepLink)
            .keylineTint(accent)
        }
    }
}
