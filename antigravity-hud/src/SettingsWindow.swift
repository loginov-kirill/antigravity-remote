import AppKit
import SwiftUI

@MainActor
final class SettingsWindowState: ObservableObject {
    static let shared = SettingsWindowState()
    @Published var selectedTab: HUDSettingsTab = .hud
    private init() {}
}

enum HUDSettingsTab: String, CaseIterable, Identifiable {
    case ports = "Ports"
    case voice = "Voice"
    case hud = "Widget"
    case sounds = "Sounds"
    case sidebar = "Sidebar"
    case network = "Network"

    var id: String { rawValue }
    var icon: String {
        switch self {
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
            Task { _ = await portsMonitor.refreshNow() }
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
