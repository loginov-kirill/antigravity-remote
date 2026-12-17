import WidgetKit
import SwiftUI
import ActivityKit
import AppIntents

@main
struct AntigravityWidgetsBundle: WidgetBundle {
    var body: some Widget {
        AntigravityLiveActivityWidget()
        AntigravityDashboardWidget()
        AntigravityQuotasWidget()
        AntigravityLockScreenWidget()
        if #available(iOS 18.0, *) {
            NewChatControlWidget()
            WalkAndTalkControlWidget()
            SmartActionControlWidget()
        }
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
                    Text("Antigravity")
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
        .description("Quickly open Antigravity to start a new chat from the Lock Screen.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

@available(iOS 18.0, *)
struct OpenNewChatControlIntent: AppIntent {
    static var title: LocalizedStringResource = "New Chat"
    static var description = IntentDescription("Opens Antigravity directly to the New Chat screen.")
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
        .description("Open Antigravity to start a new chat.")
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
    static var description = IntentDescription("Opens the waiting agent chat, active Walk & Talk cockpit, or instant new chat.")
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

struct AntigravityLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AntigravityActivityAttributes.self) { context in
            // Lock Screen / Banner Live Activity
            let isWaiting = context.state.phase == "waitingForUser"
            let accent: Color = isWaiting ? .orange : Color(red: 0.28, green: 0.68, blue: 1.0)
            let chatDeepLink = makeWidgetChatDeepLinkURL(
                chatId: context.state.primaryChatId,
                title: context.state.primaryTitle,
                projectName: context.state.primaryProject,
                projectId: context.state.primaryProjectId,
                phase: context.state.phase
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: isWaiting ? "exclamationmark.bubble.fill" : "sparkles")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(accent)
                    Text(context.state.primaryProject)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    if context.state.waitingCount > 0 {
                        Text("Waiting: \(context.state.waitingCount)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange)
                            .clipShape(Capsule())
                    } else {
                        Text("Active: \(context.state.activeCount)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.2))
                            .clipShape(Capsule())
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
                    if isWaiting {
                        Button(intent: ApproveWidgetChatIntent(chatId: context.state.primaryChatId, projectId: context.state.primaryProjectId)) {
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
                    } else {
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
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.14))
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
        } dynamicIsland: { context in
            let isWaiting = context.state.phase == "waitingForUser"
            let accent: Color = isWaiting ? .orange : Color(red: 0.28, green: 0.68, blue: 1.0)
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
                        Image(systemName: isWaiting ? "exclamationmark.bubble.fill" : "sparkles")
                            .foregroundStyle(accent)
                        Text(context.state.primaryProject)
                            .font(.caption.weight(.bold))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(isWaiting ? "Needs input" : "Step \(context.state.stepCount)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accent)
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
                            if isWaiting {
                                Button(intent: ApproveWidgetChatIntent(chatId: context.state.primaryChatId, projectId: context.state.primaryProjectId)) {
                                    Label("Approve", systemImage: "checkmark.circle.fill")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.orange)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            } else {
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
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.16))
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
                Image(systemName: isWaiting ? "exclamationmark.bubble.fill" : "sparkles")
                    .foregroundStyle(accent)
            } compactTrailing: {
                Text("\(context.state.activeCount)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
            } minimal: {
                Image(systemName: isWaiting ? "exclamationmark.bubble.fill" : "sparkles")
                    .foregroundStyle(accent)
            }
            .widgetURL(islandChatDeepLink)
            .keylineTint(accent)
        }
    }
}
