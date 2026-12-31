import AppIntents
import SwiftUI
import WidgetKit

@main
struct AntigravityWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        AntigravityWatchStatusWidget()
    }
}

// MARK: - Interactive Watch Widget AppIntents (Tap Blue / Orange / Green Numbers -> Open & Cycle Chats on iPhone)

@available(watchOS 10.0, *)
struct WatchCycleStatusChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Status Chat on Phone"
    static var description = IntentDescription("Opens and cycles running, waiting, or completed chats on your phone directly from the watch face.")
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
                WidgetCenter.shared.reloadAllTimelines()
                let badge = cycled.total > 1 ? "\(cycled.index)/\(cycled.total)" : ""
                _ = await SharedBridgeAPI.requestOpenChatOnPhone(
                    chatId: cycled.chat.id,
                    projectId: cycled.chat.projectId,
                    title: cycled.chat.title,
                    category: cat.rawValue,
                    badge: badge
                )
            } else if let recent = snap.recentChats.first {
                _ = await SharedBridgeAPI.requestOpenChatOnPhone(
                    chatId: recent.id,
                    projectId: recent.projectId,
                    title: recent.title,
                    category: cat.rawValue
                )
            }
        } else {
            WidgetCenter.shared.reloadAllTimelines()
        }
        return .result()
    }
}

@available(watchOS 10.0, *)
struct WatchOpenFocusedChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Focused Chat on Phone"
    static var description = IntentDescription("Opens the currently highlighted chat on your phone.")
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
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        var snap = SharedBridgeStore.loadSnapshot()
        let isStale = snap.map { Date().timeIntervalSince($0.updatedAt) > 2.5 } ?? true
        if snap == nil || isStale {
            if let fresh = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() {
                snap = fresh
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        if let snap {
            let target = (!cleanId.isEmpty ? snap.activeChats.first(where: { $0.id == cleanId }) : nil)
                ?? SharedBridgeStore.resolveFocusedChat(in: snap)?.chat
                ?? snap.recentChats.first
            if let target {
                _ = await SharedBridgeAPI.requestOpenChatOnPhone(
                    chatId: target.id,
                    projectId: target.projectId,
                    title: target.title
                )
            }
        } else if !cleanId.isEmpty {
            _ = await SharedBridgeAPI.requestOpenChatOnPhone(chatId: cleanId)
        }
        return .result()
    }
}

// MARK: - Timeline Entry & Provider

struct WatchStatusWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: SharedWidgetSnapshot
    let focusedChat: SharedChatSummary?
    let focusedCategory: StatusCounterCategory
    let focusedIndex: Int
    let focusedTotal: Int
}

struct WatchStatusWidgetProvider: TimelineProvider {
    private static let activeRefreshIntervalSeconds: TimeInterval = 60
    private static let idleRefreshIntervalSeconds: TimeInterval = 3 * 60

    private static func makeEntry(date: Date = Date(), snapshot: SharedWidgetSnapshot) -> WatchStatusWidgetEntry {
        if let resolved = SharedBridgeStore.resolveFocusedChat(in: snapshot) {
            return WatchStatusWidgetEntry(
                date: date,
                snapshot: snapshot,
                focusedChat: resolved.chat,
                focusedCategory: resolved.category,
                focusedIndex: resolved.index,
                focusedTotal: resolved.total
            )
        }
        return WatchStatusWidgetEntry(
            date: date,
            snapshot: snapshot,
            focusedChat: snapshot.recentChats.first,
            focusedCategory: .running,
            focusedIndex: 1,
            focusedTotal: 1
        )
    }

    func placeholder(in context: Context) -> WatchStatusWidgetEntry {
        Self.makeEntry(snapshot: Self.previewSnapshot)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchStatusWidgetEntry) -> Void) {
        if context.isPreview {
            completion(Self.makeEntry(snapshot: Self.previewSnapshot))
            return
        }
        let cached = SharedBridgeStore.loadSnapshot() ?? SharedWidgetSnapshot(isConnected: false)
        completion(Self.makeEntry(snapshot: cached))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchStatusWidgetEntry>) -> Void) {
        Task {
            let cached = SharedBridgeStore.loadSnapshot()
            let fetched = await SharedBridgeAPI.fetchStatusAndSaveSnapshot()
            let snap = fetched ?? cached ?? SharedWidgetSnapshot(isConnected: false)
            let now = Date()
            let isBusy = (snap.effectiveRunningCount + snap.effectiveWaitingCount) > 0
            let interval = isBusy ? Self.activeRefreshIntervalSeconds : Self.idleRefreshIntervalSeconds
            let nextUpdate = now.addingTimeInterval(interval)
            let entry = Self.makeEntry(date: now, snapshot: snap)
            completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
        }
    }

    static let previewSnapshot = SharedWidgetSnapshot(
        hostName: "MacBook",
        isConnected: true,
        activeCount: 4,
        runningCount: 3,
        waitingCount: 1,
        completedCount: 1,
        activeChats: [
            SharedChatSummary(
                id: "preview-1",
                title: "Approve deploy",
                projectName: "Remote",
                projectId: "remote",
                phase: "waitingForUser",
                currentAction: "Waiting for input",
                stepCount: 12
            ),
            SharedChatSummary(
                id: "preview-2",
                title: "Watch widget ready",
                projectName: "Remote",
                projectId: "remote",
                phase: "completed",
                currentAction: "Done",
                stepCount: 9
            ),
            SharedChatSummary(
                id: "preview-3",
                title: "Running sync tests",
                projectName: "Core",
                projectId: "core",
                phase: "running",
                currentAction: "Testing...",
                stepCount: 5
            )
        ]
    )
}

struct AntigravityWatchStatusWidget: Widget {
    static let kind = "com.solotounicorn.AntigravityRemote.WatchStatusWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: WatchStatusWidgetProvider()) { entry in
            AntigravityWatchStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("Chat Status")
        .description("MacBook-style 3-status counters (Running, Waiting, Completed). Tap any number to open and cycle those chats on iPhone.")
        .supportedFamilies([
            .accessoryRectangular,
            .accessoryCircular,
            .accessoryInline,
            .accessoryCorner
        ])
    }
}

private enum WatchWidgetPalette {
    static let running = Color(red: 0.25, green: 0.62, blue: 1.0)
    static let waiting = Color(red: 1.0, green: 0.60, blue: 0.08)
    static let completed = Color(red: 0.19, green: 0.82, blue: 0.35)

    static func color(for category: StatusCounterCategory) -> Color {
        switch category {
        case .running: return running
        case .waiting: return waiting
        case .completed: return completed
        }
    }

    static func statusURL(for category: StatusCounterCategory) -> URL {
        URL(string: "antigravity-watch://status/\(category.rawValue)")!
    }

    static var homeURL: URL {
        URL(string: "antigravity-watch://home")!
    }

    static func inlineSummary(for snapshot: SharedWidgetSnapshot) -> String {
        guard snapshot.isConnected else { return "Offline" }
        let r = snapshot.effectiveRunningCount
        let w = snapshot.effectiveWaitingCount
        let c = snapshot.effectiveCompletedCount
        if r == 0 && w == 0 && c == 0 {
            return "0 · 0 · 0"
        }
        return "\(r) · \(w) · \(c)"
    }
}

private struct AntigravityWatchStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchStatusWidgetEntry

    private var runningCount: Int { entry.snapshot.effectiveRunningCount }
    private var waitingCount: Int { entry.snapshot.effectiveWaitingCount }
    private var completedCount: Int { entry.snapshot.effectiveCompletedCount }
    private var hasAnyActiveOrDone: Bool { (runningCount + waitingCount + completedCount) > 0 }

    private var primaryCategory: StatusCounterCategory {
        if waitingCount > 0 { return .waiting }
        if completedCount > 0 { return .completed }
        return .running
    }

    private var primaryColor: Color {
        guard entry.snapshot.isConnected else { return .red }
        if !hasAnyActiveOrDone { return WatchWidgetPalette.completed }
        return WatchWidgetPalette.color(for: entry.focusedCategory)
    }

    private var primaryURL: URL {
        guard hasAnyActiveOrDone else { return WatchWidgetPalette.homeURL }
        return WatchWidgetPalette.statusURL(for: primaryCategory)
    }

    var body: some View {
        switch family {
        case .accessoryRectangular:
            rectangularView
                .containerBackground(for: .widget) { Color.clear }
        case .accessoryCircular:
            circularView
                .widgetURL(primaryURL)
                .containerBackground(for: .widget) { Color.clear }
        case .accessoryCorner:
            cornerView
                .widgetURL(primaryURL)
                .containerBackground(for: .widget) { Color.clear }
        case .accessoryInline:
            inlineView
                .widgetURL(primaryURL)
                .containerBackground(for: .widget) { Color.clear }
        default:
            rectangularView
                .containerBackground(for: .widget) { Color.clear }
        }
    }

    private var rectangularView: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                statusCounterButton(
                    category: .running,
                    count: runningCount,
                    color: WatchWidgetPalette.running,
                    isFocused: hasAnyActiveOrDone && entry.focusedCategory == .running && runningCount > 0
                )
                statusCounterButton(
                    category: .waiting,
                    count: waitingCount,
                    color: WatchWidgetPalette.waiting,
                    isFocused: hasAnyActiveOrDone && entry.focusedCategory == .waiting && waitingCount > 0
                )
                statusCounterButton(
                    category: .completed,
                    count: completedCount,
                    color: WatchWidgetPalette.completed,
                    isFocused: hasAnyActiveOrDone && entry.focusedCategory == .completed && completedCount > 0
                )
            }

            Button(intent: WatchOpenFocusedChatIntent(chatId: entry.focusedChat?.id ?? "")) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(primaryColor)
                        .frame(width: 5, height: 5)

                    if !entry.snapshot.isConnected {
                        Text("Mac offline · Tap to sync")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if hasAnyActiveOrDone, let chat = entry.focusedChat {
                        if entry.focusedTotal > 1 {
                            Text("\(entry.focusedIndex)/\(entry.focusedTotal)")
                                .font(.system(size: 9, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(primaryColor)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(primaryColor.opacity(0.20))
                                .clipShape(Capsule())
                        }
                        Text("\(chat.projectName) · \(chat.title)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } else {
                        Text("All idle · \(entry.snapshot.hostName)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, minHeight: 21, maxHeight: 21, alignment: .leading)
                .background(Color.white.opacity(0.08))
                .clipShape(Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusCounterButton(
        category: StatusCounterCategory,
        count: Int,
        color: Color,
        isFocused: Bool
    ) -> some View {
        let isActive = entry.snapshot.isConnected && count > 0
        return Button(intent: WatchCycleStatusChatIntent(category: category.rawValue)) {
            HStack(spacing: 4.5) {
                ZStack {
                    if isActive {
                        Circle()
                            .stroke(color.opacity(0.38), lineWidth: 1.4)
                            .frame(width: 9.5, height: 9.5)
                    }
                    Circle()
                        .fill(isActive ? color : color.opacity(0.35))
                        .frame(width: 6, height: 6)
                }
                .frame(width: 10, height: 10)

                Text("\(count)")
                    .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isActive ? Color.primary : Color.secondary.opacity(0.55))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isActive ? color.opacity(isFocused ? 0.28 : 0.16) : Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isActive ? color.opacity(isFocused ? 0.85 : 0.42) : Color.white.opacity(0.10),
                        lineWidth: isFocused ? 1.2 : 0.8
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var circularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            Circle()
                .stroke(primaryColor.opacity(0.38), lineWidth: 2.5)
                .padding(2.5)

            if entry.snapshot.isConnected {
                HStack(spacing: 3) {
                    miniCircularCount(runningCount, color: WatchWidgetPalette.running)
                    miniCircularCount(waitingCount, color: WatchWidgetPalette.waiting)
                    miniCircularCount(completedCount, color: WatchWidgetPalette.completed)
                }
            } else {
                Text("OFF")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.red)
            }
        }
    }

    private func miniCircularCount(_ count: Int, color: Color) -> some View {
        VStack(spacing: 1) {
            Circle()
                .fill(count > 0 ? color : color.opacity(0.35))
                .frame(width: 4.5, height: 4.5)
            Text("\(count)")
                .font(.system(size: 10.5, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(count > 0 ? Color.primary : Color.secondary.opacity(0.5))
        }
    }

    private var cornerView: some View {
        ZStack {
            Circle()
                .fill(primaryColor)
                .frame(width: 14, height: 14)
        }
        .widgetLabel {
            Text(WatchWidgetPalette.inlineSummary(for: entry.snapshot))
                .foregroundStyle(primaryColor)
        }
    }

    private var inlineView: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(primaryColor)
                .frame(width: 7, height: 7)
            Text(WatchWidgetPalette.inlineSummary(for: entry.snapshot))
        }
    }
}
