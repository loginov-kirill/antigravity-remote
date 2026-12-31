import SwiftUI
import AppKit

// MARK: - Native macOS Blur Background

struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: .vibrantDark)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

// MARK: - Dedicated Header & Edge Drag Handles (Keep Buttons 100% Single-Click Responsive)

final class DraggableNSView: NSView {
    var isDockedMode: Bool = false
    var onDockDragLocation: ((NSPoint) -> Void)?
    var onTapWithoutDrag: (() -> Void)?

    private var mouseDownScreenPoint: NSPoint = .zero
    private var didDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if !isDockedMode {
            window?.performDrag(with: event)
            return
        }
        mouseDownScreenPoint = NSEvent.mouseLocation
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDockedMode else { return }
        let cur = NSEvent.mouseLocation
        if !didDrag {
            let dist = hypot(cur.x - mouseDownScreenPoint.x, cur.y - mouseDownScreenPoint.y)
            guard dist >= 5 else { return }
            didDrag = true
        }
        onDockDragLocation?(cur)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDockedMode else { return }
        if !didDrag {
            onTapWithoutDrag?()
        }
        didDrag = false
    }
}

struct WindowDragHandle: NSViewRepresentable {
    var isDockedMode: Bool = false
    var onDockDragLocation: ((NSPoint) -> Void)? = nil
    var onTapWithoutDrag: (() -> Void)? = nil

    func makeNSView(context: Context) -> DraggableNSView {
        let v = DraggableNSView()
        v.isDockedMode = isDockedMode
        v.onDockDragLocation = onDockDragLocation
        v.onTapWithoutDrag = onTapWithoutDrag
        return v
    }

    func updateNSView(_ nsView: DraggableNSView, context: Context) {
        nsView.isDockedMode = isDockedMode
        nsView.onDockDragLocation = onDockDragLocation
        nsView.onTapWithoutDrag = onTapWithoutDrag
    }
}

// MARK: - Compact GPU-Friendly Orbital Spinner (Zero CPU Conic Rasterization)

struct OrbitalSpinner: View {
    var color: Color = Color(red: 0.45, green: 0.64, blue: 1.0)
    var size: CGFloat = 12.5
    @State private var isSpinning = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.22), lineWidth: 1.75)
            Circle()
                .trim(from: 0.10, to: 0.76)
                .stroke(
                    LinearGradient(
                        colors: [color.opacity(0.18), color],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    style: StrokeStyle(lineWidth: 1.75, lineCap: .round)
                )
                .rotationEffect(.degrees(isSpinning ? 360 : 0))
                .animation(.linear(duration: 0.95).repeatForever(autoreverses: false), value: isSpinning)
        }
        .frame(width: size, height: size)
        .onAppear {
            isSpinning = true
        }
    }
}

private struct CardsNaturalHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Root HUD View

struct HUDRootView: View {
    @ObservedObject var monitor: AntigravityMonitor
    @ObservedObject var settings: HUDSettings
    @ObservedObject var interaction: HUDInteractionState
    @ObservedObject var portsMonitor = LocalPortsMonitor.shared
    @ObservedObject var voice = VoiceWakeManager.shared
    @ObservedObject var cloudMonitor = CloudFleetMonitor.shared
    @ObservedObject var claudeMonitor = ClaudeCodeMonitor.shared
    @ObservedObject var quotaMonitor = QuotaBurnMonitor.shared
    @ObservedObject var crashMonitor = CrashReportMonitor.shared
    var onLayoutChanged: () -> Void
    var onRequestKeyboardFocus: () -> Void
    var onComposingStateChanged: (Bool) -> Void
    var onCollapseHoverAfterAction: () -> Void
    var onDockDragLocation: (NSPoint) -> Void

    private let collapsedMaxItems = 3

    @State private var isNewChatOpen = false
    @State private var isPortsDrawerOpen = false
    @State private var isQuotaDrawerOpen = false
    @State private var newChatTargetRuntime: ChatRuntimeSource = .mac
    @State private var autoExpandCardId: String? = nil
    @State private var activeInlineCardIds: Set<String> = []
    @State private var isExpandButtonHovered = false
    @State private var cardsNaturalHeight: CGFloat = 0
    @State private var copiedPortURL: Int? = nil
    @State private var availableProjects: [(id: String, name: String)] = []
    @State private var selectedProjectId: String = ""
    @State private var newChatPrompt: String = ""
    @State private var isCreatingChat = false
    @State private var newChatError: String? = nil
    @State private var lastStatusCycleId: String? = nil
    @FocusState private var isNewChatFieldFocused: Bool

    private var isClaudeMode: Bool {
        settings.agentProvider == .claudeCode
    }

    private var isCloudActiveInUI: Bool {
        settings.showCloudAgentsInHUD && cloudMonitor.isConfigured
    }

    private var effectiveScope: HUDFleetScope {
        isCloudActiveInUI ? settings.hudFleetScope : .mac
    }

    private var includeAGYInFeed: Bool {
        settings.hudEngineFilter != .claudeCode
    }

    private var includeClaudeInFeed: Bool {
        settings.hudEngineFilter != .antigravity
    }

    private var combinedRunningCount: Int {
        let agy = includeAGYInFeed ? monitor.runningCount : 0
        let cc = includeClaudeInFeed ? claudeMonitor.runningCount : 0
        let cloud = (isCloudActiveInUI && includeAGYInFeed) ? cloudMonitor.runningCount : 0
        return agy + cc + cloud
    }

    private var combinedWaitingCount: Int {
        let agy = includeAGYInFeed ? monitor.waitingCount : 0
        let cc = includeClaudeInFeed ? claudeMonitor.waitingCount : 0
        let cloud = (isCloudActiveInUI && includeAGYInFeed) ? cloudMonitor.waitingCount : 0
        return agy + cc + cloud
    }

    private var combinedCompletedCount: Int {
        let agy = includeAGYInFeed ? monitor.completedCount : 0
        let cc = includeClaudeInFeed ? claudeMonitor.completedCount : 0
        let cloud = (isCloudActiveInUI && includeAGYInFeed) ? cloudMonitor.completedCount : 0
        return agy + cc + cloud
    }

    private var combinedActiveCount: Int {
        combinedRunningCount + combinedWaitingCount
    }

    private static func phaseSortRank(_ phase: ChatPhase) -> Int {
        switch phase {
        case .waitingForUser: return 0
        case .completed:      return 1
        case .running:        return 2
        case .backgroundTask: return 3
        }
    }

    private static func sortUnifiedActivities(_ list: [ChatActivity]) -> [ChatActivity] {
        list.sorted { lhs, rhs in
            let lRank = phaseSortRank(lhs.phase)
            let rRank = phaseSortRank(rhs.phase)
            if lRank != rRank { return lRank < rRank }
            if lhs.lastModifiedAt != rhs.lastModifiedAt {
                return lhs.lastModifiedAt > rhs.lastModifiedAt
            }
            return lhs.id < rhs.id
        }
    }

    private var unifiedMacItems: [ChatActivity] {
        var combined: [ChatActivity] = []
        if includeAGYInFeed { combined.append(contentsOf: monitor.items) }
        if includeClaudeInFeed { combined.append(contentsOf: claudeMonitor.items) }
        return combined.count <= 1 ? combined : Self.sortUnifiedActivities(combined)
    }

    private var unifiedActiveItems: [ChatActivity] {
        var combined = unifiedMacItems
        if isCloudActiveInUI && !cloudMonitor.activeItems.isEmpty {
            let cloudFiltered = cloudMonitor.activeItems.filter { item in
                if item.isClaudeCode { return includeClaudeInFeed }
                return includeAGYInFeed
            }
            combined.append(contentsOf: cloudFiltered)
        }
        return combined.count <= 1 ? combined : Self.sortUnifiedActivities(combined)
    }

    private var scopedActiveItems: [ChatActivity] {
        switch effectiveScope {
        case .all:
            return unifiedActiveItems
        case .mac:
            return unifiedMacItems
        case .cloud:
            return cloudMonitor.activeItems.filter { item in
                item.isClaudeCode ? includeClaudeInFeed : includeAGYInFeed
            }
        }
    }

    private var isDrawerExpanded: Bool {
        interaction.isDrawerExpanded(settings: settings)
    }

    private var hasAnyInlineActivity: Bool {
        isNewChatOpen || isPortsDrawerOpen || isQuotaDrawerOpen || !activeInlineCardIds.isEmpty
    }

    var body: some View {
        Group {
            if settings.dockPosition.isDocked {
                dockedCompositeView
            } else if settings.isCollapsedToPill {
                collapsedPillView
            } else {
                liveExpandedDrawerView
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: monitor.items) { _, _ in
            pruneInlineCardIds()
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: cloudMonitor.activeItems) { _, _ in
            pruneInlineCardIds()
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: portsMonitor.devPorts) { _, _ in
            if isPortsDrawerOpen {
                DispatchQueue.main.async { onLayoutChanged() }
            }
        }
        .onChange(of: isDrawerExpanded) { _, expanded in
            if expanded {
                Task { await quotaMonitor.refreshIfNeeded(maxAge: 35) }
                if isCloudActiveInUI {
                    let stale = cloudMonitor.lastSyncedAt.map { Date().timeIntervalSince($0) > 25 } ?? true
                    if stale {
                        Task { await cloudMonitor.refreshNow() }
                    }
                }
            } else if hasAnyInlineActivity {
                isNewChatOpen = false
                isPortsDrawerOpen = false
                isQuotaDrawerOpen = false
                activeInlineCardIds.removeAll()
                onComposingStateChanged(false)
            }
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: settings.isCollapsedToPill) { _, collapsed in
            if collapsed && hasAnyInlineActivity {
                isNewChatOpen = false
                isPortsDrawerOpen = false
                isQuotaDrawerOpen = false
                activeInlineCardIds.removeAll()
                onComposingStateChanged(false)
            }
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: settings.isListExpanded) { _, _ in
            DispatchQueue.main.async { onLayoutChanged() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { onLayoutChanged() }
        }
        .onChange(of: settings.hudFleetScope) { _, _ in
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: isNewChatOpen) { _, _ in
            onComposingStateChanged(hasAnyInlineActivity)
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: isPortsDrawerOpen) { _, _ in
            onComposingStateChanged(hasAnyInlineActivity)
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: isQuotaDrawerOpen) { _, _ in
            onComposingStateChanged(hasAnyInlineActivity)
            DispatchQueue.main.async { onLayoutChanged() }
        }
    }

    private func pruneInlineCardIds() {
        let validIds = Set(unifiedActiveItems.map(\.id)).union(cloudMonitor.recentItems.map(\.id))
        let pruned = activeInlineCardIds.intersection(validIds)
        if pruned != activeInlineCardIds {
            activeInlineCardIds = pruned
            onComposingStateChanged(isNewChatOpen || isPortsDrawerOpen || isQuotaDrawerOpen || !pruned.isEmpty)
        }
    }

    @ViewBuilder
    private var liveExpandedDrawerView: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
            expandedPanelView(now: timeline.date)
        }
    }

    @ViewBuilder
    private var dockedCompositeView: some View {
        switch settings.dockPosition {
        case .top:
            VStack(alignment: interaction.topHorizontalAlignment, spacing: 8) {
                dockedStripView(vertical: false)
                    .padding(.horizontal, 4)
                if isDrawerExpanded {
                    liveExpandedDrawerView
                }
            }
        case .bottom:
            VStack(alignment: .center, spacing: 6) {
                if isDrawerExpanded {
                    liveExpandedDrawerView
                }
                dockedStripView(vertical: false)
                    .padding(.horizontal, 4)
            }
        case .left:
            HStack(alignment: .top, spacing: 5) {
                dockedStripView(vertical: true)
                if isDrawerExpanded {
                    liveExpandedDrawerView
                }
            }
        case .right:
            HStack(alignment: .top, spacing: 5) {
                if isDrawerExpanded {
                    liveExpandedDrawerView
                }
                dockedStripView(vertical: true)
            }
        case .floating:
            liveExpandedDrawerView
        }
    }

    private func handleTopStripCategoryTap(_ category: AntigravityMonitor.QuickStatusCategory) {
        let candidates: [ChatActivity]
        switch category {
        case .waiting:
            candidates = unifiedActiveItems.filter { $0.phase == .waitingForUser }
        case .completed:
            candidates = unifiedActiveItems.filter { $0.phase.isCompleted }
        case .running:
            candidates = unifiedActiveItems.filter { $0.phase == .running || $0.phase == .backgroundTask }
        }
        guard !candidates.isEmpty else {
            settings.isDrawerPinnedOpen.toggle()
            return
        }
        let chosen: ChatActivity
        if candidates.count == 1 {
            chosen = candidates[0]
        } else if let prev = lastStatusCycleId,
                  let idx = candidates.firstIndex(where: { $0.id == prev }) {
            chosen = candidates[(idx + 1) % candidates.count]
        } else {
            chosen = candidates[0]
        }
        lastStatusCycleId = chosen.id

        if chosen.isClaudeCode {
            claudeMonitor.activateConversation(chosen)
            if !settings.isDrawerPinnedOpen {
                onCollapseHoverAfterAction()
            }
        } else if chosen.isCloud {
            if isCloudActiveInUI && settings.hudFleetScope == .mac {
                settings.hudFleetScope = .all
            }
            interaction.isHoverExpanded = true
            settings.isDrawerPinnedOpen = true
            autoExpandCardId = chosen.id
            DispatchQueue.main.async { onLayoutChanged() }
        } else {
            monitor.activateConversation(chosen)
            if !settings.isDrawerPinnedOpen {
                onCollapseHoverAfterAction()
            }
        }
    }

    private func dockedStripView(vertical: Bool) -> some View {
        DockedStatusStripView(
            monitor: monitor,
            cloudMonitor: cloudMonitor,
            claudeMonitor: claudeMonitor,
            settings: settings,
            dockPosition: settings.dockPosition,
            vertical: vertical,
            targetHeight: settings.dockPosition == .top ? interaction.topStripHeight : 24,
            onStatusTap: { category in
                handleTopStripCategoryTap(category)
            },
            onTogglePinDrawer: {
                if settings.isDrawerPinnedOpen {
                    settings.isDrawerPinnedOpen = false
                    onCollapseHoverAfterAction()
                } else {
                    settings.isDrawerPinnedOpen = true
                }
            },
            onClearAllCompleted: {
                _ = monitor.clearAllCompleted()
                _ = claudeMonitor.clearAllCompleted()
                if isCloudActiveInUI {
                    _ = cloudMonitor.clearAllCompleted()
                }
            },
            onDockDragLocation: onDockDragLocation
        )
    }

    // MARK: - Collapsed Dynamic Pill

    private var collapsedPillView: some View {
        Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                settings.isCollapsedToPill = false
            }
        } label: {
            HStack(spacing: 6) {
                pillLeadingIndicator

                Text(pillSummaryText)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                ZStack {
                    VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
                    Color.black.opacity(0.35)
                }
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(pillBorderColor, lineWidth: 0.9)
            )
            .shadow(color: .black.opacity(0.32), radius: 8, x: 0, y: 3)
        }
        .buttonStyle(.plain)
        .padding(4)
    }

    @ViewBuilder
    private var pillLeadingIndicator: some View {
        if combinedWaitingCount > 0 {
            Image(systemName: "bubble.left.and.exclamationmark.bubble.right.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.orange)
        } else if combinedActiveCount > 0 {
            OrbitalSpinner(size: 11.5)
        } else if !unifiedActiveItems.isEmpty {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.green)
        } else {
            Image(systemName: "sparkles")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    private var pillSummaryText: String {
        if combinedWaitingCount > 0 {
            if combinedCompletedCount > 0 {
                return "Waiting · \(combinedActiveCount) · ✓\(combinedCompletedCount)"
            }
            return "Waiting · \(combinedActiveCount)"
        }
        if combinedActiveCount > 0 {
            if combinedCompletedCount > 0 {
                return "Agents · \(combinedActiveCount) · ✓\(combinedCompletedCount)"
            }
            return "Agents · \(combinedActiveCount)"
        }
        let doneCount = unifiedActiveItems.count
        if doneCount > 0 {
            return "Done ✓ · \(doneCount)"
        }
        return "Agents"
    }

    private var pillBorderColor: Color {
        if combinedWaitingCount > 0 {
            return Color.orange.opacity(0.55)
        }
        if combinedCompletedCount > 0 {
            return Color.green.opacity(0.45)
        }
        if combinedActiveCount > 0 {
            return Color(red: 0.45, green: 0.62, blue: 1.0).opacity(0.42)
        }
        if !unifiedActiveItems.isEmpty {
            return Color.green.opacity(0.45)
        }
        return Color.white.opacity(0.16)
    }

    // MARK: - Compact Expanded HUD Panel

    private var maxCardsListHeight: CGFloat {
        let screenVisibleHeight = NSScreen.screens
            .first(where: { screen in
                if let x = settings.savedTopRightX, let y = settings.savedTopRightY {
                    return screen.frame.contains(NSPoint(x: x - 20, y: y - 20))
                }
                return screen == NSScreen.main
            })?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 840

        var reserved: CGFloat = 128
        if isNewChatOpen {
            reserved += 86
        }
        if isQuotaDrawerOpen {
            reserved += 170
        }
        if isPortsDrawerOpen {
            let portRows = max(1, min(6, portsMonitor.devPorts.count))
            reserved += min(210, CGFloat(portRows) * 34 + 42)
        }
        return max(200, screenVisibleHeight - reserved)
    }

    @ViewBuilder
    private func cardsStackView(chats: [ChatActivity], now: Date) -> some View {
        VStack(spacing: 4.5) {
            ForEach(chats) { chat in
                ChatCardView(
                    chat: chat,
                    monitor: monitor,
                    cloudMonitor: cloudMonitor,
                    now: now,
                    holdSeconds: settings.completionHoldSeconds,
                    autoExpandTriggerId: $autoExpandCardId,
                    onSelect: {
                        if chat.isClaudeCode {
                            claudeMonitor.activateConversation(chat)
                        } else {
                            monitor.activateConversation(chat)
                        }
                        if settings.dockPosition.isDocked && !settings.isDrawerPinnedOpen {
                            onCollapseHoverAfterAction()
                        }
                    },
                    onDismiss: {
                        if chat.isClaudeCode {
                            claudeMonitor.dismissChat(chat.id)
                        } else if chat.isCloud {
                            cloudMonitor.dismissCloudChat(chat)
                        } else {
                            monitor.dismissChat(chat.id)
                        }
                    },
                    onLayoutChanged: onLayoutChanged,
                    onRequestKeyboardFocus: onRequestKeyboardFocus,
                    onInlineActivityChanged: { isOpen in
                        if isOpen {
                            activeInlineCardIds.insert(chat.id)
                        } else {
                            activeInlineCardIds.remove(chat.id)
                        }
                        onComposingStateChanged(hasAnyInlineActivity)
                    }
                )
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: CardsNaturalHeightPreferenceKey.self, value: geo.size.height)
            }
        )
    }

    private var expandCollapseFooterButton: some View {
        let currentItems = scopedActiveItems
        let totalCount = currentItems.count
        let hiddenChats = Array(currentItems.dropFirst(collapsedMaxItems))
        let hiddenCount = hiddenChats.count
        let hiddenWaiting = hiddenChats.contains { $0.phase == .waitingForUser }
        let hiddenCompleted = hiddenChats.contains { $0.phase.isCompleted }
        let hiddenRunning = hiddenChats.contains { $0.phase == .running || $0.phase == .backgroundTask }

        return Button {
            settings.isListExpanded.toggle()
            isExpandButtonHovered = false
            DispatchQueue.main.async { onLayoutChanged() }
        } label: {
            HStack(spacing: 5) {
                if settings.isListExpanded {
                    Text("Show less")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8.5, weight: .bold))
                } else {
                    if hiddenWaiting || hiddenCompleted || hiddenRunning {
                        HStack(spacing: 3) {
                            if hiddenWaiting {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 5, height: 5)
                            }
                            if hiddenCompleted {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 5, height: 5)
                            }
                            if hiddenRunning {
                                Circle()
                                    .fill(Color(red: 0.45, green: 0.65, blue: 1.0))
                                    .frame(width: 5, height: 5)
                            }
                        }
                    }

                    Text("+\(hiddenCount) more")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))

                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                }
            }
            .foregroundStyle(.white.opacity(isExpandButtonHovered ? 0.92 : 0.66))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 4.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.white.opacity(isExpandButtonHovered ? 0.12 : 0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.white.opacity(isExpandButtonHovered ? 0.22 : 0.08), lineWidth: 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isExpandButtonHovered = hovering
        }
        .help(settings.isListExpanded ? "Collapse to top \(collapsedMaxItems) chats" : "Expand widget to show all \(totalCount) chats")
    }

    private func expandedPanelView(now: Date) -> some View {
        let activeList = scopedActiveItems
        let showingCloudRecentFallback = (effectiveScope == .cloud && activeList.isEmpty && !cloudMonitor.recentItems.isEmpty)
        let listToRender: [ChatActivity] = showingCloudRecentFallback
            ? Array(cloudMonitor.recentItems.prefix(4))
            : activeList

        return VStack(alignment: .leading, spacing: 5.5) {
            headerBar

            if let crash = crashMonitor.latestUnacknowledged {
                quietCrashMarkerBar(crash: crash)
            }

            if settings.showQuotaBarInHUD, let primaryBucket = quotaMonitor.primaryBucket {
                quietQuotaHeaderBar(bucket: primaryBucket)
                if isQuotaDrawerOpen {
                    quotaDetailDrawer
                }
            }

            if isCloudActiveInUI {
                fleetScopeBar
            }

            if isNewChatOpen {
                quickNewChatDrawer
            }

            if isPortsDrawerOpen {
                localPortsDrawer
            }

            if listToRender.isEmpty {
                if !isNewChatOpen && !isPortsDrawerOpen && !isQuotaDrawerOpen {
                    idlePlaceholder
                }
            } else {
                if showingCloudRecentFallback {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.36, green: 0.78, blue: 1.0).opacity(0.85))
                        Text("Recent on Cloud 24/7")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer()
                    }
                    .padding(.horizontal, 2)
                }

                let displayedChats = (settings.isListExpanded || showingCloudRecentFallback)
                    ? listToRender
                    : Array(listToRender.prefix(collapsedMaxItems))
                let maxListH = maxCardsListHeight
                let shouldScroll = cardsNaturalHeight > maxListH + 1

                VStack(spacing: 4.5) {
                    Group {
                        if shouldScroll {
                            ScrollView(.vertical, showsIndicators: true) {
                                cardsStackView(chats: displayedChats, now: now)
                            }
                            .frame(height: maxListH)
                        } else {
                            cardsStackView(chats: displayedChats, now: now)
                        }
                    }
                    .onPreferenceChange(CardsNaturalHeightPreferenceKey.self) { newHeight in
                        if abs(cardsNaturalHeight - newHeight) > 0.5 {
                            let wasScrolling = cardsNaturalHeight > maxListH + 1
                            let nowScrolling = newHeight > maxListH + 1
                            cardsNaturalHeight = newHeight
                            if wasScrolling != nowScrolling {
                                DispatchQueue.main.async { onLayoutChanged() }
                            }
                        }
                    }

                    if !showingCloudRecentFallback && activeList.count > collapsedMaxItems {
                        expandCollapseFooterButton
                    }
                }
            }
        }
        .padding(7.5)
        .frame(width: 344)
        .background(
            ZStack {
                VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.65),
                        Color(red: 0.05, green: 0.06, blue: 0.09).opacity(0.76)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.38), radius: 12, x: 0, y: 6)
        .padding(4)
    }

    // MARK: - Quiet Unacknowledged Crash Marker

    /// Visible but quiet: one muted line that stays until it is acknowledged.
    /// Reads only locally parsed `.ips` reports and device breadcrumbs.
    private func quietCrashMarkerBar(crash: CrashRecord) -> some View {
        let extra = crashMonitor.unacknowledgedCount - 1
        let accent = Color(red: 0.95, green: 0.42, blue: 0.38)

        return HStack(spacing: 5) {
            Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(accent.opacity(0.85))

            Text(crashMarkerTitle(crash: crash, extra: extra))
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 2)

            Button {
                crashMonitor.acknowledgeAll()
                DispatchQueue.main.async { onLayoutChanged() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 15, height: 15)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Mark crash reports as seen")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(accent.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(accent.opacity(0.22), lineWidth: 0.8)
        )
        .help(crashMarkerTooltip(crash: crash))
    }

    private func crashMarkerTitle(crash: CrashRecord, extra: Int) -> String {
        let base = crash.headline
        return extra > 0 ? "\(base)  +\(extra) more" : base
    }

    private func crashMarkerTooltip(crash: CrashRecord) -> String {
        var lines: [String] = [crash.headline]
        if !crash.signalName.isEmpty {
            lines.append(crash.signalName)
        }
        if !crash.terminationReason.isEmpty {
            lines.append(crash.terminationReason)
        }
        lines.append(contentsOf: crash.frames.prefix(5))
        return lines.joined(separator: "\n")
    }

    // MARK: - Quiet Model Quota & Burn-Rate Bar

    private func quietQuotaHeaderBar(bucket: QuotaBucketSnapshot) -> some View {
        let isElevated = bucket.severity != .calm
        let accent = bucket.severity.accentColor

        return Button {
            let opening = !isQuotaDrawerOpen
            withAnimation(.easeOut(duration: 0.15)) {
                isQuotaDrawerOpen = opening
            }
            if opening {
                Task { await quotaMonitor.refreshNow(forceAccountRefresh: true) }
            }
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 5) {
                    if isElevated {
                        Image(systemName: bucket.severity == .critical ? "flame.fill" : "bolt.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(accent)
                    }

                    Text(bucket.shortHeaderTitle)
                        .font(.system(size: 9.5, weight: isElevated ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(isElevated ? .white.opacity(0.92) : .white.opacity(0.50))
                        .lineLimit(1)

                    if !bucket.resetCountdownShort.isEmpty {
                        Text("↻ \(bucket.resetCountdownShort)")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(isElevated ? .white.opacity(0.68) : .white.opacity(0.36))
                            .lineLimit(1)
                    }

                    if let paceText = bucket.paceBadgeText {
                        Text(paceText)
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(accent.opacity(0.16))
                            .clipShape(Capsule())
                            .lineLimit(1)
                    }

                    Spacer(minLength: 3)

                    if let altHint = quotaMonitor.secondaryPoolHint, isElevated {
                        Text(altHint)
                            .font(.system(size: 8.5, weight: .medium, design: .rounded))
                            .foregroundStyle(Color(red: 0.56, green: 0.80, blue: 1.0).opacity(0.88))
                            .lineLimit(1)
                    }

                    Text("\(bucket.remainingPercent)%")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(isElevated ? accent : .white.opacity(0.62))

                    Image(systemName: isQuotaDrawerOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.36))
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(isElevated ? 0.11 : 0.07))
                        Capsule()
                            .fill(isElevated ? accent.opacity(0.92) : accent.opacity(0.52))
                            .frame(width: max(3, geo.size.width * CGFloat(bucket.remainingFraction)))
                    }
                }
                .frame(height: isElevated ? 3.5 : 2.5)
            }
            .padding(.horizontal, isElevated ? 6.5 : 3)
            .padding(.vertical, isElevated ? 4.5 : 2)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isElevated ? accent.opacity(0.10) : Color.white.opacity(isQuotaDrawerOpen ? 0.05 : 0.0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isElevated ? accent.opacity(0.32) : Color.clear, lineWidth: 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Model quota remaining & burn pace — click to inspect pools or switch active model")
    }

    private var quotaDetailDrawer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.48, green: 0.76, blue: 1.0))
                Text(quotaMonitor.currentModelLabel.isEmpty ? "Quota & Burn Pace" : quotaMonitor.currentModelLabel)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Spacer()
                Button {
                    Task { await quotaMonitor.refreshNow(forceAccountRefresh: true) }
                } label: {
                    if quotaMonitor.isRefreshing {
                        OrbitalSpinner(size: 9)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                .buttonStyle(.plain)
                .help("Refresh live model quotas")

                Button {
                    SettingsWindowController.shared.show(tab: .account)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Open full Account & Quotas tab")
            }

            ForEach(quotaMonitor.pools) { pool in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(pool.name)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(pool.isCurrentModelPool ? .white.opacity(0.90) : .white.opacity(0.62))
                        if pool.isCurrentModelPool {
                            Text("ACTIVE")
                                .font(.system(size: 7.5, weight: .bold, design: .rounded))
                                .foregroundStyle(Color(red: 0.48, green: 0.78, blue: 1.0))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.18))
                                .clipShape(Capsule())
                        }
                        Spacer()
                    }

                    ForEach(pool.buckets) { b in
                        VStack(spacing: 2) {
                            HStack(spacing: 4) {
                                Text(b.windowLabel)
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.62))
                                if let rate = b.burnPercentPerHour, rate >= 0.4 {
                                    Text(String(format: "~%.0f%%/h", rate))
                                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(b.severity == .calm ? .white.opacity(0.42) : b.severity.accentColor)
                                }
                                Spacer()
                                if !b.resetCountdownShort.isEmpty {
                                    Text("resets \(b.resetCountdownShort)")
                                        .font(.system(size: 8.5, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.44))
                                }
                                Text("\(b.remainingPercent)%")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(b.severity.accentColor)
                                    .frame(minWidth: 28, alignment: .trailing)
                            }

                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.08))
                                    Capsule()
                                        .fill(b.severity.accentColor.opacity(0.88))
                                        .frame(width: max(3, geo.size.width * CGFloat(b.remainingFraction)))
                                }
                            }
                            .frame(height: 3.5)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4.5)
                .background(Color.black.opacity(0.24))
                .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            }

            // 1-Click Quick Model Switcher for shifting heavy waves
            VStack(alignment: .leading, spacing: 3.5) {
                Text("Switch Desktop Model")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.46))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(QuotaBurnMonitor.quickSwitchPresets) { preset in
                            let isCurrent = Self.matchesModelLabel(current: quotaMonitor.currentModelLabel, target: preset.fullModelName)
                            let isBusy = quotaMonitor.isSwitchingModel == preset.id
                            Button {
                                Task { await quotaMonitor.quickSwitchModel(preset) }
                            } label: {
                                HStack(spacing: 3) {
                                    if isBusy {
                                        OrbitalSpinner(size: 8)
                                    }
                                    Text(preset.shortLabel)
                                        .font(.system(size: 9, weight: isCurrent ? .bold : .medium, design: .rounded))
                                }
                                .foregroundStyle(isCurrent ? Color(red: 0.56, green: 0.84, blue: 1.0) : .white.opacity(0.75))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    isCurrent
                                        ? Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.24)
                                        : Color.white.opacity(0.07)
                                )
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(quotaMonitor.isSwitchingModel != nil)
                        }
                    }
                }
            }
        }
        .padding(7)
        .background(Color.white.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
        )
    }

    private static func matchesModelLabel(current: String, target: String) -> Bool {
        let normCur = current.lowercased().replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
        let normTgt = target.lowercased().replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
        return !normCur.isEmpty && normCur == normTgt
    }

    // MARK: - Unified Mac + Cloud 24/7 Scope Switcher

    private var fleetScopeBar: some View {
        let macCount = monitor.items.count
        let cloudCount = cloudMonitor.activeItems.count
        let allCount = macCount + cloudCount
        let cloudDotColor: Color = {
            switch cloudMonitor.connectionState {
            case .connected:
                return cloudMonitor.waitingCount > 0
                    ? .orange
                    : (cloudCount > 0 ? Color(red: 0.30, green: 0.80, blue: 1.0) : Color(red: 0.25, green: 0.84, blue: 0.52))
            case .connecting:
                return .yellow
            case .offline, .unconfigured, .paused:
                return .gray
            }
        }()

        return HStack(spacing: 3) {
            fleetScopePill(scope: .all, title: "All", count: allCount, icon: nil, dotColor: nil)
            fleetScopePill(scope: .mac, title: "Mac", count: macCount, icon: "laptopcomputer", dotColor: nil)
            fleetScopePill(scope: .cloud, title: "Cloud 24/7", count: cloudCount, icon: "icloud.fill", dotColor: cloudDotColor)

            Spacer(minLength: 2)

            Button {
                Task { await cloudMonitor.refreshNow() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.52))
                    .frame(width: 16, height: 16)
                    .background(Color.white.opacity(0.06))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Sync Cloud 24/7 status (\(cloudMonitor.connectionState.shortStatusText))")

            Button {
                cloudMonitor.openCloudWebDashboard()
            } label: {
                Image(systemName: "safari")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.42, green: 0.78, blue: 1.0).opacity(0.88))
                    .frame(width: 16, height: 16)
                    .background(Color(red: 0.30, green: 0.74, blue: 1.0).opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Open Cloud 24/7 Web Dashboard in browser")
        }
        .padding(2.5)
        .background(Color.white.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
    }

    private func fleetScopePill(
        scope: HUDFleetScope,
        title: String,
        count: Int,
        icon: String?,
        dotColor: Color?
    ) -> some View {
        let selected = effectiveScope == scope
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                settings.hudFleetScope = scope
            }
        } label: {
            HStack(spacing: 3.5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5, height: 5)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 8, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 9.5, weight: selected ? .bold : .medium, design: .rounded))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 0.5)
                        .background(Color.white.opacity(selected ? 0.18 : 0.09))
                        .clipShape(Capsule())
                }
            }
            .foregroundStyle(
                selected
                    ? (scope == .cloud ? Color(red: 0.52, green: 0.85, blue: 1.0) : .white.opacity(0.95))
                    : .white.opacity(0.56)
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(
                        selected
                            ? (scope == .cloud ? Color(red: 0.28, green: 0.72, blue: 1.0).opacity(0.22) : Color.white.opacity(0.13))
                            : Color.clear
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var selectedProjectName: String {
        if selectedProjectId.isEmpty {
            return "No Project"
        }
        return availableProjects.first(where: { $0.id == selectedProjectId })?.name ?? "Project"
    }

    private func reloadAvailableProjects(for runtime: ChatRuntimeSource) {
        if runtime == .cloud && !cloudMonitor.cloudProjects.isEmpty {
            let mapped = cloudMonitor.cloudProjects
                .filter { !$0.isAutomation && !$0.id.isEmpty && $0.id != "outside-of-project" }
                .map { (id: $0.id, name: $0.name) }
            if !mapped.isEmpty {
                availableProjects = mapped
                if selectedProjectId.isEmpty || !mapped.contains(where: { $0.id == selectedProjectId }) {
                    selectedProjectId = mapped.first?.id ?? ""
                }
                return
            }
        }
        let groups = monitor.fetchProjectsWithChats(maxPerProject: 1, totalLimit: 40)
        let mapped = groups
            .filter { !$0.projectId.isEmpty && $0.projectId != "outside-of-project" && !$0.projectId.hasPrefix("agents:") }
            .map { (id: $0.projectId, name: $0.name) }
        availableProjects = mapped
        if selectedProjectId.isEmpty || !mapped.contains(where: { $0.id == selectedProjectId }) {
            selectedProjectId = mapped.first?.id ?? ""
        }
    }

    private var quickNewChatDrawer: some View {
        let isCloudTarget = (newChatTargetRuntime == .cloud && isCloudActiveInUI)
        let accent = newChatAccent(isCloudTarget: isCloudTarget)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                newChatRuntimePicker(accent: accent)

                newChatProjectMenu(accent: accent)

                Spacer(minLength: 4)

                if let err = newChatError {
                    Text(err)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Color.red.opacity(0.9))
                        .lineLimit(1)
                }
            }

            newChatInputRow(accent: accent, isCloudTarget: isCloudTarget)
        }
        .padding(7)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(accent.opacity(0.35), lineWidth: 0.9)
        )
    }

    // The drawer is built from small typed pieces. As a single expression it ran past the
    // type checker's budget on the Swift 6.1 toolchain that CI uses.
    private func newChatAccent(isCloudTarget: Bool) -> Color {
        if newChatTargetRuntime == .claudeCode {
            return Color(red: 0.94, green: 0.58, blue: 0.38)
        }
        if isCloudTarget {
            return Color(red: 0.34, green: 0.78, blue: 1.0)
        }
        return Color(red: 0.45, green: 0.65, blue: 1.0)
    }

    private func newChatRuntimeIcon(_ rt: ChatRuntimeSource) -> String {
        switch rt {
        case .cloud: return "icloud.fill"
        case .claudeCode: return "chevron.left.forwardslash.chevron.right"
        case .mac: return "sparkles"
        }
    }

    private func newChatRuntimeLabel(_ rt: ChatRuntimeSource) -> String {
        switch rt {
        case .cloud: return "Cloud"
        case .claudeCode: return "Claude"
        case .mac: return "AGY"
        }
    }

    private func newChatRuntimeButton(_ rt: ChatRuntimeSource, accent: Color) -> some View {
        let active = newChatTargetRuntime == rt
        let labelWeight: Font.Weight = active ? .bold : .medium
        let labelColor: Color = active ? .white : .white.opacity(0.55)
        let fill: Color = active ? accent.opacity(0.32) : .clear

        return Button {
            newChatTargetRuntime = rt
            if rt == .claudeCode {
                settings.agentProvider = .claudeCode
            } else if rt == .mac {
                settings.agentProvider = .antigravity
            }
            reloadAvailableProjects(for: rt)
        } label: {
            HStack(spacing: 2.5) {
                Image(systemName: newChatRuntimeIcon(rt))
                    .font(.system(size: 7.5, weight: .semibold))
                Text(newChatRuntimeLabel(rt))
                    .font(.system(size: 9, weight: labelWeight, design: .rounded))
            }
            .foregroundStyle(labelColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func newChatRuntimePicker(accent: Color) -> some View {
        let runtimeChoices: [ChatRuntimeSource] = isCloudActiveInUI
            ? [.mac, .claudeCode, .cloud]
            : [.mac, .claudeCode]

        return HStack(spacing: 2) {
            ForEach(runtimeChoices, id: \.rawValue) { rt in
                newChatRuntimeButton(rt, accent: accent)
            }
        }
        .padding(1.5)
        .background(Color.black.opacity(0.28))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func newChatProjectMenu(accent: Color) -> some View {
        Menu {
            ForEach(availableProjects, id: \.id) { proj in
                Button {
                    selectedProjectId = proj.id
                } label: {
                    HStack {
                        Text(proj.name)
                        if proj.id == selectedProjectId {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Divider()
            Button {
                selectedProjectId = ""
            } label: {
                HStack {
                    Text("No Project (Global)")
                    if selectedProjectId.isEmpty {
                        Image(systemName: "checkmark")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(selectedProjectName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func newChatInputRow(accent: Color, isCloudTarget: Bool) -> some View {
        HStack(spacing: 5) {
            TextField(isCloudTarget ? "Start on Cloud 24/7… (Enter)" : "Start a task… (Enter)", text: $newChatPrompt)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.white)
                .focused($isNewChatFieldFocused)
                .disabled(isCreatingChat)
                .onSubmit {
                    submitNewChat()
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.32))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                )

            Button {
                submitNewChat()
            } label: {
                if isCreatingChat {
                    OrbitalSpinner(color: accent, size: 13)
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(
                            newChatPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Color.white.opacity(0.25)
                                : accent
                        )
                }
            }
            .buttonStyle(.plain)
            .disabled(isCreatingChat || newChatPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help(isCloudTarget ? "Launch task on 24/7 Cloud Server (Enter)" : "Create new chat on Mac (Enter)")
        }
    }

    private func toggleNewChatDrawer() {
        let opening = !isNewChatOpen
        if opening {
            if effectiveScope == .cloud && isCloudActiveInUI {
                newChatTargetRuntime = .cloud
            } else {
                newChatTargetRuntime = (settings.agentProvider == .claudeCode) ? .claudeCode : .mac
            }
            reloadAvailableProjects(for: newChatTargetRuntime)
            newChatError = nil
        }
        withAnimation(.easeOut(duration: 0.16)) {
            isNewChatOpen = opening
        }
        if opening {
            onRequestKeyboardFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                isNewChatFieldFocused = true
                onLayoutChanged()
            }
        } else {
            isNewChatFieldFocused = false
            DispatchQueue.main.async { onLayoutChanged() }
        }
    }

    private func submitNewChat() {
        let text = newChatPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isCreatingChat else { return }
        isCreatingChat = true
        newChatError = nil
        let targetProjectId = selectedProjectId
        let dispatchToCloud = (newChatTargetRuntime == .cloud && isCloudActiveInUI)
        let dispatchToClaude = (newChatTargetRuntime == .claudeCode)
        Task {
            let ok: Bool
            let errMsg: String?
            if dispatchToClaude {
                let cRes = await claudeMonitor.createChatInProject(projectId: targetProjectId, text: text)
                ok = cRes.ok
                errMsg = cRes.error
            } else if dispatchToCloud {
                let cRes = await cloudMonitor.createNewConversation(projectId: targetProjectId, text: text)
                ok = cRes.ok
                errMsg = cRes.error
            } else {
                let mRes = await monitor.createNewConversation(projectId: targetProjectId, text: text)
                ok = mRes.ok
                errMsg = mRes.error
            }
            await MainActor.run {
                isCreatingChat = false
                if ok {
                    newChatPrompt = ""
                    withAnimation(.easeOut(duration: 0.16)) {
                        isNewChatOpen = false
                    }
                    isNewChatFieldFocused = false
                    onLayoutChanged()
                } else {
                    newChatError = errMsg ?? "Failed to start"
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 3.5) {
            ZStack(alignment: .leading) {
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(headerDotColor)
                        .frame(width: 6.5, height: 6.5)
                        .shadow(color: headerDotColor.opacity(0.8), radius: 3)

                    Text("Agents")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .truncationMode(.tail)

                    Text(headerBadgeText)
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(headerBadgeColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(headerBadgeColor.opacity(0.15))
                        .clipShape(Capsule())
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(1)

                    Spacer(minLength: 2)
                }

                // Drag handle covers the header title/spacer area so user can drag effortlessly (or snap between edges when docked)
                WindowDragHandle(
                    isDockedMode: settings.dockPosition.isDocked,
                    onDockDragLocation: onDockDragLocation
                )
            }
            .frame(height: 18)

            if combinedCompletedCount > 0 {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        if effectiveScope != .cloud {
                            _ = monitor.clearAllCompleted()
                        }
                        if isCloudActiveInUI && effectiveScope != .mac {
                            _ = cloudMonitor.clearAllCompleted()
                        }
                    }
                } label: {
                    Image(systemName: "checkmark.gobackward")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.green.opacity(0.85))
                        .frame(width: 17, height: 17)
                        .background(Color.green.opacity(0.14))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Clear completed cards")
            }

            Button {
                let opening = !isPortsDrawerOpen
                withAnimation(.easeOut(duration: 0.16)) {
                    isPortsDrawerOpen = opening
                }
                if opening {
                    Task { _ = await portsMonitor.refreshNow() }
                }
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "network")
                        .font(.system(size: 8.5, weight: .bold))
                    if !portsMonitor.devPorts.isEmpty {
                        Text("\(portsMonitor.devPorts.count)")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    }
                }
                .foregroundStyle(
                    isPortsDrawerOpen
                        ? Color.white
                        : (portsMonitor.devPorts.isEmpty ? Color.white.opacity(0.5) : Color(red: 0.25, green: 0.85, blue: 0.56))
                )
                .padding(.horizontal, portsMonitor.devPorts.isEmpty ? 0 : 4.5)
                .frame(minWidth: 17, minHeight: 17)
                .background(
                    isPortsDrawerOpen
                        ? Color.white.opacity(0.18)
                        : (portsMonitor.devPorts.isEmpty ? Color.white.opacity(0.08) : Color(red: 0.25, green: 0.85, blue: 0.56).opacity(0.16))
                )
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(isPortsDrawerOpen ? "Hide local ports" : "Local open ports & previews (\(portsMonitor.devPorts.count))")

            Button {
                if voice.phase == .listening {
                    voice.cancelSession(playSound: true)
                } else {
                    voice.summonManually()
                }
            } label: {
                Image(systemName: voice.phase == .listening ? "waveform.circle.fill" : "waveform")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(
                        voice.phase == .listening
                            ? Color.white
                            : (voice.isEngineListening ? Color(red: 0.68, green: 0.56, blue: 1.0) : Color.white.opacity(0.45))
                    )
                    .frame(width: 17, height: 17)
                    .background(
                        voice.phase == .listening
                            ? Color(red: 0.52, green: 0.36, blue: 1.0).opacity(0.55)
                            : (voice.isEngineListening ? Color(red: 0.58, green: 0.42, blue: 1.0).opacity(0.20) : Color.white.opacity(0.08))
                    )
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(voice.isEngineListening ? "Summon voice assistant (or say \"\(settings.voiceWakeWord)\")" : "Summon voice assistant (hands-free paused)")

            MacWalkTalkHUDHeaderButton()

            Button {
                toggleNewChatDrawer()
            } label: {
                Image(systemName: isNewChatOpen ? "xmark" : "plus")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(isNewChatOpen ? Color.white : Color(red: 0.55, green: 0.76, blue: 1.0))
                    .frame(width: 17, height: 17)
                    .background(isNewChatOpen ? Color.white.opacity(0.18) : Color(red: 0.45, green: 0.65, blue: 1.0).opacity(0.18))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isNewChatOpen ? "Close new chat form" : "Quick start new chat")

            Menu {
                Section("Dock Position") {
                    ForEach(HUDDockPosition.allCases) { pos in
                        Button {
                            settings.dockPosition = pos
                        } label: {
                            HStack {
                                Label(pos.label, systemImage: pos.icon)
                                if settings.dockPosition == pos {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                if settings.dockPosition.isDocked {
                    Divider()
                    Button {
                        settings.expandDockedOnHover.toggle()
                    } label: {
                        HStack {
                            Text("Expand on Hover")
                            if settings.expandDockedOnHover {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Button("Reset Position") {
                        AppDelegate.shared?.resetHUDPositionFromSettings()
                    }
                }
            } label: {
                Image(systemName: settings.dockPosition.icon)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.68))
                    .frame(width: 17, height: 17)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 17, height: 17)
            .help("Dock position (\(settings.dockPosition.shortLabel))")

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    if settings.dockPosition.isDocked {
                        settings.isDrawerPinnedOpen.toggle()
                    } else {
                        settings.isPinnedOnTop.toggle()
                    }
                }
            } label: {
                let isActivePin = settings.dockPosition.isDocked ? settings.isDrawerPinnedOpen : settings.isPinnedOnTop
                Image(systemName: isActivePin ? "pin.fill" : "pin.slash")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(
                        isActivePin
                            ? Color(red: 0.55, green: 0.76, blue: 1.0)
                            : Color.white.opacity(0.45)
                    )
                    .frame(width: 17, height: 17)
                    .background(
                        isActivePin
                            ? Color(red: 0.45, green: 0.65, blue: 1.0).opacity(0.18)
                            : Color.white.opacity(0.08)
                    )
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(
                settings.dockPosition.isDocked
                    ? (settings.isDrawerPinnedOpen ? "Drawer pinned open (click to auto-hide on mouse exit)" : "Keep drawer pinned open")
                    : (settings.isPinnedOnTop ? "Pinned on top (click to unpin)" : "Unpinned (click to keep always on top)")
            )

            Button {
                SettingsWindowController.shared.show()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.68))
                    .frame(width: 17, height: 17)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Open Settings")

            Button {
                if settings.dockPosition.isDocked {
                    settings.isDrawerPinnedOpen = false
                    onCollapseHoverAfterAction()
                } else {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                        settings.isCollapsedToPill = true
                    }
                }
            } label: {
                Image(systemName: settings.dockPosition == .bottom ? "chevron.down" : "chevron.up")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 17, height: 17)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(settings.dockPosition.isDocked ? "Collapse drawer" : "Collapse to pill")
        }
        .padding(.horizontal, 1)
    }

    private var localPortsDrawer: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "network")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(red: 0.25, green: 0.85, blue: 0.56))
                Text("Local Ports (\(portsMonitor.devPorts.count))")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
                Button {
                    Task { _ = await portsMonitor.refreshNow() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Refresh ports")

                Button {
                    SettingsWindowController.shared.show(tab: .ports)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Open full Ports window")
            }

            if portsMonitor.devPorts.isEmpty {
                Text("No local dev servers running")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
                    .padding(.vertical, 3)
            } else {
                VStack(spacing: 4) {
                    ForEach(portsMonitor.devPorts.prefix(6)) { info in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(info.tunnelURL != nil ? Color(red: 0.35, green: 0.72, blue: 1.0) : Color(red: 0.25, green: 0.85, blue: 0.56))
                                .frame(width: 5.5, height: 5.5)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(":\(info.port)")
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white)
                                    Text(info.displayName)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.75))
                                        .lineLimit(1)
                                }
                                if let proj = info.projectName {
                                    Text(proj)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.white.opacity(0.48))
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: 4)

                            Button {
                                if let url = URL(string: info.localURL) {
                                    NSWorkspace.shared.open(url)
                                }
                            } label: {
                                Image(systemName: "safari")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .frame(width: 19, height: 19)
                                    .background(Color.white.opacity(0.09))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Open http://localhost:\(info.port)")

                            if let tunnelURL = info.tunnelURL {
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(tunnelURL, forType: .string)
                                    copiedPortURL = info.port
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                        if copiedPortURL == info.port { copiedPortURL = nil }
                                    }
                                } label: {
                                    Image(systemName: copiedPortURL == info.port ? "checkmark" : "link")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color(red: 0.35, green: 0.72, blue: 1.0))
                                        .frame(width: 19, height: 19)
                                        .background(Color(red: 0.35, green: 0.72, blue: 1.0).opacity(0.18))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Copy public HTTPS preview URL")

                                Button {
                                    RemoteTunnelManager.shared.closeDevTunnel(port: info.port)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(Color.red.opacity(0.85))
                                        .frame(width: 17, height: 17)
                                        .background(Color.red.opacity(0.16))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Stop public preview tunnel")
                            } else {
                                Button {
                                    Task {
                                        let res = await RemoteTunnelManager.shared.openDevTunnel(port: info.port)
                                        if res.ok, let urlStr = res.url {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(urlStr, forType: .string)
                                            copiedPortURL = info.port
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                                if copiedPortURL == info.port { copiedPortURL = nil }
                                            }
                                        }
                                    }
                                } label: {
                                    Group {
                                        if info.isTunnelStarting {
                                            OrbitalSpinner(color: Color(red: 0.45, green: 0.72, blue: 1.0), size: 9.5)
                                        } else {
                                            Image(systemName: "globe")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.75))
                                        }
                                    }
                                    .frame(width: 19, height: 19)
                                    .background(Color.white.opacity(0.09))
                                    .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .disabled(info.isTunnelStarting)
                                .help("Start & copy public HTTPS preview tunnel")
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4.5)
                        .background(Color.black.opacity(0.24))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
            }
        }
        .padding(7)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color(red: 0.25, green: 0.85, blue: 0.56).opacity(0.32), lineWidth: 0.9)
        )
    }

    /// Whether either agent runtime is actually installed.
    ///
    /// `dataRoots()` cannot answer this: when nothing exists it still returns the two default
    /// paths so the watchers have somewhere to point, so the roots have to be probed on disk.
    private var hasAnyRuntimeInstalled: Bool {
        if ClaudeCodeRuntime.findClaudeExecutable() != nil { return true }
        let fm = FileManager.default
        return AntigravityProfiles.shared.dataRoots().contains { fm.fileExists(atPath: $0) }
    }

    private var idlePlaceholder: some View {
        let isCloudScope = (effectiveScope == .cloud)
        // "No active chats" reads as "nothing is running right now" to someone who has the apps,
        // and as nothing at all to someone who has just installed the HUD and has neither runtime.
        // Those are different situations and the second one needs a next step.
        let noRuntime = !isCloudScope && !hasAnyRuntimeInstalled
        let message: String
        if isCloudScope {
            message = "No active Cloud 24/7 tasks (\(cloudMonitor.connectionState.shortStatusText))"
        } else if noRuntime {
            message = "No agent runtime found. Install Google Antigravity, or the claude CLI, then reopen this."
        } else {
            message = "No active chats"
        }
        return HStack(spacing: 7) {
            Image(systemName: isCloudScope ? "icloud.fill" : (noRuntime ? "exclamationmark.triangle.fill" : "moon.stars.fill"))
                .font(.system(size: 11.5))
                .foregroundStyle(noRuntime ? Color.orange.opacity(0.75) : .white.opacity(0.4))
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(noRuntime ? 0.75 : 0.5))
                .lineLimit(noRuntime ? 3 : 1)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var headerDotColor: Color {
        if combinedWaitingCount > 0 { return .orange }
        if combinedActiveCount > 0 { return Color(red: 0.40, green: 0.65, blue: 1.0) }
        if !unifiedActiveItems.isEmpty { return .green }
        return .gray
    }

    private var headerBadgeText: String {
        if combinedWaitingCount > 0 {
            return "\(combinedWaitingCount) wait"
        }
        if combinedActiveCount > 0 {
            return "\(combinedActiveCount)"
        }
        if !unifiedActiveItems.isEmpty {
            return "done"
        }
        return "idle"
    }

    private var headerBadgeColor: Color {
        if combinedWaitingCount > 0 { return .orange }
        if combinedActiveCount > 0 { return Color(red: 0.52, green: 0.72, blue: 1.0) }
        if !unifiedActiveItems.isEmpty { return .green }
        return .white.opacity(0.55)
    }
}

// MARK: - Docked 3-Status Strip (Top Notch / Screen Edges)

// MARK: - AppKit Hit & Drag Overlay for Status Strip Segments (First-Click + Drag Anywhere, Zero Grip Dots)

final class StatusChipHitNSView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onPressedChanged: ((Bool) -> Void)?
    var onTap: (() -> Void)?
    var onDragLocation: ((NSPoint) -> Void)?

    private var trackingRef: NSTrackingArea?
    private var mouseDownScreenPoint: NSPoint = .zero
    private var didDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownScreenPoint = NSEvent.mouseLocation
        didDrag = false
        onPressedChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        if !didDrag {
            let threshold: CGFloat = event.modifierFlags.contains(.command) ? 2 : 5
            guard hypot(cur.x - mouseDownScreenPoint.x, cur.y - mouseDownScreenPoint.y) >= threshold else { return }
            didDrag = true
            onPressedChanged?(false)
        }
        onDragLocation?(cur)
    }

    override func mouseUp(with event: NSEvent) {
        onPressedChanged?(false)
        if !didDrag {
            let local = convert(event.locationInWindow, from: nil)
            if bounds.insetBy(dx: -4, dy: -4).contains(local) {
                onTap?()
            }
        }
        didDrag = false
    }
}

struct StatusChipHitOverlay: NSViewRepresentable {
    var onHoverChanged: (Bool) -> Void
    var onPressedChanged: (Bool) -> Void
    var onTap: () -> Void
    var onDragLocation: (NSPoint) -> Void

    func makeNSView(context: Context) -> StatusChipHitNSView {
        let v = StatusChipHitNSView()
        v.onHoverChanged = onHoverChanged
        v.onPressedChanged = onPressedChanged
        v.onTap = onTap
        v.onDragLocation = onDragLocation
        return v
    }

    func updateNSView(_ nsView: StatusChipHitNSView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
        nsView.onPressedChanged = onPressedChanged
        nsView.onTap = onTap
        nsView.onDragLocation = onDragLocation
    }
}

// MARK: - Docked 3-Status Strip (Native macOS Menu Bar Typography & Edge Tabs)

struct DockedStatusStripView: View {
    @ObservedObject var monitor: AntigravityMonitor
    @ObservedObject var cloudMonitor: CloudFleetMonitor
    @ObservedObject var claudeMonitor: ClaudeCodeMonitor
    @ObservedObject var settings: HUDSettings
    let dockPosition: HUDDockPosition
    let vertical: Bool
    let targetHeight: CGFloat
    let onStatusTap: (AntigravityMonitor.QuickStatusCategory) -> Void
    let onTogglePinDrawer: () -> Void
    var onClearAllCompleted: (() -> Void)? = nil
    let onDockDragLocation: (NSPoint) -> Void

    @State private var hoveredCategory: AntigravityMonitor.QuickStatusCategory? = nil
    @State private var pressedCategory: AntigravityMonitor.QuickStatusCategory? = nil
    @State private var isRunningPulse = false

    private let runningColor = Color(red: 0.25, green: 0.62, blue: 1.0)
    private let waitingColor = Color(red: 1.0, green: 0.60, blue: 0.08)
    private let completedColor = Color(red: 0.19, green: 0.82, blue: 0.35)

    private var isClaudeMode: Bool {
        settings.agentProvider == .claudeCode
    }

    private var includeAGY: Bool {
        settings.hudEngineFilter != .claudeCode
    }

    private var includeClaude: Bool {
        settings.hudEngineFilter != .antigravity
    }

    private var includeCloud: Bool {
        includeAGY && settings.showCloudAgentsInHUD && cloudMonitor.isConfigured
    }

    private var runningTotal: Int {
        (includeAGY ? monitor.runningCount : 0)
            + (includeClaude ? claudeMonitor.runningCount : 0)
            + (includeCloud ? cloudMonitor.runningCount : 0)
    }

    private var waitingTotal: Int {
        (includeAGY ? monitor.waitingCount : 0)
            + (includeClaude ? claudeMonitor.waitingCount : 0)
            + (includeCloud ? cloudMonitor.waitingCount : 0)
    }

    private var completedTotal: Int {
        (includeAGY ? monitor.completedCount : 0)
            + (includeClaude ? claudeMonitor.completedCount : 0)
            + (includeCloud ? cloudMonitor.completedCount : 0)
    }

    var body: some View {
        Group {
            if vertical {
                verticalStripBody
            } else {
                horizontalStripBody
            }
        }
        .contextMenu {
            if waitingTotal > 0 {
                Button {
                    onStatusTap(.waiting)
                } label: {
                    Label("Open Waiting Chat (\(waitingTotal))", systemImage: "exclamationmark.bubble.fill")
                }
            }
            if completedTotal > 0 {
                Button {
                    onStatusTap(.completed)
                } label: {
                    Label("Open Completed Chat (\(completedTotal))", systemImage: "checkmark.circle.fill")
                }
                Button {
                    if let onClearAllCompleted {
                        onClearAllCompleted()
                    } else {
                        _ = monitor.clearAllCompleted()
                    }
                } label: {
                    Label("Clear All Completed", systemImage: "checkmark.gobackward")
                }
            }
            if runningTotal > 0 {
                Button {
                    onStatusTap(.running)
                } label: {
                    Label("Open Running Chat (\(runningTotal))", systemImage: "sparkles")
                }
            }

            if !monitor.items.isEmpty || (includeCloud && !cloudMonitor.activeItems.isEmpty) || (isClaudeMode && !claudeMonitor.items.isEmpty) {
                Divider()
            }

            Menu("Feed Engine Filter") {
                ForEach(HUDEngineFilter.allCases) { filter in
                    Button {
                        settings.hudEngineFilter = filter
                    } label: {
                        HStack {
                            Text(filter.shortLabel)
                            if settings.hudEngineFilter == filter {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Menu("Default Launch Engine") {
                ForEach(HUDAgentProvider.allCases) { provider in
                    Button {
                        settings.agentProvider = provider
                    } label: {
                        HStack {
                            Label(provider.label, systemImage: provider.icon)
                            if settings.agentProvider == provider {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            if cloudMonitor.isConfigured {
                Button {
                    settings.showCloudAgentsInHUD.toggle()
                } label: {
                    HStack {
                        Text("Include Cloud 24/7 Agents")
                        if settings.showCloudAgentsInHUD {
                            Image(systemName: "checkmark")
                        }
                    }
                }

                Button("Open Cloud 24/7 Web Dashboard") {
                    cloudMonitor.openCloudWebDashboard()
                }

                Divider()
            }

            Menu("Dock Position") {
                ForEach(HUDDockPosition.allCases) { pos in
                    Button {
                        settings.dockPosition = pos
                    } label: {
                        HStack {
                            Label(pos.label, systemImage: pos.icon)
                            if settings.dockPosition == pos {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Button {
                settings.expandDockedOnHover.toggle()
            } label: {
                HStack {
                    Text("Expand Drawer on Hover")
                    if settings.expandDockedOnHover {
                        Image(systemName: "checkmark")
                    }
                }
            }

            Button {
                onTogglePinDrawer()
            } label: {
                HStack {
                    Text("Keep Drawer Pinned Open")
                    if settings.isDrawerPinnedOpen {
                        Image(systemName: "checkmark")
                    }
                }
            }

            Divider()

            Button("Reset Position") {
                AppDelegate.shared?.resetHUDPositionFromSettings()
            }

            Button("Settings...") {
                SettingsWindowController.shared.show(tab: .hud)
            }
        }
    }

    private var horizontalStripBody: some View {
        let isTopBar = (dockPosition == .top)
        let fontSize: CGFloat = targetHeight >= 24 ? 13.0 : 12.0
        let cellHeight: CGFloat = targetHeight >= 24 ? 22.0 : 20.0

        return HStack(spacing: isTopBar ? 2 : 0) {
            if isClaudeMode {
                claudeModeBadge
            }

            statusSegment(
                category: .running,
                count: runningTotal,
                color: runningColor,
                fontSize: fontSize,
                cellHeight: cellHeight,
                vertical: false
            )

            if !isTopBar {
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .frame(width: 1, height: 11)
            }

            statusSegment(
                category: .waiting,
                count: waitingTotal,
                color: waitingColor,
                fontSize: fontSize,
                cellHeight: cellHeight,
                vertical: false
            )

            if !isTopBar {
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .frame(width: 1, height: 11)
            }

            statusSegment(
                category: .completed,
                count: completedTotal,
                color: completedColor,
                fontSize: fontSize,
                cellHeight: cellHeight,
                vertical: false
            )
        }
        .padding(.horizontal, 3)
        .frame(height: targetHeight)
        .background {
            if isTopBar {
                // Invisible on pure black Notch bar, softly smoked on light external monitor menu bars — zero borders
                Capsule()
                    .fill(Color.black.opacity(0.55))
            } else {
                Capsule()
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.92))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.13), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 5, x: 0, y: 2)
            }
        }
    }

    private var verticalStripBody: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: dockPosition == .left ? 0 : 9,
            bottomLeadingRadius: dockPosition == .left ? 0 : 9,
            bottomTrailingRadius: dockPosition == .right ? 0 : 9,
            topTrailingRadius: dockPosition == .right ? 0 : 9,
            style: .continuous
        )

        return VStack(spacing: 0) {
            statusSegment(
                category: .running,
                count: runningTotal,
                color: runningColor,
                fontSize: 12.0,
                cellHeight: 24.0,
                vertical: true
            )

            Rectangle()
                .fill(Color.white.opacity(0.09))
                .frame(width: 16, height: 1)

            statusSegment(
                category: .waiting,
                count: waitingTotal,
                color: waitingColor,
                fontSize: 12.0,
                cellHeight: 24.0,
                vertical: true
            )

            Rectangle()
                .fill(Color.white.opacity(0.09))
                .frame(width: 16, height: 1)

            statusSegment(
                category: .completed,
                count: completedTotal,
                color: completedColor,
                fontSize: 12.0,
                cellHeight: 24.0,
                vertical: true
            )
        }
        .padding(.vertical, 3)
        .padding(.leading, dockPosition == .left ? 3 : 4)
        .padding(.trailing, dockPosition == .right ? 3 : 4)
        .background(
            shape
                .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.92))
        )
        .overlay(
            shape
                .strokeBorder(Color.white.opacity(0.13), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.34), radius: 5, x: dockPosition == .left ? 2 : -2, y: 2)
    }

    private func statusSegment(
        category: AntigravityMonitor.QuickStatusCategory,
        count: Int,
        color: Color,
        fontSize: CGFloat,
        cellHeight: CGFloat,
        vertical: Bool
    ) -> some View {
        let isHovered = hoveredCategory == category
        let isPressed = pressedCategory == category
        let isActive = count > 0

        return HStack(spacing: 4.5) {
            uniformDotIndicator(category: category, isActive: isActive, color: color)

            Text("\(count)")
                .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(
                    isActive
                        ? Color.white.opacity(0.96)
                        : Color.white.opacity(isHovered ? 0.68 : 0.38)
                )
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, vertical ? 6 : 7)
        .frame(minWidth: vertical ? 32 : nil)
        .frame(height: cellHeight)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.white.opacity(isPressed ? 0.22 : (isHovered ? 0.14 : 0.0)))
        )
        .overlay(
            StatusChipHitOverlay(
                onHoverChanged: { hovering in
                    if hovering {
                        hoveredCategory = category
                    } else if hoveredCategory == category {
                        hoveredCategory = nil
                    }
                },
                onPressedChanged: { pressing in
                    if pressing {
                        pressedCategory = category
                    } else if pressedCategory == category {
                        pressedCategory = nil
                    }
                },
                onTap: {
                    onStatusTap(category)
                },
                onDragLocation: onDockDragLocation
            )
        )
        .help(statusTooltip(for: category, count: count))
    }

    @ViewBuilder
    private func uniformDotIndicator(
        category: AntigravityMonitor.QuickStatusCategory,
        isActive: Bool,
        color: Color
    ) -> some View {
        ZStack {
            if category == .running && isActive {
                Circle()
                    .stroke(color.opacity(isRunningPulse ? 0.55 : 0.22), lineWidth: 1.25)
                    .frame(width: 10, height: 10)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                            isRunningPulse = true
                        }
                    }
                    .onDisappear {
                        isRunningPulse = false
                    }
            }

            Circle()
                .fill(isActive ? color : color.opacity(0.38))
                .frame(width: 6, height: 6)
        }
        .frame(width: 10, height: 10)
    }

    /// Small marker on the strip so it is obvious the widget shows Claude Code sessions.
    private var claudeModeBadge: some View {
        Image(systemName: HUDAgentProvider.claudeCode.icon)
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
            .frame(width: 14, height: 14)
            .help("Showing Claude Code sessions. Right-click to switch the agent app.")
    }

    private func statusTooltip(for category: AntigravityMonitor.QuickStatusCategory, count: Int) -> String {
        if isClaudeMode {
            switch category {
            case .running:   return count > 0 ? "\(count) Claude Code sessions working, click to open" : "No Claude Code sessions working"
            case .waiting:   return count > 0 ? "\(count) Claude Code sessions waiting for you, click to open" : "No Claude Code sessions waiting"
            case .completed: return count > 0 ? "\(count) finished Claude Code sessions you haven't opened, click to open" : "No unread Claude Code results"
            }
        }
        switch category {
        case .running:
            guard count > 0 else { return "0 running agents" }
            if includeCloud && cloudMonitor.runningCount > 0 {
                return "\(count) running (\(monitor.runningCount) Mac · \(cloudMonitor.runningCount) Cloud 24/7) — click to cycle"
            }
            return "\(count) running — click to switch to active chat"
        case .waiting:
            guard count > 0 else { return "0 waiting for input" }
            if includeCloud && cloudMonitor.waitingCount > 0 {
                return "\(count) waiting (\(monitor.waitingCount) Mac · \(cloudMonitor.waitingCount) Cloud 24/7) — click to open"
            }
            return "\(count) waiting for your input — click to open"
        case .completed:
            guard count > 0 else { return "0 unread completed chats" }
            if includeCloud && cloudMonitor.completedCount > 0 {
                return "\(count) completed (\(monitor.completedCount) Mac · \(cloudMonitor.completedCount) Cloud 24/7) — click to inspect"
            }
            return "\(count) completed — click to open finished chat"
        }
    }
}

// MARK: - Compact 2-Line Chat Card

struct ChatCardView: View {
    let chat: ChatActivity
    @ObservedObject var monitor: AntigravityMonitor
    @ObservedObject var cloudMonitor: CloudFleetMonitor
    let now: Date
    let holdSeconds: Int
    @Binding var autoExpandTriggerId: String?
    let onSelect: () -> Void
    let onDismiss: () -> Void
    let onLayoutChanged: () -> Void
    let onRequestKeyboardFocus: () -> Void
    var onInlineActivityChanged: ((Bool) -> Void)? = nil

    @State private var isHovered = false
    @State private var isPressed = false

    // Stop / Retry state
    @State private var isStopping = false
    @State private var isRetrying = false

    // Quick Preview & Cloud Thread state
    @State private var isPreviewExpanded = false
    @State private var previewText: String? = nil
    @State private var cloudMessages: [CloudThreadMessage] = []
    @State private var cloudLiveThinking: String = ""
    @State private var isLoadingPreview = false
    @State private var copiedPreview = false
    @State private var cloudFollowUpText = ""
    @State private var isSendingCloudFollowUp = false
    @State private var cloudFollowUpError: String? = nil
    @FocusState private var isCloudFollowUpFocused: Bool

    // Inline Quick Reply state (for waitingForUser cards)
    @State private var isReplyOpen = false
    @State private var replyText = ""
    @State private var isSendingReply = false
    @State private var replyError: String? = nil
    @FocusState private var isReplyFieldFocused: Bool

    private var showsActionButtons: Bool {
        isHovered || isStopping || isPreviewExpanded || isReplyOpen
    }

    private var hasSecondaryAction: Bool {
        switch chat.phase {
        case .running, .backgroundTask, .completed, .waitingForUser:
            return true
        }
    }

    private func handlePrimaryCardTap() {
        withAnimation(.easeOut(duration: 0.1)) { isPressed = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.easeOut(duration: 0.1)) { isPressed = false }
        }
        if chat.isClaudeCode {
            onSelect()
        } else if chat.isCloud {
            if chat.phase == .waitingForUser {
                toggleReplyDrawer()
            } else {
                togglePreview()
            }
        } else {
            onSelect()
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 3.5) {
                // Main clickable header area (lines 1 & 2)
                VStack(alignment: .leading, spacing: 3.5) {
                    // Line 1: Spinner/Icon + Title + Timer/Done badge
                    HStack(alignment: .center, spacing: 6) {
                        statusLeadingView

                        if let tag = chat.resolvedColorTag {
                            Circle()
                                .fill(tag.swiftUIColor)
                                .frame(width: 7, height: 7)
                                .shadow(color: tag.swiftUIColor.opacity(0.6), radius: 2)
                        }

                        Text(chat.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.96))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 2)

                        if !showsActionButtons {
                            trailingBadge
                        } else {
                            Spacer().frame(width: hasSecondaryAction ? 52 : 34)
                        }
                    }

                    // Line 2: Cloud 24/7 badge (if remote) + Project tag · Current live step + Subagents
                    HStack(spacing: 4.5) {
                        if chat.isClaudeCode {
                            Text("Claude")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .foregroundStyle(Color(red: 0.98, green: 0.66, blue: 0.52))
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Color(red: 0.85, green: 0.47, blue: 0.34).opacity(0.22))
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .fixedSize()
                        } else if chat.isCloud {
                            HStack(spacing: 2.5) {
                                Image(systemName: "icloud.fill")
                                    .font(.system(size: 7.5, weight: .semibold))
                                Text("Cloud")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(Color(red: 0.44, green: 0.84, blue: 1.0))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color(red: 0.24, green: 0.72, blue: 1.0).opacity(0.20))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .fixedSize()
                        }

                        Text(chat.projectName)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                        let line2Meta: (icon: String, text: String, color: Color, bold: Bool) = {
                            if chat.phase.isCompleted {
                                if let act = chat.actionNeededText, !act.isEmpty {
                                    return ("bolt.fill", "Action needed", Color.orange.opacity(0.95), true)
                                }
                                if let sum = chat.summaryText, !sum.isEmpty {
                                    return ("checkmark.seal.fill", "TL;DR ready", Color.green.opacity(0.90), false)
                                }
                            }
                            return (
                                chat.actionIcon,
                                chat.currentAction,
                                actionTextColor,
                                chat.phase == .waitingForUser
                            )
                        }()

                        Image(systemName: line2Meta.icon)
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(line2Meta.color)

                        Text(line2Meta.text)
                            .font(.system(size: 10, weight: line2Meta.bold ? .semibold : .regular))
                            .foregroundStyle(line2Meta.color)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 0)

                        if chat.activeSubagents > 0 {
                            Text("+\(chat.activeSubagents)")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.purple.opacity(0.95))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.purple.opacity(0.18))
                                .clipShape(Capsule())
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    handlePrimaryCardTap()
                }

                // Inline Question Preview + Quick Reply for waitingForUser cards
                if chat.phase == .waitingForUser {
                    waitingQuestionSection
                }

                // Automatic 2-line TL;DR & Action Needed highlight for completed cards
                if chat.phase.isCompleted && !isPreviewExpanded {
                    completedSummarySection
                }

                // Inline Quick Preview (or full Cloud 24/7 thread & follow-up composer)
                if isPreviewExpanded && (chat.phase.isCompleted || chat.isCloud) {
                    completedPreviewSection
                }

                // Slim countdown line for "Done ✓"
                if case .completed(let finishedAt) = chat.phase, holdSeconds > 0 {
                    let elapsed = max(0, now.timeIntervalSince(finishedAt))
                    let ratio = max(0, min(1, 1.0 - (elapsed / Double(holdSeconds))))
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.08))
                            Capsule()
                                .fill(Color.green.opacity(0.75))
                                .frame(width: geo.size.width * ratio)
                                .animation(.linear(duration: 1.0), value: ratio)
                        }
                    }
                    .frame(height: 2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardBackground)
            .overlay(alignment: .leading) {
                if let tag = chat.resolvedColorTag {
                    Rectangle()
                        .fill(tag.swiftUIColor)
                        .frame(width: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(cardBorderColor, lineWidth: 0.9)
            )
            .scaleEffect(isPressed ? 0.985 : 1.0)

            // Top-right contextual action buttons (Color Tag + Stop / Preview / Quick Reply + Dismiss)
            if showsActionButtons {
                HStack(spacing: 4) {
                    colorTagMenuButton
                    contextualSecondaryButton

                    if isHovered {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(width: 15, height: 15)
                                .background(Color.white.opacity(0.16))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss card")
                    }
                }
                .padding(5)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onAppear {
            consumeAutoExpandTriggerIfNeeded()
        }
        .onChange(of: autoExpandTriggerId) { _, _ in
            consumeAutoExpandTriggerIfNeeded()
        }
        .onChange(of: isPreviewExpanded) { _, expanded in
            onInlineActivityChanged?(expanded || isReplyOpen)
        }
        .onChange(of: isReplyOpen) { _, open in
            onInlineActivityChanged?(isPreviewExpanded || open)
        }
        .onDisappear {
            if isPreviewExpanded || isReplyOpen {
                onInlineActivityChanged?(false)
            }
        }
        .onChange(of: chat.phase) { _, newPhase in
            if !newPhase.isCompleted && !chat.isCloud {
                previewText = nil
                if isPreviewExpanded {
                    isPreviewExpanded = false
                    DispatchQueue.main.async { onLayoutChanged() }
                }
            }
            if newPhase != .waitingForUser && isReplyOpen {
                isReplyOpen = false
                isReplyFieldFocused = false
                DispatchQueue.main.async { onLayoutChanged() }
            }
            if newPhase != .running && newPhase != .backgroundTask {
                isStopping = false
            }
        }
    }

    private func consumeAutoExpandTriggerIfNeeded() {
        guard autoExpandTriggerId == chat.id else { return }
        DispatchQueue.main.async {
            autoExpandTriggerId = nil
            if chat.phase == .waitingForUser {
                if !isReplyOpen { toggleReplyDrawer() }
            } else if !isPreviewExpanded {
                togglePreview()
            }
        }
    }

    // MARK: - Top-Right Color Tag Menu Button

    private var colorTagMenuButton: some View {
        Menu {
            ForEach(ChatColorTag.allCases) { tag in
                Button {
                    let next = (chat.resolvedColorTag == tag) ? nil : tag.rawValue
                    if chat.isCloud {
                        cloudMonitor.setChatColor(rawChatId: chat.backendConversationId, color: next)
                    } else {
                        monitor.setChatColor(conversationId: chat.id, color: next)
                    }
                } label: {
                    HStack {
                        Text(tag.label)
                        if chat.resolvedColorTag == tag {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            if chat.resolvedColorTag != nil {
                Divider()
                Button("Clear Color") {
                    if chat.isCloud {
                        cloudMonitor.setChatColor(rawChatId: chat.backendConversationId, color: nil)
                    } else {
                        monitor.setChatColor(conversationId: chat.id, color: nil)
                    }
                }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 15, height: 15)
                if let tag = chat.resolvedColorTag {
                    Circle()
                        .fill(tag.swiftUIColor)
                        .frame(width: 8, height: 8)
                } else {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.75), lineWidth: 1.2)
                        .frame(width: 8, height: 8)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 15, height: 15)
        .help("Color tag")
    }

    // MARK: - Top-Right Secondary Action Button

    @ViewBuilder
    private var contextualSecondaryButton: some View {
        switch chat.phase {
        case .running, .backgroundTask:
            Button {
                triggerStop()
            } label: {
                Group {
                    if isStopping {
                        OrbitalSpinner(color: Color.red.opacity(0.9), size: 9)
                    } else {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 6.5, weight: .bold))
                            .foregroundStyle(Color.red.opacity(0.95))
                    }
                }
                .frame(width: 15, height: 15)
                .background(Color.red.opacity(0.20))
                .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isStopping)
            .help("Stop generation")

        case .completed:
            Button {
                togglePreview()
            } label: {
                Image(systemName: isPreviewExpanded ? "eye.slash.fill" : "eye.fill")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(isPreviewExpanded ? Color.green : Color.white.opacity(0.85))
                    .frame(width: 15, height: 15)
                    .background(isPreviewExpanded ? Color.green.opacity(0.22) : Color.white.opacity(0.16))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isPreviewExpanded ? "Hide response preview" : (chat.isCloud ? "Inspect Cloud thread & reply" : "Show last response"))

        case .waitingForUser:
            Button {
                toggleReplyDrawer()
            } label: {
                Image(systemName: isReplyOpen ? "chevron.up" : "arrowshape.turn.up.left.fill")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(Color.orange)
                    .frame(width: 15, height: 15)
                    .background(Color.orange.opacity(isReplyOpen ? 0.28 : 0.18))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isReplyOpen ? "Collapse quick reply" : "Reply directly from HUD")
        }
    }

    // MARK: - Waiting-for-User Question Preview & Inline Quick Reply

    /// Claude Code sessions are answered in the Claude app itself: show the ask, tap opens the session.
    @ViewBuilder
    private var claudeWaitingSection: some View {
        if let question = chat.pendingQuestionText, !question.isEmpty {
            HStack(alignment: .top, spacing: 5) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.orange.opacity(0.75))
                    .frame(width: 2)
                Text(question)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
            .contentShape(Rectangle())
            .onTapGesture { onSelect() }
        }
    }

    @ViewBuilder
    private var waitingQuestionSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let question = chat.pendingQuestionText, !question.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.orange.opacity(0.75))
                        .frame(width: 2)
                    Text(question)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(isReplyOpen ? 4 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }

            if !isReplyOpen {
                HStack(spacing: 5) {
                    if chat.hasError {
                        Button {
                            guard !isRetrying else { return }
                            isRetrying = true
                            Task {
                                if chat.isCloud {
                                    _ = await cloudMonitor.retryConversation(rawChatId: chat.backendConversationId, projectId: chat.projectId)
                                } else {
                                    _ = await monitor.retryConversation(conversationId: chat.id, projectId: chat.projectId)
                                }
                                isRetrying = false
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                if isRetrying {
                                    OrbitalSpinner(color: Color.red, size: 8)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                Text(isRetrying ? "Retrying..." : "Retry")
                                    .font(.system(size: 9.5, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color(red: 0.90, green: 0.27, blue: 0.27))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isRetrying)
                    }

                    Button {
                        toggleReplyDrawer()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "arrowshape.turn.up.left.fill")
                                .font(.system(size: 8, weight: .bold))
                            Text(chat.pendingQuestionOptions.isEmpty ? "Reply" : "Reply (\(chat.pendingQuestionOptions.count))")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.18))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
                .padding(.top, 1)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    if !chat.pendingQuestionOptions.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(chat.pendingQuestionOptions.prefix(4).enumerated()), id: \.offset) { idx, option in
                                Button {
                                    submitOptionAnswer(index: idx)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text("\(idx + 1).")
                                            .font(.system(size: 9, weight: .bold, design: .rounded))
                                            .foregroundStyle(Color.orange.opacity(0.9))
                                        Text(option)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3.5)
                                    .background(Color.orange.opacity(0.14))
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.7)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isSendingReply)
                            }
                        }
                    }

                    HStack(spacing: 4) {
                        TextField("Quick reply…", text: $replyText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white)
                            .focused($isReplyFieldFocused)
                            .disabled(isSendingReply)
                            .onSubmit {
                                submitTextReply()
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.34))
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.orange.opacity(0.38), lineWidth: 0.8)
                            )

                        Button {
                            submitTextReply()
                        } label: {
                            if isSendingReply {
                                OrbitalSpinner(color: Color.orange, size: 11)
                                    .frame(width: 18, height: 18)
                            } else {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(
                                        replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            ? Color.white.opacity(0.25)
                                            : Color.orange
                                    )
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isSendingReply || replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let err = replyError {
                        Text(err)
                            .font(.system(size: 9))
                            .foregroundStyle(Color.red.opacity(0.9))
                            .lineLimit(1)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: - Completed Card Automatic TL;DR & Quick Preview

    @ViewBuilder
    private var completedSummarySection: some View {
        let summary = (chat.summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let actionNeeded = (chat.actionNeededText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty || !actionNeeded.isEmpty {
            VStack(alignment: .leading, spacing: 3.5) {
                if !summary.isEmpty {
                    HStack(alignment: .top, spacing: 5) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.green.opacity(0.80))
                            .frame(width: 2)
                        Text(summary)
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.white.opacity(0.90))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !actionNeeded.isEmpty {
                    HStack(alignment: .top, spacing: 5) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.orange.opacity(0.90))
                            .frame(width: 2)
                        Text("Action: \(actionNeeded)")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.62))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(.top, 1.5)
            .contentShape(Rectangle())
            .onTapGesture {
                handlePrimaryCardTap()
            }
        }
    }

    @ViewBuilder
    private var completedPreviewSection: some View {
        let cloudCyan = Color(red: 0.36, green: 0.80, blue: 1.0)
        VStack(alignment: .leading, spacing: 5) {
            if isLoadingPreview {
                HStack(spacing: 5) {
                    OrbitalSpinner(color: chat.isCloud ? cloudCyan : Color.green.opacity(0.85), size: 10)
                    Text(chat.isCloud ? "Loading Cloud 24/7 thread..." : "Loading response...")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.vertical, 4)
            } else if chat.isCloud {
                let isCloudWorking = (chat.phase == .running || chat.phase == .backgroundTask)
                if !cloudMessages.isEmpty || !cloudLiveThinking.isEmpty || isCloudWorking {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(cloudMessages.suffix(4)) { msg in
                                let isUser = (msg.role == "user")
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(isUser ? "You" : "Cloud 24/7")
                                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                        .foregroundStyle(isUser ? Color.white.opacity(0.55) : cloudCyan)
                                    Text(msg.text)
                                        .font(.system(size: 10, weight: .regular))
                                        .foregroundStyle(.white.opacity(isUser ? 0.78 : 0.90))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .padding(5)
                                .background(isUser ? Color.white.opacity(0.05) : Color.black.opacity(0.26))
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            if !cloudLiveThinking.isEmpty {
                                Text(cloudLiveThinking)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(cloudCyan.opacity(0.82))
                                    .lineLimit(3)
                            } else if isCloudWorking {
                                HStack(spacing: 5) {
                                    OrbitalSpinner(color: cloudCyan, size: 8)
                                    Text(chat.currentAction.isEmpty ? "Thinking..." : chat.currentAction)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(cloudCyan.opacity(0.85))
                                        .lineLimit(1)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(maxHeight: 132)
                    .padding(5)
                    .background(Color.black.opacity(0.30))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(cloudCyan.opacity(0.24), lineWidth: 0.7)
                    )
                } else if let text = previewText, !text.isEmpty {
                    Text(text)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(5)
                }

                // Inline Follow-Up Composer directly to Cloud 24/7 conversation
                HStack(spacing: 4) {
                    TextField("Follow up on Cloud 24/7…", text: $cloudFollowUpText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white)
                        .focused($isCloudFollowUpFocused)
                        .disabled(isSendingCloudFollowUp)
                        .onSubmit {
                            submitCloudFollowUp()
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.34))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(cloudCyan.opacity(0.32), lineWidth: 0.8)
                        )

                    Button {
                        submitCloudFollowUp()
                    } label: {
                        if isSendingCloudFollowUp {
                            OrbitalSpinner(color: cloudCyan, size: 11)
                                .frame(width: 18, height: 18)
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(
                                    cloudFollowUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? Color.white.opacity(0.25)
                                        : cloudCyan
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isSendingCloudFollowUp || cloudFollowUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let err = cloudFollowUpError {
                    Text(err)
                        .font(.system(size: 9))
                        .foregroundStyle(Color.red.opacity(0.9))
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    if let copyCandidate = cloudMessages.last(where: { $0.role != "user" })?.text ?? previewText, !copyCandidate.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(copyCandidate, forType: .string)
                            copiedPreview = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                copiedPreview = false
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: copiedPreview ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(copiedPreview ? "Copied" : "Copy")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(copiedPreview ? Color.green : .white.opacity(0.75))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.09))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if chat.phase.isCompleted {
                        Button {
                            onDismiss()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text("Done")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(Color.green.opacity(0.9))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color.green.opacity(0.14))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        cloudMonitor.openCloudWebDashboard()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "safari")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("Web UI")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(cloudCyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(cloudCyan.opacity(0.16))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
            } else if let text = previewText, !text.isEmpty {
                ScrollView(.vertical, showsIndicators: true) {
                    Text(text)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 96)
                .padding(6)
                .background(Color.black.opacity(0.32))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.green.opacity(0.22), lineWidth: 0.7)
                )

                HStack(spacing: 6) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        copiedPreview = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            copiedPreview = false
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: copiedPreview ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(copiedPreview ? "Copied" : "Copy")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(copiedPreview ? Color.green : .white.opacity(0.75))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.09))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        onSelect()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("Open")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(Color.green.opacity(0.9))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.green.opacity(0.14))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
            } else {
                Text("No response text")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.vertical, 2)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Inline Action Handlers

    private func triggerStop() {
        guard !isStopping else { return }
        isStopping = true
        let isCloud = chat.isCloud
        let isClaude = chat.isClaudeCode
        let rawId = chat.backendConversationId
        let chatId = chat.id
        let projectId = chat.projectId
        Task {
            if isCloud {
                _ = await cloudMonitor.stopConversation(rawChatId: rawId)
            } else if isClaude {
                _ = ClaudeCodeMonitor.shared.stopConversation(chatId: chatId)
            } else {
                _ = await monitor.stopConversation(conversationId: chatId, projectId: projectId)
            }
            await MainActor.run {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    isStopping = false
                }
            }
        }
    }

    private func togglePreview() {
        let opening = !isPreviewExpanded
        cloudFollowUpError = nil
        withAnimation(.easeOut(duration: 0.16)) {
            isPreviewExpanded = opening
        }
        if opening && chat.isCloud {
            onRequestKeyboardFocus()
        }
        DispatchQueue.main.async { onLayoutChanged() }

        if opening && !isLoadingPreview {
            if chat.isCloud {
                isLoadingPreview = true
                let rawId = chat.backendConversationId
                Task {
                    let thread = await cloudMonitor.fetchConversationThread(rawChatId: rawId, limit: 6, markRead: false)
                    await MainActor.run {
                        cloudMessages = thread.messages
                        cloudLiveThinking = thread.liveThinking
                        if thread.messages.isEmpty, let err = thread.agentError {
                            previewText = err
                        } else {
                            previewText = thread.messages.last(where: { $0.role != "user" })?.text ?? chat.summaryText ?? ""
                        }
                        isLoadingPreview = false
                        onLayoutChanged()
                    }
                }
            } else if previewText == nil {
                isLoadingPreview = true
                let chatId = chat.id
                let dataDir = chat.appDataDir
                Task {
                    let text = monitor.fetchLastAssistantMessage(conversationId: chatId, appDataDir: dataDir)
                    await MainActor.run {
                        previewText = text ?? chat.summaryText ?? ""
                        isLoadingPreview = false
                        onLayoutChanged()
                    }
                }
            }
        }
    }

    private func submitCloudFollowUp() {
        let trimmed = cloudFollowUpText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSendingCloudFollowUp else { return }
        isSendingCloudFollowUp = true
        cloudFollowUpError = nil
        let rawId = chat.backendConversationId
        let projectId = chat.projectId
        Task {
            let res = await cloudMonitor.sendMessage(rawChatId: rawId, projectId: projectId, text: trimmed)
            await MainActor.run {
                isSendingCloudFollowUp = false
                if res.ok {
                    cloudFollowUpText = ""
                    cloudMessages.append(CloudThreadMessage(id: UUID().uuidString, role: "user", text: trimmed, timestamp: ""))
                    isCloudFollowUpFocused = false
                    onLayoutChanged()
                } else {
                    cloudFollowUpError = res.error ?? "Failed to send to Cloud 24/7"
                }
            }
        }
    }

    private func toggleReplyDrawer() {
        let opening = !isReplyOpen
        replyError = nil
        withAnimation(.easeOut(duration: 0.16)) {
            isReplyOpen = opening
        }
        if opening {
            onRequestKeyboardFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                isReplyFieldFocused = true
                onLayoutChanged()
            }
        } else {
            isReplyFieldFocused = false
            DispatchQueue.main.async { onLayoutChanged() }
        }
    }

    private func submitOptionAnswer(index: Int) {
        guard !isSendingReply else { return }
        isSendingReply = true
        replyError = nil
        let isCloud = chat.isCloud
        let isClaude = chat.isClaudeCode
        let rawId = chat.backendConversationId
        let chatId = chat.id
        let projectId = chat.projectId
        let questionId = chat.pendingQuestionId
        Task {
            let res: AGYDerive.QuestionAnswerResult
            if isCloud {
                res = await cloudMonitor.answerPendingQuestion(
                    rawChatId: rawId,
                    projectId: projectId,
                    optionIndices: [index],
                    writeIn: "",
                    questionId: questionId
                )
            } else if isClaude {
                res = ClaudeCodeMonitor.shared.answerPendingQuestion(
                    chatId: chatId,
                    answers: [.init(optionIndices: [index], writeIn: "", skip: false)],
                    action: "submit",
                    questionId: questionId
                )
            } else {
                res = await monitor.answerPendingQuestion(
                    conversationId: chatId,
                    projectId: projectId,
                    answers: [.init(optionIndices: [index], writeIn: "", skip: false)],
                    action: "submit",
                    questionId: questionId
                )
            }
            await MainActor.run {
                isSendingReply = false
                if res.ok {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isReplyOpen = false
                    }
                    isReplyFieldFocused = false
                    onLayoutChanged()
                } else {
                    replyError = res.error ?? "Failed to send"
                }
            }
        }
    }

    private func submitTextReply() {
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSendingReply else { return }
        isSendingReply = true
        replyError = nil
        let isCloud = chat.isCloud
        let isClaude = chat.isClaudeCode
        let rawId = chat.backendConversationId
        let chatId = chat.id
        let projectId = chat.projectId
        let questionId = chat.pendingQuestionId
        let hasStructuredQuestion = !chat.pendingQuestionOptions.isEmpty || chat.pendingQuestionText != nil
        Task {
            var ok = false
            var errMsg: String? = nil
            // The question changed under the reply: keep the text in the field instead of sending it.
            var refused = false
            if isCloud {
                if hasStructuredQuestion {
                    let ans = await cloudMonitor.answerPendingQuestion(
                        rawChatId: rawId,
                        projectId: projectId,
                        optionIndices: [],
                        writeIn: trimmed,
                        questionId: questionId
                    )
                    ok = ans.ok
                    errMsg = ans.error
                    refused = ans.code != nil
                }
                if !ok && !refused {
                    let sendRes = await cloudMonitor.sendMessage(
                        rawChatId: rawId,
                        projectId: projectId,
                        text: trimmed
                    )
                    ok = sendRes.ok
                    errMsg = sendRes.error
                }
            } else if isClaude {
                if hasStructuredQuestion {
                    let ans = ClaudeCodeMonitor.shared.answerPendingQuestion(
                        chatId: chatId,
                        answers: [.init(optionIndices: [], writeIn: trimmed, skip: false)],
                        action: "submit",
                        questionId: questionId
                    )
                    ok = ans.ok
                    errMsg = ans.error
                    refused = ans.code != nil
                }
                if !ok && !refused {
                    let sendRes = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                        chatId: chatId,
                        projectId: projectId,
                        text: trimmed
                    )
                    ok = sendRes.ok
                    errMsg = sendRes.error
                }
            } else {
                if hasStructuredQuestion {
                    let ans = await monitor.answerPendingQuestion(
                        conversationId: chatId,
                        projectId: projectId,
                        answers: [.init(optionIndices: [], writeIn: trimmed, skip: false)],
                        action: "submit",
                        questionId: questionId
                    )
                    ok = ans.ok
                    errMsg = ans.error
                    refused = ans.code != nil
                }
                if !ok && !refused {
                    let sendRes = await monitor.sendMessageToConversation(
                        conversationId: chatId,
                        projectId: projectId,
                        text: trimmed
                    )
                    ok = sendRes.ok
                    errMsg = sendRes.error
                }
            }
            await MainActor.run {
                isSendingReply = false
                if ok {
                    replyText = ""
                    withAnimation(.easeOut(duration: 0.15)) {
                        isReplyOpen = false
                    }
                    isReplyFieldFocused = false
                    onLayoutChanged()
                } else {
                    replyError = errMsg ?? "Send failed"
                }
            }
        }
    }

    @ViewBuilder
    private var statusLeadingView: some View {
        switch chat.phase {
        case .running:
            OrbitalSpinner(color: Color(red: 0.45, green: 0.65, blue: 1.0), size: 12)
        case .waitingForUser:
            Image(systemName: "exclamationmark.bubble.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.orange)
        case .backgroundTask:
            OrbitalSpinner(color: Color.cyan.opacity(0.8), size: 12)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.green)
        }
    }

    @ViewBuilder
    private var trailingBadge: some View {
        switch chat.phase {
        case .completed(let finishedAt):
            let remaining = holdSeconds > 0
                ? max(1, holdSeconds - Int(now.timeIntervalSince(finishedAt)))
                : 0
            HStack(spacing: 2) {
                if holdSeconds > 0 {
                    Text("✓ \(remaining)s")
                } else {
                    Text("Done ✓")
                }
            }
            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            .foregroundStyle(Color.green)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1)
            .background(Color.green.opacity(0.16))
            .clipShape(Capsule())

        case .waitingForUser:
            Text("Waiting")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(Color.orange)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.orange.opacity(0.18))
                .clipShape(Capsule())

        case .running, .backgroundTask:
            if let startedAt = chat.startedAt {
                Text(formatElapsed(from: startedAt, to: now))
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.42))
            }
        }
    }

    private var accentColor: Color {
        switch chat.phase {
        case .running:
            return Color(red: 0.48, green: 0.68, blue: 1.0)
        case .waitingForUser:
            return Color.orange
        case .backgroundTask:
            return Color.cyan
        case .completed:
            return Color.green
        }
    }

    private var actionTextColor: Color {
        switch chat.phase {
        case .waitingForUser:
            return Color.orange.opacity(0.95)
        case .completed:
            return Color.green.opacity(0.90)
        default:
            return Color.white.opacity(0.62)
        }
    }

    private var cardBackground: Color {
        if let tag = chat.resolvedColorTag {
            return tag.swiftUIColor.opacity(isHovered ? 0.20 : 0.12)
        }
        switch chat.phase {
        case .waitingForUser:
            return Color.orange.opacity(isHovered ? 0.19 : 0.11)
        case .completed:
            return Color.green.opacity(isHovered ? 0.15 : 0.08)
        default:
            return Color.white.opacity(isHovered ? 0.12 : 0.055)
        }
    }

    private var cardBorderColor: Color {
        if let tag = chat.resolvedColorTag {
            return tag.swiftUIColor.opacity(isHovered ? 0.65 : 0.38)
        }
        switch chat.phase {
        case .waitingForUser:
            return Color.orange.opacity(isHovered ? 0.65 : 0.40)
        case .completed:
            return Color.green.opacity(isHovered ? 0.55 : 0.30)
        default:
            return Color.white.opacity(isHovered ? 0.24 : 0.08)
        }
    }

    private func formatElapsed(from start: Date, to end: Date) -> String {
        let sec = max(0, Int(end.timeIntervalSince(start)))
        if sec >= 3600 {
            let h = sec / 3600
            let m = (sec % 3600) / 60
            return String(format: "%dh%02dm", h, m)
        }
        let m = sec / 60
        let s = sec % 60
        return String(format: "%02d:%02d", m, s)
    }
}
