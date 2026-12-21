import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsWindowState: ObservableObject {
    static let shared = SettingsWindowState()
    @Published var selectedTab: HUDSettingsTab = .account
    private init() {}
}

enum HUDSettingsTab: String, CaseIterable, Identifiable {
    case account = "Account"
    case analytics = "Analytics"
    case ports = "Ports"
    case voice = "Voice"
    case hud = "Widget"
    case sounds = "Sounds"
    case sidebar = "Sidebar"
    case network = "Network"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .account: return "person.crop.circle"
        case .analytics: return "chart.bar.xaxis"
        case .ports: return "network"
        case .voice: return "waveform"
        case .hud: return "macwindow"
        case .sounds: return "speaker.wave.2.fill"
        case .sidebar: return "sidebar.left"
        case .network: return "wifi"
        }
    }
}

@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()

    private var window: NSWindow?

    private init() {}

    func show(tab: HUDSettingsTab? = nil) {
        if let tab {
            SettingsWindowState.shared.selectedTab = tab
        }
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: HUDSettingsWindowView())
        let win = NSWindow(contentViewController: hosting)
        win.title = "Antigravity HUD Settings"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.backgroundColor = NSColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0)
        win.setContentSize(NSSize(width: 668, height: 500))
        win.center()
        win.level = .floating
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}

private struct HUDSettingsWindowView: View {
    private struct HUDQuotaRow: Identifiable {
        let id: String
        let name: String
        let remainingFraction: Double
        let remainingPercent: Int
        let resetTime: String
        let tagTitle: String?
        let efforts: [String]
    }

    private struct HUDQuotaBucket: Identifiable {
        let id: String
        let name: String
        let window: String
        let remainingFraction: Double
        let remainingPercent: Int
        let resetTime: String
    }

    private struct HUDQuotaGroup: Identifiable {
        let id: String
        let name: String
        let description: String?
        let buckets: [HUDQuotaBucket]
    }

    private enum MacAnalyticsSenderFilter: String, CaseIterable, Identifiable {
        case both = "Both"
        case you = "You"
        case agent = "Agent"
        var id: String { rawValue }
    }

    private struct MacAnalyticsDay: Identifiable {
        let id: String
        let weekday: String
        let dayLabel: String
        let newChats: Int
        let userMessages: Int
        let assistantMessages: Int
        let totalMessages: Int
        let toolSteps: Int
    }

    private struct MacAnalyticsProject: Identifiable {
        let id: String
        let name: String
        let newChats: Int
        let userMessages: Int
        let assistantMessages: Int
        let totalMessages: Int
        let sharePercent: Double
    }

    private struct MacAnalyticsSnapshot {
        let rangeDays: Int
        let todayDate: String
        let todayNewChats: Int
        let todayActiveChats: Int
        let todayUserMessages: Int
        let todayAssistantMessages: Int
        let todayToolSteps: Int
        let todayTokens: Int64
        let periodNewChats: Int
        let periodActiveChats: Int
        let periodUserMessages: Int
        let periodAssistantMessages: Int
        let periodAgentTurns: Int
        let periodToolSteps: Int
        let periodTokens: Int64
        let avgUserPerDay: Double
        let avgAssistantPerDay: Double
        let agentToUserRatio: Double
        let activeDays: Int
        let currentStreakDays: Int
        let longestStreakDays: Int
        let peakHour: Int
        let peakHourHasData: Bool
        let busiestWeekday: String
        let allTimeChats: Int
        let allTimeUserMessages: Int
        let allTimeAssistantMessages: Int
        let allTimeProjects: Int
        let trackedDays: Int
        let dbPath: String
        let dbSizeBytes: Int64
        let lastSyncedAt: String
        let storageWarning: String?
        let daily: [MacAnalyticsDay]
        let projects: [MacAnalyticsProject]
    }

    @ObservedObject var settings = HUDSettings.shared
    @ObservedObject var tunnel = RemoteTunnelManager.shared
    @ObservedObject var portsMonitor = LocalPortsMonitor.shared
    @ObservedObject var voice = VoiceWakeManager.shared
    @ObservedObject var vocab = VoiceVocabularyManager.shared
    @ObservedObject var windowState = SettingsWindowState.shared
    @State private var newRuleOriginal: String = ""
    @State private var newRuleReplacement: String = ""
    @State private var showAllVocabRules: Bool = false
    @State private var axTrustedState: Bool = MacSmartPasteService.isAccessibilityTrusted
    @State private var launchAtLogin: Bool = AppDelegate.shared?.isLaunchAgentInstalled() ?? false
    @State private var copiedAddress = false
    @State private var showSystemPorts = false
    @State private var customPortText = ""
    @State private var portsError: String? = nil
    @State private var copiedTunnelPort: Int? = nil
    @State private var isLoadingAccount = false
    @State private var accountError: String?
    @State private var accountName: String = ""
    @State private var accountEmail: String = ""
    @State private var accountTier: String = ""
    @State private var accountPlan: String = ""
    @State private var accountAvatar: NSImage?
    @State private var promptCredits: Int?
    @State private var flowCredits: Int?
    @State private var accountFeatures: [String] = []
    @State private var modelQuotas: [HUDQuotaRow] = []
    @State private var quotaGroups: [HUDQuotaGroup] = []
    @State private var analyticsRangeDays: Int = 7
    @State private var analyticsSnapshot: MacAnalyticsSnapshot? = nil
    @State private var isLoadingAnalytics = false
    @State private var analyticsSenderFilter: MacAnalyticsSenderFilter = .both
    @State private var selectedAnalyticsDayId: String? = nil
    @State private var analyticsExportStatus: String? = nil
    @State private var voiceShortcutFeedback: String? = nil

    var body: some View {
        VStack(spacing: 14) {
            // Top Header + Segmented Tab Bar
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(red: 0.35, green: 0.68, blue: 1.0))
                    Text("Antigravity HUD Settings")
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                }

                HStack(spacing: 4) {
                    ForEach(HUDSettingsTab.allCases) { tab in
                        let active = windowState.selectedTab == tab
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                windowState.selectedTab = tab
                            }
                            if tab == .ports {
                                Task { _ = await portsMonitor.refreshNow() }
                            } else if tab == .analytics {
                                Task { await loadMacAnalytics(days: analyticsRangeDays, forceRefresh: false) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 10, weight: .semibold))
                                Text(tab.rawValue)
                                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                                if tab == .ports && !portsMonitor.devPorts.isEmpty {
                                    Text("\(portsMonitor.devPorts.count)")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 0.5)
                                        .background(Color(red: 0.25, green: 0.85, blue: 0.56).opacity(0.22))
                                        .foregroundStyle(Color(red: 0.25, green: 0.85, blue: 0.56))
                                        .clipShape(Capsule())
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(active ? Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.22) : Color.clear)
                            .foregroundStyle(active ? Color(red: 0.52, green: 0.78, blue: 1.0) : Color.white.opacity(0.62))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
                )
            }
            .padding(.top, 12)

            // Tab Content
            Group {
                switch windowState.selectedTab {
                case .account:
                    accountTabView
                case .analytics:
                    analyticsTabView
                case .ports:
                    portsTabView
                case .voice:
                    voiceTabView
                case .hud:
                    hudTabView
                case .sounds:
                    soundsTabView
                case .sidebar:
                    sidebarTabView
                case .network:
                    networkTabView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 16)
        .frame(width: 668, height: 500)
        .background(Color(red: 0.07, green: 0.08, blue: 0.10))
        .preferredColorScheme(.dark)
        .onAppear {
            launchAtLogin = AppDelegate.shared?.isLaunchAgentInstalled() ?? false
            Task { await loadAccountStatus(force: false) }
            Task { _ = await portsMonitor.refreshNow() }
            if windowState.selectedTab == .analytics || analyticsSnapshot == nil {
                Task { await loadMacAnalytics(days: analyticsRangeDays, forceRefresh: false) }
            }
        }
        .onChange(of: windowState.selectedTab) { _, nextTab in
            if nextTab == .analytics {
                Task { await loadMacAnalytics(days: analyticsRangeDays, forceRefresh: false) }
            }
        }
    }

    // MARK: - Account & Model Quotas

    private var accountTabView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                settingsCard {
                    HStack(spacing: 10) {
                        if let img = accountAvatar {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 38, height: 38)
                                .clipShape(Circle())
                        } else {
                            ZStack {
                                Circle()
                                    .fill(Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.22))
                                Text(accountInitials)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Color(red: 0.52, green: 0.78, blue: 1.0))
                            }
                            .frame(width: 38, height: 38)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(accountName.isEmpty ? (isLoadingAccount ? "Loading account..." : "Antigravity Account") : accountName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            if !accountEmail.isEmpty {
                                Text(accountEmail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            if !accountTier.isEmpty || !accountPlan.isEmpty {
                                HStack(spacing: 6) {
                                    if !accountTier.isEmpty {
                                        Text(accountTier)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(Color(red: 0.52, green: 0.78, blue: 1.0))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.18))
                                            .clipShape(Capsule())
                                    }
                                    if !accountPlan.isEmpty && accountPlan.lowercased() != accountTier.lowercased() {
                                        Text(accountPlan)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.75))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.white.opacity(0.08))
                                            .clipShape(Capsule())
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }

                        Spacer()

                        Button {
                            Task { await loadAccountStatus(force: true) }
                        } label: {
                            if isLoadingAccount {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isLoadingAccount)
                    }

                    if let err = accountError {
                        Text(err)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }
                }

                if !quotaGroups.isEmpty {
                    settingsCard {
                        HStack {
                            Text("Quota Limits")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.8))
                            Spacer()
                            Text("Weekly & 5-Hour")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.45))
                        }

                        ForEach(Array(quotaGroups.enumerated()), id: \.element.id) { idx, group in
                            if idx > 0 { cardDivider }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))

                                ForEach(group.buckets) { bucket in
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(bucket.name)
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(bucket.window == "weekly" ? Color(red: 0.62, green: 0.78, blue: 1.0) : .white.opacity(0.75))
                                            Spacer()
                                            if let resetLabel = formatResetTime(bucket.resetTime) {
                                                Text(resetLabel)
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.white.opacity(0.5))
                                            }
                                            Text("\(bucket.remainingPercent)%")
                                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                                .foregroundStyle(quotaColor(for: bucket.remainingFraction))
                                                .frame(minWidth: 34, alignment: .trailing)
                                        }

                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule()
                                                    .fill(Color.white.opacity(0.1))
                                                Capsule()
                                                    .fill(quotaColor(for: bucket.remainingFraction))
                                                    .frame(width: max(4, geo.size.width * CGFloat(bucket.remainingFraction)))
                                            }
                                        }
                                        .frame(height: 5)
                                    }
                                }
                            }
                        }
                    }
                }

                if !modelQuotas.isEmpty {
                    settingsCard {
                        HStack {
                            Text("Model Quotas")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.8))
                            Spacer()
                            Text("\(modelQuotas.count) models")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.45))
                        }

                        ForEach(Array(modelQuotas.enumerated()), id: \.element.id) { idx, quota in
                            if idx > 0 { cardDivider }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(quota.name)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.92))
                                    if let tag = quota.tagTitle, !tag.isEmpty {
                                        Text(tag)
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(tag == "Leaving Soon" || tag == "Notice" ? .orange : Color(red: 0.52, green: 0.78, blue: 1.0))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background((tag == "Leaving Soon" || tag == "Notice" ? Color.orange : Color(red: 0.35, green: 0.68, blue: 1.0)).opacity(0.16))
                                            .clipShape(Capsule())
                                    }
                                    Spacer()
                                    Text("\(quota.remainingPercent)%")
                                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(quotaColor(for: quota.remainingFraction))
                                }

                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(Color.white.opacity(0.1))
                                        Capsule()
                                            .fill(quotaColor(for: quota.remainingFraction))
                                            .frame(width: max(4, geo.size.width * CGFloat(quota.remainingFraction)))
                                    }
                                }
                                .frame(height: 5)

                                HStack {
                                    if !quota.efforts.isEmpty {
                                        Text(quota.efforts.joined(separator: " · "))
                                            .font(.system(size: 10))
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                    Spacer()
                                    if let resetLabel = formatResetTime(quota.resetTime) {
                                        Text(resetLabel)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                }
                            }
                        }
                    }
                }

                if promptCredits != nil || flowCredits != nil || !accountFeatures.isEmpty {
                    settingsCard {
                        Text("Plan & Credits")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))

                        if let pc = promptCredits {
                            HStack {
                                Text("Prompt Credits")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.7))
                                Spacer()
                                Text("\(pc)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                            }
                        }
                        if let fc = flowCredits {
                            HStack {
                                Text("Flow Credits")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.7))
                                Spacer()
                                Text("\(fc)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                            }
                        }
                        if !accountFeatures.isEmpty {
                            Text(accountFeatures.joined(separator: " · "))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.55))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.bottom, 4)
        }
    }

    private var accountInitials: String {
        let parts = accountName.split(separator: " ").prefix(2)
        let chars = parts.compactMap { $0.first }.map(String.init).joined()
        return chars.isEmpty ? "AG" : chars.uppercased()
    }

    private func quotaColor(for fraction: Double) -> Color {
        if fraction >= 0.5 { return Color(red: 0.25, green: 0.84, blue: 0.52) }
        if fraction >= 0.2 { return Color.orange }
        return Color.red
    }

    private func formatResetTime(_ isoString: String) -> String? {
        guard !isoString.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = iso.date(from: isoString)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime]
            date = iso.date(from: isoString)
        }
        guard let resetDate = date else { return nil }
        let remaining = Int(resetDate.timeIntervalSinceNow)
        let df = DateFormatter()
        df.timeStyle = .short
        df.dateStyle = .none
        let localTime = df.string(from: resetDate)
        if remaining <= 0 {
            return "Resets soon (\(localTime))"
        }
        let days = remaining / 86400
        let hours = (remaining % 86400) / 3600
        let mins = (remaining % 3600) / 60
        if days > 0 {
            let dateDf = DateFormatter()
            dateDf.dateFormat = "MMM d, HH:mm"
            return "Resets in \(days)d \(hours)h · \(dateDf.string(from: resetDate))"
        }
        if hours > 0 {
            return "Resets in \(hours)h \(mins)m · \(localTime)"
        }
        return "Resets in \(max(1, mins))m · \(localTime)"
    }

    private func loadAccountStatus(force: Bool) async {
        isLoadingAccount = true
        defer { isLoadingAccount = false }
        let res = await AntigravityMonitor.shared.fetchAccountStatus(forceRefresh: force)
        guard (res["ok"] as? Bool) == true else {
            accountError = (res["error"] as? String) ?? "Failed to load account status"
            return
        }
        accountError = nil
        if let acct = res["account"] as? [String: Any] {
            accountName = (acct["name"] as? String) ?? ""
            accountEmail = (acct["email"] as? String) ?? ""
            accountTier = (acct["tierName"] as? String) ?? ""
            accountPlan = (acct["planName"] as? String) ?? ""
            promptCredits = acct["availablePromptCredits"] as? Int
            flowCredits = acct["availableFlowCredits"] as? Int
            accountFeatures = (acct["features"] as? [String]) ?? []
            if let b64 = acct["avatarBase64"] as? String,
               let data = Data(base64Encoded: b64),
               let img = NSImage(data: data) {
                accountAvatar = img
            }
        }
        if let rawGroups = res["quotaGroups"] as? [[String: Any]] {
            quotaGroups = rawGroups.compactMap { g in
                guard let name = g["name"] as? String else { return nil }
                let rawBuckets = (g["buckets"] as? [[String: Any]]) ?? []
                let buckets: [HUDQuotaBucket] = rawBuckets.compactMap { b in
                    guard let bName = b["name"] as? String else { return nil }
                    return HUDQuotaBucket(
                        id: (b["id"] as? String) ?? "\(name)-\(bName)",
                        name: bName,
                        window: (b["window"] as? String) ?? "",
                        remainingFraction: (b["remainingFraction"] as? Double) ?? 1.0,
                        remainingPercent: (b["remainingPercent"] as? Int) ?? 100,
                        resetTime: (b["resetTime"] as? String) ?? ""
                    )
                }
                guard !buckets.isEmpty else { return nil }
                return HUDQuotaGroup(
                    id: (g["id"] as? String) ?? name,
                    name: name,
                    description: g["description"] as? String,
                    buckets: buckets
                )
            }
        }
        if let rawQuotas = res["modelQuotas"] as? [[String: Any]] {
            modelQuotas = rawQuotas.compactMap { q in
                guard let name = q["name"] as? String else { return nil }
                return HUDQuotaRow(
                    id: (q["id"] as? String) ?? name,
                    name: name,
                    remainingFraction: (q["remainingFraction"] as? Double) ?? 1.0,
                    remainingPercent: (q["remainingPercent"] as? Int) ?? 100,
                    resetTime: (q["resetTime"] as? String) ?? "",
                    tagTitle: q["tagTitle"] as? String,
                    efforts: (q["efforts"] as? [String]) ?? []
                )
            }
        }
    }

    // MARK: - Local Ports & Live Previews Tab

    private var visibleLocalPorts: [LocalPortInfo] {
        showSystemPorts ? portsMonitor.allPorts : portsMonitor.devPorts
    }

    private var portsTabView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                settingsCard {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Open Local Ports & Live Previews")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("\(portsMonitor.devPorts.count) dev servers · \(tunnel.devTunnelMap.count) public HTTPS tunnels")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.55))
                        }

                        Spacer()

                        Toggle("System", isOn: $showSystemPorts)
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.7))

                        Button {
                            Task { _ = await portsMonitor.refreshNow() }
                        } label: {
                            if portsMonitor.isRefreshing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(portsMonitor.isRefreshing)
                    }

                    if let err = portsError {
                        Text(err)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }
                }

                if visibleLocalPorts.isEmpty {
                    settingsCard {
                        HStack(spacing: 8) {
                            Image(systemName: "network.slash")
                                .font(.system(size: 14))
                                .foregroundStyle(.white.opacity(0.4))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("No local dev servers listening")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.85))
                                Text("Start a server (Vite, Next.js, Python, Node, etc.) and it will appear here and in the iPhone Live Previews Hub.")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                        }
                    }
                } else {
                    settingsCard {
                        ForEach(Array(visibleLocalPorts.enumerated()), id: \.element.id) { idx, info in
                            if idx > 0 { cardDivider }
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(":\(info.port)")
                                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                                        .foregroundStyle(info.tunnelURL != nil ? Color(red: 0.35, green: 0.72, blue: 1.0) : Color(red: 0.25, green: 0.85, blue: 0.56))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2.5)
                                        .background((info.tunnelURL != nil ? Color(red: 0.35, green: 0.72, blue: 1.0) : Color(red: 0.25, green: 0.85, blue: 0.56)).opacity(0.16))
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                                    VStack(alignment: .leading, spacing: 1.5) {
                                        HStack(spacing: 5) {
                                            Text(info.displayName)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(.white)
                                            if let proj = info.projectName {
                                                Text(proj)
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(.white.opacity(0.7))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.white.opacity(0.08))
                                                    .clipShape(Capsule())
                                            }
                                            if info.isSystem {
                                                Text("System")
                                                    .font(.system(size: 9.5, weight: .medium))
                                                    .foregroundStyle(.orange)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.orange.opacity(0.14))
                                                    .clipShape(Capsule())
                                            }
                                        }

                                        Text("PID \(info.pid) · \(info.bindAddress):\(info.port)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.45))
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 6)

                                    Button("Local") {
                                        if let url = URL(string: info.localURL) {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    if let tunnelURL = info.tunnelURL {
                                        Button {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(tunnelURL, forType: .string)
                                            copiedTunnelPort = info.port
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                                if copiedTunnelPort == info.port { copiedTunnelPort = nil }
                                            }
                                        } label: {
                                            Text(copiedTunnelPort == info.port ? "Copied ✓" : "Copy HTTPS")
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)

                                        Button {
                                            tunnel.closeDevTunnel(port: info.port)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9.5, weight: .bold))
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .help("Stop public preview tunnel")
                                    } else {
                                        Button {
                                            portsError = nil
                                            Task {
                                                let res = await tunnel.openDevTunnel(port: info.port)
                                                if res.ok, let urlStr = res.url {
                                                    NSPasteboard.general.clearContents()
                                                    NSPasteboard.general.setString(urlStr, forType: .string)
                                                    copiedTunnelPort = info.port
                                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                                        if copiedTunnelPort == info.port { copiedTunnelPort = nil }
                                                    }
                                                } else {
                                                    portsError = res.error ?? "Failed to open tunnel"
                                                }
                                            }
                                        } label: {
                                            if info.isTunnelStarting {
                                                ProgressView().controlSize(.small)
                                            } else {
                                                Label("Share", systemImage: "globe")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(info.isTunnelStarting)
                                    }
                                }

                                if let tunnelURL = info.tunnelURL {
                                    HStack(spacing: 6) {
                                        Image(systemName: "lock.fill")
                                            .font(.system(size: 9))
                                            .foregroundStyle(Color(red: 0.25, green: 0.85, blue: 0.56))
                                        Text(tunnelURL)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(Color(red: 0.52, green: 0.78, blue: 1.0))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Button("Open") {
                                            if let url = URL(string: tunnelURL) {
                                                NSWorkspace.shared.open(url)
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color(red: 0.52, green: 0.78, blue: 1.0))
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                    }
                }

                settingsCard {
                    HStack(spacing: 8) {
                        Text("Custom port")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                        TextField("e.g. 3000", text: $customPortText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 95)
                        Spacer()
                        Button("Start HTTPS Preview") {
                            let trimmed = customPortText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let p = Int(trimmed), (1...65535).contains(p) else {
                                portsError = "Enter a valid port number (1-65535)"
                                return
                            }
                            portsError = nil
                            customPortText = ""
                            Task {
                                let res = await tunnel.openDevTunnel(port: p)
                                if res.ok, let urlStr = res.url {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(urlStr, forType: .string)
                                    _ = await portsMonitor.refreshNow()
                                } else {
                                    portsError = res.error ?? "Failed to open tunnel for :\(p)"
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.bottom, 4)
        }
    }

    // MARK: - HUD Tab

    private var hudTabView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                settingsCard {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Agent App")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                            Text("The widget shows this app's chats, and the new-chat hotkey opens a chat there.")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.48))
                        }
                        Spacer()
                        Picker("", selection: $settings.agentProvider) {
                            ForEach(HUDAgentProvider.allCases) { provider in
                                Text(provider.label).tag(provider)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                    }
                }

                settingsCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Widget Dock Position")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                            Spacer()
                            Text(settings.dockPosition.isDocked ? "Drag grip to slide or snap across edges" : "Free-floating window")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.46))
                        }

                        HStack(spacing: 5) {
                            ForEach(HUDDockPosition.allCases) { pos in
                                let selected = settings.dockPosition == pos
                                Button {
                                    withAnimation(.easeOut(duration: 0.14)) {
                                        settings.dockPosition = pos
                                    }
                                } label: {
                                    VStack(spacing: 4) {
                                        Image(systemName: pos.icon)
                                            .font(.system(size: 12, weight: .semibold))
                                        Text(pos.shortLabel)
                                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(
                                        selected
                                            ? Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.22)
                                            : Color.white.opacity(0.04)
                                    )
                                    .foregroundStyle(
                                        selected
                                            ? Color(red: 0.54, green: 0.80, blue: 1.0)
                                            : Color.white.opacity(0.68)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(
                                                selected ? Color(red: 0.45, green: 0.72, blue: 1.0).opacity(0.45) : Color.white.opacity(0.08),
                                                lineWidth: 0.8
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    cardDivider
                    toggleRow("Show widget", isOn: $settings.isHUDVisible)

                    if settings.dockPosition.isDocked {
                        cardDivider
                        toggleRow("Expand chat drawer on hover", isOn: $settings.expandDockedOnHover)
                        cardDivider
                        toggleRow("Keep drawer pinned open", isOn: $settings.isDrawerPinnedOpen)
                    } else {
                        cardDivider
                        toggleRow("Compact mode (mini-pill)", isOn: $settings.isCollapsedToPill)
                    }

                    cardDivider
                    toggleRow("Show Cloud 24/7 agents in widget", isOn: $settings.showCloudAgentsInHUD)
                    cardDivider
                    toggleRow("Show quiet model quota & burn-rate bar", isOn: $settings.showQuotaBarInHUD)
                    cardDivider
                    toggleRow("Expand chat list (show all beyond 3)", isOn: $settings.isListExpanded)
                    cardDivider
                    toggleRow("Keep visible when no chats are active", isOn: $settings.alwaysShowWhenIdle)
                    cardDivider
                    toggleRow("Click-through mode", isOn: $settings.isClickThrough)
                    cardDivider
                    toggleRow("Show background daemons", isOn: Binding(
                        get: { settings.showBackgroundTasks },
                        set: {
                            settings.showBackgroundTasks = $0
                            AntigravityMonitor.shared.refresh()
                        }
                    ))
                }

                settingsCard {
                    HStack {
                        Text("\"Done ✓\" Status")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { settings.completionHoldSeconds },
                            set: {
                                settings.completionHoldSeconds = $0
                                AntigravityMonitor.shared.refresh()
                            }
                        )) {
                            Text("Until clicked").tag(-1)
                            Text("10 seconds").tag(10)
                            Text("15 seconds").tag(15)
                            Text("30 seconds").tag(30)
                            Text("Hide immediately").tag(0)
                        }
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    cardDivider

                    toggleRow("Launch at macOS login", isOn: Binding(
                        get: { launchAtLogin },
                        set: { newVal in
                            AppDelegate.shared?.setLaunchAtLogin(newVal)
                            launchAtLogin = AppDelegate.shared?.isLaunchAgentInstalled() ?? newVal
                        }
                    ))
                }

                HStack {
                    Spacer()
                    Button {
                        AppDelegate.shared?.resetHUDPositionFromSettings()
                    } label: {
                        Label("Reset Default Position", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Voice Wake & Siri-Style Assistant Tab

    private var voiceTabView: some View {
        let wakeDisplay = settings.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Orbit"
            : settings.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines)

        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                settingsCard {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(
                                    voice.isEngineListening
                                        ? Color(red: 0.25, green: 0.85, blue: 0.56).opacity(0.20)
                                        : Color.white.opacity(0.08)
                                )
                                .frame(width: 34, height: 34)
                            Image(systemName: voice.isEngineListening ? "waveform" : "mic.slash")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(
                                    voice.isEngineListening
                                        ? Color(red: 0.30, green: 0.90, blue: 0.58)
                                        : Color.white.opacity(0.50)
                                )
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(voice.isEngineListening ? Color.orange : Color.green)
                                    .frame(width: 6.5, height: 6.5)
                                Text(voice.isEngineListening ? "Continuous Mic Active" : "Zero-Resource Background Mode")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            Text(voice.statusMessage)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.60))
                                .lineLimit(1)
                        }

                        Spacer()

                        Button {
                            voice.summonManually()
                        } label: {
                            Label("Summon Now", systemImage: "sparkles")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if !voice.micPermissionGranted || (!voice.isUsingParakeetUltra && !voice.speechPermissionGranted) {
                        cardDivider
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Text("Grant Microphone access so your Mac can hear you.")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.78))
                            Spacer()
                            if !voice.micPermissionGranted {
                                Button("Mic Settings") {
                                    voice.openMicrophonePrivacySettings()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            if !voice.isUsingParakeetUltra && !voice.speechPermissionGranted {
                                Button("Speech Settings") {
                                    voice.openSpeechPrivacySettings()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button("Retry") {
                                Task { await voice.requestPermissionsAndStart() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    cardDivider

                    HStack {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Speech Recognition Model")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                            Text(ParakeetUltraEngine.isAvailableOnDisk()
                                 ? "Parakeet Ultra runs 100% locally on Apple Neural Engine (~0.17s, multilingual RU/EN)."
                                 : "Parakeet Ultra CoreML weights not found on disk; falling back to Apple Speech.")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.48))
                        }
                        Spacer()
                        Picker("", selection: $settings.voiceEngine) {
                            Text("Parakeet Ultra (Local · 0.2s)").tag("parakeet_ultra")
                            Text("Apple Speech (Streaming)").tag("apple_speech")
                        }
                        .labelsHidden()
                        .frame(width: 215)
                    }

                    cardDivider

                    HStack {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Hotkey Dictation Mode")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                            Text("Hold shortcut to talk & release to paste, or quick-tap to record hands-free.")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.48))
                        }
                        Spacer()
                        Picker("", selection: $settings.voiceOutputMode) {
                            Text("Smart Paste at Cursor (Any App)").tag("smart_paste")
                            Text(settings.isClaudeCodeMode ? "Open New Claude Code Chat" : "Open New Antigravity Chat").tag("new_chat")
                        }
                        .labelsHidden()
                        .frame(width: 215)
                    }

                    if settings.voiceOutputMode == "smart_paste" {
                        cardDivider
                        HStack(spacing: 8) {
                            Image(systemName: axTrustedState ? "checkmark.shield.fill" : "hand.raised.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(axTrustedState ? Color.green : Color.orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(axTrustedState
                                     ? "Universal Smart Paste & Edit Watcher Active Across All Mac Apps"
                                     : "Antigravity Paste Ready · Enable Accessibility Once for Telegram / Chrome / Notes")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.88))
                                Text("Restores your clipboard automatically and watches manual edits for 18s to self-learn.")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white.opacity(0.46))
                            }
                            Spacer()
                            if !axTrustedState {
                                Button("Enable Accessibility…") {
                                    MacSmartPasteService.promptAccessibilityPermission()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                        axTrustedState = MacSmartPasteService.isAccessibilityTrusted
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            Button("Refresh") {
                                axTrustedState = MacSmartPasteService.isAccessibilityTrusted
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                settingsCard {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text("Self-Learning Dictionary (Lifelog + Spokenly 2-Way Sync)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.94))
                                Text("\(vocab.rules.count) rules (\(vocab.totalVariantCount) spoken variants, \(vocab.autoLearnedCount) auto-learned) · \(vocab.spokenlySyncStatus)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.50))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                let dir = DictationHistoryArchiver.shared.historyRootURL
                                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(dir)
                            } label: {
                                Label("Audio Logs", systemImage: "waveform.badge.magnifyingglass")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Open permanent dictation WAV audio & transcript logs in Lifelog")

                            Button {
                                Task { await vocab.syncWithSpokenly() }
                            } label: {
                                Label("Sync Spokenly + iCloud", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        toggleRow("Auto-learn corrections when you edit misrecognized words", isOn: $settings.voiceAutoLearnCorrections)

                        if !vocab.lastLearnedBanner.isEmpty {
                            HStack(spacing: 5) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.green)
                                Text(vocab.lastLearnedBanner)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Color(red: 0.45, green: 0.90, blue: 0.65))
                                    .lineLimit(1)
                            }
                        }

                        cardDivider

                        HStack(spacing: 6) {
                            TextField("Misheard (comma-separated)", text: $newRuleOriginal)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.45))
                            TextField("Correct word", text: $newRuleReplacement)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11))
                                .frame(width: 145)
                            Button("Add") {
                                let o = newRuleOriginal.trimmingCharacters(in: .whitespacesAndNewlines)
                                let r = newRuleReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !o.isEmpty, !r.isEmpty else { return }
                                _ = vocab.upsertRule(original: o, replacement: r, source: "manual", pushToSpokenly: true)
                                newRuleOriginal = ""
                                newRuleReplacement = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(newRuleOriginal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || newRuleReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        let displayedRules = showAllVocabRules ? vocab.rules : Array(vocab.rules.prefix(6))
                        VStack(spacing: 4) {
                            ForEach(displayedRules) { rule in
                                HStack(spacing: 6) {
                                    Text(rule.original)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.white.opacity(0.68))
                                        .lineLimit(1)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.35))
                                    Text(rule.replacement)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Color(red: 0.55, green: 0.85, blue: 1.0))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(rule.source == "auto_learned" ? "auto" : (rule.source == "spokenly_sync" ? "sync" : (rule.source == "manual" ? "manual" : "seed")))
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(rule.source == "auto_learned" ? Color.green : .white.opacity(0.45))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.white.opacity(0.06))
                                        .clipShape(Capsule())
                                    Button {
                                        vocab.removeRule(id: rule.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.white.opacity(0.35))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 1.5)
                            }
                        }

                        if vocab.rules.count > 6 {
                            Button(showAllVocabRules ? "Show fewer rules" : "Show all \(vocab.rules.count) rules…") {
                                showAllVocabRules.toggle()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color(red: 0.48, green: 0.78, blue: 1.0))
                        }
                    }
                }

                settingsCard {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text("Native Siri & Vocal Shortcuts (0% CPU · No Orange Mic Icon)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                Text("Uses Apple's hardware co-processor in the background. Mic opens only for ~3s while you speak.")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.50))
                            }
                            Spacer()
                            Button {
                                Task {
                                    let res = await voice.installVoiceShortcut()
                                    voiceShortcutFeedback = res.message
                                }
                            } label: {
                                Label("Add \"\(wakeDisplay)\" Shortcut", systemImage: "plus.app")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Vocal Shortcuts…") {
                                voice.openVocalShortcutsSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if let fb = voiceShortcutFeedback {
                            Text(fb)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color(red: 0.45, green: 0.85, blue: 0.62))
                        }
                    }

                    cardDivider

                    HStack {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Quick Summon Shortcut")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.9))
                            Text("Tap from anywhere on Mac to open the Siri voice bar with 0% idle mic usage.")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        Spacer()
                        Picker("", selection: $settings.voiceHotkeyPreset) {
                            Text("Control + Option (⌃⌥)").tag("ctrl_opt")
                            Text("Control + Command (⌃⌘)").tag("ctrl_cmd")
                            Text("Option + Space (⌥ Space)").tag("opt_space")
                            Text("Option + V (⌥ V)").tag("opt_v")
                            Text("Control + Space (⌃ Space)").tag("ctrl_space")
                            Text("Disabled").tag("none")
                        }
                        .labelsHidden()
                        .frame(width: 195)
                    }

                    cardDivider

                    VStack(alignment: .leading, spacing: 3) {
                        toggleRow("Continuous app mic for \"\(wakeDisplay)\" (shows macOS orange mic icon)", isOn: $settings.voiceWakeEnabled)
                        Text("macOS enforces the orange menu bar indicator whenever any third-party app keeps the mic open. Leave off to keep 0% idle CPU and a clean menu bar.")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.42))
                    }

                    cardDivider

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Wake Word / Shortcut Name")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.9))
                            Text("Matches spoken forms automatically when dictating.")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        Spacer()
                        TextField("Orbit", text: $settings.voiceWakeWord)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(width: 150)
                    }

                    cardDivider

                    HStack {
                        Text("Speech Recognition Language")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Picker("", selection: $settings.voiceLocale) {
                            Text("English (en-US)").tag("en-US")
                            Text("English (en-GB)").tag("en-GB")
                        }
                        .labelsHidden()
                        .frame(width: 215)
                    }

                    cardDivider

                    HStack {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Auto-Send Silence Pause")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.9))
                            Text("Automatically opens a new chat and sends after you finish speaking.")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        Spacer()
                        Picker("", selection: $settings.voiceSilenceSeconds) {
                            Text("1.2 sec (Fast)").tag(1.2)
                            Text("1.5 sec").tag(1.5)
                            Text("1.8 sec (Default)").tag(1.8)
                            Text("2.2 sec").tag(2.2)
                            Text("2.8 sec (Relaxed)").tag(2.8)
                        }
                        .labelsHidden()
                        .frame(width: 155)
                    }
                }

                settingsCard {
                    toggleRow("Prefer Built-in Mac Microphone (keeps AirPods stereo audio)", isOn: $settings.voicePreferBuiltInMic)
                    cardDivider
                    toggleRow("Mute system audio while recording (silences music while speaking)", isOn: $settings.voiceMuteSystemAudioWhileRecording)
                    cardDivider
                    toggleRow("Always lowercase dictated text (0 ms overhead, preserves URLs)", isOn: $settings.voiceAlwaysLowercase)
                    cardDivider
                    toggleRow("Strip filler words & blacklist (uh, um, oh oh, erm, hmm)", isOn: $settings.voiceStripFillerWords)
                    if settings.voiceStripFillerWords {
                        HStack(spacing: 8) {
                            Text("Blacklist")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.62))
                                .frame(width: 60, alignment: .leading)
                            TextField("uh, um, oh oh, erm, hmm", text: $settings.voiceBlacklistedWords)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                        }
                        .padding(.top, 2)
                    }
                    cardDivider
                    toggleRow("Auto-clean long dictated messages via local LLM (fixes stutters & punctuation)", isOn: $settings.voicePostProcessLongMessages)
                    cardDivider
                    toggleRow("Edit highlighted text by voice (rewrite, shorten, translate in place)", isOn: $settings.voiceEditSelectedTextEnabled)
                    cardDivider
                    toggleRow("Auto-finish on silence pause in tap mode (leave off to finish via shortcut/Enter)", isOn: $settings.voiceTapAutoFinishOnSilence)
                    cardDivider
                    toggleRow("Bring Antigravity window to front on new voice chat", isOn: $settings.voiceBringAntigravityToFront)
                    cardDivider
                    toggleRow("Play Siri-style wake & confirmation chimes", isOn: $settings.voicePlayChime)
                }

                settingsCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Voice Commands Guide")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("• \"\(wakeDisplay), <your request>\" — opens a new chat in your active Antigravity project and sends.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.60))
                        Text("• \"\(wakeDisplay), in project <name> <request>\" — routes directly to that project (or \"without project\" for Global).")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.60))
                        Text("• Say \"Cancel\" or press Esc to abort; press Enter to send immediately without waiting.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.60))

                        if !voice.lastDispatchedSummary.isEmpty {
                            cardDivider
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.green)
                                Text("Last sent: \(voice.lastDispatchedSummary)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 4)
        }
        .onAppear {
            voice.refreshPermissionFlags()
            axTrustedState = MacSmartPasteService.isAccessibilityTrusted
            vocab.reloadIfNeeded()
        }
    }

    // MARK: - Sounds Tab

    private var soundsTabView: some View {
        VStack(spacing: 12) {
            settingsCard {
                VStack(alignment: .leading, spacing: 6) {
                    toggleRow("Mute all sounds (Silent Mode)", isOn: $settings.isMuted)
                    Text("Quickly silence all notification sounds without changing your individual sound preferences. Also available from the menu bar.")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    toggleRow("Sound on completion (\"Done ✓\")", isOn: $settings.playCompletionSound)

                    HStack(spacing: 8) {
                        Text("Sound")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.6))
                        Spacer()
                        Picker("", selection: $settings.completionSoundName) {
                            ForEach(HUDSettings.availableSounds, id: \.id) { snd in
                                Text(snd.label).tag(snd.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                        .disabled(!settings.playCompletionSound || settings.isMuted)

                        Button {
                            HUDSettings.playSound(named: settings.completionSoundName, ignoreMute: true)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .bold))
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Preview sound")
                    }
                }
            }
            .opacity(settings.isMuted ? 0.55 : 1.0)

            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    toggleRow("Sound when agent is waiting (\"Waiting\")", isOn: $settings.playWaitingSound)

                    HStack(spacing: 8) {
                        Text("Sound")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.6))
                        Spacer()
                        Picker("", selection: $settings.waitingSoundName) {
                            ForEach(HUDSettings.availableSounds, id: \.id) { snd in
                                Text(snd.label).tag(snd.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                        .disabled(!settings.playWaitingSound || settings.isMuted)

                        Button {
                            HUDSettings.playSound(named: settings.waitingSoundName, ignoreMute: true)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .bold))
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Preview sound")
                    }
                }
            }
            .opacity(settings.isMuted ? 0.55 : 1.0)

            Text("Distinct sounds let you tell apart \"agent finished a task\" from \"agent asked a question and is waiting for you\".")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    // MARK: - Sidebar Tab

    private var sidebarTabView: some View {
        VStack(spacing: 12) {
            settingsCard {
                HStack {
                    Text("Chats per project in sidebar")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Picker("", selection: Binding(
                        get: { settings.sidebarMaxConvosPerProject },
                        set: { AntigravitySidebarPatcher.shared.applyLimit($0) }
                    )) {
                        Text("1 chat").tag(1)
                        Text("2 chats").tag(2)
                        Text("3 chats").tag(3)
                        Text("4 chats").tag(4)
                        Text("6 chats (default)").tag(6)
                    }
                    .labelsHidden()
                    .frame(width: 155)
                }

                cardDivider

                toggleRow("Group automated agents under \"Automations\"", isOn: Binding(
                    get: { settings.sidebarGroupAutomations },
                    set: { AntigravitySidebarPatcher.shared.setGroupAutomations($0) }
                ))

                cardDivider

                toggleRow("Hide top menu (New / History / Automations)", isOn: Binding(
                    get: { settings.sidebarHideTopNav },
                    set: { AntigravitySidebarPatcher.shared.setHideTopNav($0) }
                ))

                cardDivider

                toggleRow("Compact row height", isOn: Binding(
                    get: { settings.sidebarCompactMode },
                    set: { AntigravitySidebarPatcher.shared.setCompactMode($0) }
                ))

                cardDivider

                toggleRow("Place \"See all\" inline with project title", isOn: Binding(
                    get: { settings.sidebarInlineSeeAll },
                    set: { AntigravitySidebarPatcher.shared.setInlineSeeAll($0) }
                ))

                cardDivider

                toggleRow("Interactive checkboxes on chat list items", isOn: Binding(
                    get: { settings.desktopListCheckboxes },
                    set: { AntigravitySidebarPatcher.shared.setListCheckboxes($0) }
                ))
            }

            Text("Applied live via DevTools without modifying Antigravity.app files. Active, unread completed, and color-labeled chats are always shown automatically.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    // MARK: - Network Tab

    private var networkTabView: some View {
        let ip = WatchBridgeServer.localIPAddress() ?? "127.0.0.1"
        let addr = "http://\(ip):\(WatchBridgeServer.shared.port)"
        return ScrollView {
            VStack(spacing: 10) {
                settingsCard {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(WatchBridgeServer.shared.isRunning ? Color.green : Color.gray)
                                    .frame(width: 7, height: 7)
                                Text("Watch Bridge (LAN)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            Text(addr)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(addr, forType: .string)
                            copiedAddress = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                copiedAddress = false
                            }
                        } label: {
                            Text(copiedAddress ? "Copied ✓" : "Copy")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    cardDivider

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(tunnel.state.isRunning ? Color.green : Color.secondary)
                                    .frame(width: 7, height: 7)
                                Text("Internet Tunnel & Auto-Attach")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            Text(tunnel.state.publicURL ?? tunnel.state.statusLabel)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                            if tunnel.state.isRunning {
                                Text("Encrypted cloud auto-discovery active (no QR needed)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.green.opacity(0.85))
                            }
                        }
                        Spacer()
                        Button {
                            QRPairingWindowController.shared.show()
                        } label: {
                            Label("QR (Optional)", systemImage: "qrcode")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                settingsCard {
                    toggleRow("Keep Mac awake for iPhone Remote Access (screen can sleep)", isOn: Binding(
                        get: { settings.keepAwakeForRemoteAccess },
                        set: {
                            settings.keepAwakeForRemoteAccess = $0
                            AntigravityMonitor.shared.updateSleepAssertion()
                        }
                    ))
                    cardDivider
                    toggleRow("Prevent Mac sleep while agents are active", isOn: Binding(
                        get: { settings.preventSleepWhileActive },
                        set: {
                            settings.preventSleepWhileActive = $0
                            AntigravityMonitor.shared.updateSleepAssertion()
                        }
                    ))
                    cardDivider
                    toggleRow("Prefer local Whisper for voice (RU+EN code)", isOn: $settings.useWhisperTranscription)
                }

                settingsCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Permanent Tunnel (Optional: Tailscale or Named Cloudflare)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        TextField("https://agy.yourdomain.com (leave empty for Quick Tunnel)", text: $tunnel.permanentTunnelURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        SecureField("Cloudflare Named Tunnel Token (optional)", text: $tunnel.cloudflareTunnelToken)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        HStack {
                            Spacer()
                            Button("Apply & Restart Tunnel") {
                                tunnel.restart()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    cardDivider

                    VStack(alignment: .leading, spacing: 5) {
                        Text("24/7 Cloud Fallback Runtime (Auto-Used by iPhone When Mac Sleeps)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        TextField("https://cloud.yourdomain.com (optional 24/7 Linux Antigravity bridge)", text: $tunnel.cloudFallbackURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Text("When your MacBook is asleep or powered off, iPhone & Watch automatically route new chats and agent runs to this cloud endpoint and switch back to Mac on wake.")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.48))
                    }

                    cardDivider

                    VStack(alignment: .leading, spacing: 5) {
                        Text("Instant Push Notifications (ntfy.sh topic or webhook URL)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        TextField("e.g. my-antigravity-secret-topic", text: $settings.pushNtfyTopic)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
        }
    }

    // MARK: - MacBook Analytics Tab

    private var analyticsTabView: some View {
        let userBlue = Color(red: 0.28, green: 0.68, blue: 1.0)
        let agentPurple = Color(red: 0.68, green: 0.46, blue: 1.0)
        let stepGreen = Color(red: 0.24, green: 0.84, blue: 0.54)
        let tokenAmber = Color(red: 0.98, green: 0.65, blue: 0.20)

        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                // Range switcher + refresh
                HStack(spacing: 8) {
                    HStack(spacing: 3) {
                        ForEach([7, 14, 30, 90], id: \.self) { days in
                            let selected = analyticsRangeDays == days
                            Button {
                                guard analyticsRangeDays != days else { return }
                                analyticsRangeDays = days
                                selectedAnalyticsDayId = nil
                                Task { await loadMacAnalytics(days: days, forceRefresh: false) }
                            } label: {
                                Text("\(days)D")
                                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? .white : .white.opacity(0.6))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(selected ? userBlue.opacity(0.26) : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    HStack(spacing: 3) {
                        ForEach(MacAnalyticsSenderFilter.allCases) { filter in
                            let active = analyticsSenderFilter == filter
                            Button {
                                analyticsSenderFilter = filter
                            } label: {
                                Text(filter.rawValue)
                                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? .white : .white.opacity(0.55))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(active ? Color.white.opacity(0.14) : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Spacer()

                    Button {
                        Task { await loadMacAnalytics(days: analyticsRangeDays, forceRefresh: true) }
                    } label: {
                        HStack(spacing: 4) {
                            if isLoadingAnalytics {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            Text("Sync")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.07))
                        .foregroundStyle(.white.opacity(0.85))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                if let snap = analyticsSnapshot {
                    // Today's Pulse (You vs Agent)
                    settingsCard {
                        HStack {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill((snap.todayUserMessages + snap.todayAssistantMessages) > 0 ? stepGreen : Color.white.opacity(0.3))
                                    .frame(width: 7, height: 7)
                                Text("Today's Pulse")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            Spacer()
                            Text(snap.todayDate)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                        }

                        HStack(spacing: 8) {
                            macMetricTile(title: "Your Messages", value: "\(snap.todayUserMessages)", sub: "Prompts today", tint: userBlue)
                            macMetricTile(title: "Agent Replies", value: "\(snap.todayAssistantMessages)", sub: "Visible replies", tint: agentPurple)
                            macMetricTile(title: "New Chats", value: "\(snap.todayNewChats)", sub: "\(snap.todayActiveChats) active", tint: Color.cyan)
                            macMetricTile(title: "Tool Steps", value: formatMacCompact(snap.todayToolSteps), sub: formatMacTokens(snap.todayTokens), tint: stepGreen)
                        }
                    }

                    // Daily Activity (Stacked You vs Agent Bars)
                    settingsCard {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Daily Messages — Last \(snap.rangeDays) Days")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                HStack(spacing: 10) {
                                    HStack(spacing: 4) {
                                        Circle().fill(userBlue).frame(width: 6, height: 6)
                                        Text("You: \(formatMacCompact(snap.periodUserMessages)) (\(String(format: "%.1f", snap.avgUserPerDay))/d)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.white.opacity(0.72))
                                    }
                                    HStack(spacing: 4) {
                                        Circle().fill(agentPurple).frame(width: 6, height: 6)
                                        Text("Agent: \(formatMacCompact(snap.periodAssistantMessages)) (\(String(format: "%.1f", snap.avgAssistantPerDay))/d)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.white.opacity(0.72))
                                    }
                                }
                            }
                            Spacer()
                            Text("\(formatMacCompact(snap.periodUserMessages + snap.periodAssistantMessages)) total")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(userBlue)
                        }

                        // Selected day detail bar
                        if let selId = selectedAnalyticsDayId,
                           let day = snap.daily.first(where: { $0.id == selId }) {
                            HStack(spacing: 8) {
                                Text("\(day.weekday), \(day.dayLabel)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("\(day.userMessages) you")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(userBlue)
                                Text("·")
                                    .foregroundStyle(.white.opacity(0.35))
                                Text("\(day.assistantMessages) agent")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(agentPurple)
                                Text("·")
                                    .foregroundStyle(.white.opacity(0.35))
                                Text("\(day.newChats) chats · \(formatMacCompact(day.toolSteps)) steps")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }

                        // Stacked bar chart
                        let maxDayVal = max(1, snap.daily.map { dayBarTotal($0) }.max() ?? 1)
                        HStack(alignment: .bottom, spacing: snap.rangeDays <= 14 ? 5 : 2) {
                            ForEach(snap.daily) { day in
                                let uVal = (analyticsSenderFilter == .agent) ? 0 : day.userMessages
                                let aVal = (analyticsSenderFilter == .you) ? 0 : day.assistantMessages
                                let tot = uVal + aVal
                                let maxH: CGFloat = 92
                                let totalH = tot > 0 ? max(4, CGFloat(tot) / CGFloat(maxDayVal) * maxH) : 2
                                let userH = tot > 0 ? totalH * (CGFloat(uVal) / CGFloat(tot)) : 0
                                let agentH = max(0, totalH - userH)
                                let isSelected = selectedAnalyticsDayId == day.id

                                Button {
                                    selectedAnalyticsDayId = (selectedAnalyticsDayId == day.id) ? nil : day.id
                                } label: {
                                    VStack(spacing: 3) {
                                        Spacer(minLength: 0)
                                        VStack(spacing: 0) {
                                            if agentH > 0 {
                                                Rectangle()
                                                    .fill(agentPurple.opacity(isSelected ? 1.0 : 0.85))
                                                    .frame(height: agentH)
                                            }
                                            if userH > 0 {
                                                Rectangle()
                                                    .fill(userBlue.opacity(isSelected ? 1.0 : 0.90))
                                                    .frame(height: userH)
                                            }
                                            if tot == 0 {
                                                Rectangle()
                                                    .fill(Color.white.opacity(0.08))
                                                    .frame(height: 2)
                                            }
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: snap.rangeDays <= 14 ? 3 : 1.5))
                                        .frame(maxWidth: .infinity)

                                        if snap.rangeDays <= 7 {
                                            Text(day.weekday)
                                                .font(.system(size: 9))
                                                .foregroundStyle(isSelected ? .white : .white.opacity(0.5))
                                        }
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: 112)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(height: 112)

                        // Period You vs Agent proportional split bar
                        let pTotal = max(1, snap.periodUserMessages + snap.periodAssistantMessages)
                        let userShare = Double(snap.periodUserMessages) / Double(pTotal)
                        VStack(spacing: 4) {
                            GeometryReader { geo in
                                HStack(spacing: 2) {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(userBlue)
                                        .frame(width: max(4, geo.size.width * CGFloat(userShare)))
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(agentPurple)
                                }
                            }
                            .frame(height: 6)

                            HStack {
                                Text("You \(Int((userShare * 100).rounded()))% · Agent \(100 - Int((userShare * 100).rounded()))%")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.6))
                                Spacer()
                                Text("Ratio \(String(format: "%.2fx", snap.agentToUserRatio)) · \(formatMacCompact(snap.periodToolSteps)) tool steps · \(formatMacTokens(snap.periodTokens))")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                        }
                    }

                    // Projects Breakdown + Highlights side by side
                    HStack(alignment: .top, spacing: 10) {
                        settingsCard {
                            Text("Projects (\(snap.rangeDays)D)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            if snap.projects.isEmpty {
                                Text("No project activity in this range.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.5))
                            } else {
                                ForEach(snap.projects.prefix(5)) { proj in
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(proj.name)
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.9))
                                                .lineLimit(1)
                                            Spacer()
                                            Text("\(proj.userMessages) you · \(proj.assistantMessages) agent")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.07))
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(userBlue.opacity(0.8))
                                                    .frame(width: max(3, geo.size.width * CGFloat(min(100, proj.sharePercent) / 100.0)))
                                            }
                                        }
                                        .frame(height: 4)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)

                        settingsCard {
                            Text("Highlights")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            macStatRow("Current Streak", "\(snap.currentStreakDays)d (Best \(snap.longestStreakDays)d)", tint: tokenAmber)
                            macStatRow("Active Days", "\(snap.activeDays) / \(snap.rangeDays) days", tint: stepGreen)
                            macStatRow("Peak Hour", snap.peakHourHasData ? String(format: "%02d:00", snap.peakHour) : "—", tint: Color.cyan)
                            macStatRow("Busiest Day", snap.busiestWeekday.isEmpty ? "—" : snap.busiestWeekday, tint: agentPurple)
                            macStatRow("All-Time Chats", "\(snap.allTimeChats) (\(snap.allTimeProjects) projects)", tint: .white)
                            macStatRow("All-Time Msgs", "\(formatMacCompact(snap.allTimeUserMessages)) you · \(formatMacCompact(snap.allTimeAssistantMessages)) agent", tint: userBlue)
                        }
                        .frame(width: 230)
                    }

                    // Persistent MacBook Storage Card
                    settingsCard {
                        HStack {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.fill.badge.checkmark")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(stepGreen)
                                Text("MacBook Persistent Analytics Store")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            Spacer()
                            Text("\(snap.allTimeChats) chats · \(snap.trackedDays) days · \(formatMacBytes(snap.dbSizeBytes))")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                        }

                        Text(snap.dbPath)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let warn = snap.storageWarning {
                            Text(warn)
                                .font(.system(size: 10.5))
                                .foregroundStyle(tokenAmber)
                        }

                        if let status = analyticsExportStatus {
                            Text(status)
                                .font(.system(size: 10.5))
                                .foregroundStyle(stepGreen)
                        }

                        HStack(spacing: 8) {
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: snap.dbPath)])
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Export CSV") {
                                exportMacAnalytics(format: "csv")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Export JSON") {
                                exportMacAnalytics(format: "json")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer()
                        }
                    }
                } else {
                    settingsCard {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading persisted analytics from MacBook store...")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        .padding(.vertical, 16)
                    }
                }
            }
        }
    }

    private func dayBarTotal(_ day: MacAnalyticsDay) -> Int {
        switch analyticsSenderFilter {
        case .both: return day.userMessages + day.assistantMessages
        case .you: return day.userMessages
        case .agent: return day.assistantMessages
        }
    }

    private func macMetricTile(title: String, value: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
            Text(sub)
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.white.opacity(0.04))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.28), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func macStatRow(_ label: String, _ value: String, tint: Color) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.58))
            Spacer()
            Text(value)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint.opacity(0.95))
        }
    }

    private func loadMacAnalytics(days: Int, forceRefresh: Bool) async {
        isLoadingAnalytics = true
        defer { isLoadingAnalytics = false }
        let payload = await AnalyticsEngine.shared.buildAnalyticsPayload(days: days, forceRefresh: forceRefresh)
        guard analyticsRangeDays == days else { return }

        let today = payload["today"] as? [String: Any] ?? [:]
        let period = payload["period"] as? [String: Any] ?? [:]
        let allTime = payload["allTime"] as? [String: Any] ?? [:]
        let storage = payload["storage"] as? [String: Any] ?? [:]
        let dailyArr = payload["daily"] as? [[String: Any]] ?? []
        let projArr = payload["projects"] as? [[String: Any]] ?? []

        let dailyItems: [MacAnalyticsDay] = dailyArr.map { d in
            MacAnalyticsDay(
                id: d["date"] as? String ?? "",
                weekday: d["weekday"] as? String ?? "",
                dayLabel: d["dayLabel"] as? String ?? "",
                newChats: d["newChats"] as? Int ?? 0,
                userMessages: d["userMessages"] as? Int ?? 0,
                assistantMessages: d["assistantMessages"] as? Int ?? 0,
                totalMessages: d["totalMessages"] as? Int ?? 0,
                toolSteps: d["toolSteps"] as? Int ?? 0
            )
        }

        let projItems: [MacAnalyticsProject] = projArr.map { p in
            MacAnalyticsProject(
                id: p["id"] as? String ?? UUID().uuidString,
                name: p["name"] as? String ?? "Global",
                newChats: p["newChats"] as? Int ?? 0,
                userMessages: p["userMessages"] as? Int ?? 0,
                assistantMessages: p["assistantMessages"] as? Int ?? 0,
                totalMessages: p["totalMessages"] as? Int ?? 0,
                sharePercent: p["sharePercent"] as? Double ?? 0
            )
        }

        let todayTokens = (today["inputTokens"] as? Int64 ?? 0)
            + (today["outputTokens"] as? Int64 ?? 0)
            + (today["cacheReadTokens"] as? Int64 ?? 0)
        let periodTokens = (period["inputTokens"] as? Int64 ?? 0)
            + (period["outputTokens"] as? Int64 ?? 0)
            + (period["cacheReadTokens"] as? Int64 ?? 0)

        analyticsSnapshot = MacAnalyticsSnapshot(
            rangeDays: payload["rangeDays"] as? Int ?? days,
            todayDate: today["date"] as? String ?? "",
            todayNewChats: today["newChats"] as? Int ?? 0,
            todayActiveChats: today["activeChats"] as? Int ?? 0,
            todayUserMessages: today["userMessages"] as? Int ?? 0,
            todayAssistantMessages: today["assistantMessages"] as? Int ?? 0,
            todayToolSteps: today["toolSteps"] as? Int ?? 0,
            todayTokens: todayTokens,
            periodNewChats: period["newChats"] as? Int ?? 0,
            periodActiveChats: period["activeChats"] as? Int ?? 0,
            periodUserMessages: period["userMessages"] as? Int ?? 0,
            periodAssistantMessages: period["assistantMessages"] as? Int ?? 0,
            periodAgentTurns: period["agentTurns"] as? Int ?? 0,
            periodToolSteps: period["toolSteps"] as? Int ?? 0,
            periodTokens: periodTokens,
            avgUserPerDay: period["avgUserMessagesPerDay"] as? Double ?? 0,
            avgAssistantPerDay: period["avgAssistantMessagesPerDay"] as? Double ?? 0,
            agentToUserRatio: period["agentToUserRatio"] as? Double ?? 0,
            activeDays: period["activeDays"] as? Int ?? 0,
            currentStreakDays: allTime["currentStreakDays"] as? Int ?? 0,
            longestStreakDays: allTime["longestStreakDays"] as? Int ?? 0,
            peakHour: allTime["peakHour"] as? Int ?? 0,
            peakHourHasData: allTime["peakHourHasData"] as? Bool ?? false,
            busiestWeekday: allTime["busiestWeekday"] as? String ?? "",
            allTimeChats: allTime["totalChats"] as? Int ?? 0,
            allTimeUserMessages: allTime["totalUserMessages"] as? Int ?? 0,
            allTimeAssistantMessages: allTime["totalAssistantMessages"] as? Int ?? 0,
            allTimeProjects: allTime["totalProjects"] as? Int ?? 0,
            trackedDays: storage["trackedDays"] as? Int ?? 0,
            dbPath: storage["dbPath"] as? String ?? AnalyticsEngine.shared.storeDBPath,
            dbSizeBytes: storage["dbSizeBytes"] as? Int64 ?? 0,
            lastSyncedAt: storage["lastSyncedAt"] as? String ?? "",
            storageWarning: storage["warning"] as? String,
            daily: dailyItems,
            projects: projItems
        )
    }

    private func exportMacAnalytics(format: String) {
        let days = analyticsRangeDays
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "antigravity-analytics-\(days)d.\(format)"
        panel.allowedContentTypes = format == "csv" ? [.commaSeparatedText] : [.json]
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        Task {
            do {
                if format == "csv" {
                    let csv = await AnalyticsEngine.shared.exportDailyCSV(days: days)
                    try Data(csv.utf8).write(to: destURL, options: .atomic)
                } else {
                    let payload = await AnalyticsEngine.shared.buildAnalyticsPayload(days: days, forceRefresh: true)
                    let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
                    try data.write(to: destURL, options: .atomic)
                }
                analyticsExportStatus = "Saved \(destURL.lastPathComponent)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    analyticsExportStatus = nil
                }
            } catch {
                analyticsExportStatus = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func formatMacCompact(_ val: Int) -> String {
        if val >= 1_000_000 { return String(format: "%.1fM", Double(val) / 1_000_000.0) }
        if val >= 1_000 { return String(format: "%.1fK", Double(val) / 1_000.0) }
        return "\(val)"
    }

    private func formatMacTokens(_ val: Int64) -> String {
        if val >= 1_000_000_000 { return String(format: "%.1fB tok", Double(val) / 1_000_000_000.0) }
        if val >= 1_000_000 { return String(format: "%.1fM tok", Double(val) / 1_000_000.0) }
        if val >= 1_000 { return String(format: "%.0fK tok", Double(val) / 1_000.0) }
        return "\(val) tok"
    }

    private func formatMacBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Helpers

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
        )
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.07))
            .frame(height: 1)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.9))
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}
