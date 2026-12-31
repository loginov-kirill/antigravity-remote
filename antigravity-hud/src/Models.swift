import Foundation
import Combine
import AppKit
import SwiftUI

enum ChatColorTag: String, CaseIterable, Codable, Identifiable {
    case red
    case orange
    case yellow
    case green
    case blue
    case purple
    case pink

    var id: String { rawValue }

    var label: String {
        switch self {
        case .red:    return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green:  return "Green"
        case .blue:   return "Blue"
        case .purple: return "Purple"
        case .pink:   return "Pink"
        }
    }

    var hex: String {
        switch self {
        case .red:    return "#EF4444"
        case .orange: return "#F97316"
        case .yellow: return "#EAB308"
        case .green:  return "#22C55E"
        case .blue:   return "#3B82F6"
        case .purple: return "#A855F7"
        case .pink:   return "#EC4899"
        }
    }

    var swiftUIColor: Color {
        switch self {
        case .red:    return Color(red: 0.937, green: 0.267, blue: 0.267)
        case .orange: return Color(red: 0.976, green: 0.451, blue: 0.086)
        case .yellow: return Color(red: 0.918, green: 0.702, blue: 0.031)
        case .green:  return Color(red: 0.133, green: 0.773, blue: 0.369)
        case .blue:   return Color(red: 0.231, green: 0.510, blue: 0.965)
        case .purple: return Color(red: 0.659, green: 0.333, blue: 0.969)
        case .pink:   return Color(red: 0.925, green: 0.282, blue: 0.600)
        }
    }

    static func normalized(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty,
              let valid = ChatColorTag(rawValue: trimmed) else {
            return nil
        }
        return valid.rawValue
    }
}

enum ChatPhase: Equatable {
    case running
    case waitingForUser
    case backgroundTask
    case completed(finishedAt: Date)

    var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    var isActive: Bool {
        switch self {
        case .running, .waitingForUser, .backgroundTask:
            return true
        case .completed:
            return false
        }
    }
}

enum ChatRuntimeSource: String, Codable, Equatable {
    case mac = "mac"
    case cloud = "cloud"
    case claudeCode = "claude_code"

    var badgeLabel: String {
        switch self {
        case .mac:        return "Mac"
        case .cloud:      return "Cloud"
        case .claudeCode: return "Claude"
        }
    }
}

/// Which agent app the HUD widget, status strip and voice hotkeys drive.
enum HUDAgentProvider: String, CaseIterable, Codable, Identifiable {
    case antigravity = "antigravity"
    case claudeCode = "claude_code"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .claudeCode:  return "Claude Code"
        }
    }

    var icon: String {
        switch self {
        case .antigravity: return "sparkles"
        case .claudeCode:  return "chevron.left.forwardslash.chevron.right"
        }
    }

    var toggled: HUDAgentProvider {
        self == .antigravity ? .claudeCode : .antigravity
    }
}

enum HUDFleetScope: String, CaseIterable, Codable, Identifiable {
    case all = "all"
    case mac = "mac"
    case cloud = "cloud"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .all:   return "All"
        case .mac:   return "Mac"
        case .cloud: return "Cloud 24/7"
        }
    }
}

enum HUDEngineFilter: String, CaseIterable, Codable, Identifiable {
    case all = "all"
    case antigravity = "antigravity"
    case claudeCode = "claude_code"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .all:         return "All"
        case .antigravity: return "AGY"
        case .claudeCode:  return "Claude"
        }
    }
}

struct ChatActivity: Identifiable, Equatable {
    let id: String
    var title: String
    var projectName: String
    var projectId: String
    var workspacePath: String?
    var stepCount: Int
    var activeSubagents: Int
    var currentAction: String
    var actionIcon: String
    var phase: ChatPhase
    var startedAt: Date?
    var lastModifiedAt: Date
    var appDataDir: String
    var pendingQuestionText: String? = nil
    var pendingQuestionOptions: [String] = []
    /// Identity of the prompt behind `pendingQuestionText`, sent back with every answer.
    var pendingQuestionId: String? = nil
    /// The conversation that asked, when a subagent is the one waiting. `nil` means this chat itself.
    var pendingQuestionOwnerId: String? = nil
    var pendingQuestionSingleChoice: Bool = false
    var errorText: String? = nil
    var summaryText: String? = nil
    var actionNeededText: String? = nil
    var isPinned: Bool = false
    var colorTag: String? = nil
    var isDone: Bool = false
    /// Scheduled run or a session a program opened on the person's behalf (see `ClaudeCodeMonitor.looksAgentLaunched`).
    var isAutomation: Bool = false
    var runtimeSource: ChatRuntimeSource = .mac
    var remoteConversationId: String? = nil

    var isCloud: Bool {
        runtimeSource == .cloud
    }

    var isClaudeCode: Bool {
        runtimeSource == .claudeCode
    }

    var backendConversationId: String {
        if let remoteConversationId, !remoteConversationId.isEmpty {
            return remoteConversationId
        }
        return id
    }

    var hasError: Bool {
        guard let errorText else { return false }
        return !errorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var resolvedColorTag: ChatColorTag? {
        guard let colorTag else { return nil }
        return ChatColorTag(rawValue: colorTag)
    }
}

enum HUDDockPosition: String, CaseIterable, Codable, Identifiable {
    case top = "top"
    case left = "left"
    case right = "right"
    case bottom = "bottom"
    case floating = "floating"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .top:      return "Top Bar (Notch)"
        case .left:     return "Left Screen Edge"
        case .right:    return "Right Screen Edge"
        case .bottom:   return "Bottom Screen Edge"
        case .floating: return "Floating Window"
        }
    }

    var shortLabel: String {
        switch self {
        case .top:      return "Top Bar"
        case .left:     return "Left Edge"
        case .right:    return "Right Edge"
        case .bottom:   return "Bottom Edge"
        case .floating: return "Floating"
        }
    }

    var icon: String {
        switch self {
        case .top:      return "menubar.dock.rectangle"
        case .left:     return "sidebar.leading"
        case .right:    return "sidebar.trailing"
        case .bottom:   return "dock.rectangle"
        case .floating: return "macwindow.on.rectangle"
        }
    }

    var isDocked: Bool {
        self != .floating
    }

    var isVerticalStrip: Bool {
        self == .left || self == .right
    }
}

@MainActor
final class HUDSettings: ObservableObject {
    static let shared = HUDSettings()

    private let defaults = UserDefaults.standard

    @Published var isHUDVisible: Bool {
        didSet { defaults.set(isHUDVisible, forKey: "isHUDVisible") }
    }

    /// Agent app the widget and voice hotkeys work with (Antigravity or Claude Code desktop)
    @Published var agentProvider: HUDAgentProvider {
        didSet { defaults.set(agentProvider.rawValue, forKey: "hudAgentProviderV1") }
    }

    var isClaudeCodeMode: Bool { agentProvider == .claudeCode }

    /// Dock placement on screen: Top Bar (Notch) by default, Left/Right/Bottom screen edges, or classic Floating
    @Published var dockPosition: HUDDockPosition {
        didSet {
            defaults.set(dockPosition.rawValue, forKey: "hudDockPositionV1")
            if !dockPosition.isDocked {
                isDrawerPinnedOpen = false
            }
        }
    }

    /// Automatically unfold the full chat drawer when hovering over the docked status strip
    @Published var expandDockedOnHover: Bool {
        didSet { defaults.set(expandDockedOnHover, forKey: "hudExpandDockedOnHoverV1") }
    }

    /// Keep the docked drawer temporarily pinned open even after moving the mouse away
    @Published var isDrawerPinnedOpen: Bool {
        didSet { defaults.set(isDrawerPinnedOpen, forKey: "hudIsDrawerPinnedOpenV1") }
    }

    @Published var isCollapsedToPill: Bool {
        didSet { defaults.set(isCollapsedToPill, forKey: "isCollapsedToPill") }
    }

    /// Expand the HUD chat list beyond the default 3 visible cards to show all chats
    @Published var isListExpanded: Bool {
        didSet { defaults.set(isListExpanded, forKey: "isListExpanded") }
    }

    @Published var alwaysShowWhenIdle: Bool {
        didSet { defaults.set(alwaysShowWhenIdle, forKey: "alwaysShowWhenIdle") }
    }

    @Published var isClickThrough: Bool {
        didSet { defaults.set(isClickThrough, forKey: "isClickThrough") }
    }

    /// Keep the floating HUD window always on top of other windows
    @Published var isPinnedOnTop: Bool {
        didSet { defaults.set(isPinnedOnTop, forKey: "isPinnedOnTop") }
    }

    /// Master mute switch to silence all HUD notification sounds
    @Published var isMuted: Bool {
        didSet { defaults.set(isMuted, forKey: "isMuted") }
    }

    @Published var playCompletionSound: Bool {
        didSet { defaults.set(playCompletionSound, forKey: "playCompletionSound") }
    }

    @Published var completionSoundName: String {
        didSet { defaults.set(completionSoundName, forKey: "completionSoundName") }
    }

    @Published var playWaitingSound: Bool {
        didSet { defaults.set(playWaitingSound, forKey: "playWaitingSound") }
    }

    @Published var waitingSoundName: String {
        didSet { defaults.set(waitingSoundName, forKey: "waitingSoundName") }
    }

    static let availableSounds: [(id: String, label: String)] = [
        ("Glass", "Glass (soft chime)"),
        ("Ping", "Ping (crisp alert)"),
        ("Pop", "Pop (short click)"),
        ("Tink", "Tink (light tone)"),
        ("Hero", "Hero (chord)"),
        ("Purr", "Purr (gentle)"),
        ("Submarine", "Submarine (deep)"),
        ("Funk", "Funk (bold)"),
        ("Blow", "Blow (airy)")
    ]

    static func playSound(named name: String, ignoreMute: Bool = false) {
        guard !name.isEmpty else { return }
        if !ignoreMute && shared.isMuted { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    @Published var showBackgroundTasks: Bool {
        didSet { defaults.set(showBackgroundTasks, forKey: "showBackgroundTasks") }
    }

    /// Seconds to keep "Done ✓" card visible: -1 = until clicked (default), 0 = off, >0 = seconds
    @Published var completionHoldSeconds: Int {
        didSet { defaults.set(completionHoldSeconds, forKey: "completionHoldModeV2") }
    }

    /// Max conversations shown per project in Antigravity sidebar before "See all (N)": 2, 3, 4, or 6 (default native)
    @Published var sidebarMaxConvosPerProject: Int {
        didSet { defaults.set(sidebarMaxConvosPerProject, forKey: "sidebarMaxConvosPerProject") }
    }

    /// Hide top navigation block in Antigravity sidebar (New Conversation, History, Automations, Customizations)
    @Published var sidebarHideTopNav: Bool {
        didSet { defaults.set(sidebarHideTopNav, forKey: "sidebarHideTopNav") }
    }

    /// Compact vertical row heights and spacing in Antigravity sidebar
    @Published var sidebarCompactMode: Bool {
        didSet { defaults.set(sidebarCompactMode, forKey: "sidebarCompactMode") }
    }

    /// Place "See all (N)" inline on the right side of the project header row
    @Published var sidebarInlineSeeAll: Bool {
        didSet { defaults.set(sidebarInlineSeeAll, forKey: "sidebarInlineSeeAll") }
    }

    /// Group automated sidecar / cron AI agent projects under a single collapsible "Automations" section in the sidebar
    @Published var sidebarGroupAutomations: Bool {
        didSet { defaults.set(sidebarGroupAutomations, forKey: "sidebarGroupAutomations") }
    }

    /// Show interactive multi-select checkboxes on list items inside Antigravity Desktop chat & artifacts
    @Published var desktopListCheckboxes: Bool {
        didSet { defaults.set(desktopListCheckboxes, forKey: "desktopListCheckboxes") }
    }

    /// Prevent Mac from sleeping while any Antigravity agent is active or waiting
    @Published var preventSleepWhileActive: Bool {
        didSet { defaults.set(preventSleepWhileActive, forKey: "preventSleepWhileActive") }
    }

    /// Keep Mac system & network awake whenever Remote Access (Internet Tunnel) is enabled (screen can still sleep)
    @Published var keepAwakeForRemoteAccess: Bool {
        didSet { defaults.set(keepAwakeForRemoteAccess, forKey: "keepAwakeForRemoteAccess") }
    }

    /// Prefer local Whisper CLI for voice transcription (better RU+EN tech terms), falling back to Apple Speech
    @Published var useWhisperTranscription: Bool {
        didSet { defaults.set(useWhisperTranscription, forKey: "useWhisperTranscription") }
    }

    /// Primary Mac hotkey speech engine ("parakeet_ultra" for 0.2s local CoreML Neural Engine, or "apple_speech")
    @Published var voiceEngine: String {
        didSet { defaults.set(voiceEngine, forKey: "voiceEngineV1") }
    }

    /// Default action when hotkey dictation finishes ("smart_paste" = paste at cursor in any app like Spokenly; "new_chat" = open new Antigravity chat)
    @Published var voiceOutputMode: String {
        didSet { defaults.set(voiceOutputMode, forKey: "voiceOutputModeV1") }
    }

    /// Automatically learn word replacements when the user manually edits misrecognized words after pasting
    @Published var voiceAutoLearnCorrections: Bool {
        didSet { defaults.set(voiceAutoLearnCorrections, forKey: "voiceAutoLearnCorrectionsV1") }
    }

    /// In tap-to-talk mode, automatically finish and paste on silence pause (off by default like Spokenly so thinking pauses never cut off speech)
    @Published var voiceTapAutoFinishOnSilence: Bool {
        didSet { defaults.set(voiceTapAutoFinishOnSilence, forKey: "voiceTapAutoFinishOnSilenceV1") }
    }

    /// Enable continuous app-level wake-word mic listening (note: macOS displays the orange menu bar mic icon while active; keep off to use Siri / Vocal Shortcuts + Hotkey with 0% idle CPU and no orange icon)
    @Published var voiceWakeEnabled: Bool {
        didSet { defaults.set(voiceWakeEnabled, forKey: "voiceAlwaysOnWakeWordV2") }
    }

    /// Global keyboard shortcut to summon the Siri-style voice prompt on demand ("ctrl_opt", "ctrl_cmd", "opt_space", "opt_v", "ctrl_space", or "none")
    @Published var voiceHotkeyPreset: String {
        didSet { defaults.set(voiceHotkeyPreset, forKey: "voiceHotkeyPreset") }
    }

    /// Wake word trigger phrase (defaults to "Orbit", customizable in Settings)
    @Published var voiceWakeWord: String {
        didSet { defaults.set(voiceWakeWord, forKey: "voiceWakeWord") }
    }

    /// Primary speech recognition locale for Mac voice wake & dictation (defaults to "en-US")
    @Published var voiceLocale: String {
        didSet { defaults.set(voiceLocale, forKey: "voiceLocale") }
    }

    /// Seconds of speech pause before automatically sending the dictated prompt (Siri-style endpointing)
    @Published var voiceSilenceSeconds: Double {
        didSet { defaults.set(voiceSilenceSeconds, forKey: "voiceSilenceSeconds") }
    }

    /// Bind wake-word listener to Mac's built-in microphone when lid is open so AirPods stay in full stereo A2DP and iPhone Continuity Mic is not triggered
    @Published var voicePreferBuiltInMic: Bool {
        didSet { defaults.set(voicePreferBuiltInMic, forKey: "voicePreferBuiltInMic") }
    }

    /// Automatically mute macOS output audio while actively dictating and restore previous mute/volume state immediately when speaking stops
    @Published var voiceMuteSystemAudioWhileRecording: Bool {
        didSet { defaults.set(voiceMuteSystemAudioWhileRecording, forKey: "voiceMuteSystemAudioWhileRecordingV1") }
    }

    /// Always output dictated text in lowercase (preserving URLs and file paths) with zero latency overhead
    @Published var voiceAlwaysLowercase: Bool {
        didSet { defaults.set(voiceAlwaysLowercase, forKey: "voiceAlwaysLowercaseV1") }
    }

    /// Deterministically strip English hesitation fillers and blacklisted words (uh, um, oh oh, erm, hmm) with 0 ms overhead
    @Published var voiceStripFillerWords: Bool {
        didSet { defaults.set(voiceStripFillerWords, forKey: "voiceStripFillerWordsV1") }
    }

    /// Comma-separated blacklisted filler words/phrases removed from dictated transcripts
    @Published var voiceBlacklistedWords: String {
        didSet { defaults.set(voiceBlacklistedWords, forKey: "voiceBlacklistedWordsV1") }
    }

    /// Smooth out stutters, verbal restarts, and punctuation on long dictated messages (>= 16 words) via fast local Ollama
    @Published var voicePostProcessLongMessages: Bool {
        didSet { defaults.set(voicePostProcessLongMessages, forKey: "voicePostProcessLongMessagesV1") }
    }

    /// When text is highlighted in the active app and you speak an edit/translate/reply command, transform the selection in place via local LLM
    @Published var voiceEditSelectedTextEnabled: Bool {
        didSet { defaults.set(voiceEditSelectedTextEnabled, forKey: "voiceEditSelectedTextEnabledV1") }
    }

    /// Play Siri-style subtle chimes on wake word trigger, send, and cancel
    @Published var voicePlayChime: Bool {
        didSet { defaults.set(voicePlayChime, forKey: "voicePlayChime") }
    }

    /// Bring Antigravity Desktop window to foreground when opening a new voice chat
    @Published var voiceBringAntigravityToFront: Bool {
        didSet { defaults.set(voiceBringAntigravityToFront, forKey: "voiceBringAntigravityToFront") }
    }

    /// Optional ntfy.sh topic (e.g. "my-antigravity-alerts") or full webhook URL for instant mobile push notifications
    @Published var pushNtfyTopic: String {
        didSet { defaults.set(pushNtfyTopic, forKey: "pushNtfyTopic") }
    }

    /// Show live 24/7 Cloud Bridge agents alongside local Mac agents inside the desktop HUD widget
    @Published var showCloudAgentsInHUD: Bool {
        didSet { defaults.set(showCloudAgentsInHUD, forKey: "hudShowCloudAgentsV1") }
    }

    /// Active runtime filter inside the HUD drawer ("all", "mac", or "cloud")
    @Published var hudFleetScope: HUDFleetScope {
        didSet { defaults.set(hudFleetScope.rawValue, forKey: "hudFleetScopeV1") }
    }

    /// Show the quiet model quota remaining & burn-rate bar at the top of the expanded HUD drawer
    @Published var showQuotaBarInHUD: Bool {
        didSet { defaults.set(showQuotaBarInHUD, forKey: "hudShowQuotaBarV1") }
    }

    /// Unified engine filter inside the HUD drawer ("all", "antigravity", or "claude_code")
    @Published var hudEngineFilter: HUDEngineFilter {
        didSet { defaults.set(hudEngineFilter.rawValue, forKey: "hudEngineFilterV1") }
    }

    /// Selected Claude Code model slug (e.g. "default", "opus[1m]", "claude-fable-5-1[1m]", "sonnet", "haiku")
    @Published var claudeSelectedModel: String {
        didSet { defaults.set(claudeSelectedModel, forKey: "claudeSelectedModelV1") }
    }

    /// Selected Claude Code thinking effort ("low", "medium", "high", "xhigh", "max")
    @Published var claudeSelectedEffort: String {
        didSet { defaults.set(claudeSelectedEffort, forKey: "claudeSelectedEffortV1") }
    }

    /// Selected Claude Code permission mode ("auto", "acceptEdits", "plan", "manual", "bypassPermissions")
    @Published var claudePermissionMode: String {
        didSet { defaults.set(claudePermissionMode, forKey: "claudePermissionModeV1") }
    }

    var savedTopRightX: Double? {
        get { defaults.object(forKey: "savedTopRightX") as? Double }
        set {
            if let newValue {
                defaults.set(newValue, forKey: "savedTopRightX")
            } else {
                defaults.removeObject(forKey: "savedTopRightX")
            }
        }
    }

    var savedTopRightY: Double? {
        get { defaults.object(forKey: "savedTopRightY") as? Double }
        set {
            if let newValue {
                defaults.set(newValue, forKey: "savedTopRightY")
            } else {
                defaults.removeObject(forKey: "savedTopRightY")
            }
        }
    }

    private func dockOffsetKey(for pos: HUDDockPosition) -> String {
        "hudDockEdgeOffset_\(pos.rawValue)_V1"
    }

    func dockEdgeOffset(for pos: HUDDockPosition) -> Double? {
        guard pos.isDocked else { return nil }
        return defaults.object(forKey: dockOffsetKey(for: pos)) as? Double
    }

    func setDockEdgeOffset(_ value: Double?, for pos: HUDDockPosition) {
        guard pos.isDocked else { return }
        let key = dockOffsetKey(for: pos)
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func clearAllDockOffsets() {
        for pos in HUDDockPosition.allCases where pos.isDocked {
            defaults.removeObject(forKey: dockOffsetKey(for: pos))
        }
    }

    private init() {
        if defaults.object(forKey: "isHUDVisible") == nil {
            defaults.set(true, forKey: "isHUDVisible")
        }
        if defaults.string(forKey: "hudDockPositionV1") == nil {
            defaults.set(HUDDockPosition.top.rawValue, forKey: "hudDockPositionV1")
        }
        if defaults.object(forKey: "hudExpandDockedOnHoverV1") == nil {
            defaults.set(true, forKey: "hudExpandDockedOnHoverV1")
        }
        if defaults.object(forKey: "alwaysShowWhenIdle") == nil {
            defaults.set(true, forKey: "alwaysShowWhenIdle")
        }
        if defaults.object(forKey: "isPinnedOnTop") == nil {
            defaults.set(true, forKey: "isPinnedOnTop")
        }
        if defaults.object(forKey: "completionHoldModeV2") == nil {
            defaults.set(-1, forKey: "completionHoldModeV2")
        }
        if defaults.object(forKey: "sidebarMaxConvosPerProject") == nil {
            defaults.set(2, forKey: "sidebarMaxConvosPerProject")
        }
        // All off on a fresh install. These rewrite Google Antigravity's own window over CDP, and
        // someone who installed what they were told is a menu bar widget should not discover that
        // their IDE lost its top navigation with nothing connecting cause to effect. Settings ->
        // Sidebar turns them on. An existing install keeps whatever is already written here.
        if defaults.object(forKey: "sidebarHideTopNav") == nil {
            defaults.set(false, forKey: "sidebarHideTopNav")
        }
        if defaults.object(forKey: "sidebarCompactMode") == nil {
            defaults.set(false, forKey: "sidebarCompactMode")
        }
        if defaults.object(forKey: "sidebarInlineSeeAll") == nil {
            defaults.set(false, forKey: "sidebarInlineSeeAll")
        }
        if defaults.object(forKey: "sidebarGroupAutomations") == nil {
            defaults.set(false, forKey: "sidebarGroupAutomations")
        }
        if defaults.object(forKey: "desktopListCheckboxes") == nil {
            defaults.set(false, forKey: "desktopListCheckboxes")
        }

        if defaults.object(forKey: "playWaitingSound") == nil {
            defaults.set(true, forKey: "playWaitingSound")
        }
        if defaults.string(forKey: "completionSoundName") == nil {
            defaults.set("Glass", forKey: "completionSoundName")
        }
        if defaults.string(forKey: "waitingSoundName") == nil {
            defaults.set("Ping", forKey: "waitingSoundName")
        }
        if defaults.object(forKey: "preventSleepWhileActive") == nil {
            defaults.set(true, forKey: "preventSleepWhileActive")
        }
        if defaults.object(forKey: "keepAwakeForRemoteAccess") == nil {
            defaults.set(true, forKey: "keepAwakeForRemoteAccess")
        }
        if defaults.object(forKey: "useWhisperTranscription") == nil {
            defaults.set(true, forKey: "useWhisperTranscription")
        }
        if defaults.string(forKey: "voiceEngineV1") == nil {
            defaults.set("parakeet_ultra", forKey: "voiceEngineV1")
        }
        if defaults.string(forKey: "voiceOutputModeV1") == nil {
            defaults.set("smart_paste", forKey: "voiceOutputModeV1")
        }
        if defaults.object(forKey: "voiceAutoLearnCorrectionsV1") == nil {
            defaults.set(true, forKey: "voiceAutoLearnCorrectionsV1")
        }
        if defaults.object(forKey: "voiceTapAutoFinishOnSilenceV1") == nil {
            defaults.set(false, forKey: "voiceTapAutoFinishOnSilenceV1")
        }
        if defaults.object(forKey: "voiceAlwaysOnWakeWordV2") == nil {
            defaults.set(false, forKey: "voiceAlwaysOnWakeWordV2")
        }
        if defaults.string(forKey: "voiceHotkeyPreset") == nil {
            defaults.set("opt_space", forKey: "voiceHotkeyPreset")
        }
        if defaults.string(forKey: "voiceWakeWord") == nil {
            defaults.set("Orbit", forKey: "voiceWakeWord")
        }
        if defaults.string(forKey: "voiceLocale") == nil {
            defaults.set("en-US", forKey: "voiceLocale")
        }
        if defaults.object(forKey: "voiceSilenceSeconds") == nil {
            defaults.set(1.8, forKey: "voiceSilenceSeconds")
        }
        if defaults.object(forKey: "voicePreferBuiltInMic") == nil {
            defaults.set(true, forKey: "voicePreferBuiltInMic")
        }
        if defaults.object(forKey: "voiceMuteSystemAudioWhileRecordingV1") == nil {
            defaults.set(true, forKey: "voiceMuteSystemAudioWhileRecordingV1")
        }
        if defaults.object(forKey: "voiceAlwaysLowercaseV1") == nil {
            defaults.set(true, forKey: "voiceAlwaysLowercaseV1")
        }
        if defaults.object(forKey: "voiceStripFillerWordsV1") == nil {
            defaults.set(true, forKey: "voiceStripFillerWordsV1")
        }
        if defaults.string(forKey: "voiceBlacklistedWordsV1") == nil {
            defaults.set("uh, uhh, uhhh, um, umm, ummm, erm, hmm, hmmm, oh oh", forKey: "voiceBlacklistedWordsV1")
        }
        if defaults.object(forKey: "voicePostProcessLongMessagesV1") == nil {
            defaults.set(false, forKey: "voicePostProcessLongMessagesV1")
        }
        if defaults.object(forKey: "voiceEditSelectedTextEnabledV1") == nil {
            defaults.set(true, forKey: "voiceEditSelectedTextEnabledV1")
        }
        if defaults.object(forKey: "voicePlayChime") == nil {
            defaults.set(true, forKey: "voicePlayChime")
        }
        if defaults.object(forKey: "voiceBringAntigravityToFront") == nil {
            defaults.set(true, forKey: "voiceBringAntigravityToFront")
        }
        if defaults.object(forKey: "hudShowCloudAgentsV1") == nil {
            defaults.set(true, forKey: "hudShowCloudAgentsV1")
        }
        if defaults.string(forKey: "hudFleetScopeV1") == nil {
            defaults.set(HUDFleetScope.all.rawValue, forKey: "hudFleetScopeV1")
        }
        if defaults.object(forKey: "hudShowQuotaBarV1") == nil {
            defaults.set(true, forKey: "hudShowQuotaBarV1")
        }

        self.isHUDVisible = defaults.bool(forKey: "isHUDVisible")
        let rawDock = defaults.string(forKey: "hudDockPositionV1") ?? HUDDockPosition.top.rawValue
        self.dockPosition = HUDDockPosition(rawValue: rawDock) ?? .top
        self.expandDockedOnHover = defaults.bool(forKey: "hudExpandDockedOnHoverV1")
        self.isDrawerPinnedOpen = defaults.bool(forKey: "hudIsDrawerPinnedOpenV1")
        self.isCollapsedToPill = defaults.bool(forKey: "isCollapsedToPill")
        self.isListExpanded = defaults.bool(forKey: "isListExpanded")
        self.alwaysShowWhenIdle = defaults.bool(forKey: "alwaysShowWhenIdle")
        self.isClickThrough = defaults.bool(forKey: "isClickThrough")
        self.isPinnedOnTop = defaults.bool(forKey: "isPinnedOnTop")
        self.isMuted = defaults.bool(forKey: "isMuted")
        self.playCompletionSound = defaults.bool(forKey: "playCompletionSound")
        self.completionSoundName = defaults.string(forKey: "completionSoundName") ?? "Glass"
        self.playWaitingSound = defaults.bool(forKey: "playWaitingSound")
        self.waitingSoundName = defaults.string(forKey: "waitingSoundName") ?? "Ping"
        self.showBackgroundTasks = defaults.bool(forKey: "showBackgroundTasks")
        self.completionHoldSeconds = defaults.integer(forKey: "completionHoldModeV2")
        self.sidebarMaxConvosPerProject = defaults.integer(forKey: "sidebarMaxConvosPerProject")
        self.sidebarHideTopNav = defaults.bool(forKey: "sidebarHideTopNav")
        self.sidebarCompactMode = defaults.bool(forKey: "sidebarCompactMode")
        self.sidebarInlineSeeAll = defaults.bool(forKey: "sidebarInlineSeeAll")
        self.sidebarGroupAutomations = defaults.bool(forKey: "sidebarGroupAutomations")
        self.desktopListCheckboxes = defaults.bool(forKey: "desktopListCheckboxes")
        self.preventSleepWhileActive = defaults.bool(forKey: "preventSleepWhileActive")
        self.keepAwakeForRemoteAccess = defaults.bool(forKey: "keepAwakeForRemoteAccess")
        self.useWhisperTranscription = defaults.bool(forKey: "useWhisperTranscription")
        self.voiceEngine = defaults.string(forKey: "voiceEngineV1") ?? "parakeet_ultra"
        self.voiceOutputMode = defaults.string(forKey: "voiceOutputModeV1") ?? "smart_paste"
        self.voiceAutoLearnCorrections = defaults.bool(forKey: "voiceAutoLearnCorrectionsV1")
        self.voiceTapAutoFinishOnSilence = defaults.bool(forKey: "voiceTapAutoFinishOnSilenceV1")
        self.voiceWakeEnabled = defaults.bool(forKey: "voiceAlwaysOnWakeWordV2")
        self.voiceHotkeyPreset = defaults.string(forKey: "voiceHotkeyPreset") ?? "opt_space"
        self.voiceWakeWord = defaults.string(forKey: "voiceWakeWord") ?? "Orbit"
        self.voiceLocale = defaults.string(forKey: "voiceLocale") ?? "en-US"
        let savedSilence = defaults.double(forKey: "voiceSilenceSeconds")
        self.voiceSilenceSeconds = savedSilence > 0.5 ? savedSilence : 1.8
        self.voicePreferBuiltInMic = defaults.bool(forKey: "voicePreferBuiltInMic")
        self.voiceMuteSystemAudioWhileRecording = defaults.bool(forKey: "voiceMuteSystemAudioWhileRecordingV1")
        self.voiceAlwaysLowercase = defaults.bool(forKey: "voiceAlwaysLowercaseV1")
        self.voiceStripFillerWords = defaults.bool(forKey: "voiceStripFillerWordsV1")
        self.voiceBlacklistedWords = defaults.string(forKey: "voiceBlacklistedWordsV1") ?? "uh, uhh, uhhh, um, umm, ummm, erm, hmm, hmmm, oh oh"
        self.voicePostProcessLongMessages = defaults.bool(forKey: "voicePostProcessLongMessagesV1")
        self.voiceEditSelectedTextEnabled = defaults.bool(forKey: "voiceEditSelectedTextEnabledV1")
        self.voicePlayChime = defaults.bool(forKey: "voicePlayChime")
        self.voiceBringAntigravityToFront = defaults.bool(forKey: "voiceBringAntigravityToFront")
        self.pushNtfyTopic = defaults.string(forKey: "pushNtfyTopic") ?? ""
        self.showCloudAgentsInHUD = defaults.bool(forKey: "hudShowCloudAgentsV1")
        self.agentProvider = HUDAgentProvider(rawValue: defaults.string(forKey: "hudAgentProviderV1") ?? "") ?? .antigravity
        let rawScope = defaults.string(forKey: "hudFleetScopeV1") ?? HUDFleetScope.all.rawValue
        self.hudFleetScope = HUDFleetScope(rawValue: rawScope) ?? .all
        self.showQuotaBarInHUD = defaults.bool(forKey: "hudShowQuotaBarV1")
        let rawEngineFilter = defaults.string(forKey: "hudEngineFilterV1") ?? HUDEngineFilter.all.rawValue
        self.hudEngineFilter = HUDEngineFilter(rawValue: rawEngineFilter) ?? .all
        self.claudeSelectedModel = defaults.string(forKey: "claudeSelectedModelV1") ?? "default"
        self.claudeSelectedEffort = defaults.string(forKey: "claudeSelectedEffortV1") ?? "high"
        self.claudePermissionMode = defaults.string(forKey: "claudePermissionModeV1") ?? "auto"
    }
}
