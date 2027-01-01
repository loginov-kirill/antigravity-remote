import Foundation
import CryptoKit
import Darwin
import Network
import SwiftUI
import UIKit
import UserNotifications
import BackgroundTasks
import WatchConnectivity
import WidgetKit

enum BridgeTransport: String {
    case lan
    case internet
    case cloudFallback
    case offline

    var label: String {
        switch self {
        case .lan: return "Wi-Fi (LAN)"
        case .internet: return "Internet (Mac Tunnel)"
        case .cloudFallback: return "24/7 Cloud Fallback"
        case .offline: return "Offline"
        }
    }

    var isCloud: Bool {
        self == .cloudFallback
    }

    var iconName: String {
        switch self {
        case .lan: return "wifi"
        case .internet: return "globe"
        case .cloudFallback: return "icloud.bolt.fill"
        case .offline: return "wifi.slash"
        }
    }
}

struct PendingAttachment: Identifiable, Equatable {
    let id: UUID
    let name: String
    let data: Data
    let thumbnail: UIImage?

    init(id: UUID = UUID(), name: String, data: Data, thumbnail: UIImage?) {
        self.id = id
        self.name = name
        self.data = data
        self.thumbnail = thumbnail
    }

    static func == (lhs: PendingAttachment, rhs: PendingAttachment) -> Bool {
        lhs.id == rhs.id
    }
}

struct PersistedAttachmentRef: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let fileNameOnDisk: String
    let byteCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, fileNameOnDisk, byteCount
    }

    init(id: UUID, name: String, fileNameOnDisk: String, byteCount: Int) {
        self.id = id
        self.name = name
        self.fileNameOnDisk = fileNameOnDisk
        self.byteCount = byteCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Attachment"
        self.fileNameOnDisk = try c.decode(String.self, forKey: .fileNameOnDisk)
        self.byteCount = try c.decodeIfPresent(Int.self, forKey: .byteCount) ?? 0
    }
}

struct OutboxMessage: Codable, Identifiable, Equatable {
    enum Status: String, Codable, Equatable {
        case sending
        case failed
    }

    let id: UUID
    let chatId: String
    let projectId: String
    let text: String
    let attachments: [PersistedAttachmentRef]
    let createdAt: Date
    var status: Status
    var lastError: String?
    let forceSend: Bool
    /// Set when the last attempt may have arrived there without an answer. A retry stays with it.
    var unconfirmedRuntime: BridgeRuntime?
    /// Replaces `id` as the key once the person chose to send the message to the cloud as well.
    var sendKey: String?

    var pin: OutboxPin {
        get { OutboxPin(key: sendKey ?? id.uuidString, runtime: unconfirmedRuntime) }
        set {
            sendKey = newValue.key == id.uuidString ? nil : newValue.key
            unconfirmedRuntime = newValue.runtime
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, chatId, projectId, text, attachments, createdAt, status, lastError, forceSend, unconfirmedRuntime, sendKey
    }

    init(
        id: UUID,
        chatId: String,
        projectId: String,
        text: String,
        attachments: [PersistedAttachmentRef],
        createdAt: Date,
        status: Status,
        lastError: String?,
        forceSend: Bool = false
    ) {
        self.id = id
        self.chatId = chatId
        self.projectId = projectId
        self.text = text
        self.attachments = attachments
        self.createdAt = createdAt
        self.status = status
        self.lastError = lastError
        self.forceSend = forceSend
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.chatId = try c.decode(String.self, forKey: .chatId)
        self.projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.attachments = try c.decodeIfPresent([PersistedAttachmentRef].self, forKey: .attachments) ?? []
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .failed
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        self.forceSend = try c.decodeIfPresent(Bool.self, forKey: .forceSend) ?? false
        self.unconfirmedRuntime = try c.decodeIfPresent(BridgeRuntime.self, forKey: .unconfirmedRuntime)
        self.sendKey = try c.decodeIfPresent(String.self, forKey: .sendKey)
    }
}

struct SavedChatDraft: Codable, Equatable {
    let chatId: String
    var projectId: String?
    var text: String
    var slashCommandName: String?
    var attachments: [PersistedAttachmentRef]
    var selectedListItems: [AGYSelectableListItem]
    var selectingMessageIds: [String]
    var selectedOptionsByQuestion: [Int: [Int]]
    var writeInByQuestion: [Int: String]
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case chatId, projectId, text, slashCommandName, attachments
        case selectedListItems, selectingMessageIds
        case selectedOptionsByQuestion, writeInByQuestion
        case updatedAt
    }

    init(
        chatId: String,
        projectId: String? = nil,
        text: String,
        slashCommandName: String? = nil,
        attachments: [PersistedAttachmentRef] = [],
        selectedListItems: [AGYSelectableListItem] = [],
        selectingMessageIds: [String] = [],
        selectedOptionsByQuestion: [Int: [Int]] = [:],
        writeInByQuestion: [Int: String] = [:],
        updatedAt: Date = Date()
    ) {
        self.chatId = chatId
        self.projectId = projectId
        self.text = text
        self.slashCommandName = slashCommandName
        self.attachments = attachments
        self.selectedListItems = selectedListItems
        self.selectingMessageIds = selectingMessageIds
        self.selectedOptionsByQuestion = selectedOptionsByQuestion
        self.writeInByQuestion = writeInByQuestion
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.chatId = try c.decode(String.self, forKey: .chatId)
        self.projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.slashCommandName = try c.decodeIfPresent(String.self, forKey: .slashCommandName)
        self.attachments = try c.decodeIfPresent([PersistedAttachmentRef].self, forKey: .attachments) ?? []
        self.selectedListItems = try c.decodeIfPresent([AGYSelectableListItem].self, forKey: .selectedListItems) ?? []
        self.selectingMessageIds = try c.decodeIfPresent([String].self, forKey: .selectingMessageIds) ?? []
        self.selectedOptionsByQuestion = (try? c.decodeIfPresent([Int: [Int]].self, forKey: .selectedOptionsByQuestion)) ?? [:]
        self.writeInByQuestion = (try? c.decodeIfPresent([Int: String].self, forKey: .writeInByQuestion)) ?? [:]
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    var hasAnySavedContent: Bool {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let cmd = slashCommandName, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if !attachments.isEmpty { return true }
        if !selectedListItems.isEmpty { return true }
        if selectedOptionsByQuestion.values.contains(where: { !$0.isEmpty }) { return true }
        if writeInByQuestion.values.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return true }
        return false
    }
}

struct CachedChatStream: Codable, Equatable {
    var messages: [WatchMessage]
    var liveThinking: String?
    var liveTools: [String]?
    var queuedMessages: [QueuedMessage]?
    var pendingQuestions: [PendingQuestion]?
    var agentError: AgentErrorInfo?
    var etag: String?
    var savedAt: Date?

    enum CodingKeys: String, CodingKey {
        case messages, liveThinking, liveTools, queuedMessages, pendingQuestions, agentError, etag, savedAt
    }

    init(
        messages: [WatchMessage],
        liveThinking: String? = nil,
        liveTools: [String]? = nil,
        queuedMessages: [QueuedMessage]? = nil,
        pendingQuestions: [PendingQuestion]? = nil,
        agentError: AgentErrorInfo? = nil,
        etag: String? = nil,
        savedAt: Date? = Date()
    ) {
        self.messages = messages
        self.liveThinking = liveThinking
        self.liveTools = liveTools
        self.queuedMessages = queuedMessages
        self.pendingQuestions = pendingQuestions
        self.agentError = agentError
        self.etag = etag
        self.savedAt = savedAt
    }

    init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self),
           let msgs = try? c.decodeIfPresent([WatchMessage].self, forKey: .messages) {
            self.messages = msgs
            self.liveThinking = try? c.decodeIfPresent(String.self, forKey: .liveThinking)
            self.liveTools = try? c.decodeIfPresent([String].self, forKey: .liveTools)
            self.queuedMessages = try? c.decodeIfPresent([QueuedMessage].self, forKey: .queuedMessages)
            self.pendingQuestions = try? c.decodeIfPresent([PendingQuestion].self, forKey: .pendingQuestions)
            self.agentError = try? c.decodeIfPresent(AgentErrorInfo.self, forKey: .agentError)
            self.etag = try? c.decodeIfPresent(String.self, forKey: .etag)
            self.savedAt = try? c.decodeIfPresent(Date.self, forKey: .savedAt)
            return
        }
        // Backward compatibility with v1 flat `[WatchMessage]` cache files
        let single = try decoder.singleValueContainer()
        self.messages = try single.decode([WatchMessage].self)
        self.liveThinking = nil
        self.liveTools = nil
        self.queuedMessages = nil
        self.pendingQuestions = nil
        self.agentError = nil
        self.etag = nil
        self.savedAt = nil
    }
}

// MARK: - Full-Text Chat Search (`GET /api/search`)

/// One hit from the Mac bridge full-text search over every chat ever recorded
/// (live SQLite plus the Mac vault archive).
///
/// Only `chatId` really matters: every other field is decoded with
/// `decodeIfPresent` so a trimmed payload, an older bridge build, or a vault row
/// missing a project name degrades a single row instead of dropping the whole
/// response.
struct ChatSearchHit: Identifiable, Equatable, Hashable, Decodable {
    let chatId: String
    let rawEngine: String?
    let rawTitle: String?
    let projectId: String
    let rawProjectName: String?
    let updatedAt: String
    let rawSource: String?
    let rawMatchedIn: String?
    let rawSnippet: String?
    let score: Double
    /// `false` means the chat survives only in the Mac vault archive and cannot be opened live.
    let openable: Bool

    var id: String { chatId }

    enum CodingKeys: String, CodingKey {
        case chatId, engine, title, projectId, projectName
        case updatedAt, source, matchedIn, snippet, score, openable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try c.decodeIfPresent(String.self, forKey: .chatId) ?? ""
        self.chatId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawEngine = try c.decodeIfPresent(String.self, forKey: .engine)
        self.rawTitle = try c.decodeIfPresent(String.self, forKey: .title)
        self.projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        self.rawProjectName = try c.decodeIfPresent(String.self, forKey: .projectName)
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.rawSource = try c.decodeIfPresent(String.self, forKey: .source)
        self.rawMatchedIn = try c.decodeIfPresent(String.self, forKey: .matchedIn)
        self.rawSnippet = try c.decodeIfPresent(String.self, forKey: .snippet)
        self.score = (try? c.decodeIfPresent(Double.self, forKey: .score)).flatMap { $0 } ?? 0
        self.openable = try c.decodeIfPresent(Bool.self, forKey: .openable) ?? true
    }

    var resolvedEngine: AgentEngine {
        AgentEngine.from(rawEngine, chatId: chatId)
    }

    var displayTitle: String {
        let cleaned = (rawTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled chat" : cleaned
    }

    var displayProjectName: String {
        let cleaned = (rawProjectName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Global" : cleaned
    }

    /// Vault-only rows cannot be opened live, no matter what `source` says.
    var isVaultOnly: Bool { !openable }

    /// Collapsed to a single line so the row never grows taller than one snippet line.
    var displaySnippet: String {
        let raw = rawSnippet ?? ""
        guard !raw.isEmpty else { return "" }
        let flattened = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let collapsed = flattened
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        if collapsed.count > 220 {
            return String(collapsed.prefix(220)) + "..."
        }
        return collapsed
    }

    /// Section-scoped row identity. `LazyVStack` recycles cells across sections,
    /// so an "All history" row must never share an identity with a chat row above it.
    var searchRowIdentity: String {
        "allhistory:\(chatId):\(openable ? 1 : 0):\(updatedAt)"
    }

    /// Short "where did this match" hint ("Message", "Title", ...), empty when unknown.
    var matchedInLabel: String {
        switch (rawMatchedIn ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "message":  return "Message"
        case "title":    return "Title"
        case "summary":  return "Summary"
        case "project":  return "Project"
        default:         return ""
        }
    }
}

/// Envelope of `GET /api/search`. Every field has a safe default so a partial
/// payload still renders.
struct ChatSearchResponse: Decodable {
    let ok: Bool
    let query: String
    let tookMs: Int
    let truncated: Bool
    let results: [ChatSearchHit]

    enum CodingKeys: String, CodingKey {
        case ok, query, tookMs, truncated, results
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.query = try c.decodeIfPresent(String.self, forKey: .query) ?? ""
        self.truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        if let intMs = (try? c.decodeIfPresent(Int.self, forKey: .tookMs)).flatMap({ $0 }) {
            self.tookMs = intMs
        } else if let doubleMs = (try? c.decodeIfPresent(Double.self, forKey: .tookMs)).flatMap({ $0 }) {
            self.tookMs = Int(doubleMs)
        } else {
            self.tookMs = 0
        }
        if let decodedResults = try? c.decodeIfPresent([ChatSearchHit].self, forKey: .results) {
            self.results = decodedResults ?? []
        } else {
            self.results = []
        }
    }
}

@MainActor
final class iOSBridgeClient: NSObject, ObservableObject {
    static let shared = iOSBridgeClient()

    private static let defaultHostKey = "bridgeHostAddress"
    private static let tailscaleAddressKey = "bridgeTailscaleAddressV1"
    private static let remoteURLKey = "bridgeRemoteURL"
    private static let authTokenKey = "bridgeAuthToken"
    private static let rendezvousGistIdKey = "bridgeRendezvousGistIdV1"
    private static let cloudFallbackURLKey = "bridgeCloudFallbackURLV1"
    private static let cloudAuthTokenKey = "bridgeCloudAuthTokenV1"
    private static let cloudFallbackModeKey = "bridgeCloudFallbackModeV1"
    private static let hostNameKey = "bridgeHostNameV1"
    private static let lastWorkingTransportKey = "bridgeLastWorkingTransportV1"
    private static let analyticsRangeDaysKey = "analyticsRangeDaysV1"
    private static let didAskForNotificationsKey = "didAskForNotificationsV1"
    private static let notifyCompleteKey = "notifyOnComplete"
    private static let notifyWaitingKey = "notifyOnWaiting"
    private static let savedPhasesKey = "savedChatPhasesV1"
    private static let selectedLaunchEngineKey = "selectedLaunchEngineV1"
    private static let didMigrateCacheV2Key = "didMigrateCacheToAppSupportV2"
    static let bgRefreshTaskId = "com.solotounicorn.AntigravityRemote.refresh"
    nonisolated static let notificationStackThreadId = "antigravity-agents"
    private static let fallbackDefaultHost = ""

    @Published var hostAddress: String {
        didSet {
            UserDefaults.standard.set(hostAddress, forKey: Self.defaultHostKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var tailscaleAddress: String {
        didSet {
            UserDefaults.standard.set(tailscaleAddress, forKey: Self.tailscaleAddressKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var remoteURL: String {
        didSet {
            UserDefaults.standard.set(remoteURL, forKey: Self.remoteURLKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var authToken: String {
        didSet {
            UserDefaults.standard.set(authToken, forKey: Self.authTokenKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var rendezvousGistId: String {
        didSet {
            UserDefaults.standard.set(rendezvousGistId, forKey: Self.rendezvousGistIdKey)
            syncCredentialsToSharedStore()
        }
    }

    @Published var cloudFallbackURL: String {
        didSet {
            UserDefaults.standard.set(cloudFallbackURL, forKey: Self.cloudFallbackURLKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var cloudAuthToken: String {
        didSet {
            UserDefaults.standard.set(cloudAuthToken, forKey: Self.cloudAuthTokenKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var cloudFallbackMode: CloudFallbackMode {
        didSet {
            UserDefaults.standard.set(cloudFallbackMode.rawValue, forKey: Self.cloudFallbackModeKey)
            syncSettingsToWatch()
            syncCredentialsToSharedStore()
        }
    }

    @Published var serverUnavailableMacTools: [String] = []
    @Published var isCheckingMacWake = false
    @Published var isAutoDiscovering = false

    /// `true` when this install has never been pointed at a Mac: no LAN host, no HTTPS tunnel, no
    /// Tailscale address, no cloud runtime and no token. Reading it must never cause a write, because
    /// every credential setter persists to UserDefaults, to the shared Keychain group, to the Watch
    /// and to the widgets.
    var isUnpaired: Bool {
        let stored = [hostAddress, tailscaleAddress, remoteURL, cloudFallbackURL, authToken]
        return stored.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Observable mirror of `isUnpaired`. The credential properties publish in `willSet`, so a view
    /// that recomputed `isUnpaired` from their publishers would read the value they are replacing.
    /// This one is refreshed in `syncCredentialsToSharedStore()`, which every setter calls in `didSet`.
    @Published private(set) var isUnpairedPublished = true

    /// Rendezvous auto-discovery derives the endpoint from the pairing token, so with no token there
    /// is nothing to look up and the attempt would finish instantly without changing anything.
    var canAutoAttach: Bool {
        authToken.trimmingCharacters(in: .whitespacesAndNewlines).count >= 16
    }

    @Published var activeTransport: BridgeTransport = .offline
    @Published var isConnected = false
    @Published var hostName = "Mac" {
        didSet {
            if !hostName.isEmpty {
                UserDefaults.standard.set(hostName, forKey: Self.hostNameKey)
            }
        }
    }
    @Published var activeChats: [WatchChatItem] = []
    @Published var recentChats: [WatchChatItem] = []
    @Published var todayChats: [WatchChatItem] = []
    @Published var pinnedChats: [WatchChatItem] = []
    @Published var labeledChats: [WatchChatItem] = []
    @Published var recentChatsTotal = 0
    @Published var antigravityRecentChatsTotal: Int? = nil
    @Published var claudeRecentChatsTotal: Int? = nil
    /// Antigravity Desktop clients on the Mac, one per signed-in account (status only).
    @Published var desktopClients: [DesktopClientInfo] = []
    @Published var hasMoreRecentChats = false
    @Published var isLoadingMoreRecentChats = false
    @Published var lastRecentLoadFailed = false
    @Published var recentPaginationRetryTick = 0
    @Published var engineRecentChats: [WatchChatItem] = []
    @Published var engineRecentTotal = 0
    @Published var hasMoreEngineRecentChats = false
    @Published var isLoadingEngineRecentChats = false
    @Published var searchedRecentChats: [WatchChatItem] = []
    @Published var searchedRecentTotal = 0
    @Published var hasMoreSearchedRecentChats = false
    @Published var isLoadingSearchedRecentChats = false
    /// Full-text `GET /api/search` results ("All history" section on iPhone).
    @Published var chatSearchResults: [ChatSearchHit] = []
    /// Query currently being searched (set the moment the debounce is scheduled).
    @Published var chatSearchQuery: String = ""
    /// Query the newest landed response belongs to, so "no results" is never shown before the first answer.
    @Published var chatSearchCompletedQuery: String = ""
    @Published var isSearchingAllHistory = false
    @Published var chatSearchError: String?
    @Published var chatSearchTookMs = 0
    @Published var chatSearchTruncated = false
    /// `true` when the bridge answered `404` / `501`, meaning this Mac build has no search route yet.
    @Published var chatSearchUnavailable = false
    @Published var archivedChats: [WatchChatItem] = []
    @Published var archivedChatsTotal = 0
    @Published var hasMoreArchivedChats = false
    @Published var isLoadingArchivedChats = false
    @Published var projects: [WatchProjectGroup] = []
    @Published var activeCount = 0
    @Published var waitingCount = 0
    @Published var completedCount = 0
    @Published var lastError: String?
    @Published var discoveredMacs: [DiscoveredMac] = []
    @Published var availableModels: [WatchModelOption] = []
    @Published var currentModel: String = ""
    @Published var selectedLaunchEngine: AgentEngine = .antigravity {
        didSet {
            UserDefaults.standard.set(selectedLaunchEngine.rawValue, forKey: Self.selectedLaunchEngineKey)
        }
    }
    @Published var claudeAvailable: Bool = true
    @Published var claudeCurrentModel: String = ""
    @Published var claudeAvailableModels: [WatchModelOption] = []
    @Published private(set) var chatModels: ChatModelMemory = {
        guard let data = UserDefaults.standard.data(forKey: ChatModelMemory.storageKey) else { return ChatModelMemory() }
        return (try? JSONDecoder().decode(ChatModelMemory.self, from: data)) ?? ChatModelMemory()
    }()
    @Published var claudePermissionMode: String = "auto"
    @Published var claudeSlashCommands: [WatchSlashCommand] = WatchSlashCommand.defaultClaudeBuiltIns
    @Published var isSwitchingModel = false
    @Published var accountStatus: AccountStatusResponse?
    @Published var isLoadingAccount = false
    @Published var accountError: String?
    @Published var slashCommands: [WatchSlashCommand] = WatchSlashCommand.defaultBuiltIns
    @Published var pairingNotice: String?
    @Published var notificationsAuthorized = false
    /// `true` once iOS has recorded a refusal. Asking again returns `false` without showing a prompt,
    /// so the only way forward from here is the Settings app.
    @Published var notificationsDenied = false
    /// Why Bonjour is not listing anything, when the browser itself could not start. Local Network
    /// access is the usual reason, and without this the failure is completely invisible.
    @Published var discoveryIssue: String?
    @Published var notifyOnComplete: Bool {
        didSet { UserDefaults.standard.set(notifyOnComplete, forKey: Self.notifyCompleteKey) }
    }
    @Published var notifyOnWaiting: Bool {
        didSet { UserDefaults.standard.set(notifyOnWaiting, forKey: Self.notifyWaitingKey) }
    }
    @Published var pendingDeepLinkChatId: String?
    @Published var deepLinkNavigationRevision: Int = 0
    @Published private(set) var sceneActivationTick: Int = 0
    @Published private(set) var deepLinkedChatsById: [String: WatchChatItem] = [:]
    private var serverFetchedChatsById: [String: WatchChatItem] = [:]
    private var pendingDeepLinkRequestedAt: Date = .distantPast
    private var recentHandledNotificationKeys: [String: Date] = [:]
    private var hasInitializedPhoneOpenSeq = false
    private var lastObservedPhoneOpenSeq: Int64 = 0
    private var lastWatchOpenChatId: String = ""
    private var lastWatchOpenChatAt: Date = .distantPast
    @Published var pendingSharedPrompt: String?
    @Published var pendingNewChatProjectId: String = "outside-of-project"
    @Published var pendingOpenNewChat: Bool = false
    @Published var pendingOpenLivePreviews: Bool = false
    @Published var showInstantNewChat: Bool = false
    @Published var quickNewChatFocusTrigger: Int = 0
    @Published var didRestoreDrafts: Bool = false
    @Published var pendingGoHome: Bool = false
    @Published var isSSEConnected = false
    @Published private(set) var mediaReloadToken: Int = 0
    @Published var outboxMessages: [OutboxMessage] = []
    @Published var chatDrafts: [String: SavedChatDraft] = [:]
    @Published var activeDevPreviewURL: URL? = nil
    @Published var activeDevPreviewSession: DevPreviewSession? = nil
    @Published var devPreviewStatus: String? = nil
    @Published var devPreviewError: String? = nil
    @Published var localPorts: [LocalPortItem] = []
    @Published var localPortsCount: Int = 0
    @Published var activeDevTunnelsCount: Int = 0
    @Published var isLoadingLocalPorts = false
    @Published var analytics: AnalyticsResponse? = nil
    @Published var analyticsRangeDays: Int = 7 {
        didSet {
            UserDefaults.standard.set(analyticsRangeDays, forKey: Self.analyticsRangeDaysKey)
        }
    }
    @Published var isLoadingAnalytics = false
    @Published var analyticsError: String? = nil
    @Published var analyticsLastFetchedAt: Date? = nil
    @Published var analyticsShowingCachedFallback = false
    var currentlyViewedChatId: String?

    private var lastWidgetReloadAt: Date = .distantPast
    private var lastReloadedWidgetCountsSig: String = ""
    private var lastPushedWatchSnapshotSig: String = ""
    private var lastPushedWatchComplicationTriplet: String = ""
    private var lastWatchComplicationPushAt: Date = .distantPast
    private var lastSuccessfulStatusSyncAt: Date = .distantPast
    private var suppressWatchEchoForSignature: String = ""

    private var pollTask: Task<Void, Never>?
    private var sseTask: Task<Void, Never>?
    private var ntfyRendezvousStreamTask: Task<Void, Never>?
    private var inFlightRefreshTask: Task<Void, Never>?
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private var isWiFiAvailable: Bool = true
    private var lastWorkingTransport: BridgeTransport? {
        didSet {
            if let t = lastWorkingTransport, t != .offline {
                UserDefaults.standard.set(t.rawValue, forKey: Self.lastWorkingTransportKey)
            }
        }
    }
    private var lastNetworkPathSignature: String = ""
    private var connectionGeneration: Int = 0
    private var previousPhases: [String: String] = [:]
    private var locallySeenCompletedAt: [String: Date] = [:]
    private var locallySeenCompletedModAt: [String: String] = [:]
    private var locallyStoppedChatIds: [String: Date] = [:]
    private var pendingReadSyncChatIds: Set<String> = []
    private var inFlightReadSyncChatIds: Set<String> = []
    private var snapshotOrder = ServerSnapshotOrder()
    private var locallyArchivedAt: [String: Date] = [:]
    private var locallyRestoredChats: [String: (chat: WatchChatItem, at: Date)] = [:]
    private var locallyPinnedOverrides: [String: (pinned: Bool, at: Date)] = [:]
    private var locallyColoredOverrides: [String: (color: String?, at: Date)] = [:]
    private var pendingColorSyncByChatId: [String: String] = [:]
    private var inFlightColorSyncChatIds: Set<String> = []
    private var persistedColorTagsBackup: [String: String] = [:]
    private var serverChatColors: [String: String] = [:]
    private var hasReceivedServerChatColors = false
    private var hasSyncedColorTagsThisSession = false
    private var locallyDoneOverrides: [String: (done: Bool, at: Date)] = [:]
    private var pendingDoneSyncByChatId: [String: Bool] = [:]
    private var inFlightDoneSyncChatIds: Set<String> = []
    private var persistedDoneBackup: [String: Bool] = [:]
    private var serverChatDone: [String: Bool] = [:]
    private var hasReceivedServerChatDone = false
    private var hasSyncedDoneThisSession = false
    private var hasCompletedFirstPoll = false
    private var recentChatsNextOffset: Int = 0
    private var recentChatsReachedEnd: Bool = false
    private var hasReceivedLiveStatusThisSession: Bool = false
    private var hasRestoredUnverifiedBootRecentTail: Bool = false
    private var inFlightLoadMoreRecentTask: Task<Bool, Never>?
    private var searchedRecentQuery: String = ""
    private var searchedRecentEngine: AgentEngine? = nil
    private var searchedRecentNextOffset: Int = 0
    private var searchedRecentGeneration: Int = 0
    private var chatSearchGeneration: Int = 0
    private var chatSearchDebounceTask: Task<Void, Never>?
    private var engineRecentFilter: AgentEngine? = nil
    private var engineRecentNextOffset: Int = 0
    private var engineRecentGeneration: Int = 0
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var bgGracePollTask: Task<Void, Never>?
    private var deferredBecomeActiveWorkItem: DispatchWorkItem?
    private var didInstallNotificationDelegate = false

    // Performance caches (O(1) lookups, ETag tracking, RAM stream cache, debounced disk writes)
    private var chatByIdCache: [String: WatchChatItem] = [:]
    private var failedOutboxCountCache: [String: Int] = [:]
    private var chatStreamsMemoryCache: [String: CachedChatStream] = [:]
    private var chatMessagesLRUOrder: [String] = []
    private var chatETags: [String: String] = [:]
    private var endpointETags: [String: String] = [:]
    private var inMemoryAttachmentData: [String: Data] = [:]
    private var statusDiskPersistTask: Task<Void, Never>?
    private var extendedCachePersistTask: Task<Void, Never>?
    private var syncStatePersistTask: Task<Void, Never>?
    private var draftDiskPersistTask: Task<Void, Never>?
    private var slashCommandsFetchedAt: [String: Date] = [:]
    private var prefetchedChatIds: Set<String> = []
    private var hasRefreshedModelsThisSession = false
    private var hasRefreshedAccountThisSession = false
    private var didRunStorageMaintenanceThisSession = false
    private var activeRuntimeIsCloud = false
    private var lastMacInternetProbeWhileOnCloudAt: Date = .distantPast
    private var forceMacProbeOnNextRefresh = false
    private var recentEndpointFailures: [String: Date] = [:]
    private var statusETagByBase: [String: String] = [:]
    private var consecutiveRefreshFailures: Int = 0
    private let sendMemory = SendActionMemory()
    /// Holds the Watch and widget sync back until a whole pairing change is in place, so they never
    /// see a new host together with the previous token.
    private var isApplyingPairing = false
    private let pairingConfirmation = PairingConfirmationPresenter()

    private let lanSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.2
        cfg.timeoutIntervalForResource = 4.2
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.httpShouldUsePipelining = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private let macProbeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.8
        cfg.timeoutIntervalForResource = 5.5
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 18.0
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.httpShouldUsePipelining = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private let uploadSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 45.0
        cfg.timeoutIntervalForResource = 120.0
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private let sseSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 40.0
        cfg.timeoutIntervalForResource = 0
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private nonisolated static func decodeInBackground<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(type, from: data)
        }.value
    }

    private func rebuildChatLookupCache() {
        var map: [String: WatchChatItem] = [:]
        map.reserveCapacity(deepLinkedChatsById.count + activeChats.count + recentChats.count + engineRecentChats.count + searchedRecentChats.count + pinnedChats.count + archivedChats.count + 32)
        for (cid, item) in deepLinkedChatsById {
            map[cid] = item
        }
        for item in archivedChats {
            map[item.id] = item
        }
        for item in engineRecentChats {
            map[item.id] = item
        }
        for item in searchedRecentChats {
            map[item.id] = item
        }
        for group in projects {
            for item in group.chats {
                map[item.id] = item
            }
        }
        for item in pinnedChats {
            map[item.id] = item
        }
        for item in labeledChats {
            map[item.id] = item
        }
        for item in todayChats {
            map[item.id] = item
        }
        for item in recentChats {
            map[item.id] = item
        }
        for (cid, item) in serverFetchedChatsById {
            map[cid] = item
        }
        for item in activeChats {
            map[item.id] = item
        }
        chatByIdCache = map
    }

    private func rebuildFailedOutboxCache() {
        var counts: [String: Int] = [:]
        for msg in outboxMessages where msg.status == .failed {
            counts[msg.chatId, default: 0] += 1
        }
        failedOutboxCountCache = counts
    }

    func chat(byId id: String) -> WatchChatItem? {
        guard var item = chatByIdCache[id] else { return nil }
        let targetColor = effectiveColorTag(
            for: id,
            fallback: item.colorTag,
            serverColors: hasReceivedServerChatColors ? serverChatColors : nil
        )
        if item.resolvedColorTag?.rawValue != targetColor {
            item = item.withColorTag(targetColor)
        }
        let targetDone = effectiveIsDone(
            for: id,
            fallback: item.isDone,
            serverDone: hasReceivedServerChatDone ? serverChatDone : nil
        )
        if item.done != targetDone {
            item = item.withDone(targetDone)
        }
        return item
    }

    func isChatDone(_ chatId: String) -> Bool {
        let fallback = chatByIdCache[chatId]?.isDone
        return effectiveIsDone(
            for: chatId,
            fallback: fallback,
            serverDone: hasReceivedServerChatDone ? serverChatDone : nil
        )
    }

    private func effectiveIsDone(
        for chatId: String,
        fallback: Bool?,
        serverDone: [String: Bool]?
    ) -> Bool {
        if let queuedDone = pendingDoneSyncByChatId[chatId] {
            return queuedDone
        }
        if let dov = locallyDoneOverrides[chatId] {
            return dov.done
        }
        if let serverDone {
            return serverDone[chatId] == true
        }
        if !hasReceivedServerChatDone && persistedDoneBackup[chatId] == true {
            return true
        }
        return fallback == true
    }

    private static func cleanDoneMap(_ rawMap: [String: Bool]?) -> [String: Bool]? {
        guard let rawMap else { return nil }
        var cleaned: [String: Bool] = [:]
        for (cid, flag) in rawMap where !cid.isEmpty && flag {
            cleaned[cid] = true
        }
        return cleaned
    }

    private func updateServerDoneState(from cleanedServer: [String: Bool]?) {
        guard let cleanedServer else { return }
        let isInitialEmptyLoss = cleanedServer.isEmpty
            && !self.hasReceivedServerChatDone
            && !self.hasSyncedDoneThisSession
            && !self.persistedDoneBackup.isEmpty
        if isInitialEmptyLoss {
            return
        }
        self.hasReceivedServerChatDone = true
        self.serverChatDone = cleanedServer

        var mergedBackup = cleanedServer
        for (cid, pendingVal) in self.pendingDoneSyncByChatId {
            if pendingVal {
                mergedBackup[cid] = true
            } else {
                mergedBackup.removeValue(forKey: cid)
            }
        }
        if self.persistedDoneBackup != mergedBackup {
            self.persistedDoneBackup = mergedBackup
            self.scheduleSyncStatePersist()
        }
    }

    private func effectiveColorTag(
        for chatId: String,
        fallback: String?,
        serverColors: [String: String]?
    ) -> String? {
        if let queuedRaw = pendingColorSyncByChatId[chatId] {
            return ChatColorTag.from(queuedRaw)?.rawValue
        }
        if let cov = locallyColoredOverrides[chatId] {
            return cov.color
        }
        if let serverColors {
            return ChatColorTag.from(serverColors[chatId])?.rawValue
        }
        return ChatColorTag.from(fallback)?.rawValue
    }

    private static func cleanColorMap(_ rawMap: [String: String]?) -> [String: String]? {
        guard let rawMap else { return nil }
        var cleaned: [String: String] = [:]
        cleaned.reserveCapacity(rawMap.count)
        for (cid, raw) in rawMap where !cid.isEmpty {
            if let valid = ChatColorTag.from(raw)?.rawValue {
                cleaned[cid] = valid
            }
        }
        return cleaned
    }

    private func updateServerColorState(from cleanedServer: [String: String]?) {
        guard let cleanedServer else { return }
        let isInitialEmptyLoss = cleanedServer.isEmpty
            && !self.hasReceivedServerChatColors
            && !self.hasSyncedColorTagsThisSession
            && !self.persistedColorTagsBackup.isEmpty
        if isInitialEmptyLoss {
            return
        }
        self.hasReceivedServerChatColors = true
        self.serverChatColors = cleanedServer

        var mergedBackup = cleanedServer
        for (cid, pendingVal) in self.pendingColorSyncByChatId {
            if let valid = ChatColorTag.from(pendingVal)?.rawValue {
                mergedBackup[cid] = valid
            } else {
                mergedBackup.removeValue(forKey: cid)
            }
        }
        if self.persistedColorTagsBackup != mergedBackup {
            self.persistedColorTagsBackup = mergedBackup
            self.scheduleSyncStatePersist()
        }
    }

    private override init() {
        let defaults = UserDefaults.standard
        let keychainCreds = SharedBridgeStore.loadCredentials()

        var savedHost = defaults.string(forKey: Self.defaultHostKey) ?? ""
        if savedHost.isEmpty || (savedHost == Self.fallbackDefaultHost && !keychainCreds.hostAddress.isEmpty) {
            if !keychainCreds.hostAddress.isEmpty {
                savedHost = keychainCreds.hostAddress
            }
        }
        let isValidURL = savedHost.hasPrefix("http://") || savedHost.hasPrefix("https://")
        let colonCount = savedHost.filter { $0 == ":" }.count
        if savedHost.isEmpty || (!isValidURL && (colonCount > 1 || savedHost.contains("%"))) {
            self.hostAddress = Self.fallbackDefaultHost
            defaults.set(Self.fallbackDefaultHost, forKey: Self.defaultHostKey)
        } else {
            self.hostAddress = savedHost
            defaults.set(savedHost, forKey: Self.defaultHostKey)
        }

        let udTailscale = (defaults.string(forKey: Self.tailscaleAddressKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTailscale = udTailscale.isEmpty ? keychainCreds.tailscaleAddress : udTailscale
        self.tailscaleAddress = resolvedTailscale
        if udTailscale.isEmpty && !resolvedTailscale.isEmpty {
            defaults.set(resolvedTailscale, forKey: Self.tailscaleAddressKey)
        }

        let udRemote = defaults.string(forKey: Self.remoteURLKey) ?? ""
        let resolvedRemote = udRemote.isEmpty ? keychainCreds.remoteURL : udRemote
        self.remoteURL = resolvedRemote
        if udRemote.isEmpty && !resolvedRemote.isEmpty {
            defaults.set(resolvedRemote, forKey: Self.remoteURLKey)
        }

        let udToken = (defaults.string(forKey: Self.authTokenKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kcToken = keychainCreds.authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = !udToken.isEmpty
            ? udToken
            : (!kcToken.isEmpty ? kcToken : SharedBridgeStore.defaultBootstrapAuthToken)
        self.authToken = resolvedToken
        if udToken != resolvedToken {
            defaults.set(resolvedToken, forKey: Self.authTokenKey)
        }

        let udGist = (defaults.string(forKey: Self.rendezvousGistIdKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kcGist = keychainCreds.rendezvousGistId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedGist = !udGist.isEmpty
            ? udGist
            : (!kcGist.isEmpty ? kcGist : SharedBridgeStore.defaultRendezvousGistId)
        self.rendezvousGistId = resolvedGist
        if udGist != resolvedGist {
            defaults.set(resolvedGist, forKey: Self.rendezvousGistIdKey)
        }

        let udCloudURL = (defaults.string(forKey: Self.cloudFallbackURLKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kcCloudURL = keychainCreds.cloudFallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCloudURL = !udCloudURL.isEmpty
            ? udCloudURL
            : (!kcCloudURL.isEmpty ? kcCloudURL : SharedBridgeStore.defaultCloudFallbackURL)
        self.cloudFallbackURL = resolvedCloudURL
        if udCloudURL != resolvedCloudURL {
            defaults.set(resolvedCloudURL, forKey: Self.cloudFallbackURLKey)
        }

        let udCloudToken = (defaults.string(forKey: Self.cloudAuthTokenKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kcCloudToken = keychainCreds.cloudAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCloudToken = !udCloudToken.isEmpty ? udCloudToken : kcCloudToken
        self.cloudAuthToken = resolvedCloudToken
        if udCloudToken != resolvedCloudToken {
            defaults.set(resolvedCloudToken, forKey: Self.cloudAuthTokenKey)
        }

        if let rawMode = defaults.string(forKey: Self.cloudFallbackModeKey),
           let parsedMode = CloudFallbackMode(rawValue: rawMode) {
            self.cloudFallbackMode = parsedMode
        } else {
            self.cloudFallbackMode = keychainCreds.cloudFallbackMode
            defaults.set(keychainCreds.cloudFallbackMode.rawValue, forKey: Self.cloudFallbackModeKey)
        }

        let udHostName = defaults.string(forKey: Self.hostNameKey) ?? ""
        let resolvedHostName = !udHostName.isEmpty
            ? udHostName
            : (!keychainCreds.hostName.isEmpty ? keychainCreds.hostName : "Mac")
        self.hostName = resolvedHostName

        let savedRange = defaults.integer(forKey: Self.analyticsRangeDaysKey)
        if [7, 14, 30, 90].contains(savedRange) {
            self.analyticsRangeDays = savedRange
        }

        if let rawTransport = defaults.string(forKey: Self.lastWorkingTransportKey),
           let parsedTransport = BridgeTransport(rawValue: rawTransport),
           parsedTransport != .offline {
            self.lastWorkingTransport = parsedTransport
        } else if keychainCreds.preferInternet && !resolvedRemote.isEmpty {
            self.lastWorkingTransport = .internet
        }

        if defaults.object(forKey: Self.notifyCompleteKey) == nil {
            defaults.set(true, forKey: Self.notifyCompleteKey)
        }
        if defaults.object(forKey: Self.notifyWaitingKey) == nil {
            defaults.set(true, forKey: Self.notifyWaitingKey)
        }
        self.notifyOnComplete = defaults.bool(forKey: Self.notifyCompleteKey)
        self.notifyOnWaiting = defaults.bool(forKey: Self.notifyWaitingKey)
        if let rawEngine = defaults.string(forKey: Self.selectedLaunchEngineKey) {
            self.selectedLaunchEngine = AgentEngine.from(rawEngine)
        }
        if let savedPhases = defaults.dictionary(forKey: Self.savedPhasesKey) as? [String: String],
           !savedPhases.isEmpty {
            self.previousPhases = savedPhases
            self.hasCompletedFirstPoll = true
        }

        super.init()
        installNotificationCenterDelegate()
        syncCredentialsToSharedStore()
        restoreBootSnapshotSync()
        startNetworkPathMonitor()
        restoreExtendedAndMigrateCacheAsync()
        restoreOutboxAndDraftsAsync()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.refreshNotificationAuthStatus()
            self?.requestNotificationPermissionAfterPairing()
            self?.activateWatchConnectivity()
        }
    }

    private func startNetworkPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let ifaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let sig = "\(path.status)|\(wifi)|\(ifaces)|\(path.isExpensive)"
            let isSatisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wifiChanged = (self.isWiFiAvailable != wifi)
                let pathChanged = (!self.lastNetworkPathSignature.isEmpty && self.lastNetworkPathSignature != sig)
                self.isWiFiAvailable = wifi
                self.lastNetworkPathSignature = sig

                if wifiChanged || pathChanged {
                    self.recentEndpointFailures.removeAll()
                    self.consecutiveRefreshFailures = 0
                    if !wifi && !self.remoteBaseURLString.isEmpty && self.activeTransport != .cloudFallback && self.cloudFallbackMode != .preferCloud {
                        self.activeTransport = .internet
                        self.restartSSEStream()
                        await self.refreshStatus()
                    } else if isSatisfied {
                        if wifi && self.activeTransport == .cloudFallback && self.cloudFallbackMode == .auto {
                            self.forceMacProbeOnNextRefresh = true
                        }
                        self.restartSSEStream()
                        await self.refreshStatus()
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.solotounicorn.AntigravityRemote.PathMonitor"))
        self.pathMonitor = monitor
    }

    // MARK: - URL Normalization & Auth

    private func normalizedBaseURL(from raw: String, defaultHTTPS: Bool = false) -> String {
        SharedBridgeCredentials.normalizedBaseURL(from: raw, defaultHTTPS: defaultHTTPS)
    }

    /// Checks in <0.05ms whether this iPhone currently has an active Tailscale WireGuard tunnel (`utun*` in `100.64.0.0/10`).
    /// When Tailscale VPN is OFF on the iPhone, skipping `100.x.y.z` avoids multi-second carrier CGNAT blackhole timeouts.
    nonisolated static func localDeviceHasActiveTailscaleTunnel() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard (Int32(interface.ifa_flags) & IFF_UP) != 0 else { continue }
            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("utun") || name.hasPrefix("tailscale") || name.hasPrefix("ipsec") else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let saLen = socklen_t(addr.pointee.sa_len)
            if getnameinfo(addr, saLen, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                let parts = ip.split(separator: ".").compactMap { Int($0) }
                if parts.count == 4 && parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127 {
                    return true
                }
            }
        }
        return false
    }

    var lanBaseURLString: String {
        let raw = normalizedBaseURL(from: hostAddress)
        if SharedBridgeCredentials.isTailscaleMeshEndpoint(raw) && !Self.localDeviceHasActiveTailscaleTunnel() {
            return ""
        }
        return raw
    }

    var tailscaleBaseURLString: String {
        let explicit = normalizedBaseURL(from: tailscaleAddress)
        if !explicit.isEmpty { return explicit }
        let lan = normalizedBaseURL(from: hostAddress)
        return SharedBridgeCredentials.isTailscaleMeshEndpoint(lan) ? lan : ""
    }

    var effectiveTailscaleBaseURLString: String {
        guard Self.localDeviceHasActiveTailscaleTunnel() else { return "" }
        return tailscaleBaseURLString
    }

    private func markEndpointHealthy(_ base: String) {
        guard !base.isEmpty else { return }
        recentEndpointFailures.removeValue(forKey: base)
    }

    private func markEndpointFailed(_ base: String) {
        guard !base.isEmpty else { return }
        recentEndpointFailures[base] = Date()
    }

    private func isEndpointInCooldown(_ base: String, window: TimeInterval = 25.0) -> Bool {
        guard let failedAt = recentEndpointFailures[base] else { return false }
        if Date().timeIntervalSince(failedAt) >= window {
            recentEndpointFailures.removeValue(forKey: base)
            return false
        }
        return true
    }

    /// Returns candidate Mac base URLs ordered with the currently proven endpoint first and recently-timed-out
    /// LAN/Tailscale endpoints demoted behind healthy fallbacks so back-to-back requests never stall.
    private func orderedMacCandidateBases() -> [String] {
        let cloud = cloudBaseURLString
        let primary = baseURLString
        let mesh = effectiveTailscaleBaseURLString
        let remote = remoteBaseURLString
        let lan = isWiFiAvailable ? lanBaseURLString : ""

        var rawOrder: [String] = []
        for candidate in [primary, mesh, remote, lan] where !candidate.isEmpty && candidate != cloud {
            if !rawOrder.contains(candidate) {
                rawOrder.append(candidate)
            }
        }
        let healthy = rawOrder.filter { !isEndpointInCooldown($0) }
        let cooling = rawOrder.filter { isEndpointInCooldown($0) }
        return healthy + cooling
    }

    var remoteBaseURLString: String {
        normalizedBaseURL(from: remoteURL)
    }

    var cloudBaseURLString: String {
        normalizedBaseURL(from: cloudFallbackURL, defaultHTTPS: true)
    }

    var effectiveCloudAuthToken: String {
        let overrideTok = cloudAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return overrideTok.isEmpty ? authToken.trimmingCharacters(in: .whitespacesAndNewlines) : overrideTok
    }

    var isCloudFallbackAllowed: Bool {
        cloudFallbackMode != .macOnly && !cloudBaseURLString.isEmpty
    }

    var isUsingCloudFallback: Bool {
        isConnected && (activeTransport == .cloudFallback || activeRuntimeIsCloud)
    }

    var activeUnavailableMacTools: [String] {
        guard isUsingCloudFallback else { return [] }
        let clean = serverUnavailableMacTools
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return clean.isEmpty ? MacOnlyToolsCatalog.defaultDisplayLines : clean
    }

    var activeUnavailableMacToolsSummary: String {
        let clean = serverUnavailableMacTools
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if clean.isEmpty {
            return MacOnlyToolsCatalog.compactSummary
        }
        return clean.joined(separator: ", ")
    }

    /// Currently active endpoint (routes to Cloud when Cloud Fallback or Force Cloud is active; otherwise Mac LAN / Mac Tunnel).
    var baseURLString: String {
        if cloudFallbackMode == .preferCloud, !cloudBaseURLString.isEmpty {
            return cloudBaseURLString
        }
        if activeTransport == .cloudFallback, isCloudFallbackAllowed {
            return cloudBaseURLString
        }
        if activeTransport == .offline, lastWorkingTransport == .cloudFallback,
           lanBaseURLString.isEmpty, remoteBaseURLString.isEmpty, isCloudFallbackAllowed {
            return cloudBaseURLString
        }
        let preferInternet = !isWiFiAvailable
            || activeTransport == .internet
            || (activeTransport == .offline && lastWorkingTransport == .internet)
        if preferInternet, !remoteBaseURLString.isEmpty {
            return remoteBaseURLString
        }
        if !effectiveTailscaleBaseURLString.isEmpty && !isEndpointInCooldown(effectiveTailscaleBaseURLString) {
            return effectiveTailscaleBaseURLString
        }
        if isWiFiAvailable && !lanBaseURLString.isEmpty && !isEndpointInCooldown(lanBaseURLString) {
            return lanBaseURLString
        }
        if !remoteBaseURLString.isEmpty {
            return remoteBaseURLString
        }
        if isWiFiAvailable && !lanBaseURLString.isEmpty {
            return lanBaseURLString
        }
        return isCloudFallbackAllowed ? cloudBaseURLString : ""
    }

    private func isCloudEndpointURL(_ url: URL) -> Bool {
        let cloud = cloudBaseURLString
        guard !cloud.isEmpty else { return false }
        let abs = url.absoluteString
        return abs == cloud || abs.hasPrefix("\(cloud)/") || abs.hasPrefix("\(cloud)?")
    }

    private func makeRequest(url: URL, method: String = "GET", timeout: TimeInterval? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("keep-alive", forHTTPHeaderField: "Connection")
        if let timeout {
            req.timeoutInterval = timeout
        }
        let tok = isCloudEndpointURL(url) ? effectiveCloudAuthToken : authToken
        // Plaintext Wi-Fi LAN gets an HMAC signature instead of the master token.
        BridgeRequestSignature.authorize(&req, token: tok)
        return req
    }

    private static func isGatewayOrMacSleepingStatus(_ statusCode: Int) -> Bool {
        statusCode == 502 || statusCode == 503 || statusCode == 504 || statusCode == 530
    }

    private func resetRuntimeScopedSyncCaches(newRuntimeIsCloud: Bool) {
        guard activeRuntimeIsCloud != newRuntimeIsCloud else { return }
        activeRuntimeIsCloud = newRuntimeIsCloud
        snapshotOrder.reset()
        hasInitializedPhoneOpenSeq = false
        lastObservedPhoneOpenSeq = 0
        recentChatsNextOffset = 0
        recentChatsReachedEnd = false
        hasRestoredUnverifiedBootRecentTail = false
        serverFetchedChatsById.removeAll()
        chatETags.removeAll()
        endpointETags.removeAll()
        statusETagByBase.removeAll()
        slashCommandsFetchedAt.removeAll()
        prefetchedChatIds.removeAll()
        hasRefreshedModelsThisSession = false
        hasRefreshedAccountThisSession = false
        if !newRuntimeIsCloud {
            serverUnavailableMacTools = []
        }
    }

    private func promoteToCloudFallbackAfterDirectAction() {
        resetRuntimeScopedSyncCaches(newRuntimeIsCloud: true)
        if !isConnected { isConnected = true }
        if activeTransport != .cloudFallback { activeTransport = .cloudFallback }
        lastWorkingTransport = .cloudFallback
        lastError = nil
        restartSSEStream()
        startOfflineRendezvousStreamIfNeeded()
        Task { await self.refreshStatus() }
    }

    private func runtime(of base: String) -> BridgeRuntime {
        base == cloudBaseURLString ? .cloud : .mac
    }

    /// Executes a write/launch request (`POST /api/chat/new`, `/send`, `/voice`, `/upload`, etc.) against the active
    /// primary Mac endpoint first, and if the MacBook just went to sleep or turned off (`URLError` or `502/503/504/530`),
    /// transparently fails over to the 24/7 Cloud Fallback runtime on the spot without dropping the user's prompt.
    /// A message that may have reached the Mac never goes to the Cloud as well, see `SendAction`.
    private func performActionWithCloudFailover(
        pathAndQuery: String,
        method: String = "POST",
        contentType: String? = "application/json; charset=utf-8",
        body: Data? = nil,
        timeout: TimeInterval = 15.0,
        allowCloudFallback: Bool = true,
        isUpload: Bool = false,
        action explicitAction: SendAction? = nil
    ) async -> (data: Data, http: HTTPURLResponse, usedCloud: Bool)? {
        // `nil` for requests that are safe to repeat anywhere, such as picking a model.
        let action = explicitAction ?? sendMemory.action(pathAndQuery: pathAndQuery, body: body)
        defer { if let action { sendMemory.settle(action) } }

        func hop(_ base: String, runtime: BridgeRuntime, timeout: TimeInterval, session: URLSession, connect: TimeInterval? = nil) -> SendHop? {
            guard !base.isEmpty, let url = URL(string: "\(base)\(pathAndQuery)") else { return nil }
            var req = makeRequest(url: url, method: method, timeout: timeout)
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = body
            return SendHop(request: req, runtime: runtime, session: session, connectDeadline: connect)
        }

        let cloud = cloudBaseURLString
        let mainSession = isUpload ? uploadSession : session
        let cloudHop = isCloudFallbackAllowed
            ? hop(cloud, runtime: .cloud, timeout: timeout, session: mainSession)
            : nil

        // 1. If already running on Cloud Fallback or pinned to Cloud, send straight to Cloud (0ms wait on sleeping Mac)
        if cloudFallbackMode == .preferCloud || activeTransport == .cloudFallback,
           let cloudHop, action?.mayTry(.cloud) != false {
            let report = await SendDelivery.run([cloudHop], action: action)
            if let answer = report.answer ?? action?.unconfirmedAnswer {
                return (answer.data, answer.http, true)
            }
            return nil
        }

        // 2. Mac candidates (proven active endpoint first, skipping Tailscale when iPhone VPN is off), then Cloud
        let macBases = orderedMacCandidateBases()
        let lan = lanBaseURLString
        let mesh = effectiveTailscaleBaseURLString
        let remote = remoteBaseURLString
        let canFallbackToCloud = allowCloudFallback && cloudHop != nil
        var hops: [SendHop] = []
        var hopBases: [String] = []

        for (index, macBase) in macBases.enumerated() {
            let isLAN = ((macBase == lan || macBase == mesh) && macBase != remote)
            let hasNextMac = index < macBases.count - 1
            let budget: SendBudget
            if action != nil || isUpload {
                budget = SendBudget.forSend(
                    timeout: timeout,
                    isLAN: isLAN,
                    isUpload: isUpload,
                    hasNextMacRoute: hasNextMac,
                    hasNextRoute: hasNextMac || canFallbackToCloud
                )
            } else {
                budget = SendBudget(answer: isLAN ? min(timeout, 2.5) : (canFallbackToCloud ? min(timeout, 7.5) : timeout), connect: nil)
            }
            if let next = hop(macBase, runtime: .mac, timeout: budget.answer, session: mainSession, connect: budget.connect) {
                hops.append(next)
                hopBases.append(macBase)
            }
        }
        if canFallbackToCloud, let cloudHop { hops.append(cloudHop) }

        let report = await SendDelivery.run(hops, action: action)
        for failed in report.failedHops where failed < hopBases.count {
            markEndpointFailed(hopBases[failed])
        }
        guard let index = report.answeredHop, let answer = report.answer else {
            return action?.unconfirmedAnswer.map { ($0.data, $0.http, false) }
        }
        if index < hopBases.count {
            markEndpointHealthy(hopBases[index])
            return (answer.data, answer.http, false)
        }
        // 3. MacBook is asleep or offline -> the 24/7 Cloud Fallback Runtime took it
        if (200..<300).contains(answer.http.statusCode) {
            promoteToCloudFallbackAfterDirectAction()
        }
        return (answer.data, answer.http, true)
    }

    // MARK: - QR & Deep-Link Pairing

    func openNewChatInstantly(projectId: String? = nil) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if let projectId, !projectId.isEmpty {
                self.pendingNewChatProjectId = projectId
            } else {
                self.pendingNewChatProjectId = "outside-of-project"
            }
            self.showInstantNewChat = true
            self.quickNewChatFocusTrigger &+= 1
        }
    }

    func isActivelyViewingChat(_ chatId: String) -> Bool {
        guard !chatId.isEmpty else { return false }
        return UIApplication.shared.applicationState == .active && currentlyViewedChatId == chatId
    }

    func fallbackChatStub(for chatId: String) -> WatchChatItem {
        if let existing = chat(byId: chatId) {
            return existing
        }
        let isClaude = chatId.hasPrefix("cc:")
        return WatchChatItem(
            id: chatId,
            title: "Chat",
            projectName: isClaude ? "Claude Code" : "Antigravity",
            projectId: "",
            stepCount: 0,
            activeSubagents: 0,
            currentAction: "",
            actionIcon: "bubble.left",
            phase: "idle",
            startedAt: "",
            lastModifiedAt: "",
            pendingQuestionText: nil,
            engine: isClaude ? "claude_code" : "antigravity"
        )
    }

    func routeToChat(chatId: String, hint: WatchChatItem? = nil) {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }

        if let hint {
            deepLinkedChatsById[cleanId] = hint
            rebuildChatLookupCache()
        }

        showInstantNewChat = false
        activeDevPreviewSession = nil
        activeDevPreviewURL = nil
        pendingOpenNewChat = false
        pendingGoHome = false
        pendingOpenLivePreviews = false
        pendingSharedPrompt = nil
        WalkAndTalkSessionManager.shared.isCockpitPresented = false
        pendingDeepLinkChatId = cleanId
        pendingDeepLinkRequestedAt = Date()
        deepLinkNavigationRevision &+= 1
    }

    func confirmDeepLinkChatOpened(_ chatId: String) {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, pendingDeepLinkChatId == cleanId else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        pendingDeepLinkChatId = nil
    }

    func notifySceneDidBecomeActive() {
        pairingConfirmation.showIfWaiting()
        sceneActivationTick &+= 1
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["agy-watch-open-active"])
        guard let pending = pendingDeepLinkChatId, !pending.isEmpty else { return }
        if Date().timeIntervalSince(pendingDeepLinkRequestedAt) > 180.0 {
            pendingDeepLinkChatId = nil
            return
        }
        if currentlyViewedChatId == pending && UIApplication.shared.applicationState == .active {
            // View is already mounted; let iOSContentView verify navPath and clear pendingDeepLinkChatId
            deepLinkNavigationRevision &+= 1
        } else {
            deepLinkNavigationRevision &+= 1
        }
    }

    @discardableResult
    func handlePairingURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "antigravity-remote" || scheme == "antigravity" {
            let host = url.host?.lowercased() ?? ""
            if host == "chat" || host == "open" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let pathId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let queryId = comps?.queryItems?.first(where: { $0.name == "id" || $0.name == "chatId" })?.value ?? ""
                let chatId = (!pathId.isEmpty ? pathId : queryId).trimmingCharacters(in: .whitespacesAndNewlines)
                if !chatId.isEmpty {
                    let qTitle = comps?.queryItems?.first(where: { $0.name == "title" })?.value ?? ""
                    let qProj = comps?.queryItems?.first(where: { $0.name == "project" || $0.name == "projectName" })?.value ?? ""
                    let qProjId = comps?.queryItems?.first(where: { $0.name == "projectId" })?.value ?? ""
                    let qPhase = comps?.queryItems?.first(where: { $0.name == "phase" })?.value ?? "idle"
                    let hint: WatchChatItem? = (!qTitle.isEmpty || !qProj.isEmpty || !qProjId.isEmpty)
                        ? WatchChatItem(
                            id: chatId,
                            title: qTitle.isEmpty ? "Chat" : qTitle,
                            projectName: qProj.isEmpty ? "Antigravity" : qProj,
                            projectId: qProjId,
                            stepCount: 0,
                            activeSubagents: 0,
                            currentAction: "",
                            actionIcon: "bubble.left",
                            phase: qPhase,
                            startedAt: "",
                            lastModifiedAt: "",
                            pendingQuestionText: nil
                        )
                        : nil
                    self.routeToChat(chatId: chatId, hint: hint)
                    return true
                }
            } else if host == "share" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let text = comps?.queryItems?.first(where: { $0.name == "text" })?.value ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.pendingSharedPrompt = text
                    self.openNewChatInstantly()
                    return true
                }
            } else if host == "new-chat" || host == "newchat" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let projectId = comps?.queryItems?.first(where: { $0.name == "projectId" })?.value
                self.openNewChatInstantly(projectId: projectId)
                return true
            } else if host == "walk-talk" || host == "walk-and-talk" || host == "walktalk" || host == "voice" {
                self.showInstantNewChat = false
                WalkAndTalkSessionManager.shared.openCockpitAndStartIfNeeded(autoStart: true)
                return true
            } else if host == "smart-action" || host == "action-button" {
                self.triggerSmartActionRouter()
                return true
            } else if host == ShareHandoff.linkHost {
                DoubleTapShot.presentSharedPicture()
                return true
            } else if host == "snap-site" || host == "markup-screenshot" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let rawPageURL = comps?.queryItems?.first(where: { $0.name == "url" || $0.name == "pageURL" })?.value ?? ""
                let pageURL = SiteShotContext.sanitizeURL(rawPageURL)
                let recordsVoice = (comps?.queryItems?.first(where: { $0.name == "voice" })?.value ?? "1") != "0"
                self.showInstantNewChat = false
                Task { @MainActor in
                    if UIPasteboard.general.hasImages,
                       let clipImg = UIPasteboard.general.image,
                       let jpegData = clipImg.jpegData(compressionQuality: 0.92),
                       let loaded = await ShotRenderer.load(jpegData) {
                        await DoubleTapShot.present(loaded, pageURL: pageURL, recordsVoice: recordsVoice)
                    } else if let pageURL {
                        let fetchURL = SiteShotContext.resolveFetchableURL(
                            pageURL,
                            macHostAddress: self.hostAddress,
                            localPorts: self.localPorts.map {
                                SiteShotContext.PortRoute(port: $0.port, projectName: $0.projectName, tunnelURL: $0.tunnelURL)
                            }
                        )
                        if case .success(let tall) = await FullPageWebSnapshotter.capture(url: fetchURL) {
                            await DoubleTapShot.present(tall, pageURL: pageURL, recordsVoice: recordsVoice)
                        }
                    }
                }
                return true
            } else if host == "previews" || host == "ports" {
                self.showInstantNewChat = false
                self.pendingOpenLivePreviews = true
                return true
            } else if host == "home" || host == "chats" {
                self.showInstantNewChat = false
                self.pendingGoHome = true
                return true
            }
        }
        return applyPairingString(url.absoluteString, origin: .external).ok
    }

    /// Validates whether a scanned QR code or pasted string is an Antigravity pairing payload
    /// (prevents accidentally scanning unrelated QR codes such as `https://accounts.google.com/...`).
    static func isValidPairingString(_ raw: String) -> Bool {
        PairingLink(raw) != nil
    }

    private var pairingState: PairingState {
        PairingState(
            remoteURL: remoteURL,
            hostAddress: hostAddress,
            tailscaleAddress: tailscaleAddress,
            cloudFallbackURL: cloudFallbackURL,
            rendezvousGistId: rendezvousGistId,
            authToken: authToken,
            cloudAuthToken: cloudAuthToken
        )
    }

    /// `PairingPolicy` decides what the text may change. A link from outside the app that points
    /// somewhere new waits for a tap on the confirmation.
    func applyPairingString(_ raw: String, origin: PairingOrigin) -> (ok: Bool, message: String) {
        guard let link = PairingLink(raw) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Not a pairing QR code. Open \(ProductName.notchApp) on the Mac and use Connect iPhone.")
        }
        switch PairingPolicy.decide(link, origin: origin, current: pairingState) {
        case .reject(let message):
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showPairingNotice(message)
            return (false, message)
        case .confirm(let plan):
            pairingConfirmation.present(plan) { [weak self] in
                self?.confirmPairing(link, shown: plan)
            }
            return (true, "Waiting for your confirmation")
        case .apply(let plan):
            applyPairingPlan(plan)
            return (true, link.form == .pairingCode ? "QR code accepted" : "Address saved")
        }
    }

    /// The stored credentials may have changed while the question was on screen, so decide again.
    private func confirmPairing(_ link: PairingLink, shown: PairingPlan) {
        switch PairingPolicy.decide(link, origin: .external, current: pairingState) {
        case .confirm(let plan) where plan == shown:
            applyPairingPlan(plan)
        case .apply(let plan):
            applyPairingPlan(plan)
        case .confirm(let plan):
            pairingConfirmation.present(plan) { [weak self] in
                self?.confirmPairing(link, shown: plan)
            }
        case .reject(let message):
            showPairingNotice(message)
        }
    }

    private func showPairingNotice(_ message: String) {
        pairingNotice = message
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if self.pairingNotice == message { self.pairingNotice = nil }
        }
    }

    private func applyPairingPlan(_ plan: PairingPlan) {
        isApplyingPairing = true
        let next = plan.state
        authToken = next.authToken
        cloudAuthToken = next.cloudAuthToken
        remoteURL = next.remoteURL
        hostAddress = next.hostAddress
        tailscaleAddress = next.tailscaleAddress
        cloudFallbackURL = next.cloudFallbackURL
        rendezvousGistId = next.rendezvousGistId
        if let prefersInternet = plan.prefersInternet {
            activeTransport = prefersInternet ? .internet : .lan
        }
        if let name = plan.hostName { hostName = name }
        isApplyingPairing = false
        syncSettingsToWatch()
        syncCredentialsToSharedStore()
        reconnectAfterPairing()
    }

    private func reconnectAfterPairing() {
        connectionGeneration &+= 1
        snapshotOrder.reset()
        let expectedGen = connectionGeneration
        lastError = nil
        restartSSEStream()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        pairingNotice = "Connecting to \(hostName)..."
        Task {
            await self.refreshStatus()
            if !self.isConnected && self.connectionGeneration == expectedGen {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if self.connectionGeneration == expectedGen {
                    await self.refreshStatus()
                }
            }
            guard self.connectionGeneration == expectedGen else { return }
            if self.isConnected {
                self.restartSSEStream()
                self.requestNotificationPermissionAfterPairing()
                self.pairingNotice = "Connected (\(self.activeTransport.label))"
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if self.connectionGeneration == expectedGen {
                    self.pairingNotice = nil
                }
            } else {
                self.pairingNotice = self.lastError ?? "Connection failed"
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if self.connectionGeneration == expectedGen {
                    self.pairingNotice = nil
                }
            }
        }
    }

    // MARK: - Mac Localhost Preview Tunnel (Open localhost:PORT links from iPhone over Internet)

    static func extractLocalhostPort(from url: URL) -> Int? {
        guard let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased() else {
            return nil
        }
        guard host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0" || host == "::1" || host == "[::1]" else {
            return nil
        }
        return url.port ?? (scheme == "https" ? 443 : 80)
    }

    func openMacLocalhostURL(_ originalURL: URL) {
        guard let port = Self.extractLocalhostPort(from: originalURL) else { return }
        let base = baseURLString
        guard !base.isEmpty, let endpoint = URL(string: "\(base)/api/dev-tunnel") else {
            showDevPreviewError("Not connected to Mac")
            return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        self.devPreviewError = nil
        self.devPreviewStatus = "Opening localhost:\(port)..."

        var req = makeRequest(url: endpoint, method: "POST", timeout: 30.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["port": port])

        Task {
            do {
                let (data, response) = try await session.data(for: req)
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                let httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0

                guard httpCode == 200,
                      (obj["ok"] as? Bool) == true,
                      let tunnelBase = obj["url"] as? String,
                      let tunnelComps = URLComponents(string: tunnelBase) else {
                    let msg = (obj["error"] as? String) ?? "Cannot open localhost:\(port) (HTTP \(httpCode))"
                    self.devPreviewStatus = nil
                    self.showDevPreviewError(msg)
                    return
                }

                var rewritten = URLComponents(url: originalURL, resolvingAgainstBaseURL: false)
                rewritten?.scheme = tunnelComps.scheme ?? "https"
                rewritten?.host = tunnelComps.host
                rewritten?.port = tunnelComps.port

                self.devPreviewStatus = nil
                if let finalURL = rewritten?.url ?? URL(string: tunnelBase) {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    let currentChat = self.currentlyViewedChatId.flatMap { self.chat(byId: $0) }
                    self.activeDevPreviewURL = finalURL
                    self.activeDevPreviewSession = DevPreviewSession(
                        url: finalURL,
                        port: port,
                        label: "localhost:\(port)",
                        sourceChatId: currentChat?.id ?? self.currentlyViewedChatId,
                        sourceProjectId: currentChat?.projectId
                    )
                } else {
                    self.showDevPreviewError("Invalid preview URL")
                }
            } catch {
                self.devPreviewStatus = nil
                self.showDevPreviewError("Failed to open localhost:\(port): \(error.localizedDescription)")
            }
        }
    }

    func fetchLocalPorts(includeSystem: Bool = false) async {
        let base = baseURLString
        guard !base.isEmpty,
              let url = URL(string: "\(base)/api/local-ports\(includeSystem ? "?all=1" : "")") else {
            return
        }
        isLoadingLocalPorts = true
        defer { isLoadingLocalPorts = false }

        do {
            let (data, response) = try await session.data(for: makeRequest(url: url, timeout: 10.0))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
            let decoded = try await Self.decodeInBackground(LocalPortsResponse.self, from: data)
            if decoded.ok {
                let nextPorts = decoded.ports ?? []
                let portsChanged = (self.localPorts != nextPorts)
                self.localPorts = nextPorts
                if let devCount = decoded.devCount {
                    self.localPortsCount = devCount
                } else if !includeSystem {
                    self.localPortsCount = self.localPorts.count
                }
                if let activeTunnels = decoded.activeTunnelCount {
                    self.activeDevTunnelsCount = activeTunnels
                }
                if portsChanged && !includeSystem {
                    scheduleExtendedCachePersist()
                }
            }
        } catch {
            // Keep cached list on transient error
        }
    }

    // MARK: Chrome screenshots

    func fetchChromeWindows() async -> Result<[ChromeWindow], ChromeShotProblem> {
        guard let answer = await readFromMac(path: "/api/chrome/windows", timeout: 12) else {
            return .failure(ChromeShotProblem(message: "Cannot reach your Mac"))
        }
        return ChromeShotAnswer.windows(status: answer.status, body: answer.data)
    }

    func fetchChromeImage(windowId: Int) async -> Result<Data, ChromeShotProblem> {
        guard let answer = await readFromMac(path: "/api/chrome/windows/\(windowId)/image", timeout: 20) else {
            return .failure(ChromeShotProblem(message: "Cannot reach your Mac"))
        }
        if let problem = ChromeShotAnswer.problem(status: answer.status, body: answer.data) { return .failure(problem) }
        return .success(answer.data)
    }

    /// Requests a single-use 60-second download link for the Apple-signed Action Button `.shortcut`
    /// so Safari can hand it directly to Shortcuts -> Add Shortcut.
    func requestSiteSnapShortcutInstallURL() async -> (url: URL?, error: String?) {
        struct TicketReply: Decodable {
            let ok: Bool?
            let path: String?
            let error: String?
        }
        for base in orderedMacCandidateBases() {
            guard !Task.isCancelled else { return (nil, "Cancelled") }
            guard let endpoint = URL(string: base + "/api/shortcuts/site-snap-ticket") else { continue }
            var req = makeRequest(url: endpoint, method: "POST", timeout: 12)
            req.httpBody = Data()
            guard let (data, response) = try? await session.data(for: req),
                  let status = (response as? HTTPURLResponse)?.statusCode,
                  !Self.isGatewayOrMacSleepingStatus(status) else { continue }
            if let reply = try? JSONDecoder().decode(TicketReply.self, from: data) {
                if status == 200, reply.ok == true, let path = reply.path, let fullURL = URL(string: base + path) {
                    return (fullURL, nil)
                }
                if status == 404 {
                    return (nil, ChromeShotAnswer.outdatedMac)
                }
                return (nil, reply.error ?? "Could not prepare shortcut (\(status))")
            }
        }
        return (nil, "Cannot reach your Mac to sign the shortcut")
    }

    /// For things only the Mac has, so the cloud server is never asked, even while it runs the chats.
    private func readFromMac(path: String, timeout: TimeInterval) async -> (status: Int, data: Data)? {
        for base in orderedMacCandidateBases() {
            guard !Task.isCancelled else { return nil }
            guard let url = URL(string: base + path),
                  let (data, response) = try? await session.data(for: makeRequest(url: url, timeout: timeout)),
                  let status = (response as? HTTPURLResponse)?.statusCode,
                  !Self.isGatewayOrMacSleepingStatus(status) else { continue }
            return (status, data)
        }
        return nil
    }

    private var analyticsCacheByRange: [Int: AnalyticsResponse] = [:]
    private var analyticsFetchedAtByRange: [Int: Date] = [:]
    private var analyticsRequestGeneration: Int = 0

    func refreshAnalyticsIfStale(maxAge: TimeInterval = 30.0) async {
        let targetDays = analyticsRangeDays
        if let lastFetched = analyticsFetchedAtByRange[targetDays],
           Date().timeIntervalSince(lastFetched) < maxAge,
           let cached = analyticsCacheByRange[targetDays],
           cached.storage?.persistedOnMac == true {
            if self.analytics != cached {
                self.analytics = cached
            }
            return
        }
        await fetchAnalytics(days: targetDays, forceRefresh: false)
    }

    func fetchAnalytics(days: Int? = nil, forceRefresh: Bool = false) async {
        let targetDays = days ?? analyticsRangeDays
        analyticsRangeDays = targetDays
        analyticsRequestGeneration &+= 1
        let requestGen = analyticsRequestGeneration

        if let cached = analyticsCacheByRange[targetDays] {
            self.analytics = cached
            self.analyticsLastFetchedAt = analyticsFetchedAtByRange[targetDays]
        }

        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else {
            if self.analytics == nil {
                self.analyticsError = "Not connected to Mac"
            } else {
                self.analyticsShowingCachedFallback = true
            }
            return
        }

        isLoadingAnalytics = true
        analyticsError = nil
        defer {
            if self.analyticsRequestGeneration == requestGen {
                self.isLoadingAnalytics = false
            }
        }

        let etagKey = "analytics:\(targetDays)"
        // Only send ETag when we already have a modern snapshot with storage metadata
        let canUseETag = !forceRefresh
            && (self.analyticsCacheByRange[targetDays]?.storage?.persistedOnMac == true)

        var lastHTTPCode: Int? = nil
        var hadNetworkError = false

        for base in candidates {
            guard let url = URL(string: "\(base)/api/analytics?days=\(targetDays)\(forceRefresh ? "&refresh=1" : "")") else {
                continue
            }
            var req = makeRequest(url: url, timeout: 15.0)
            if canUseETag, let tag = endpointETags[etagKey] {
                req.setValue(tag, forHTTPHeaderField: "If-None-Match")
            }

            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }

                if http.statusCode == 304 {
                    guard self.analyticsRequestGeneration == requestGen || self.analyticsRangeDays == targetDays else {
                        return
                    }
                    let now = Date()
                    self.analyticsFetchedAtByRange[targetDays] = now
                    if self.analyticsRangeDays == targetDays {
                        self.analyticsLastFetchedAt = now
                        self.analyticsShowingCachedFallback = false
                        self.analyticsError = nil
                    }
                    return
                }

                guard http.statusCode == 200 else {
                    lastHTTPCode = http.statusCode
                    continue
                }

                let decoded = try await Self.decodeInBackground(AnalyticsResponse.self, from: data)
                guard decoded.ok else {
                    lastHTTPCode = 503
                    continue
                }

                // Zero-regression guard: never overwrite real cached analytics with a degraded all-zero snapshot
                let existing = self.analyticsCacheByRange[targetDays]
                let isSuspiciousZeroDrop = (decoded.storage?.isDegraded == true && decoded.period.totalMessages == 0)
                    || (decoded.allTime.totalChats == 0 && (existing?.allTime.totalChats ?? 0) > 0)
                if isSuspiciousZeroDrop, let existing {
                    if self.analyticsRangeDays == targetDays {
                        self.analytics = existing
                        self.analyticsShowingCachedFallback = true
                    }
                    return
                }

                if let newTag = http.value(forHTTPHeaderField: "ETag"), !newTag.isEmpty {
                    endpointETags[etagKey] = newTag
                }

                let now = Date()
                let prev = self.analyticsCacheByRange[targetDays]
                self.analyticsCacheByRange[targetDays] = decoded
                self.analyticsFetchedAtByRange[targetDays] = now

                if self.analyticsRangeDays == targetDays {
                    self.analytics = decoded
                    self.analyticsLastFetchedAt = now
                    self.analyticsShowingCachedFallback = false
                    self.analyticsError = nil
                }
                if prev != decoded {
                    scheduleExtendedCachePersist()
                }
                return
            } catch {
                hadNetworkError = true
                continue
            }
        }

        // All candidate endpoints failed
        guard self.analyticsRequestGeneration == requestGen else { return }
        if self.analytics == nil {
            if let code = lastHTTPCode {
                self.analyticsError = "Analytics unavailable (HTTP \(code))"
            } else if hadNetworkError {
                self.analyticsError = "Could not load analytics"
            } else {
                self.analyticsError = "Not connected to Mac"
            }
        } else {
            self.analyticsShowingCachedFallback = true
        }
    }

    func openDevPreview(
        port: Int,
        label: String? = nil,
        path: String = "",
        sourceChatId: String? = nil,
        sourceProjectId: String? = nil
    ) async -> (ok: Bool, url: URL?, error: String?) {
        let base = baseURLString
        guard !base.isEmpty, let endpoint = URL(string: "\(base)/api/dev-tunnel") else {
            return (false, nil, "Not connected to Mac")
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        var req = makeRequest(url: endpoint, method: "POST", timeout: 30.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["port": port])

        do {
            let (data, response) = try await session.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0

            guard httpCode == 200,
                  (obj["ok"] as? Bool) == true,
                  let tunnelBase = obj["url"] as? String else {
                let msg = (obj["error"] as? String) ?? "Cannot open localhost:\(port) (HTTP \(httpCode))"
                return (false, nil, msg)
            }

            let finalStr = path.isEmpty ? tunnelBase : "\(tunnelBase)\(path.hasPrefix("/") ? path : "/\(path)")"
            guard let finalURL = URL(string: finalStr) else {
                return (false, nil, "Invalid preview URL")
            }

            UINotificationFeedbackGenerator().notificationOccurred(.success)
            let resolvedChat = (sourceChatId ?? currentlyViewedChatId).flatMap { chat(byId: $0) }
            self.activeDevPreviewURL = finalURL
            self.activeDevPreviewSession = DevPreviewSession(
                url: finalURL,
                port: port,
                label: label ?? "localhost:\(port)",
                sourceChatId: sourceChatId ?? resolvedChat?.id,
                sourceProjectId: sourceProjectId ?? resolvedChat?.projectId
            )
            Task { await self.fetchLocalPorts(includeSystem: false) }
            return (true, finalURL, nil)
        } catch {
            return (false, nil, "Failed to open localhost:\(port): \(error.localizedDescription)")
        }
    }

    func stopDevTunnel(port: Int) async -> Bool {
        let base = baseURLString
        guard !base.isEmpty, let endpoint = URL(string: "\(base)/api/dev-tunnel/stop") else {
            return false
        }
        var req = makeRequest(url: endpoint, method: "POST", timeout: 8.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["port": port])
        do {
            let (_, resp) = try await session.data(for: req)
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            if ok {
                await fetchLocalPorts(includeSystem: false)
            }
            return ok
        } catch {
            return false
        }
    }

    // MARK: - Desktop Clients

    /// Wakes (or focuses) one Antigravity Desktop client on the Mac.
    ///
    /// Chats and projects are shared across clients and the Mac routes actions by itself, so this
    /// is only needed when a client is closed and its account should come back online.
    @discardableResult
    func launchDesktopClient(id: String) async -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let body = try? JSONSerialization.data(withJSONObject: ["id": trimmed, "activate": true])
        guard let result = await performActionWithCloudFailover(
            pathAndQuery: "/api/clients/launch",
            body: body,
            timeout: 10.0
        ) else {
            return false
        }
        guard (200..<300).contains(result.http.statusCode) else { return false }
        await refreshStatus()
        return true
    }

    // MARK: - Shared Store Sync (Widgets & Share Extension)

    func syncCredentialsToSharedStore() {
        guard !isApplyingPairing else { return }
        let creds = SharedBridgeCredentials(
            hostAddress: hostAddress,
            tailscaleAddress: tailscaleAddress,
            remoteURL: remoteURL,
            authToken: authToken,
            hostName: hostName,
            preferInternet: activeTransport == .internet,
            rendezvousGistId: rendezvousGistId,
            cloudFallbackURL: cloudFallbackURL,
            cloudAuthToken: cloudAuthToken,
            cloudFallbackMode: cloudFallbackMode
        )
        SharedBridgeStore.saveCredentials(creds)
        let unpaired = isUnpaired
        if isUnpairedPublished != unpaired { isUnpairedPublished = unpaired }
    }

    func triggerSmartActionRouter() {
        if WalkAndTalkSessionManager.shared.isSessionActive {
            self.showInstantNewChat = false
            WalkAndTalkSessionManager.shared.openCockpitAndStartIfNeeded(autoStart: false)
            return
        }
        if let waitingChat = activeChats.first(where: { $0.isWaiting }) {
            self.routeToChat(chatId: waitingChat.id, hint: waitingChat)
            return
        }
        self.openNewChatInstantly()
    }

    func registerLiveActivityPushToken(_ hexToken: String) {
        let clean = hexToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 32 else { return }
        let payload: [String: String] = [
            "token": clean,
            "bundleId": Bundle.main.bundleIdentifier ?? "com.solotounicorn.AntigravityRemote",
            "env": "production"
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var targets: [String] = []
        for candidate in readSyncCandidateBaseURLs() where !targets.contains(candidate) {
            targets.append(candidate)
        }
        let cloud = cloudBaseURLString
        if !cloud.isEmpty && !targets.contains(cloud) {
            targets.append(cloud)
        }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for base in targets {
                guard let url = URL(string: "\(base)/api/live-activity/token") else { continue }
                var req = await self.makeRequest(url: url, method: "POST", timeout: 4.5)
                req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = body
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    func syncSnapshotToSharedStore(forceWidgetReload: Bool = false) {
        let activeSummaries = activeChats.prefix(40).map {
            SharedChatSummary(
                id: $0.id,
                title: $0.title,
                projectName: $0.projectName,
                projectId: $0.projectId,
                phase: $0.phase,
                currentAction: ($0.isCompleted || $0.isIdle) ? ($0.displaySummary ?? $0.currentAction) : $0.currentAction,
                stepCount: $0.stepCount,
                activeSubagents: $0.activeSubagents,
                pendingQuestionText: $0.pendingQuestionText,
                question: $0.shownQuestion
            )
        }
        let recentSummaries = recentChats.prefix(8).map {
            SharedChatSummary(
                id: $0.id,
                title: $0.title,
                projectName: $0.projectName,
                projectId: $0.projectId,
                phase: $0.phase,
                currentAction: $0.displaySummary ?? $0.currentAction,
                stepCount: $0.stepCount,
                activeSubagents: $0.activeSubagents,
                pendingQuestionText: $0.pendingQuestionText,
                question: $0.shownQuestion
            )
        }
        let projectSummaries = projects.prefix(12).map {
            SharedProjectSummary(
                id: $0.id,
                name: $0.name,
                projectId: $0.projectId,
                activeCount: $0.activeCount,
                totalCount: $0.displayTotalCount
            )
        }

        let existing = SharedBridgeStore.loadSnapshot()
        let quotas: [SharedModelQuota]
        if let rawQuotas = accountStatus?.modelQuotas, !rawQuotas.isEmpty {
            quotas = rawQuotas.prefix(6).map {
                SharedModelQuota(
                    id: $0.id,
                    name: $0.name,
                    shortName: SharedModelQuota.deriveShortName(from: $0.name),
                    remainingFraction: $0.remainingFraction,
                    remainingPercent: $0.remainingPercent,
                    resetTime: $0.resetTime
                )
            }
        } else {
            quotas = existing?.modelQuotas ?? []
        }

        let tier = accountStatus?.account?.tierName ?? accountStatus?.account?.planName ?? existing?.accountTier
        let cloudActive = isUsingCloudFallback
        let snap = SharedWidgetSnapshot(
            hostName: hostName,
            isConnected: isConnected,
            isCloudFallback: cloudActive,
            unavailableMacToolsSummary: cloudActive ? activeUnavailableMacToolsSummary : nil,
            activeCount: activeCount,
            runningCount: activeChats.filter(\.isWorking).count,
            waitingCount: waitingCount,
            completedCount: activeChats.filter(\.isCompleted).count,
            localPortsCount: localPortsCount,
            activeDevTunnelsCount: activeDevTunnelsCount,
            activeChats: activeSummaries,
            recentChats: recentSummaries,
            projects: projectSummaries,
            modelQuotas: quotas,
            accountTier: tier,
            updatedAt: Date()
        )
        SharedBridgeStore.saveSnapshot(snap)

        let countsSig = SharedBridgeStore.statusCountsSignature(for: snap)
        let countsChanged = (countsSig != lastReloadedWidgetCountsSig)
        let now = Date()
        if forceWidgetReload || countsChanged || now.timeIntervalSince(lastWidgetReloadAt) >= 12 {
            lastWidgetReloadAt = now
            lastReloadedWidgetCountsSig = countsSig
            WidgetCenter.shared.reloadAllTimelines()
        }
        pushSnapshotToWatchIfNeeded(snap, countsSignature: countsSig, force: forceWidgetReload)
    }

    private func showDevPreviewError(_ message: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        self.devPreviewError = message
        Task {
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            if self.devPreviewError == message {
                self.devPreviewError = nil
            }
        }
    }

    // MARK: - Polling & Live SSE Stream Lifecycle

    func startPolling() {
        startBonjourDiscovery()
        startSSEStream()
        guard pollTask == nil else { return }

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                let sleepNanos: UInt64 = (self?.isSSEConnected == true) ? 10_000_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: sleepNanos)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        stopSSEStream()
        stopOfflineRendezvousStream()
    }

    // MARK: - Zero-QR Encrypted Cloud Auto-Discovery & Live Wake Listener

    @discardableResult
    func discoverAndApplyRendezvousEndpoint(force: Bool = false) async -> Bool {
        let tok = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tok.count >= 16 else { return false }
        let gist = rendezvousGistId.trimmingCharacters(in: .whitespacesAndNewlines)

        isAutoDiscovering = true
        defer { isAutoDiscovering = false }

        guard let beacon = await SharedRendezvousResolver.shared.resolveLatestEndpoint(
            authToken: tok,
            gistId: gist.isEmpty ? SharedBridgeStore.defaultRendezvousGistId : gist,
            force: force
        ) else {
            return false
        }

        var changed = false
        if let cloudFromBeacon = beacon.cloud {
            let cleanCloud = normalizedBaseURL(from: cloudFromBeacon, defaultHTTPS: true)
            if !cleanCloud.isEmpty && cleanCloud != cloudBaseURLString {
                self.cloudFallbackURL = cleanCloud
                changed = true
            }
        }
        if beacon.isCloudBeacon {
            let freshCloud = normalizedBaseURL(from: beacon.url, defaultHTTPS: true)
            if !freshCloud.isEmpty && freshCloud != cloudBaseURLString {
                self.cloudFallbackURL = freshCloud
                changed = true
            }
            return changed
        }

        let freshRemote = normalizedBaseURL(from: beacon.url)
        if !freshRemote.isEmpty && freshRemote != remoteBaseURLString && freshRemote != cloudBaseURLString {
            self.remoteURL = freshRemote
            changed = true
        }
        let freshLAN = beacon.lan.trimmingCharacters(in: .whitespacesAndNewlines)
        if !freshLAN.isEmpty && freshLAN != "127.0.0.1:17389" && self.hostAddress != freshLAN {
            self.hostAddress = freshLAN
            changed = true
        }
        if let meshFromBeacon = beacon.mesh {
            let cleanMesh = normalizedBaseURL(from: meshFromBeacon)
            if !cleanMesh.isEmpty && self.tailscaleAddress != cleanMesh {
                self.tailscaleAddress = cleanMesh
                changed = true
            }
        }
        let freshHost = beacon.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !freshHost.isEmpty && !isUsingCloudFallback && self.hostName != freshHost {
            self.hostName = freshHost
        }
        return changed
    }

    func forceReconnectNow() async {
        lastError = "Reconnecting to Mac..."
        recentEndpointFailures.removeAll()
        consecutiveRefreshFailures = 0
        forceMacProbeOnNextRefresh = true
        _ = await discoverAndApplyRendezvousEndpoint(force: true)
        restartSSEStream()
        await refreshStatus()
    }

    /// Probes the primary MacBook on demand while running on 24/7 Cloud Fallback and switches back immediately if awake.
    @discardableResult
    func checkMacAndSwitchBackIfOnline() async -> Bool {
        isCheckingMacWake = true
        defer { isCheckingMacWake = false }
        if cloudFallbackMode == .preferCloud {
            cloudFallbackMode = .auto
        }
        forceMacProbeOnNextRefresh = true
        _ = await discoverAndApplyRendezvousEndpoint(force: true)
        await refreshStatus()
        return isConnected && !isUsingCloudFallback
    }

    private var shouldListenForMacWakeBeacon: Bool {
        guard pollTask != nil else { return false }
        if !isConnected { return true }
        return isUsingCloudFallback && cloudFallbackMode == .auto
    }

    private func startOfflineRendezvousStreamIfNeeded() {
        guard shouldListenForMacWakeBeacon, ntfyRendezvousStreamTask == nil else { return }
        let tok = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tok.count >= 16 else { return }
        let topic = SharedRendezvousCrypto.deriveNtfyTopic(authToken: tok)
        guard let streamURL = URL(string: "https://ntfy.sh/\(topic)/json") else { return }

        ntfyRendezvousStreamTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.shouldListenForMacWakeBeacon else { break }
                var req = URLRequest(url: streamURL)
                req.httpMethod = "GET"
                req.timeoutInterval = 90
                do {
                    let (bytes, resp) = try await self.sseSession.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                        try? await Task.sleep(nanoseconds: 6_000_000_000)
                        continue
                    }
                    for try await line in bytes.lines {
                        if Task.isCancelled || !self.shouldListenForMacWakeBeacon { break }
                        guard let lineData = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                              (obj["event"] as? String) == "message",
                              let msg = obj["message"] as? String,
                              let beacon = SharedRendezvousCrypto.decryptBeacon(from: msg, authToken: tok) else {
                            continue
                        }
                        if let cloudFromBeacon = beacon.cloud {
                            let cleanCloud = self.normalizedBaseURL(from: cloudFromBeacon, defaultHTTPS: true)
                            if !cleanCloud.isEmpty && self.cloudBaseURLString != cleanCloud {
                                self.cloudFallbackURL = cleanCloud
                            }
                        }
                        if beacon.isCloudBeacon {
                            let freshCloud = self.normalizedBaseURL(from: beacon.url, defaultHTTPS: true)
                            if !freshCloud.isEmpty && self.cloudBaseURLString != freshCloud {
                                self.cloudFallbackURL = freshCloud
                            }
                            if !self.isConnected {
                                await self.refreshStatus()
                            }
                            continue
                        }
                        let freshRemote = self.normalizedBaseURL(from: beacon.url)
                        if !freshRemote.isEmpty && freshRemote != self.cloudBaseURLString && self.remoteURL != freshRemote {
                            self.remoteURL = freshRemote
                        }
                        let freshLAN = beacon.lan.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !freshLAN.isEmpty && freshLAN != "127.0.0.1:17389" && self.hostAddress != freshLAN {
                            self.hostAddress = freshLAN
                        }
                        if !beacon.host.isEmpty && !self.isUsingCloudFallback && self.hostName != beacon.host {
                            self.hostName = beacon.host
                        }
                        self.forceMacProbeOnNextRefresh = true
                        await self.refreshStatus()
                        if self.isConnected && !self.isUsingCloudFallback {
                            self.restartSSEStream()
                            break
                        }
                    }
                } catch {
                    // Transient disconnect on wake stream; back off quietly
                }
                if Task.isCancelled || !self.shouldListenForMacWakeBeacon { break }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            await MainActor.run { [weak self] in
                self?.ntfyRendezvousStreamTask = nil
            }
        }
    }

    private func stopOfflineRendezvousStream() {
        ntfyRendezvousStreamTask?.cancel()
        ntfyRendezvousStreamTask = nil
    }

    private func startSSEStream() {
        guard sseTask == nil else { return }
        sseTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let base = self.baseURLString
                guard !base.isEmpty, let url = URL(string: "\(base)/api/stream") else {
                    self.isSSEConnected = false
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                let streamTransport: BridgeTransport
                if !self.cloudBaseURLString.isEmpty && base == self.cloudBaseURLString {
                    streamTransport = .cloudFallback
                } else if !self.remoteBaseURLString.isEmpty && base == self.remoteBaseURLString {
                    streamTransport = .internet
                } else {
                    streamTransport = .lan
                }

                var req = self.makeRequest(url: url, method: "GET", timeout: 45)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                do {
                    let (bytes, response) = try await self.sseSession.bytes(for: req)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        self.isSSEConnected = false
                        if let http = response as? HTTPURLResponse, Self.isGatewayOrMacSleepingStatus(http.statusCode) {
                            self.markEndpointFailed(base)
                        }
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        continue
                    }
                    self.markEndpointHealthy(base)
                    self.isSSEConnected = true
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        if line.hasPrefix("data: ") {
                            let jsonStr = String(line.dropFirst(6))
                            if let data = jsonStr.data(using: .utf8),
                               let decoded = try? await Self.decodeInBackground(WatchStatusResponse.self, from: data),
                               decoded.ok {
                                self.applySSEStatus(decoded, transport: streamTransport)
                            }
                        }
                    }
                } catch {
                    self.isSSEConnected = false
                }
                self.isSSEConnected = false
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
    }

    private func stopSSEStream() {
        sseTask?.cancel()
        sseTask = nil
        isSSEConnected = false
    }

    private func restartSSEStream() {
        stopSSEStream()
        if pollTask != nil {
            startSSEStream()
        }
    }

    private static func makeIdleCopy(of chat: WatchChatItem) -> WatchChatItem {
        WatchChatItem(
            id: chat.id,
            title: chat.title,
            projectName: chat.projectName,
            projectId: chat.projectId,
            stepCount: chat.stepCount,
            activeSubagents: 0,
            currentAction: "Idle",
            actionIcon: "bubble.left",
            phase: "idle",
            startedAt: chat.startedAt,
            lastModifiedAt: chat.lastModifiedAt,
            pendingQuestionText: nil,
            summaryText: chat.summaryText ?? chat.displaySummary,
            actionNeededText: chat.actionNeededText,
            isPinned: chat.isPinned,
            colorTag: chat.colorTag,
            isDone: chat.isDone,
            engine: chat.engine
        )
    }

    func asIdleIfCompleted(_ chat: WatchChatItem) -> WatchChatItem {
        chat.isCompleted ? Self.makeIdleCopy(of: chat) : chat
    }

    private static let serverTimestampBasicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let serverTimestampFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func parseServerTimestamp(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return serverTimestampBasicFormatter.date(from: raw)
            ?? serverTimestampFractionalFormatter.date(from: raw)
    }

    private func shouldAcceptServerSnapshot(seq: Int64?, rawTimestamp: String) -> Bool {
        snapshotOrder.accept(seq: seq, timestamp: Self.parseServerTimestamp(rawTimestamp))
    }

    private static func insertChronologically(_ item: WatchChatItem, into list: [WatchChatItem]) -> [WatchChatItem] {
        var next = list.filter { $0.id != item.id }
        if let insertIdx = next.firstIndex(where: { $0.lastModifiedAt <= item.lastModifiedAt }) {
            next.insert(item, at: insertIdx)
        } else {
            next.append(item)
        }
        return next
    }

    @discardableResult
    private func recalculateDerivedCounts() -> Bool {
        let nextActive = activeChats.filter(\.isLiveActive).count
        let nextWaiting = activeChats.filter(\.isWaiting).count
        let nextCompleted = activeChats.filter(\.isCompleted).count
        var changed = false
        if self.activeCount != nextActive { self.activeCount = nextActive; changed = true }
        if self.waitingCount != nextWaiting { self.waitingCount = nextWaiting; changed = true }
        if self.completedCount != nextCompleted { self.completedCount = nextCompleted; changed = true }
        return changed
    }

    private func readSyncCandidateBaseURLs() -> [String] {
        let cloud = cloudBaseURLString
        if (cloudFallbackMode == .preferCloud || activeTransport == .cloudFallback),
           isCloudFallbackAllowed, !cloud.isEmpty {
            return [cloud]
        }
        var urls = orderedMacCandidateBases()
        if isCloudFallbackAllowed && !cloud.isEmpty && !urls.contains(cloud) {
            urls.append(cloud)
        }
        return urls
    }

    private func sendReadReceipt(chatId: String) {
        guard !chatId.isEmpty else { return }
        pendingReadSyncChatIds.insert(chatId)
        guard !inFlightReadSyncChatIds.contains(chatId) else { return }

        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else { return }

        inFlightReadSyncChatIds.insert(chatId)
        let requests: [URLRequest] = candidates.compactMap { base in
            guard let url = URL(string: "\(base)/api/chat/\(chatId)/read") else { return nil }
            return makeRequest(url: url, method: "POST", timeout: 6.0)
        }
        guard !requests.isEmpty else {
            inFlightReadSyncChatIds.remove(chatId)
            return
        }

        let activeSession = session
        Task.detached(priority: .utility) { [weak self] in
            var delivered = false
            for req in requests {
                if let (_, resp) = try? await activeSession.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) || http.statusCode == 404 || http.statusCode == 410 {
                    delivered = true
                    break
                }
            }
            if !delivered {
                try? await Task.sleep(nanoseconds: 700_000_000)
                for req in requests {
                    if let (_, resp) = try? await activeSession.data(for: req),
                       let http = resp as? HTTPURLResponse,
                       (200..<300).contains(http.statusCode) || http.statusCode == 404 || http.statusCode == 410 {
                        delivered = true
                        break
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlightReadSyncChatIds.remove(chatId)
                if delivered {
                    self.pendingReadSyncChatIds.remove(chatId)
                    self.scheduleSyncStatePersist()
                }
            }
        }
    }

    private func flushPendingReadReceipts() {
        if isConnected, !pendingReadSyncChatIds.isEmpty {
            let pending = Array(pendingReadSyncChatIds)
            for cid in pending {
                sendReadReceipt(chatId: cid)
            }
        }
        flushPendingColorSyncs()
        flushPendingDoneSyncs()
    }

    private func flushPendingDoneSyncs() {
        guard isConnected, !pendingDoneSyncByChatId.isEmpty else { return }
        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else { return }

        for (chatId, doneFlag) in pendingDoneSyncByChatId where !inFlightDoneSyncChatIds.contains(chatId) {
            inFlightDoneSyncChatIds.insert(chatId)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let requests: [URLRequest] = candidates.compactMap { base in
                guard let url = URL(string: "\(base)/api/chat/\(chatId)/done") else { return nil }
                var req = makeRequest(url: url, method: "POST", timeout: 6.0)
                req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: [
                    "done": doneFlag,
                    "ts": nowMs
                ])
                return req
            }
            let activeSession = session
            Task.detached(priority: .utility) { [weak self] in
                var delivered = false
                for req in requests {
                    if let (data, resp) = try? await activeSession.data(for: req),
                       let http = resp as? HTTPURLResponse,
                       http.statusCode == 200,
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       (obj["ok"] as? Bool) == true {
                        delivered = true
                        break
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.inFlightDoneSyncChatIds.remove(chatId)
                    if delivered, self.pendingDoneSyncByChatId[chatId] == doneFlag {
                        self.pendingDoneSyncByChatId.removeValue(forKey: chatId)
                        self.scheduleSyncStatePersist()
                    }
                }
            }
        }
    }

    private func syncDoneStatesBackupWithMac() async {
        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else { return }
        var fetchedServerDone: [String: Bool]?
        for base in candidates {
            guard let url = URL(string: "\(base)/api/chat-done") else { continue }
            if let (data, resp) = try? await session.data(for: makeRequest(url: url, timeout: 8.0)),
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true,
               let serverDone = obj["done"] as? [String: Bool] {
                fetchedServerDone = serverDone
                break
            }
        }
        guard let serverDone = fetchedServerDone else { return }
        let cleaned = Self.cleanDoneMap(serverDone) ?? [:]

        if cleaned.isEmpty && !self.hasReceivedServerChatDone && !self.persistedDoneBackup.isEmpty {
            for (cid, flag) in self.persistedDoneBackup where self.pendingDoneSyncByChatId[cid] == nil {
                self.pendingDoneSyncByChatId[cid] = flag
            }
            self.flushPendingDoneSyncs()
            return
        }

        self.hasReceivedServerChatDone = true
        self.serverChatDone = cleaned

        var merged = cleaned
        for (cid, flag) in self.pendingDoneSyncByChatId {
            if flag { merged[cid] = true } else { merged.removeValue(forKey: cid) }
        }
        if self.persistedDoneBackup != merged {
            self.persistedDoneBackup = merged
            self.scheduleSyncStatePersist()
        }
        self.applyDoneStateAcrossPublishedLists()
    }

    private func applyDoneStateAcrossPublishedLists() {
        let effectiveMap: [String: Bool]? = hasReceivedServerChatDone ? serverChatDone : nil
        var anyUpdated = false
        let nextActive = activeChats.map { item -> WatchChatItem in
            let target = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveMap)
            return item.done != target ? item.withDone(target) : item
        }
        if nextActive != activeChats { activeChats = nextActive; anyUpdated = true }

        let nextRecent = recentChats.map { item -> WatchChatItem in
            let target = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveMap)
            return item.done != target ? item.withDone(target) : item
        }
        if nextRecent != recentChats { recentChats = nextRecent; anyUpdated = true }

        let nextToday = todayChats.map { item -> WatchChatItem in
            let target = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveMap)
            return item.done != target ? item.withDone(target) : item
        }
        if nextToday != todayChats { todayChats = nextToday; anyUpdated = true }

        let nextPinned = pinnedChats.map { item -> WatchChatItem in
            let target = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveMap)
            return item.done != target ? item.withDone(target) : item
        }
        if nextPinned != pinnedChats { pinnedChats = nextPinned; anyUpdated = true }

        let nextLabeled = labeledChats.map { item -> WatchChatItem in
            let target = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveMap)
            return item.done != target ? item.withDone(target) : item
        }
        if nextLabeled != labeledChats { labeledChats = nextLabeled; anyUpdated = true }

        let nextProjects = projects.map { group -> WatchProjectGroup in
            let nextChats = group.chats.map { item -> WatchChatItem in
                let target = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveMap)
                return item.done != target ? item.withDone(target) : item
            }
            guard nextChats != group.chats else { return group }
            return group.replacingChats(nextChats, activeCount: group.activeCount, totalCount: group.totalCount)
        }
        if nextProjects != projects { projects = nextProjects; anyUpdated = true }

        if anyUpdated {
            rebuildChatLookupCache()
            persistStatusToDiskCache()
        }
    }

    private func flushPendingColorSyncs() {
        guard isConnected, !pendingColorSyncByChatId.isEmpty else { return }
        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else { return }

        for (chatId, rawColor) in pendingColorSyncByChatId where !inFlightColorSyncChatIds.contains(chatId) {
            inFlightColorSyncChatIds.insert(chatId)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let requests: [URLRequest] = candidates.compactMap { base in
                guard let url = URL(string: "\(base)/api/chat/\(chatId)/color") else { return nil }
                var req = makeRequest(url: url, method: "POST", timeout: 6.0)
                req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: [
                    "color": rawColor,
                    "ts": nowMs
                ])
                return req
            }
            let activeSession = session
            Task.detached(priority: .utility) { [weak self] in
                var delivered = false
                for req in requests {
                    if let (data, resp) = try? await activeSession.data(for: req),
                       let http = resp as? HTTPURLResponse,
                       http.statusCode == 200,
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       (obj["ok"] as? Bool) == true {
                        delivered = true
                        break
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.inFlightColorSyncChatIds.remove(chatId)
                    if delivered, self.pendingColorSyncByChatId[chatId] == rawColor {
                        self.pendingColorSyncByChatId.removeValue(forKey: chatId)
                        self.scheduleSyncStatePersist()
                    }
                }
            }
        }
    }

    private func syncColorTagsBackupWithMac() async {
        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else { return }
        var fetchedServerColors: [String: String]?
        for base in candidates {
            guard let url = URL(string: "\(base)/api/chat-colors") else { continue }
            if let (data, resp) = try? await session.data(for: makeRequest(url: url, timeout: 8.0)),
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true,
               let serverColors = obj["colors"] as? [String: String] {
                fetchedServerColors = serverColors
                break
            }
        }
        guard let serverColors = fetchedServerColors else { return }

        var cleanedServer: [String: String] = [:]
        for (cid, raw) in serverColors {
            if let valid = ChatColorTag.from(raw)?.rawValue {
                cleanedServer[cid] = valid
            }
        }

        // If Mac lost its UserDefaults color tags while iPhone holds a non-empty backup, restore them to Mac!
        if cleanedServer.isEmpty && !self.hasReceivedServerChatColors && !self.persistedColorTagsBackup.isEmpty {
            for (cid, tag) in self.persistedColorTagsBackup where self.pendingColorSyncByChatId[cid] == nil {
                self.pendingColorSyncByChatId[cid] = tag
            }
            self.flushPendingColorSyncs()
            return
        }

        self.hasReceivedServerChatColors = true
        self.serverChatColors = cleanedServer

        for (cid, pendingVal) in self.pendingColorSyncByChatId {
            if let valid = ChatColorTag.from(pendingVal)?.rawValue {
                cleanedServer[cid] = valid
            } else {
                cleanedServer.removeValue(forKey: cid)
            }
        }
        if self.persistedColorTagsBackup != cleanedServer {
            self.persistedColorTagsBackup = cleanedServer
            self.scheduleSyncStatePersist()
        }
        let effectiveMap = self.serverChatColors
        var anyListUpdated = false
        let nextActive = self.activeChats.map { item -> WatchChatItem in
            let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
        }
        if nextActive != self.activeChats { self.activeChats = nextActive; anyListUpdated = true }
        let nextRecent = self.recentChats.map { item -> WatchChatItem in
            let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
        }
        if nextRecent != self.recentChats { self.recentChats = nextRecent; anyListUpdated = true }
        let nextToday = self.todayChats.map { item -> WatchChatItem in
            let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
        }
        if nextToday != self.todayChats { self.todayChats = nextToday; anyListUpdated = true }
        let nextPinned = self.pinnedChats.map { item -> WatchChatItem in
            let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
        }
        if nextPinned != self.pinnedChats { self.pinnedChats = nextPinned; anyListUpdated = true }
        let nextLabeled = self.labeledChats.compactMap { item -> WatchChatItem? in
            let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            guard let target else { return nil }
            return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
        }
        if nextLabeled != self.labeledChats { self.labeledChats = nextLabeled; anyListUpdated = true }
        let nextArchived = self.archivedChats.map { item -> WatchChatItem in
            let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
        }
        if nextArchived != self.archivedChats { self.archivedChats = nextArchived; anyListUpdated = true }
        let nextProjects = self.projects.map { group -> WatchProjectGroup in
            let nextChats = group.chats.map { item -> WatchChatItem in
                let target = self.effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
                return item.resolvedColorTag?.rawValue != target ? item.withColorTag(target) : item
            }
            guard nextChats != group.chats else { return group }
            return group.replacingChats(nextChats, activeCount: group.activeCount, totalCount: group.totalCount)
        }
        if nextProjects != self.projects { self.projects = nextProjects; anyListUpdated = true }
        if anyListUpdated {
            self.rebuildChatLookupCache()
            self.persistStatusToDiskCache()
        }
    }

    /// Immediately transitions a green "completed" chat to gray ("idle") in local UI state
    /// and ensures the Mac server marks it as seen even if the user navigates back immediately
    /// or is momentarily offline.
    func markCompletedAsSeenLocally(chatId: String) {
        guard !chatId.isEmpty else { return }
        let now = Date()
        locallySeenCompletedAt[chatId] = now

        let candidateModTimes: [String] = [
            activeChats.first(where: { $0.id == chatId })?.lastModifiedAt,
            pinnedChats.first(where: { $0.id == chatId })?.lastModifiedAt,
            projects.lazy.flatMap(\.chats).first(where: { $0.id == chatId })?.lastModifiedAt,
            recentChats.first(where: { $0.id == chatId })?.lastModifiedAt,
            chatByIdCache[chatId]?.lastModifiedAt,
            locallySeenCompletedModAt[chatId]
        ].compactMap { $0 }.filter { !$0.isEmpty }
        if let newestMod = candidateModTimes.max(by: { lhs, rhs in
            if let lDate = Self.parseServerTimestamp(lhs),
               let rDate = Self.parseServerTimestamp(rhs) {
                return lDate < rDate
            }
            return lhs < rhs
        }) {
            locallySeenCompletedModAt[chatId] = newestMod
        }

        var changed = false
        var demotedChat: WatchChatItem?

        if let idx = activeChats.firstIndex(where: { $0.id == chatId && $0.isCompleted }) {
            let item = activeChats.remove(at: idx)
            demotedChat = Self.makeIdleCopy(of: item)
            changed = true
        }

        if let idleItem = demotedChat {
            let wasAlreadyInRecent = recentChats.contains(where: { $0.id == chatId })
            let nextRecent = Self.insertChronologically(idleItem, into: recentChats)
            recentChats = nextRecent
            recentChatsTotal = max(recentChatsTotal + (wasAlreadyInRecent ? 0 : 1), nextRecent.count)
            changed = true
        } else if let rIdx = recentChats.firstIndex(where: { $0.id == chatId && $0.isCompleted }) {
            recentChats[rIdx] = Self.makeIdleCopy(of: recentChats[rIdx])
            changed = true
        }

        if let pIdx = pinnedChats.firstIndex(where: { $0.id == chatId && $0.isCompleted }) {
            pinnedChats[pIdx] = Self.makeIdleCopy(of: pinnedChats[pIdx])
            changed = true
        }
        if let lIdx = labeledChats.firstIndex(where: { $0.id == chatId && $0.isCompleted }) {
            labeledChats[lIdx] = Self.makeIdleCopy(of: labeledChats[lIdx])
            changed = true
        }

        let updatedProjects = projects.map { group -> WatchProjectGroup in
            guard group.chats.contains(where: { $0.id == chatId && $0.isCompleted }) else {
                return group
            }
            changed = true
            let nextChats = group.chats.map { item -> WatchChatItem in
                (item.id == chatId && item.isCompleted) ? Self.makeIdleCopy(of: item) : item
            }
            return group.replacingChats(
                nextChats,
                activeCount: nextChats.filter(\.isLiveActive).count,
                totalCount: group.totalCount
            )
        }
        if changed {
            projects = updatedProjects
            recalculateDerivedCounts()
            rebuildChatLookupCache()
            previousPhases.removeValue(forKey: chatId)
            LiveActivityManager.shared.sync(activeChats: activeChats, hostName: hostName)
            persistStatusToDiskCache()
            syncSnapshotToSharedStore(forceWidgetReload: true)
        }

        // Reliably notify Mac server via POST /api/chat/{id}/read with LAN+Internet fallback
        sendReadReceipt(chatId: chatId)
        scheduleSyncStatePersist()
    }

    /// Marks all currently completed (green) chats as read immediately on iPhone, Mac HUD, and Desktop.
    func markAllCompletedAsReadLocally() {
        let completedItems = activeChats.filter(\.isCompleted)
        var extraCompletedIds = Set<String>()
        for item in recentChats where item.isCompleted { extraCompletedIds.insert(item.id) }
        for item in pinnedChats where item.isCompleted { extraCompletedIds.insert(item.id) }
        for item in labeledChats where item.isCompleted { extraCompletedIds.insert(item.id) }
        for group in projects {
            for item in group.chats where item.isCompleted { extraCompletedIds.insert(item.id) }
        }
        let allIds = Set(completedItems.map(\.id)).union(extraCompletedIds)
        guard !allIds.isEmpty else { return }

        let now = Date()
        for item in completedItems {
            locallySeenCompletedAt[item.id] = now
            locallySeenCompletedModAt[item.id] = item.lastModifiedAt
            pendingReadSyncChatIds.insert(item.id)
        }
        for id in extraCompletedIds {
            locallySeenCompletedAt[id] = now
            if let existing = chatByIdCache[id] {
                locallySeenCompletedModAt[id] = existing.lastModifiedAt
            }
            pendingReadSyncChatIds.insert(id)
        }

        activeChats.removeAll { $0.isCompleted }
        var nextRecent = recentChats.map { $0.isCompleted ? Self.makeIdleCopy(of: $0) : $0 }
        for item in completedItems {
            nextRecent = Self.insertChronologically(Self.makeIdleCopy(of: item), into: nextRecent)
        }
        recentChats = nextRecent
        recentChatsTotal = max(recentChatsTotal, nextRecent.count)
        pinnedChats = pinnedChats.map { $0.isCompleted ? Self.makeIdleCopy(of: $0) : $0 }
        labeledChats = labeledChats.map { $0.isCompleted ? Self.makeIdleCopy(of: $0) : $0 }
        projects = projects.map { group in
            let nextChats = group.chats.map { $0.isCompleted ? Self.makeIdleCopy(of: $0) : $0 }
            return group.replacingChats(
                nextChats,
                activeCount: nextChats.filter(\.isLiveActive).count,
                totalCount: group.totalCount
            )
        }
        for id in allIds {
            previousPhases.removeValue(forKey: id)
        }
        recalculateDerivedCounts()
        rebuildChatLookupCache()
        LiveActivityManager.shared.sync(activeChats: activeChats, hostName: hostName)
        persistStatusToDiskCache()
        syncSnapshotToSharedStore(forceWidgetReload: true)
        scheduleSyncStatePersist()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        let candidates = readSyncCandidateBaseURLs()
        let requests: [URLRequest] = candidates.compactMap { base in
            guard let url = URL(string: "\(base)/api/chats/read-all") else { return nil }
            return makeRequest(url: url, method: "POST", timeout: 6.0)
        }
        let activeSession = session
        let syncedIds = allIds
        Task.detached(priority: .utility) { [weak self] in
            var delivered = false
            for req in requests {
                if let (_, resp) = try? await activeSession.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) {
                    delivered = true
                    break
                }
            }
            if delivered {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.pendingReadSyncChatIds.subtract(syncedIds)
                    self.scheduleSyncStatePersist()
                }
            }
        }
    }

    private func sanitizeStatusPayload(_ decoded: WatchStatusResponse) -> (
        activeChats: [WatchChatItem],
        recentChats: [WatchChatItem],
        todayChats: [WatchChatItem],
        pinnedChats: [WatchChatItem],
        labeledChats: [WatchChatItem],
        projects: [WatchProjectGroup]?
    ) {
        let now = Date()
        let completedGraceSeconds: TimeInterval = 60.0
        let archivedGraceSeconds: TimeInterval = 15.0
        let restoredGraceSeconds: TimeInterval = 15.0
        let pinnedGraceSeconds: TimeInterval = 15.0

        // Prune expired grace entries or chats that started a new active run / received newer messages
        let liveActiveIds = Set(
            decoded.chats
                .filter(\.isLiveActive)
                .map(\.id)
        )
        let serverCompletedModById = Dictionary(
            decoded.chats.filter(\.isCompleted).map { ($0.id, $0.lastModifiedAt) },
            uniquingKeysWith: { _, last in last }
        )
        let serverReturnedIds = Set(decoded.chats.map(\.id)).union(decoded.recentChats.map(\.id))

        locallyStoppedChatIds = locallyStoppedChatIds.filter { _, ts in
            now.timeIntervalSince(ts) < 15.0
        }

        locallySeenCompletedAt = locallySeenCompletedAt.filter { id, ts in
            if liveActiveIds.contains(id) {
                locallySeenCompletedModAt.removeValue(forKey: id)
                pendingReadSyncChatIds.remove(id)
                return false
            }
            if let serverMod = serverCompletedModById[id], !serverMod.isEmpty {
                let isNewerTurn: Bool = {
                    if let sDate = Self.parseServerTimestamp(serverMod) {
                        // A turn is only genuinely newer if it completed AFTER the user marked this chat read (`ts`)
                        // AND after the previously recorded `seenMod` timestamp.
                        guard sDate > ts.addingTimeInterval(0.5) else { return false }
                        if let seenMod = locallySeenCompletedModAt[id],
                           let seenDate = Self.parseServerTimestamp(seenMod) {
                            return sDate > seenDate.addingTimeInterval(0.5)
                        }
                        return true
                    }
                    if let seenMod = locallySeenCompletedModAt[id], !seenMod.isEmpty {
                        return serverMod > seenMod && now.timeIntervalSince(ts) > 2.0
                    }
                    return false
                }()
                if isNewerTurn {
                    // Chat completed a brand-new turn after the user read the previous one
                    locallySeenCompletedModAt.removeValue(forKey: id)
                    pendingReadSyncChatIds.remove(id)
                    return false
                }
            }
            return pendingReadSyncChatIds.contains(id) || now.timeIntervalSince(ts) < completedGraceSeconds
        }
        locallySeenCompletedModAt = locallySeenCompletedModAt.filter { locallySeenCompletedAt[$0.key] != nil }

        locallyArchivedAt = locallyArchivedAt.filter { _, ts in
            now.timeIntervalSince(ts) < archivedGraceSeconds
        }
        locallyRestoredChats = locallyRestoredChats.filter { id, entry in
            !serverReturnedIds.contains(id) && now.timeIntervalSince(entry.at) < restoredGraceSeconds
        }
        locallyPinnedOverrides = locallyPinnedOverrides.filter { _, entry in
            now.timeIntervalSince(entry.at) < pinnedGraceSeconds
        }
        locallyColoredOverrides = locallyColoredOverrides.filter { _, entry in
            now.timeIntervalSince(entry.at) < pinnedGraceSeconds
        }
        locallyDoneOverrides = locallyDoneOverrides.filter { _, entry in
            now.timeIntervalSince(entry.at) < pinnedGraceSeconds
        }

        // If the user is actively viewing a chat that just transitioned to "completed",
        // auto-mark it seen so it never flashes green when navigating back.
        if let viewedId = currentlyViewedChatId,
           decoded.chats.contains(where: { $0.id == viewedId && $0.isCompleted }) {
            locallySeenCompletedAt[viewedId] = now
            if let mod = serverCompletedModById[viewedId] {
                locallySeenCompletedModAt[viewedId] = mod
            }
            sendReadReceipt(chatId: viewedId)
        }

        let archivedIds = Set(locallyArchivedAt.keys)
        let suppressedCompletedIds = Set(locallySeenCompletedAt.keys)
        let restoredOverrides = locallyRestoredChats
        let pinOverrides = locallyPinnedOverrides
        let colorOverrides = locallyColoredOverrides
        let queuedColors = pendingColorSyncByChatId

        let serverColorMap = Self.cleanColorMap(decoded.chatColors)
        updateServerColorState(from: serverColorMap)
        let effectiveServerColors: [String: String]? = serverColorMap
            ?? (hasReceivedServerChatColors ? serverChatColors : nil)

        let serverDoneMap = Self.cleanDoneMap(decoded.chatDone)
        updateServerDoneState(from: serverDoneMap)
        let effectiveServerDone: [String: Bool]? = serverDoneMap
            ?? (hasReceivedServerChatDone ? serverChatDone : nil)
        let doneOverrides = locallyDoneOverrides
        let queuedDone = pendingDoneSyncByChatId

        let serverPinned = decoded.pinnedChats ?? []
        let serverToday = decoded.todayChats ?? []
        let serverLabeled = decoded.labeledChats ?? []

        func applyOverrides(to item: WatchChatItem) -> WatchChatItem {
            var next = (item.isCompleted && suppressedCompletedIds.contains(item.id))
                ? Self.makeIdleCopy(of: item)
                : item
            if let ov = pinOverrides[next.id], next.pinned != ov.pinned {
                next = next.withPinned(ov.pinned)
            }
            if let queuedRaw = queuedColors[next.id] {
                let targetTag = ChatColorTag.from(queuedRaw)?.rawValue
                if next.resolvedColorTag?.rawValue != targetTag {
                    next = next.withColorTag(targetTag)
                }
            } else if let cov = colorOverrides[next.id] {
                if next.resolvedColorTag?.rawValue != cov.color {
                    next = next.withColorTag(cov.color)
                }
            } else if let effectiveServerColors {
                let targetTag = effectiveServerColors[next.id]
                if next.resolvedColorTag?.rawValue != targetTag {
                    next = next.withColorTag(targetTag)
                }
            }
            if let qDone = queuedDone[next.id] {
                if next.done != qDone { next = next.withDone(qDone) }
            } else if let dov = doneOverrides[next.id] {
                if next.done != dov.done { next = next.withDone(dov.done) }
            } else if let effectiveServerDone {
                let targetDone = (effectiveServerDone[next.id] == true)
                if next.done != targetDone { next = next.withDone(targetDone) }
            } else if !hasReceivedServerChatDone && persistedDoneBackup[next.id] == true {
                if !next.done { next = next.withDone(true) }
            }
            return next
        }

        let normalizedProjects: [WatchProjectGroup]? = decoded.projects?.compactMap { group -> WatchProjectGroup? in
            let nextChats = group.chats
                .filter { !archivedIds.contains($0.id) }
                .map { applyOverrides(to: $0) }
            let isNamedProject = !group.projectId.isEmpty && group.projectId != "outside-of-project"
            if nextChats.isEmpty && !isNamedProject && group.chats.contains(where: { archivedIds.contains($0.id) }) {
                return nil
            }
            let archivedRemovedCount = group.chats.count - nextChats.count
            let nextTotal = group.totalCount.map { max(nextChats.count, $0 - archivedRemovedCount) }
            return group.replacingChats(
                nextChats,
                activeCount: nextChats.filter(\.isLiveActive).count,
                totalCount: nextTotal
            )
        }

        let normalizedToday = serverToday
            .filter { !archivedIds.contains($0.id) }
            .map { applyOverrides(to: $0) }
        let normalizedLabeled = serverLabeled
            .filter { !archivedIds.contains($0.id) }
            .map { applyOverrides(to: $0) }
            .filter { $0.resolvedColorTag != nil }

        guard !suppressedCompletedIds.isEmpty || !archivedIds.isEmpty || !restoredOverrides.isEmpty || !pinOverrides.isEmpty || !colorOverrides.isEmpty || !queuedColors.isEmpty || effectiveServerColors != nil || !doneOverrides.isEmpty || !queuedDone.isEmpty || effectiveServerDone != nil || !persistedDoneBackup.isEmpty else {
            return (decoded.chats, decoded.recentChats, normalizedToday, serverPinned, normalizedLabeled, normalizedProjects)
        }

        var demotedFromActive: [WatchChatItem] = []
        let filteredActive = decoded.chats.compactMap { item -> WatchChatItem? in
            if archivedIds.contains(item.id) {
                return nil
            }
            if item.isCompleted && suppressedCompletedIds.contains(item.id) {
                demotedFromActive.append(applyOverrides(to: item))
                return nil
            }
            return applyOverrides(to: item)
        }

        var mergedRecent = decoded.recentChats
            .filter { !archivedIds.contains($0.id) }
            .map { applyOverrides(to: $0) }
        if !demotedFromActive.isEmpty {
            let existingRecentIds = Set(mergedRecent.map(\.id))
            for demoted in demotedFromActive where !existingRecentIds.contains(demoted.id) {
                mergedRecent = Self.insertChronologically(demoted, into: mergedRecent)
            }
        }
        if !restoredOverrides.isEmpty {
            let activeIdSet = Set(filteredActive.map(\.id))
            let existingRecentIds = Set(mergedRecent.map(\.id))
            let restoredToPrepend = restoredOverrides
                .filter { !archivedIds.contains($0.key) && !activeIdSet.contains($0.key) && !existingRecentIds.contains($0.key) }
                .sorted { $0.value.at > $1.value.at }
                .map { applyOverrides(to: $0.value.chat) }
            if !restoredToPrepend.isEmpty {
                mergedRecent = restoredToPrepend + mergedRecent
            }
        }

        var nextPinned = serverPinned
            .filter { item in
                guard !archivedIds.contains(item.id) else { return false }
                if let ov = pinOverrides[item.id], !ov.pinned { return false }
                return true
            }
            .map { applyOverrides(to: $0).withPinned(true) }

        // Prepend any chat optimistically pinned locally that hasn't landed in server payload yet
        let existingPinnedIds = Set(nextPinned.map(\.id))
        let locallyPinnedAdditions = pinOverrides
            .filter { $0.value.pinned && !archivedIds.contains($0.key) && !existingPinnedIds.contains($0.key) }
            .sorted { $0.value.at > $1.value.at }
        if !locallyPinnedAdditions.isEmpty {
            var lookup: [String: WatchChatItem] = chatByIdCache
            for g in normalizedProjects ?? [] {
                for c in g.chats { lookup[c.id] = c }
            }
            for c in mergedRecent { lookup[c.id] = c }
            for c in filteredActive { lookup[c.id] = c }
            var toPrepend: [WatchChatItem] = []
            for (cid, _) in locallyPinnedAdditions {
                if let found = lookup[cid] {
                    toPrepend.append(applyOverrides(to: found).withPinned(true))
                }
            }
            if !toPrepend.isEmpty {
                nextPinned = toPrepend + nextPinned
            }
        }

        var mergedToday = normalizedToday
        if !demotedFromActive.isEmpty {
            let existingTodayIds = Set(mergedToday.map(\.id))
            for demoted in demotedFromActive where !existingTodayIds.contains(demoted.id) {
                mergedToday = Self.insertChronologically(demoted, into: mergedToday)
            }
        }

        var nextLabeled = normalizedLabeled
        let existingLabeledIds = Set(nextLabeled.map(\.id))
        let locallyLabeledAdditions = colorOverrides
            .filter { $0.value.color != nil && !archivedIds.contains($0.key) && !existingLabeledIds.contains($0.key) }
            .sorted { $0.value.at > $1.value.at }
        if !locallyLabeledAdditions.isEmpty {
            var lookup: [String: WatchChatItem] = chatByIdCache
            for g in normalizedProjects ?? [] {
                for c in g.chats { lookup[c.id] = c }
            }
            for c in mergedRecent { lookup[c.id] = c }
            for c in filteredActive { lookup[c.id] = c }
            var toPrepend: [WatchChatItem] = []
            for (cid, entry) in locallyLabeledAdditions {
                if let found = lookup[cid], let color = entry.color {
                    toPrepend.append(applyOverrides(to: found).withColorTag(color))
                }
            }
            if !toPrepend.isEmpty {
                nextLabeled = toPrepend + nextLabeled
            }
        }

        return (filteredActive, mergedRecent, mergedToday, nextPinned, nextLabeled, normalizedProjects)
    }

    private func handlePhaseTransitions(sanitizedActive: [WatchChatItem], sanitizedRecent: [WatchChatItem]) {
        let activeIds = Set(sanitizedActive.map(\.id))
        if hasCompletedFirstPoll {
            let generator = UINotificationFeedbackGenerator()
            for chat in sanitizedActive {
                let prev = previousPhases[chat.id]
                if prev != chat.phase {
                    if chat.phase == "waitingForUser" {
                        generator.notificationOccurred(.warning)
                        if notifyOnWaiting {
                            postAgentNotification(chat: chat, isWaiting: true)
                        }
                    } else if chat.phase == "completed" && (prev == "running" || prev == "waitingForUser") {
                        let isSuppressed = isActivelyViewingChat(chat.id) || (locallyStoppedChatIds[chat.id] != nil)
                        if !isSuppressed {
                            generator.notificationOccurred(.success)
                            if notifyOnComplete {
                                postAgentNotification(chat: chat, isWaiting: false)
                            }
                        }
                    }
                }
            }
            // Also catch chats that transitioned from running/waiting directly to recentChats (idle)
            for (prevId, prevPhase) in previousPhases where (prevPhase == "running" || prevPhase == "waitingForUser") && !activeIds.contains(prevId) {
                if isActivelyViewingChat(prevId) || locallyStoppedChatIds[prevId] != nil {
                    continue
                }
                if let doneChat = sanitizedRecent.first(where: { $0.id == prevId }) {
                    generator.notificationOccurred(.success)
                    if notifyOnComplete {
                        postAgentNotification(chat: doneChat, isWaiting: false)
                    }
                }
            }
        }

        var nextPhases: [String: String] = [:]
        for chat in sanitizedActive {
            nextPhases[chat.id] = chat.phase
        }
        if previousPhases != nextPhases {
            previousPhases = nextPhases
            UserDefaults.standard.set(nextPhases, forKey: Self.savedPhasesKey)
        }
        hasCompletedFirstPoll = true
    }

    private func mergeRecentChats(
        freshRecent: [WatchChatItem],
        activeIds: Set<String>,
        serverFreshCount: Int
    ) -> [WatchChatItem] {
        let isFirstLiveMerge = !hasReceivedLiveStatusThisSession
        hasReceivedLiveStatusThisSession = true

        // If `boot_snapshot.json` restored >20 chats from an earlier session, drop that unverified tail
        // on the first live server sync so newly created chats never leave a gap in pagination offsets.
        if isFirstLiveMerge && hasRestoredUnverifiedBootRecentTail {
            hasRestoredUnverifiedBootRecentTail = false
            recentChatsNextOffset = serverFreshCount
            recentChatsReachedEnd = false
            return freshRecent
        }

        if recentChatsNextOffset == 0 && serverFreshCount > 0 {
            recentChatsNextOffset = serverFreshCount
        }

        if self.recentChats.count <= freshRecent.count {
            recentChatsNextOffset = max(recentChatsNextOffset, serverFreshCount)
            return freshRecent
        }
        let freshIds = Set(freshRecent.map(\.id))
        let archivedIds = Set(locallyArchivedAt.keys)
        let effectiveMap: [String: String]? = hasReceivedServerChatColors ? serverChatColors : nil
        let effectiveDoneMap: [String: Bool]? = hasReceivedServerChatDone ? serverChatDone : nil
        let preservedTail = self.recentChats
            .filter { !freshIds.contains($0.id) && !activeIds.contains($0.id) && !archivedIds.contains($0.id) }
            .map { rawItem -> WatchChatItem in
                var item = rawItem.isCompleted ? Self.makeIdleCopy(of: rawItem) : rawItem
                if let ov = locallyPinnedOverrides[item.id], item.pinned != ov.pinned {
                    item = item.withPinned(ov.pinned)
                }
                let targetColor = effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
                if item.resolvedColorTag?.rawValue != targetColor {
                    item = item.withColorTag(targetColor)
                }
                let targetDone = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveDoneMap)
                if item.done != targetDone {
                    item = item.withDone(targetDone)
                }
                return item
            }
        return freshRecent + preservedTail
    }

    private func sanitizeRecentPageItem(_ rawItem: WatchChatItem, effectiveColorMap: [String: String]?) -> WatchChatItem {
        var item = rawItem.isCompleted ? Self.makeIdleCopy(of: rawItem) : rawItem
        if let ov = locallyPinnedOverrides[item.id], item.pinned != ov.pinned {
            item = item.withPinned(ov.pinned)
        }
        let targetColor = effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveColorMap)
        if item.resolvedColorTag?.rawValue != targetColor {
            item = item.withColorTag(targetColor)
        }
        let effectiveDoneMap: [String: Bool]? = hasReceivedServerChatDone ? serverChatDone : nil
        let targetDone = effectiveIsDone(for: item.id, fallback: item.isDone, serverDone: effectiveDoneMap)
        if item.done != targetDone {
            item = item.withDone(targetDone)
        }
        return item
    }

    private func reconcileArchivedChatsColors() -> Bool {
        guard !archivedChats.isEmpty else { return false }
        let effectiveMap: [String: String]? = hasReceivedServerChatColors ? serverChatColors : nil
        let updated = archivedChats.map { item -> WatchChatItem in
            let targetColor = effectiveColorTag(for: item.id, fallback: item.colorTag, serverColors: effectiveMap)
            return item.resolvedColorTag?.rawValue != targetColor ? item.withColorTag(targetColor) : item
        }
        guard updated != archivedChats else { return false }
        archivedChats = updated
        return true
    }

    private func applySSEStatus(_ decoded: WatchStatusResponse, transport: BridgeTransport) {
        let resolvedIsCloud = (transport == .cloudFallback) || decoded.reportsCloudRuntime
        let effectiveTransport: BridgeTransport = resolvedIsCloud ? .cloudFallback : transport
        let runtimeChanged = (self.activeRuntimeIsCloud != resolvedIsCloud)
        resetRuntimeScopedSyncCaches(newRuntimeIsCloud: resolvedIsCloud)

        if resolvedIsCloud {
            if let tools = decoded.unavailableMacTools, !tools.isEmpty {
                if self.serverUnavailableMacTools != tools {
                    self.serverUnavailableMacTools = tools
                }
            }
            if cloudFallbackMode == .auto {
                startOfflineRendezvousStreamIfNeeded()
            }
        } else {
            stopOfflineRendezvousStream()
            if let advertisedCloud = decoded.cloudFallbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !advertisedCloud.isEmpty {
                let cleanCloud = normalizedBaseURL(from: advertisedCloud, defaultHTTPS: true)
                if !cleanCloud.isEmpty && self.cloudBaseURLString != cleanCloud {
                    self.cloudFallbackURL = cleanCloud
                }
            }
        }

        let wasConnected = self.isConnected
        let prevTransport = self.activeTransport
        self.consecutiveRefreshFailures = 0
        if !self.isConnected { self.isConnected = true }
        if self.activeTransport != effectiveTransport { self.activeTransport = effectiveTransport }
        self.lastWorkingTransport = effectiveTransport
        if self.lastError != nil { self.lastError = nil }
        if !wasConnected || prevTransport != effectiveTransport {
            self.mediaReloadToken &+= 1
        }

        guard shouldAcceptServerSnapshot(seq: decoded.seq, rawTimestamp: decoded.timestamp) else {
            flushPendingReadReceipts()
            return
        }

        let sanitized = sanitizeStatusPayload(decoded)
        let activeIds = Set(sanitized.activeChats.map(\.id))
        let nextRecent = mergeRecentChats(
            freshRecent: sanitized.recentChats,
            activeIds: activeIds,
            serverFreshCount: decoded.recentChats.count
        )
        let reportedTotal = decoded.recentChatsTotal ?? nextRecent.count
        let nextTotal = recentChatsReachedEnd ? nextRecent.count : max(reportedTotal, nextRecent.count)
        let nextHasMore = !recentChatsReachedEnd && (nextRecent.count < nextTotal)

        var changed = runtimeChanged
        if self.hostName != decoded.hostName { self.hostName = decoded.hostName; changed = true }
        if self.activeChats != sanitized.activeChats { self.activeChats = sanitized.activeChats; changed = true }
        if self.recentChats != nextRecent { self.recentChats = nextRecent; changed = true }
        if decoded.todayChats != nil && self.todayChats != sanitized.todayChats {
            self.todayChats = sanitized.todayChats
            changed = true
        }
        if decoded.pinnedChats != nil && self.pinnedChats != sanitized.pinnedChats {
            self.pinnedChats = sanitized.pinnedChats
            changed = true
        }
        if decoded.labeledChats != nil && self.labeledChats != sanitized.labeledChats {
            self.labeledChats = sanitized.labeledChats
            changed = true
        }
        if self.recentChatsTotal != nextTotal { self.recentChatsTotal = nextTotal; changed = true }
        if let agyTotal = decoded.antigravityRecentChatsTotal, self.antigravityRecentChatsTotal != agyTotal {
            self.antigravityRecentChatsTotal = agyTotal
            changed = true
        }
        if let ccTotal = decoded.claudeRecentChatsTotal, self.claudeRecentChatsTotal != ccTotal {
            self.claudeRecentChatsTotal = ccTotal
            changed = true
        }
        if let clients = decoded.clients, self.desktopClients != clients {
            self.desktopClients = clients
            changed = true
        }
        if let archivedTotal = decoded.archivedChatsTotal, self.archivedChatsTotal != archivedTotal {
            self.archivedChatsTotal = archivedTotal
        }
        if let lpCount = decoded.localPortsCount, self.localPortsCount != lpCount {
            self.localPortsCount = lpCount
            changed = true
        }
        if let dtCount = decoded.activeDevTunnelsCount, self.activeDevTunnelsCount != dtCount {
            self.activeDevTunnelsCount = dtCount
            changed = true
        }
        if let ccAvail = decoded.claudeCodeAvailable, self.claudeAvailable != ccAvail {
            self.claudeAvailable = ccAvail
            changed = true
        }
        if let ccModel = decoded.claudeCurrentModel, !ccModel.isEmpty, self.claudeCurrentModel != ccModel {
            self.claudeCurrentModel = ccModel
            changed = true
        }
        if let ccPerm = decoded.claudePermissionMode, !ccPerm.isEmpty, self.claudePermissionMode != ccPerm {
            self.claudePermissionMode = ccPerm
            changed = true
        }
        if UserDefaults.standard.object(forKey: Self.selectedLaunchEngineKey) == nil,
           let defEng = decoded.defaultEngine, !defEng.isEmpty {
            let parsed = AgentEngine.from(defEng)
            if self.selectedLaunchEngine != parsed {
                self.selectedLaunchEngine = parsed
            }
        }
        if !resolvedIsCloud,
           let rawMesh = decoded.tailscaleURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawMesh.isEmpty {
            let cleanMesh = normalizedBaseURL(from: rawMesh)
            if !cleanMesh.isEmpty && self.tailscaleAddress != cleanMesh {
                self.tailscaleAddress = cleanMesh
            }
        }
        if !resolvedIsCloud,
           let rawTunnel = decoded.tunnelURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           rawTunnel.hasPrefix("https://") {
            var cleanTunnel = rawTunnel
            while cleanTunnel.hasSuffix("/") { cleanTunnel.removeLast() }
            if !cleanTunnel.isEmpty && cleanTunnel != cloudBaseURLString && self.remoteURL != cleanTunnel {
                self.remoteURL = cleanTunnel
            }
        }
        if self.hasMoreRecentChats != nextHasMore { self.hasMoreRecentChats = nextHasMore }
        if recalculateDerivedCounts() { changed = true }
        if let projects = sanitized.projects, self.projects != projects { self.projects = projects; changed = true }
        if reconcileArchivedChatsColors() { changed = true }
        if let wtSeq = decoded.walkTalkSeq {
            WalkAndTalkSessionManager.shared.handleRemoteSeqUpdate(wtSeq)
        }
        lastSuccessfulStatusSyncAt = Date()
        observeRemotePhoneOpenRequest(decoded.phoneOpenRequest)

        if changed {
            if !serverFetchedChatsById.isEmpty {
                for c in sanitized.activeChats { serverFetchedChatsById.removeValue(forKey: c.id) }
                for c in sanitized.recentChats { serverFetchedChatsById.removeValue(forKey: c.id) }
            }
            rebuildChatLookupCache()
            LiveActivityManager.shared.sync(activeChats: sanitized.activeChats, hostName: decoded.hostName)
            persistStatusToDiskCache()
            syncSnapshotToSharedStore()
        }
        handlePhaseTransitions(sanitizedActive: sanitized.activeChats, sanitizedRecent: sanitized.recentChats)
        flushPendingReadReceipts()
        flushPendingColorSyncs()
    }

    func startBonjourDiscovery() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_antigravity-hud._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self else { return }
                var found: [DiscoveredMac] = []
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint {
                        let cleanHost = name
                            .replacingOccurrences(of: " ", with: "-")
                            .replacingOccurrences(of: "’", with: "")
                            .replacingOccurrences(of: "'", with: "")
                        let candidate = "\(cleanHost).local:17389"
                        found.append(DiscoveredMac(id: name, name: name, endpoint: candidate))
                    }
                }
                self.discoveredMacs = found
                let shouldPreemptBackToMac = (!self.isConnected || self.isUsingCloudFallback)
                    && self.cloudFallbackMode != .preferCloud
                if shouldPreemptBackToMac, let first = results.first {
                    self.resolveAndSwitchIfReachable(result: first)
                }
            }
        }

        // Without this the browser can die silently: when Local Network access is refused, NWBrowser
        // goes straight to .failed and `browseResultsChangedHandler` is simply never called again, so
        // the Macs section would sit there searching forever with nothing to find.
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .failed:
                    self.discoveryIssue = "Wi-Fi search stopped. If \(ProductName.display) has no Local Network access, turn it on in iPhone Settings."
                    // A failed browser never recovers. Dropping it lets the next foreground start a
                    // fresh one, which is what a user who just granted the permission expects.
                    self.browser = nil
                case .waiting:
                    self.discoveryIssue = "Waiting on the network. Check Wi-Fi, and Local Network access for \(ProductName.display) in iPhone Settings."
                case .ready:
                    self.discoveryIssue = nil
                case .cancelled:
                    self.browser = nil
                default:
                    break
                }
            }
        }

        // Stored before start, so a state update that lands immediately can never be overwritten by
        // this assignment and strand a dead browser behind the `browser == nil` guard above.
        self.browser = browser
        browser.start(queue: DispatchQueue(label: "com.solotounicorn.AntigravityRemote.Bonjour"))
    }

    private func resolveAndSwitchIfReachable(result: NWBrowser.Result) {
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let conn = NWConnection(to: result.endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remote = conn.currentPath?.remoteEndpoint,
                   case .hostPort(let host, let port) = remote,
                   case .ipv4(let ipv4) = host {
                    let hostStr = "\(ipv4)"
                    let addr = "\(hostStr):\(port.rawValue)"
                    Task { @MainActor in
                        guard let self,
                              (!self.isConnected || self.isUsingCloudFallback),
                              self.cloudFallbackMode != .preferCloud else { return }
                        if let testURL = URL(string: "http://\(addr)/api/ping"),
                           let (_, resp) = try? await self.lanSession.data(for: self.makeRequest(url: testURL)),
                           (resp as? HTTPURLResponse)?.statusCode == 200 {
                            self.hostAddress = addr
                            self.forceMacProbeOnNextRefresh = true
                            await self.refreshStatus()
                            if self.isConnected && !self.isUsingCloudFallback {
                                self.restartSSEStream()
                            }
                        }
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .utility))
    }

    // MARK: - Smart Dual-Mode Status Refresh (Happy-Eyeballs Parallel Race + Automatic Cloud Fallback)

    private struct StatusFetchAttempt: Sendable {
        let transport: BridgeTransport
        let base: String
        let decoded: WatchStatusResponse?
        let notModified: Bool
        let errorMessage: String?

        var isSuccess: Bool {
            decoded != nil || notModified
        }
    }

    private func fetchStatusCandidate(
        transport: BridgeTransport,
        base: String,
        useFastLAN: Bool,
        useQuickProbe: Bool = false
    ) async -> StatusFetchAttempt {
        guard let url = URL(string: "\(base)/api/status") else {
            return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: "Invalid address")
        }
        let reqTimeout: TimeInterval = useFastLAN ? 2.2 : (useQuickProbe ? 3.8 : 9.0)
        var req = makeRequest(url: url, timeout: reqTimeout)
        if hasReceivedLiveStatusThisSession, let tag = statusETagByBase[base], !tag.isEmpty {
            req.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }
        let activeSession: URLSession
        if useFastLAN {
            activeSession = lanSession
        } else if useQuickProbe {
            activeSession = macProbeSession
        } else {
            activeSession = session
        }
        let targetName = (transport == .cloudFallback) ? "Cloud runtime" : "Mac"
        do {
            let (data, response) = try await activeSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: "No response from \(targetName)")
            }
            if http.statusCode == 304 {
                markEndpointHealthy(base)
                return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: true, errorMessage: nil)
            }
            if http.statusCode == 401 {
                return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: "Access key mismatch — check Settings")
            }
            if Self.isGatewayOrMacSleepingStatus(http.statusCode) {
                markEndpointFailed(base)
                return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: "\(targetName) is offline or sleeping")
            }
            guard http.statusCode == 200 else {
                return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: "Server error (\(http.statusCode))")
            }
            if let newTag = http.value(forHTTPHeaderField: "ETag"), !newTag.isEmpty {
                statusETagByBase[base] = newTag
            }
            markEndpointHealthy(base)
            let decoded = try await Self.decodeInBackground(WatchStatusResponse.self, from: data)
            return StatusFetchAttempt(transport: transport, base: base, decoded: decoded, notModified: false, errorMessage: nil)
        } catch let urlErr as URLError {
            markEndpointFailed(base)
            let msg: String
            switch urlErr.code {
            case .notConnectedToInternet, .dataNotAllowed:
                msg = "No internet connection"
            case .cannotFindHost, .dnsLookupFailed:
                msg = "\(targetName) is offline or reconnecting"
            case .timedOut:
                msg = "Connection timed out"
            case .secureConnectionFailed, .serverCertificateUntrusted:
                msg = "HTTPS connection error — retrying"
            default:
                msg = "Cannot reach \(targetName)"
            }
            return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: msg)
        } catch {
            markEndpointFailed(base)
            return StatusFetchAttempt(transport: transport, base: base, decoded: nil, notModified: false, errorMessage: "Cannot reach \(targetName)")
        }
    }

    func refreshStatus() async {
        if let existing = inFlightRefreshTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performRefreshStatus()
        }
        inFlightRefreshTask = task
        await task.value
        if inFlightRefreshTask == task {
            inFlightRefreshTask = nil
        }
    }

    private func performRefreshStatus() async {
        let gen = self.connectionGeneration
        let cloud = cloudBaseURLString
        let cloudAllowed = isCloudFallbackAllowed

        // Explicit Force-Cloud mode: talk directly to 24/7 Cloud runtime
        if cloudFallbackMode == .preferCloud && !cloud.isEmpty {
            let cloudAttempt = await fetchStatusCandidate(
                transport: .cloudFallback,
                base: cloud,
                useFastLAN: false
            )
            guard gen == self.connectionGeneration else { return }
            applyRefreshWinnerOrDisconnect(
                winningAttempt: cloudAttempt.isSuccess ? cloudAttempt : nil,
                lastFailureMessage: cloudAttempt.errorMessage ?? "Cannot reach Cloud runtime"
            )
            return
        }

        // Bootstrap live Mac tunnel URL via Encrypted Cloud Rendezvous if we have none saved yet
        if remoteBaseURLString.isEmpty {
            _ = await discoverAndApplyRendezvousEndpoint(force: false)
        }

        let lan = lanBaseURLString
        let mesh = effectiveTailscaleBaseURLString
        let remote = remoteBaseURLString
        var winningAttempt: StatusFetchAttempt?
        var lastFailureMessage = "Cannot reach Mac"

        // Fast Mac-wake preemption check while already running on Cloud Fallback:
        // Probe Mac LAN/Tailscale every cycle (2.2s cap) and Mac Internet Tunnel every 15s (3.8s cap)
        // so normal Cloud status polls never stall waiting 10s on a sleeping MacBook!
        if activeTransport == .cloudFallback && cloudFallbackMode == .auto && !forceMacProbeOnNextRefresh {
            if !mesh.isEmpty && !isEndpointInCooldown(mesh, window: 12.0) {
                let meshProbe = await fetchStatusCandidate(transport: .lan, base: mesh, useFastLAN: true)
                if meshProbe.isSuccess {
                    winningAttempt = meshProbe
                }
            }
            if winningAttempt == nil && isWiFiAvailable && !lan.isEmpty && !isEndpointInCooldown(lan, window: 12.0) {
                let lanProbe = await fetchStatusCandidate(transport: .lan, base: lan, useFastLAN: true)
                if lanProbe.isSuccess {
                    winningAttempt = lanProbe
                }
            }
            let now = Date()
            if winningAttempt == nil && now.timeIntervalSince(lastMacInternetProbeWhileOnCloudAt) >= 15.0 {
                lastMacInternetProbeWhileOnCloudAt = now
                if !remote.isEmpty && remote != cloud {
                    let remoteProbe = await fetchStatusCandidate(
                        transport: .internet,
                        base: remote,
                        useFastLAN: false,
                        useQuickProbe: true
                    )
                    if remoteProbe.isSuccess {
                        winningAttempt = remoteProbe
                    }
                }
                if winningAttempt == nil {
                    let discoveredNew = await discoverAndApplyRendezvousEndpoint(force: false)
                    let freshRemote = remoteBaseURLString
                    if discoveredNew && !freshRemote.isEmpty && freshRemote != remote && freshRemote != cloud {
                        let rotatedProbe = await fetchStatusCandidate(
                            transport: .internet,
                            base: freshRemote,
                            useFastLAN: false,
                            useQuickProbe: true
                        )
                        if rotatedProbe.isSuccess {
                            winningAttempt = rotatedProbe
                        }
                    }
                }
            }
            if winningAttempt == nil && !cloud.isEmpty {
                let cloudAttempt = await fetchStatusCandidate(
                    transport: .cloudFallback,
                    base: cloud,
                    useFastLAN: false
                )
                if cloudAttempt.isSuccess {
                    winningAttempt = cloudAttempt
                } else if let e = cloudAttempt.errorMessage {
                    lastFailureMessage = e
                }
            }
            guard gen == self.connectionGeneration else { return }
            applyRefreshWinnerOrDisconnect(
                winningAttempt: winningAttempt,
                lastFailureMessage: lastFailureMessage
            )
            return
        }

        forceMacProbeOnNextRefresh = false
        lastMacInternetProbeWhileOnCloudAt = Date()

        // Order Mac candidates: on cellular skip Wi-Fi LAN (while keeping Tailscale if active on iPhone);
        // on Wi-Fi prefer whichever Mac transport is healthy and worked last.
        var candidates: [(transport: BridgeTransport, base: String, useFastLAN: Bool)] = []
        let preferInternetOnWiFi = (activeTransport == .internet)
            || (activeTransport == .offline && lastWorkingTransport == .internet)
        let bestLocal = !mesh.isEmpty && (!isEndpointInCooldown(mesh) || lan.isEmpty) ? mesh : (isWiFiAvailable ? lan : "")

        if !isWiFiAvailable {
            if !mesh.isEmpty && !isEndpointInCooldown(mesh) {
                candidates.append((.lan, mesh, !remote.isEmpty || cloudAllowed))
            }
            if !remote.isEmpty && remote != cloud && remote != mesh {
                candidates.append((.internet, remote, false))
            }
        } else if preferInternetOnWiFi || isEndpointInCooldown(bestLocal) {
            if !remote.isEmpty && remote != cloud { candidates.append((.internet, remote, false)) }
            if !bestLocal.isEmpty && bestLocal != remote { candidates.append((.lan, bestLocal, true)) }
        } else {
            if !bestLocal.isEmpty { candidates.append((.lan, bestLocal, !remote.isEmpty || cloudAllowed)) }
            if !remote.isEmpty && remote != bestLocal && remote != cloud { candidates.append((.internet, remote, false)) }
        }

        if candidates.isEmpty && !cloudAllowed {
            guard gen == self.connectionGeneration else { return }
            if isConnected { isConnected = false }
            if activeTransport != .offline { activeTransport = .offline }
            // A brand new install lands here too, and telling it to wait for a Mac it was never
            // pointed at is a lie that never resolves.
            let nextErr = isUnpaired ? "No Mac paired yet" : "Waiting for Mac to come online..."
            if lastError != nextErr { lastError = nextErr }
            startOfflineRendezvousStreamIfNeeded()
            return
        }

        // Never use the 3.8s quick-probe timeout when already connected to Mac (prevents spurious drops on mobile 4G/5G);
        // only use quick-probe when currently offline so Cloud Fallback activates quickly if MacBook is genuinely asleep.
        let useQuickForRemote = cloudAllowed && !isConnected

        // Happy-Eyeballs across Mac candidates: give primary 150ms head start, then race secondary in parallel
        if candidates.count == 2 {
            let primary = candidates[0]
            let secondary = candidates[1]
            let raceResult: (winner: StatusFetchAttempt?, fallbackError: String) = await withTaskGroup(
                of: StatusFetchAttempt.self
            ) { group in
                group.addTask {
                    await self.fetchStatusCandidate(
                        transport: primary.transport,
                        base: primary.base,
                        useFastLAN: primary.useFastLAN,
                        useQuickProbe: useQuickForRemote && !primary.useFastLAN
                    )
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else {
                        return StatusFetchAttempt(transport: secondary.transport, base: secondary.base, decoded: nil, notModified: false, errorMessage: nil)
                    }
                    return await self.fetchStatusCandidate(
                        transport: secondary.transport,
                        base: secondary.base,
                        useFastLAN: secondary.useFastLAN,
                        useQuickProbe: useQuickForRemote && !secondary.useFastLAN
                    )
                }

                var errMsg = "Cannot reach Mac"
                for await attempt in group {
                    if attempt.isSuccess {
                        group.cancelAll()
                        return (attempt, errMsg)
                    }
                    if let e = attempt.errorMessage {
                        errMsg = e
                    }
                }
                return (nil, errMsg)
            }
            winningAttempt = raceResult.winner
            lastFailureMessage = raceResult.fallbackError
        } else if let primary = candidates.first {
            let attempt = await fetchStatusCandidate(
                transport: primary.transport,
                base: primary.base,
                useFastLAN: primary.useFastLAN,
                useQuickProbe: useQuickForRemote && !primary.useFastLAN
            )
            if attempt.isSuccess {
                winningAttempt = attempt
            } else if let e = attempt.errorMessage {
                lastFailureMessage = e
            }
        }

        // Hysteresis retry: if we had a live Mac connection and a single mobile packet drop occurred,
        // retry the primary Mac endpoint once after 450ms before failing over to Cloud or marking Offline.
        if winningAttempt == nil && isConnected && !activeRuntimeIsCloud,
           let retryBase = (!remote.isEmpty && remote != cloud) ? remote : candidates.first?.base {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard gen == self.connectionGeneration else { return }
            let retryTransport: BridgeTransport = (retryBase == remote) ? .internet : .lan
            let retryAttempt = await fetchStatusCandidate(
                transport: retryTransport,
                base: retryBase,
                useFastLAN: retryTransport == .lan,
                useQuickProbe: false
            )
            if retryAttempt.isSuccess {
                winningAttempt = retryAttempt
            } else if let e = retryAttempt.errorMessage {
                lastFailureMessage = e
            }
        }

        guard gen == self.connectionGeneration else { return }

        // If all known Mac endpoints failed (e.g. Quick Tunnel rotated its random trycloudflare.com URL),
        // automatically query the Encrypted Cloud Rendezvous beacon and immediately retry Mac!
        if winningAttempt == nil {
            if lastFailureMessage.contains("key mismatch")
                && !SharedBridgeStore.defaultBootstrapAuthToken.isEmpty
                && authToken != SharedBridgeStore.defaultBootstrapAuthToken {
                self.authToken = SharedBridgeStore.defaultBootstrapAuthToken
            }
            let triedBases = Set(candidates.map(\.base))
            let discoveredNew = await discoverAndApplyRendezvousEndpoint(force: false)
            guard gen == self.connectionGeneration else { return }

            let freshRemote = remoteBaseURLString
            let freshLAN = lanBaseURLString
            if discoveredNew || (!freshRemote.isEmpty && freshRemote != cloud && !triedBases.contains(freshRemote)) {
                if !freshRemote.isEmpty && freshRemote != cloud && !triedBases.contains(freshRemote) {
                    let retryAttempt = await fetchStatusCandidate(
                        transport: .internet,
                        base: freshRemote,
                        useFastLAN: false,
                        useQuickProbe: useQuickForRemote
                    )
                    if retryAttempt.isSuccess {
                        winningAttempt = retryAttempt
                        self.restartSSEStream()
                    } else if let e = retryAttempt.errorMessage {
                        lastFailureMessage = e
                    }
                }
                if winningAttempt == nil && isWiFiAvailable && !freshLAN.isEmpty && !triedBases.contains(freshLAN) {
                    let retryLAN = await fetchStatusCandidate(
                        transport: .lan,
                        base: freshLAN,
                        useFastLAN: true
                    )
                    if retryLAN.isSuccess {
                        winningAttempt = retryLAN
                        self.restartSSEStream()
                    }
                }
            }
        }

        guard gen == self.connectionGeneration else { return }

        // Hold an active Mac connection through 1 transient radio stall before switching runtimes to Cloud Fallback
        if winningAttempt == nil && isConnected && !activeRuntimeIsCloud && (isSSEConnected || consecutiveRefreshFailures == 0) {
            consecutiveRefreshFailures += 1
            return
        }

        // Transparent 24/7 Cloud Runtime Fallback when MacBook is asleep or powered off!
        if winningAttempt == nil && isCloudFallbackAllowed && !cloudBaseURLString.isEmpty {
            let cloudAttempt = await fetchStatusCandidate(
                transport: .cloudFallback,
                base: cloudBaseURLString,
                useFastLAN: false
            )
            if cloudAttempt.isSuccess {
                winningAttempt = cloudAttempt
            } else if let e = cloudAttempt.errorMessage {
                lastFailureMessage = "Mac asleep · \(e)"
            }
        }

        guard gen == self.connectionGeneration else { return }
        applyRefreshWinnerOrDisconnect(
            winningAttempt: winningAttempt,
            lastFailureMessage: lastFailureMessage
        )
    }

    private func applyRefreshWinnerOrDisconnect(
        winningAttempt: StatusFetchAttempt?,
        lastFailureMessage: String
    ) {
        guard let winner = winningAttempt, winner.isSuccess else {
            consecutiveRefreshFailures += 1
            if isConnected && (isSSEConnected || consecutiveRefreshFailures < 2) {
                return
            }
            let wasConnected = self.isConnected
            if self.isConnected { self.isConnected = false }
            if self.activeTransport != .offline { self.activeTransport = .offline }
            if self.lastError != lastFailureMessage { self.lastError = lastFailureMessage }
            if wasConnected {
                syncSnapshotToSharedStore(forceWidgetReload: true)
            }
            startOfflineRendezvousStreamIfNeeded()
            return
        }

        consecutiveRefreshFailures = 0

        if winner.notModified && winner.decoded == nil {
            let resolvedIsCloud = (winner.transport == .cloudFallback)
            let effectiveTransport: BridgeTransport = resolvedIsCloud ? .cloudFallback : winner.transport
            let wasConnected = self.isConnected
            let previousTransport = self.activeTransport
            if !self.isConnected { self.isConnected = true }
            if self.activeTransport != effectiveTransport { self.activeTransport = effectiveTransport }
            self.lastWorkingTransport = effectiveTransport
            if self.lastError != nil { self.lastError = nil }
            if !wasConnected || previousTransport != effectiveTransport {
                self.mediaReloadToken &+= 1
            }
            if previousTransport != effectiveTransport {
                self.restartSSEStream()
            }
            flushPendingReadReceipts()
            flushPendingColorSyncs()
            return
        }

        guard let decoded = winner.decoded else { return }

        let resolvedIsCloud = (winner.transport == .cloudFallback) || decoded.reportsCloudRuntime
        let effectiveTransport: BridgeTransport = resolvedIsCloud ? .cloudFallback : winner.transport
        let runtimeChanged = (self.activeRuntimeIsCloud != resolvedIsCloud)
        resetRuntimeScopedSyncCaches(newRuntimeIsCloud: resolvedIsCloud)

        if resolvedIsCloud {
            if let tools = decoded.unavailableMacTools, !tools.isEmpty {
                if self.serverUnavailableMacTools != tools {
                    self.serverUnavailableMacTools = tools
                }
            }
            if cloudFallbackMode == .auto {
                startOfflineRendezvousStreamIfNeeded()
            } else {
                stopOfflineRendezvousStream()
            }
        } else {
            stopOfflineRendezvousStream()
            if let advertisedCloud = decoded.cloudFallbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !advertisedCloud.isEmpty {
                let cleanCloud = normalizedBaseURL(from: advertisedCloud, defaultHTTPS: true)
                if !cleanCloud.isEmpty && self.cloudBaseURLString != cleanCloud {
                    self.cloudFallbackURL = cleanCloud
                }
            }
        }

        let previousTransport = self.activeTransport
        let wasConnected = self.isConnected
        let prevTransport = self.activeTransport
        self.consecutiveRefreshFailures = 0
        if !self.isConnected { self.isConnected = true }
        if self.activeTransport != effectiveTransport { self.activeTransport = effectiveTransport }
        self.lastWorkingTransport = effectiveTransport
        if self.lastError != nil { self.lastError = nil }
        if !wasConnected || prevTransport != effectiveTransport {
            self.mediaReloadToken &+= 1
        }
        if self.hostName != decoded.hostName { self.hostName = decoded.hostName }
        if !resolvedIsCloud,
           let rawMesh = decoded.tailscaleURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawMesh.isEmpty {
            let cleanMesh = normalizedBaseURL(from: rawMesh)
            if !cleanMesh.isEmpty && self.tailscaleAddress != cleanMesh {
                self.tailscaleAddress = cleanMesh
            }
        }
        if !resolvedIsCloud,
           let rawTunnel = decoded.tunnelURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           rawTunnel.hasPrefix("https://") {
            var cleanTunnel = rawTunnel
            while cleanTunnel.hasSuffix("/") { cleanTunnel.removeLast() }
            if !cleanTunnel.isEmpty && cleanTunnel != cloudBaseURLString && self.remoteURL != cleanTunnel {
                self.remoteURL = cleanTunnel
            }
        }
        if previousTransport != effectiveTransport || runtimeChanged {
            self.restartSSEStream()
        }

        guard shouldAcceptServerSnapshot(seq: decoded.seq, rawTimestamp: decoded.timestamp) else {
            flushPendingReadReceipts()
            return
        }

        let sanitized = sanitizeStatusPayload(decoded)
        let activeIds = Set(sanitized.activeChats.map(\.id))
        let nextRecent = mergeRecentChats(
            freshRecent: sanitized.recentChats,
            activeIds: activeIds,
            serverFreshCount: decoded.recentChats.count
        )
        let reportedTotal = decoded.recentChatsTotal ?? nextRecent.count
        let nextTotal = recentChatsReachedEnd ? nextRecent.count : max(reportedTotal, nextRecent.count)
        let nextHasMore = !recentChatsReachedEnd && (nextRecent.count < nextTotal)

        var snapshotChanged = runtimeChanged
        if self.activeChats != sanitized.activeChats { self.activeChats = sanitized.activeChats; snapshotChanged = true }
        if self.recentChats != nextRecent { self.recentChats = nextRecent; snapshotChanged = true }
        if decoded.todayChats != nil && self.todayChats != sanitized.todayChats {
            self.todayChats = sanitized.todayChats
            snapshotChanged = true
        }
        if decoded.pinnedChats != nil && self.pinnedChats != sanitized.pinnedChats {
            self.pinnedChats = sanitized.pinnedChats
            snapshotChanged = true
        }
        if decoded.labeledChats != nil && self.labeledChats != sanitized.labeledChats {
            self.labeledChats = sanitized.labeledChats
            snapshotChanged = true
        }
        if self.recentChatsTotal != nextTotal { self.recentChatsTotal = nextTotal; snapshotChanged = true }
        if let agyTotal = decoded.antigravityRecentChatsTotal, self.antigravityRecentChatsTotal != agyTotal {
            self.antigravityRecentChatsTotal = agyTotal
            snapshotChanged = true
        }
        if let ccTotal = decoded.claudeRecentChatsTotal, self.claudeRecentChatsTotal != ccTotal {
            self.claudeRecentChatsTotal = ccTotal
            snapshotChanged = true
        }
        if let clients = decoded.clients, self.desktopClients != clients {
            self.desktopClients = clients
            snapshotChanged = true
        }
        if let archivedTotal = decoded.archivedChatsTotal, self.archivedChatsTotal != archivedTotal {
            self.archivedChatsTotal = archivedTotal
        }
        if let lpCount = decoded.localPortsCount, self.localPortsCount != lpCount {
            self.localPortsCount = lpCount
            snapshotChanged = true
        }
        if let dtCount = decoded.activeDevTunnelsCount, self.activeDevTunnelsCount != dtCount {
            self.activeDevTunnelsCount = dtCount
            snapshotChanged = true
        }
        if let ccAvail = decoded.claudeCodeAvailable, self.claudeAvailable != ccAvail {
            self.claudeAvailable = ccAvail
            snapshotChanged = true
        }
        if let ccModel = decoded.claudeCurrentModel, !ccModel.isEmpty, self.claudeCurrentModel != ccModel {
            self.claudeCurrentModel = ccModel
            snapshotChanged = true
        }
        if let ccPerm = decoded.claudePermissionMode, !ccPerm.isEmpty, self.claudePermissionMode != ccPerm {
            self.claudePermissionMode = ccPerm
            snapshotChanged = true
        }
        if UserDefaults.standard.object(forKey: Self.selectedLaunchEngineKey) == nil,
           let defEng = decoded.defaultEngine, !defEng.isEmpty {
            let parsed = AgentEngine.from(defEng)
            if self.selectedLaunchEngine != parsed {
                self.selectedLaunchEngine = parsed
            }
        }
        if self.hasMoreRecentChats != nextHasMore { self.hasMoreRecentChats = nextHasMore }
        if let projects = sanitized.projects, self.projects != projects { self.projects = projects; snapshotChanged = true }
        if reconcileArchivedChatsColors() { snapshotChanged = true }
        if recalculateDerivedCounts() { snapshotChanged = true }
        if let wtSeq = decoded.walkTalkSeq {
            WalkAndTalkSessionManager.shared.handleRemoteSeqUpdate(wtSeq)
        }
        lastSuccessfulStatusSyncAt = Date()
        observeRemotePhoneOpenRequest(decoded.phoneOpenRequest)

        if snapshotChanged {
            if !serverFetchedChatsById.isEmpty {
                for c in sanitized.activeChats { serverFetchedChatsById.removeValue(forKey: c.id) }
                for c in nextRecent { serverFetchedChatsById.removeValue(forKey: c.id) }
            }
            rebuildChatLookupCache()
            persistStatusToDiskCache()
            scheduleTopChatsPrefetch()
            syncCredentialsToSharedStore()
            syncSnapshotToSharedStore()
        }

        if !self.hasRefreshedModelsThisSession || self.availableModels.isEmpty {
            self.hasRefreshedModelsThisSession = true
            Task { await self.fetchModels(forceRefresh: false) }
        }
        if !self.hasRefreshedAccountThisSession || self.accountStatus == nil {
            self.hasRefreshedAccountThisSession = true
            Task { await self.fetchAccountStatus(forceRefresh: false) }
        }
        if !self.hasSyncedColorTagsThisSession {
            self.hasSyncedColorTagsThisSession = true
            Task { await self.syncColorTagsBackupWithMac() }
        }
        if !self.hasSyncedDoneThisSession {
            self.hasSyncedDoneThisSession = true
            Task { await self.syncDoneStatesBackupWithMac() }
        }
        if !self.didRunStorageMaintenanceThisSession {
            self.didRunStorageMaintenanceThisSession = true
            self.scheduleStorageMaintenance()
        }

        handlePhaseTransitions(sanitizedActive: sanitized.activeChats, sanitizedRecent: sanitized.recentChats)
        flushPendingReadReceipts()
        flushPendingColorSyncs()
        LiveActivityManager.shared.sync(activeChats: sanitized.activeChats, hostName: decoded.hostName)
    }

    @discardableResult
    func loadMoreRecentChats(pageSize: Int = 50) async -> Bool {
        if let existing = inFlightLoadMoreRecentTask {
            return await existing.value
        }
        guard hasMoreRecentChats && !recentChatsReachedEnd else { return false }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performLoadMoreRecentChats(pageSize: pageSize)
        }
        inFlightLoadMoreRecentTask = task
        let ok = await task.value
        if inFlightLoadMoreRecentTask == task {
            inFlightLoadMoreRecentTask = nil
        }
        return ok
    }

    private func fetchRecentChatsPageWithFailover(
        offset: Int,
        limit: Int,
        query: String? = nil,
        engine: AgentEngine? = nil
    ) async -> RecentChatsPageResponse? {
        var candidates = readSyncCandidateBaseURLs()
        if candidates.isEmpty && remoteBaseURLString.isEmpty {
            _ = await discoverAndApplyRendezvousEndpoint(force: false)
            candidates = readSyncCandidateBaseURLs()
        }
        guard !candidates.isEmpty else { return nil }

        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for base in candidates {
            var comps = URLComponents(string: "\(base)/api/recent-chats")
            var items: [URLQueryItem] = [
                URLQueryItem(name: "offset", value: "\(max(0, offset))"),
                URLQueryItem(name: "limit", value: "\(max(1, min(limit, 200)))")
            ]
            if !trimmedQuery.isEmpty {
                items.append(URLQueryItem(name: "q", value: trimmedQuery))
            }
            if let engine {
                items.append(URLQueryItem(name: "engine", value: engine.rawValue))
            }
            comps?.queryItems = items
            guard let url = comps?.url else { continue }

            let isLAN = (base == lanBaseURLString && base != remoteBaseURLString)
            let useFastLAN = isLAN && candidates.count > 1
            let activeSession = useFastLAN ? lanSession : session
            let req = makeRequest(url: url, method: "GET", timeout: useFastLAN ? 2.5 : 10.0)
            do {
                let (data, response) = try await activeSession.data(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { continue }
                let decoded = try await Self.decodeInBackground(RecentChatsPageResponse.self, from: data)
                if !self.isConnected {
                    self.isConnected = true
                    self.lastError = nil
                }
                let isCloudBase = !cloudBaseURLString.isEmpty && base == cloudBaseURLString
                let winningTransport: BridgeTransport = isCloudBase ? .cloudFallback : (isLAN ? .lan : .internet)
                if self.activeTransport != winningTransport {
                    self.activeTransport = winningTransport
                    self.lastWorkingTransport = winningTransport
                }
                return decoded
            } catch {
                continue
            }
        }
        return nil
    }

    private func performLoadMoreRecentChats(pageSize: Int) async -> Bool {
        isLoadingMoreRecentChats = true
        defer { isLoadingMoreRecentChats = false }

        if hasRestoredUnverifiedBootRecentTail && !hasReceivedLiveStatusThisSession {
            await refreshStatus()
            guard hasMoreRecentChats && !recentChatsReachedEnd else {
                return true
            }
        }

        let baseCursor = recentChatsNextOffset > 0 ? recentChatsNextOffset : recentChats.count
        let overlap = baseCursor >= 4 ? 4 : 0
        var cursor = max(0, min(baseCursor, recentChats.count) - overlap)
        let fetchLimit = min(200, max(20, pageSize) + overlap)

        var existingIds = Set(recentChats.map(\.id)).union(activeChats.map(\.id))
        let archivedIds = Set(locallyArchivedAt.keys)
        let effectiveMap: [String: String]? = hasReceivedServerChatColors ? serverChatColors : nil
        var didAppendAny = false

        // Advance up to 4 hops if a page contained only already-loaded IDs so pagination never stalls.
        for _ in 0..<4 {
            guard let decoded = await fetchRecentChatsPageWithFailover(offset: cursor, limit: fetchLimit) else {
                lastRecentLoadFailed = true
                if didAppendAny {
                    rebuildChatLookupCache()
                    persistStatusToDiskCache()
                }
                return didAppendAny
            }

            let appended = decoded.chats
                .filter { !existingIds.contains($0.id) && !archivedIds.contains($0.id) }
                .map { sanitizeRecentPageItem($0, effectiveColorMap: effectiveMap) }

            cursor += decoded.chats.count
            recentChatsNextOffset = max(recentChatsNextOffset, cursor)

            if !appended.isEmpty {
                recentChats.append(contentsOf: appended)
                existingIds.formUnion(appended.map(\.id))
                didAppendAny = true
            }

            if !decoded.hasMore || decoded.chats.isEmpty {
                recentChatsReachedEnd = true
                hasMoreRecentChats = false
                recentChatsTotal = recentChats.count
                break
            } else {
                recentChatsTotal = max(decoded.total, recentChats.count)
                hasMoreRecentChats = true
                if didAppendAny {
                    break
                }
            }
        }

        lastRecentLoadFailed = false
        if didAppendAny {
            rebuildChatLookupCache()
            persistStatusToDiskCache()
        }
        return didAppendAny || recentChatsReachedEnd
    }

    func triggerRecentPaginationRetry() {
        recentPaginationRetryTick &+= 1
        Task { _ = await loadMoreRecentChats() }
    }

    func recentChatsTotal(for engine: AgentEngine?) -> Int {
        guard let engine else { return recentChatsTotal }
        if engineRecentFilter == engine, engineRecentTotal > 0 {
            return engineRecentTotal
        }
        switch engine {
        case .antigravity:
            return antigravityRecentChatsTotal ?? recentChats.filter { $0.resolvedEngine == .antigravity }.count
        case .claudeCode:
            return claudeRecentChatsTotal ?? recentChats.filter { $0.resolvedEngine == .claudeCode }.count
        }
    }

    func loadEngineRecentChats(engine: AgentEngine?, reset: Bool = true, pageSize: Int = 50) async {
        guard let engine else {
            engineRecentGeneration &+= 1
            engineRecentFilter = nil
            engineRecentNextOffset = 0
            if !engineRecentChats.isEmpty { engineRecentChats = [] }
            if engineRecentTotal != 0 { engineRecentTotal = 0 }
            if hasMoreEngineRecentChats { hasMoreEngineRecentChats = false }
            if isLoadingEngineRecentChats { isLoadingEngineRecentChats = false }
            return
        }

        if !reset {
            guard hasMoreEngineRecentChats, !isLoadingEngineRecentChats, engineRecentFilter == engine else {
                return
            }
        }

        let gen: Int
        let offset: Int
        if reset || engineRecentFilter != engine {
            engineRecentGeneration &+= 1
            gen = engineRecentGeneration
            engineRecentFilter = engine
            engineRecentNextOffset = 0
            offset = 0
        } else {
            gen = engineRecentGeneration
            offset = engineRecentNextOffset
        }

        isLoadingEngineRecentChats = true
        defer {
            if self.engineRecentGeneration == gen {
                self.isLoadingEngineRecentChats = false
            }
        }

        guard let decoded = await fetchRecentChatsPageWithFailover(offset: offset, limit: pageSize, engine: engine) else {
            return
        }
        guard self.engineRecentGeneration == gen else { return }

        let activeIds = Set(activeChats.map(\.id))
        let archivedIds = Set(locallyArchivedAt.keys)
        let effectiveMap: [String: String]? = hasReceivedServerChatColors ? serverChatColors : nil
        let sanitizedItems = decoded.chats
            .filter { $0.resolvedEngine == engine && !activeIds.contains($0.id) && !archivedIds.contains($0.id) }
            .map { sanitizeRecentPageItem($0, effectiveColorMap: effectiveMap) }

        engineRecentNextOffset = offset + decoded.chats.count
        if offset == 0 {
            engineRecentChats = sanitizedItems
        } else {
            let existing = Set(engineRecentChats.map(\.id))
            let newItems = sanitizedItems.filter { !existing.contains($0.id) }
            if !newItems.isEmpty {
                engineRecentChats.append(contentsOf: newItems)
            }
        }
        hasMoreEngineRecentChats = decoded.hasMore && !decoded.chats.isEmpty
        engineRecentTotal = hasMoreEngineRecentChats
            ? max(decoded.total, engineRecentChats.count)
            : engineRecentChats.count
        switch engine {
        case .antigravity:
            antigravityRecentChatsTotal = engineRecentTotal
        case .claudeCode:
            claudeRecentChatsTotal = engineRecentTotal
        }
        rebuildChatLookupCache()
    }

    func searchRecentChats(query: String, engine: AgentEngine? = nil, reset: Bool = true, pageSize: Int = 50) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            searchedRecentGeneration &+= 1
            searchedRecentQuery = ""
            searchedRecentEngine = nil
            searchedRecentNextOffset = 0
            if !searchedRecentChats.isEmpty { searchedRecentChats = [] }
            if searchedRecentTotal != 0 { searchedRecentTotal = 0 }
            if hasMoreSearchedRecentChats { hasMoreSearchedRecentChats = false }
            if isLoadingSearchedRecentChats { isLoadingSearchedRecentChats = false }
            return
        }

        if !reset {
            guard hasMoreSearchedRecentChats,
                  !isLoadingSearchedRecentChats,
                  searchedRecentQuery == trimmed,
                  searchedRecentEngine == engine else {
                return
            }
        }

        let gen: Int
        let offset: Int
        if reset || searchedRecentQuery != trimmed || searchedRecentEngine != engine {
            searchedRecentGeneration &+= 1
            gen = searchedRecentGeneration
            searchedRecentQuery = trimmed
            searchedRecentEngine = engine
            searchedRecentNextOffset = 0
            offset = 0
        } else {
            gen = searchedRecentGeneration
            offset = searchedRecentNextOffset
        }

        isLoadingSearchedRecentChats = true
        defer {
            if self.searchedRecentGeneration == gen {
                self.isLoadingSearchedRecentChats = false
            }
        }

        guard let decoded = await fetchRecentChatsPageWithFailover(offset: offset, limit: pageSize, query: trimmed, engine: engine) else {
            return
        }
        guard self.searchedRecentGeneration == gen else { return }

        let activeIds = Set(activeChats.map(\.id))
        let archivedIds = Set(locallyArchivedAt.keys)
        let effectiveMap: [String: String]? = hasReceivedServerChatColors ? serverChatColors : nil
        let sanitizedItems = decoded.chats
            .filter { !activeIds.contains($0.id) && !archivedIds.contains($0.id) }
            .map { sanitizeRecentPageItem($0, effectiveColorMap: effectiveMap) }

        searchedRecentNextOffset = offset + decoded.chats.count
        if offset == 0 {
            searchedRecentChats = sanitizedItems
        } else {
            let existing = Set(searchedRecentChats.map(\.id))
            let newItems = sanitizedItems.filter { !existing.contains($0.id) }
            if !newItems.isEmpty {
                searchedRecentChats.append(contentsOf: newItems)
            }
        }
        hasMoreSearchedRecentChats = decoded.hasMore && !decoded.chats.isEmpty
        searchedRecentTotal = hasMoreSearchedRecentChats
            ? max(decoded.total, searchedRecentChats.count)
            : searchedRecentChats.count
        rebuildChatLookupCache()
    }

    // MARK: - Full-Text Search Over Every Chat (`GET /api/search`)

    private enum ChatSearchFetchOutcome {
        case success(ChatSearchResponse)
        /// Bridge reachable but the route does not exist on this Mac build.
        case unavailable
        case failed
    }

    /// Debounced entry point for the iPhone search field.
    ///
    /// Cancels the pending debounce and invalidates any in-flight request, so only
    /// the newest query can ever land in `chatSearchResults`.
    func scheduleChatSearch(
        query: String,
        engine: AgentEngine? = nil,
        source: String = "all",
        limit: Int = 40,
        debounceMs: UInt64 = 250
    ) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        chatSearchDebounceTask?.cancel()
        chatSearchDebounceTask = nil
        // One or zero characters would match nearly every chat: not worth a round trip.
        guard trimmed.count >= 2 else {
            clearChatSearch()
            return
        }
        if chatSearchQuery != trimmed {
            chatSearchQuery = trimmed
        }
        chatSearchDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            guard !Task.isCancelled else { return }
            await self?.searchChats(query: trimmed, engine: engine, source: source, limit: limit)
        }
    }

    /// Drops every search result and status flag without touching the chat lists,
    /// so clearing the field restores the previous list in the same update.
    func clearChatSearch() {
        chatSearchDebounceTask?.cancel()
        chatSearchDebounceTask = nil
        chatSearchGeneration &+= 1
        if !chatSearchQuery.isEmpty { chatSearchQuery = "" }
        if !chatSearchCompletedQuery.isEmpty { chatSearchCompletedQuery = "" }
        if !chatSearchResults.isEmpty { chatSearchResults = [] }
        if chatSearchError != nil { chatSearchError = nil }
        if isSearchingAllHistory { isSearchingAllHistory = false }
        if chatSearchTruncated { chatSearchTruncated = false }
        if chatSearchTookMs != 0 { chatSearchTookMs = 0 }
        if chatSearchUnavailable { chatSearchUnavailable = false }
    }

    /// Runs the full-text search immediately (no debounce). Works over the Mac
    /// bridge and the 24/7 cloud fallback through `readSyncCandidateBaseURLs()`.
    @discardableResult
    func searchChats(
        query: String,
        engine: AgentEngine? = nil,
        source: String = "all",
        limit: Int = 40
    ) async -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearChatSearch()
            return false
        }

        chatSearchGeneration &+= 1
        let gen = chatSearchGeneration
        if chatSearchQuery != trimmed { chatSearchQuery = trimmed }
        if !isSearchingAllHistory { isSearchingAllHistory = true }
        if chatSearchError != nil { chatSearchError = nil }
        defer {
            if self.chatSearchGeneration == gen {
                self.isSearchingAllHistory = false
            }
        }

        let outcome = await fetchChatSearchWithFailover(
            query: trimmed,
            engine: engine,
            source: source,
            limit: limit
        )
        // A newer query (or a clear) superseded this request while it was in flight.
        guard self.chatSearchGeneration == gen else { return false }

        switch outcome {
        case .success(let decoded):
            chatSearchUnavailable = false
            chatSearchResults = decoded.results.filter { !$0.chatId.isEmpty }
            chatSearchTookMs = decoded.tookMs
            chatSearchTruncated = decoded.truncated
            chatSearchCompletedQuery = trimmed
            chatSearchError = decoded.ok ? nil : "Search failed on the Mac"
            return decoded.ok
        case .unavailable:
            chatSearchUnavailable = true
            chatSearchResults = []
            chatSearchTookMs = 0
            chatSearchTruncated = false
            chatSearchCompletedQuery = trimmed
            chatSearchError = "This Mac build has no full history search yet"
            return false
        case .failed:
            chatSearchResults = []
            chatSearchTookMs = 0
            chatSearchTruncated = false
            chatSearchCompletedQuery = trimmed
            chatSearchError = isConnected ? "Could not reach full history search" : "Waiting for Mac..."
            return false
        }
    }

    /// LAN -> Tailscale -> Quick Tunnel -> cloud fallback, exactly like the other
    /// read paths. Deliberately does not touch `isConnected`, `activeTransport`
    /// or any ETag, so a failing search can never disturb `/api/status` polling.
    private func fetchChatSearchWithFailover(
        query: String,
        engine: AgentEngine?,
        source: String,
        limit: Int
    ) async -> ChatSearchFetchOutcome {
        var candidates = readSyncCandidateBaseURLs()
        if candidates.isEmpty, !baseURLString.isEmpty {
            candidates = [baseURLString]
        }
        guard !candidates.isEmpty else { return .failed }

        let lan = lanBaseURLString
        let mesh = effectiveTailscaleBaseURLString
        let remote = remoteBaseURLString
        let cleanSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        var sawRouteMissing = false

        for base in candidates {
            var comps = URLComponents(string: "\(base)/api/search")
            comps?.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: "\(max(1, min(limit, 100)))"),
                URLQueryItem(name: "engine", value: engine?.rawValue ?? "all"),
                URLQueryItem(name: "source", value: cleanSource.isEmpty ? "all" : cleanSource)
            ]
            guard let url = comps?.url else { continue }

            let isLAN = ((base == lan || base == mesh) && base != remote)
            let useFastLAN = isLAN && candidates.count > 1
            let activeSession = useFastLAN ? lanSession : session
            let req = makeRequest(url: url, method: "GET", timeout: useFastLAN ? 3.5 : 12.0)
            do {
                let (data, response) = try await activeSession.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 404 || http.statusCode == 501 {
                    sawRouteMissing = true
                    continue
                }
                guard http.statusCode == 200 else { continue }
                let decoded = try await Self.decodeInBackground(ChatSearchResponse.self, from: data)
                return .success(decoded)
            } catch {
                continue
            }
        }
        return sawRouteMissing ? .unavailable : .failed
    }

    /// Turns an openable hit into the same `WatchChatItem` the normal rows carry,
    /// so tapping a result reuses the existing chat navigation and fetch path
    /// instead of a second loader.
    @discardableResult
    func chatItem(forSearchHit hit: ChatSearchHit) -> WatchChatItem {
        if let existing = chat(byId: hit.chatId) {
            return existing
        }
        let stub = WatchChatItem(
            id: hit.chatId,
            title: hit.displayTitle,
            projectName: hit.displayProjectName,
            projectId: hit.projectId,
            stepCount: 0,
            activeSubagents: 0,
            currentAction: "",
            actionIcon: "bubble.left",
            phase: "idle",
            startedAt: hit.updatedAt,
            lastModifiedAt: hit.updatedAt,
            pendingQuestionText: nil,
            engine: hit.resolvedEngine.rawValue
        )
        deepLinkedChatsById[hit.chatId] = stub
        rebuildChatLookupCache()
        return stub
    }

    enum ChatStreamFetchResult {
        case updated(MessagesResponse)
        case notModified
        case failed
    }

    func fetchMessages(chatId: String, limit: Int = 12) async -> [WatchMessage] {
        (await fetchChatStream(chatId: chatId, limit: limit))?.messages ?? []
    }

    func fetchChatStream(chatId: String, limit: Int = 14) async -> MessagesResponse? {
        switch await fetchChatStreamDelta(chatId: chatId, limit: limit, useETag: false) {
        case .updated(let resp):
            return resp
        case .notModified, .failed:
            return nil
        }
    }

    /// Ultra-fast chat stream fetch using ETag (`If-None-Match` -> `304 Not Modified`),
    /// gzip compression, background JSON decoding, LAN <-> Quick Tunnel failover, and RAM + upgrade-safe Disk caching.
    func fetchChatStreamDelta(chatId: String, limit: Int = 14, useETag: Bool = true, isPrefetch: Bool = false) async -> ChatStreamFetchResult {
        let prefetchParam = isPrefetch ? "&prefetch=1" : ""
        var candidates = readSyncCandidateBaseURLs()
        if candidates.isEmpty, !baseURLString.isEmpty {
            candidates = [baseURLString]
        }
        guard !candidates.isEmpty else {
            return .failed
        }

        let etagKey = "\(chatId):\(limit)"
        let resolvedETag = chatETags[etagKey] ?? (limit == 14 ? chatStreamsMemoryCache[chatId]?.etag : nil)

        let lan = lanBaseURLString
        let mesh = effectiveTailscaleBaseURLString
        let remote = remoteBaseURLString
        for candidateBase in candidates {
            guard let url = URL(string: "\(candidateBase)/api/chat/\(chatId)/messages?limit=\(limit)\(prefetchParam)") else {
                continue
            }
            let isLAN = ((candidateBase == lan || candidateBase == mesh) && candidateBase != remote)
            let useFastLAN = isLAN && candidates.count > 1
            let activeSession = useFastLAN ? lanSession : session
            var req = makeRequest(url: url, timeout: useFastLAN ? 2.2 : (isPrefetch ? 5.0 : 8.5))
            if useETag, let tag = resolvedETag, !tag.isEmpty {
                req.setValue(tag, forHTTPHeaderField: "If-None-Match")
            }
            do {
                let (data, response) = try await activeSession.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    continue
                }
                if http.statusCode == 304 {
                    markEndpointHealthy(candidateBase)
                    return .notModified
                }
                if Self.isGatewayOrMacSleepingStatus(http.statusCode) {
                    markEndpointFailed(candidateBase)
                    continue
                }
                guard http.statusCode == 200 else {
                    continue
                }
                markEndpointHealthy(candidateBase)
                let newTag = http.value(forHTTPHeaderField: "ETag")
                if let newTag, !newTag.isEmpty {
                    if chatETags[etagKey] != newTag {
                        chatETags[etagKey] = newTag
                        scheduleExtendedCachePersist()
                    }
                }
                let decoded = try await Self.decodeInBackground(MessagesResponse.self, from: data)
                if let serverChat = decoded.chat {
                    var didUpdateLookup = false
                    if deepLinkedChatsById[chatId] != serverChat {
                        deepLinkedChatsById[chatId] = serverChat
                        didUpdateLookup = true
                    }
                    if serverFetchedChatsById[chatId] != serverChat {
                        serverFetchedChatsById[chatId] = serverChat
                        didUpdateLookup = true
                    }
                    if didUpdateLookup {
                        rebuildChatLookupCache()
                    }
                }
                let stream = CachedChatStream(
                    messages: decoded.messages,
                    liveThinking: decoded.liveThinking,
                    liveTools: decoded.liveTools,
                    queuedMessages: decoded.queuedMessages,
                    pendingQuestions: decoded.pendingQuestions,
                    agentError: decoded.agentError,
                    etag: (limit == 14) ? (newTag ?? resolvedETag) : chatStreamsMemoryCache[chatId]?.etag,
                    savedAt: Date()
                )
                let previousCached = chatStreamsMemoryCache[chatId]
                storeStreamInMemoryCache(chatId: chatId, stream: stream)
                if previousCached?.messages != stream.messages
                    || previousCached?.pendingQuestions != stream.pendingQuestions
                    || previousCached?.agentError != stream.agentError
                    || previousCached?.queuedMessages != stream.queuedMessages
                    || previousCached?.etag != stream.etag {
                    persistChatStreamToDiskCache(chatId: chatId, stream: stream)
                }
                return .updated(decoded)
            } catch {
                markEndpointFailed(candidateBase)
                continue
            }
        }
        return .failed
    }

    func invalidateChatETag(for chatId: String) {
        chatETags = chatETags.filter { !$0.key.hasPrefix("\(chatId):") }
        if var existing = chatStreamsMemoryCache[chatId] {
            existing.etag = nil
            chatStreamsMemoryCache[chatId] = existing
        }
    }

    private func storeStreamInMemoryCache(chatId: String, stream: CachedChatStream) {
        guard !stream.messages.isEmpty || !(stream.pendingQuestions ?? []).isEmpty || stream.agentError != nil else { return }
        chatStreamsMemoryCache[chatId] = stream
        if let tag = stream.etag, !tag.isEmpty, chatETags["\(chatId):14"] == nil {
            chatETags["\(chatId):14"] = tag
        }
        chatMessagesLRUOrder.removeAll { $0 == chatId }
        chatMessagesLRUOrder.append(chatId)
        if chatMessagesLRUOrder.count > 60, let evicted = chatMessagesLRUOrder.first {
            chatMessagesLRUOrder.removeFirst()
            chatStreamsMemoryCache.removeValue(forKey: evicted)
        }
    }

    /// Silently warms up RAM cache from disk for Pinned + Active + Recent chats so tapping any chat is 0.0ms,
    /// and prefetches up to 3 active/pinned chats over the network in low-priority background tasks.
    private func scheduleTopChatsPrefetch() {
        var seen = Set<String>()
        var topIds: [String] = []
        for cid in (pinnedChats.prefix(10) + activeChats.prefix(6) + recentChats.prefix(12)).map(\.id) {
            if seen.insert(cid).inserted {
                topIds.append(cid)
            }
        }
        let diskWarmIds = topIds.filter { chatStreamsMemoryCache[$0] == nil }
        if !diskWarmIds.isEmpty {
            Self.cacheQueue.async(qos: .userInitiated) { [weak self] in
                let decoder = JSONDecoder()
                var loaded: [(String, CachedChatStream)] = []
                for cid in diskWarmIds {
                    let url = Self.chatCacheURL(for: cid)
                    if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                       let stream = try? decoder.decode(CachedChatStream.self, from: data),
                       (!stream.messages.isEmpty || !(stream.pendingQuestions ?? []).isEmpty) {
                        loaded.append((cid, stream))
                    }
                }
                guard !loaded.isEmpty else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for (cid, stream) in loaded where self.chatStreamsMemoryCache[cid] == nil {
                        self.storeStreamInMemoryCache(chatId: cid, stream: stream)
                    }
                }
            }
        }

        guard isConnected else { return }
        let netCandidates = (activeChats.prefix(3) + pinnedChats.prefix(2)).map(\.id)
        var uniqueNetIds: [String] = []
        var netSeen = Set<String>()
        for cid in netCandidates where netSeen.insert(cid).inserted && !prefetchedChatIds.contains(cid) {
            uniqueNetIds.append(cid)
        }
        for cid in uniqueNetIds.prefix(3) {
            prefetchedChatIds.insert(cid)
            Task(priority: .utility) { [weak self] in
                _ = await self?.fetchChatStreamDelta(chatId: cid, limit: 14, useETag: true, isPrefetch: true)
            }
        }
    }

    // MARK: - Upgrade-Safe Persistent Store (Application Support — Survives App & iOS Updates, 0ms Frame-0 Boot)

    private struct CachedBootSnapshot: Codable {
        var hostName: String
        var activeChats: [WatchChatItem]
        var recentChats: [WatchChatItem]
        var todayChats: [WatchChatItem]?
        var pinnedChats: [WatchChatItem]?
        var labeledChats: [WatchChatItem]?
        var archivedChats: [WatchChatItem]?
        var recentChatsTotal: Int
        var archivedChatsTotal: Int?
        var hasMoreArchivedChats: Bool?
        var projects: [WatchProjectGroup]
        var currentModel: String
        var availableModels: [WatchModelOption]?
        var slashCommands: [WatchSlashCommand]?
        var claudeCurrentModel: String?
        var claudeAvailableModels: [WatchModelOption]?
        var claudePermissionMode: String?
        var claudeSlashCommands: [WatchSlashCommand]?
        var localPortsCount: Int?
        var activeDevTunnelsCount: Int?

        enum CodingKeys: String, CodingKey {
            case hostName, activeChats, recentChats, todayChats, pinnedChats, labeledChats, archivedChats
            case recentChatsTotal, archivedChatsTotal, hasMoreArchivedChats
            case projects, currentModel, availableModels, slashCommands
            case claudeCurrentModel, claudeAvailableModels, claudePermissionMode, claudeSlashCommands
            case localPortsCount, activeDevTunnelsCount
        }

        init(
            hostName: String,
            activeChats: [WatchChatItem],
            recentChats: [WatchChatItem],
            todayChats: [WatchChatItem]?,
            pinnedChats: [WatchChatItem]?,
            labeledChats: [WatchChatItem]?,
            archivedChats: [WatchChatItem]?,
            recentChatsTotal: Int,
            archivedChatsTotal: Int?,
            hasMoreArchivedChats: Bool?,
            projects: [WatchProjectGroup],
            currentModel: String,
            availableModels: [WatchModelOption]?,
            slashCommands: [WatchSlashCommand]?,
            claudeCurrentModel: String? = nil,
            claudeAvailableModels: [WatchModelOption]? = nil,
            claudePermissionMode: String? = nil,
            claudeSlashCommands: [WatchSlashCommand]? = nil,
            localPortsCount: Int?,
            activeDevTunnelsCount: Int?
        ) {
            self.hostName = hostName
            self.activeChats = activeChats
            self.recentChats = recentChats
            self.todayChats = todayChats
            self.pinnedChats = pinnedChats
            self.labeledChats = labeledChats
            self.archivedChats = archivedChats
            self.recentChatsTotal = recentChatsTotal
            self.archivedChatsTotal = archivedChatsTotal
            self.hasMoreArchivedChats = hasMoreArchivedChats
            self.projects = projects
            self.currentModel = currentModel
            self.availableModels = availableModels
            self.slashCommands = slashCommands
            self.claudeCurrentModel = claudeCurrentModel
            self.claudeAvailableModels = claudeAvailableModels
            self.claudePermissionMode = claudePermissionMode
            self.claudeSlashCommands = claudeSlashCommands
            self.localPortsCount = localPortsCount
            self.activeDevTunnelsCount = activeDevTunnelsCount
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? "Mac"
            self.activeChats = try c.decodeIfPresent([WatchChatItem].self, forKey: .activeChats) ?? []
            self.recentChats = try c.decodeIfPresent([WatchChatItem].self, forKey: .recentChats) ?? []
            self.todayChats = try c.decodeIfPresent([WatchChatItem].self, forKey: .todayChats)
            self.pinnedChats = try c.decodeIfPresent([WatchChatItem].self, forKey: .pinnedChats)
            self.labeledChats = try c.decodeIfPresent([WatchChatItem].self, forKey: .labeledChats)
            self.archivedChats = try c.decodeIfPresent([WatchChatItem].self, forKey: .archivedChats)
            self.recentChatsTotal = try c.decodeIfPresent(Int.self, forKey: .recentChatsTotal) ?? self.recentChats.count
            self.archivedChatsTotal = try c.decodeIfPresent(Int.self, forKey: .archivedChatsTotal)
            self.hasMoreArchivedChats = try c.decodeIfPresent(Bool.self, forKey: .hasMoreArchivedChats)
            self.projects = try c.decodeIfPresent([WatchProjectGroup].self, forKey: .projects) ?? []
            self.currentModel = try c.decodeIfPresent(String.self, forKey: .currentModel) ?? ""
            self.availableModels = try c.decodeIfPresent([WatchModelOption].self, forKey: .availableModels)
            self.slashCommands = try c.decodeIfPresent([WatchSlashCommand].self, forKey: .slashCommands)
            self.claudeCurrentModel = try c.decodeIfPresent(String.self, forKey: .claudeCurrentModel)
            self.claudeAvailableModels = try c.decodeIfPresent([WatchModelOption].self, forKey: .claudeAvailableModels)
            self.claudePermissionMode = try c.decodeIfPresent(String.self, forKey: .claudePermissionMode)
            self.claudeSlashCommands = try c.decodeIfPresent([WatchSlashCommand].self, forKey: .claudeSlashCommands)
            self.localPortsCount = try c.decodeIfPresent(Int.self, forKey: .localPortsCount)
            self.activeDevTunnelsCount = try c.decodeIfPresent(Int.self, forKey: .activeDevTunnelsCount)
        }
    }

    private struct CachedExtendedSnapshot: Codable {
        var accountStatus: AccountStatusResponse?
        var analyticsByRange: [Int: AnalyticsResponse]?
        var localPorts: [LocalPortItem]?
        var chatETags: [String: String]?
        var endpointETags: [String: String]?

        enum CodingKeys: String, CodingKey {
            case accountStatus, analyticsByRange, localPorts, chatETags, endpointETags
        }

        init(
            accountStatus: AccountStatusResponse?,
            analyticsByRange: [Int: AnalyticsResponse]?,
            localPorts: [LocalPortItem]?,
            chatETags: [String: String]?,
            endpointETags: [String: String]?
        ) {
            self.accountStatus = accountStatus
            self.analyticsByRange = analyticsByRange
            self.localPorts = localPorts
            self.chatETags = chatETags
            self.endpointETags = endpointETags
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.accountStatus = try? c.decodeIfPresent(AccountStatusResponse.self, forKey: .accountStatus)
            self.analyticsByRange = try? c.decodeIfPresent([Int: AnalyticsResponse].self, forKey: .analyticsByRange)
            self.localPorts = try? c.decodeIfPresent([LocalPortItem].self, forKey: .localPorts)
            self.chatETags = try? c.decodeIfPresent([String: String].self, forKey: .chatETags)
            self.endpointETags = try? c.decodeIfPresent([String: String].self, forKey: .endpointETags)
        }
    }

    private struct PersistedReadSyncState: Codable {
        var seenCompletedEpochs: [String: Double]
        var seenCompletedModAt: [String: String]
        var pendingReadSyncChatIds: [String]
        var pendingColorSyncByChatId: [String: String]
        var colorTagsBackup: [String: String]
        var pendingDoneSyncByChatId: [String: Bool]
        var doneBackup: [String: Bool]

        init(
            seenCompletedEpochs: [String: Double] = [:],
            seenCompletedModAt: [String: String] = [:],
            pendingReadSyncChatIds: [String] = [],
            pendingColorSyncByChatId: [String: String] = [:],
            colorTagsBackup: [String: String] = [:],
            pendingDoneSyncByChatId: [String: Bool] = [:],
            doneBackup: [String: Bool] = [:]
        ) {
            self.seenCompletedEpochs = seenCompletedEpochs
            self.seenCompletedModAt = seenCompletedModAt
            self.pendingReadSyncChatIds = pendingReadSyncChatIds
            self.pendingColorSyncByChatId = pendingColorSyncByChatId
            self.colorTagsBackup = colorTagsBackup
            self.pendingDoneSyncByChatId = pendingDoneSyncByChatId
            self.doneBackup = doneBackup
        }

        enum CodingKeys: String, CodingKey {
            case seenCompletedEpochs, seenCompletedModAt, pendingReadSyncChatIds
            case pendingColorSyncByChatId, colorTagsBackup
            case pendingDoneSyncByChatId, doneBackup
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.seenCompletedEpochs = (try? c.decodeIfPresent([String: Double].self, forKey: .seenCompletedEpochs)) ?? [:]
            self.seenCompletedModAt = (try? c.decodeIfPresent([String: String].self, forKey: .seenCompletedModAt)) ?? [:]
            self.pendingReadSyncChatIds = (try? c.decodeIfPresent([String].self, forKey: .pendingReadSyncChatIds)) ?? []
            self.pendingColorSyncByChatId = (try? c.decodeIfPresent([String: String].self, forKey: .pendingColorSyncByChatId)) ?? [:]
            self.colorTagsBackup = (try? c.decodeIfPresent([String: String].self, forKey: .colorTagsBackup)) ?? [:]
            self.pendingDoneSyncByChatId = (try? c.decodeIfPresent([String: Bool].self, forKey: .pendingDoneSyncByChatId)) ?? [:]
            self.doneBackup = (try? c.decodeIfPresent([String: Bool].self, forKey: .doneBackup)) ?? [:]
        }
    }

    private static let cacheQueue = DispatchQueue(label: "com.solotounicorn.AntigravityRemote.DiskCache", qos: .userInitiated)

    /// Stored in `Application Support` so iOS NEVER purges startup snapshots or chat history during app/OS updates.
    nonisolated private static var cacheRootURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("AntigravityStore", isDirectory: true)
    }

    nonisolated private static var legacyCachesRootURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("AntigravityCache", isDirectory: true)
    }

    nonisolated private static var statusCacheURL: URL {
        cacheRootURL.appendingPathComponent("boot_snapshot.json")
    }

    nonisolated private static var extendedCacheURL: URL {
        cacheRootURL.appendingPathComponent("extended_cache.json")
    }

    nonisolated private static var syncStateURL: URL {
        cacheRootURL.appendingPathComponent("sync_state.json")
    }

    nonisolated private static var chatsCacheDirectoryURL: URL {
        cacheRootURL.appendingPathComponent("chats", isDirectory: true)
    }

    nonisolated private static func chatCacheURL(for chatId: String) -> URL {
        let safe = chatId.replacingOccurrences(of: "/", with: "_")
        return chatsCacheDirectoryURL.appendingPathComponent("chat_\(safe).json")
    }

    nonisolated private static func ensureExcludedFromBackup(_ dirURL: URL) {
        var url = dirURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    nonisolated private static func prepareStoreDirectoriesIfNeeded() {
        let fm = FileManager.default
        let root = cacheRootURL
        let chatsDir = chatsCacheDirectoryURL
        let mediaDir = mediaCacheRootURL
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: chatsDir.path) {
            try? fm.createDirectory(at: chatsDir, withIntermediateDirectories: true)
            ensureExcludedFromBackup(chatsDir)
        }
        if !fm.fileExists(atPath: mediaDir.path) {
            try? fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
            ensureExcludedFromBackup(mediaDir)
        }
    }

    /// Synchronously restores `sync_state.json` + `boot_snapshot.json` via memory-mapped I/O (< 2ms)
    /// so Frame 0 of the app already renders all chats, color tags, pins, projects, and model with zero flash.
    private func restoreBootSnapshotSync() {
        let now = Date()
        let maxSyncRetention: TimeInterval = 7 * 86400

        if let syncData = try? Data(contentsOf: Self.syncStateURL, options: .mappedIfSafe),
           let syncState = try? JSONDecoder().decode(PersistedReadSyncState.self, from: syncData) {
            let pendingSet = Set(syncState.pendingReadSyncChatIds.filter { !$0.isEmpty })
            var restoredSeenAt: [String: Date] = [:]
            for (cid, epoch) in syncState.seenCompletedEpochs where !cid.isEmpty {
                let d = Date(timeIntervalSince1970: epoch)
                if now.timeIntervalSince(d) < maxSyncRetention {
                    restoredSeenAt[cid] = d
                }
            }
            self.locallySeenCompletedAt = restoredSeenAt
            self.locallySeenCompletedModAt = syncState.seenCompletedModAt.filter { restoredSeenAt[$0.key] != nil }
            self.pendingReadSyncChatIds = pendingSet.filter { restoredSeenAt[$0] != nil }
            self.pendingColorSyncByChatId = syncState.pendingColorSyncByChatId
            self.persistedColorTagsBackup = syncState.colorTagsBackup
            self.serverChatColors = syncState.colorTagsBackup
            self.pendingDoneSyncByChatId = syncState.pendingDoneSyncByChatId
            self.persistedDoneBackup = syncState.doneBackup
            self.serverChatDone = syncState.doneBackup
        }

        if let draftData = try? Data(contentsOf: Self.draftsIndexURL, options: .mappedIfSafe),
           let loadedDrafts = try? JSONDecoder().decode([String: SavedChatDraft].self, from: draftData) {
            self.chatDrafts = loadedDrafts
            self.didRestoreDrafts = true
        }

        let bootCandidates = [
            Self.statusCacheURL,
            Self.legacyCachesRootURL.appendingPathComponent("status_snapshot.json")
        ]
        for candidateURL in bootCandidates {
            if let data = try? Data(contentsOf: candidateURL, options: .mappedIfSafe),
               let snap = try? JSONDecoder().decode(CachedBootSnapshot.self, from: data) {
                applyBootSnapshot(snap)
                break
            }
        }
    }

    private func applyBootSnapshot(_ snap: CachedBootSnapshot) {
        if !snap.hostName.isEmpty {
            self.hostName = snap.hostName
        }
        self.activeChats = snap.activeChats
        self.recentChats = snap.recentChats
        self.todayChats = snap.todayChats ?? []
        self.recentChatsNextOffset = snap.recentChats.count
        self.recentChatsReachedEnd = false
        self.hasRestoredUnverifiedBootRecentTail = snap.recentChats.count > 20
        self.pinnedChats = snap.pinnedChats ?? []
        self.labeledChats = snap.labeledChats ?? []
        if let archived = snap.archivedChats, !archived.isEmpty {
            self.archivedChats = archived
        }
        self.recentChatsTotal = max(snap.recentChatsTotal, snap.recentChats.count)
        self.hasMoreRecentChats = snap.recentChats.count < self.recentChatsTotal
        if let archTotal = snap.archivedChatsTotal {
            self.archivedChatsTotal = max(archTotal, self.archivedChats.count)
        }
        if let moreArch = snap.hasMoreArchivedChats {
            self.hasMoreArchivedChats = moreArch
        }
        self.projects = snap.projects
        if let lpCount = snap.localPortsCount {
            self.localPortsCount = lpCount
        }
        if let dtCount = snap.activeDevTunnelsCount {
            self.activeDevTunnelsCount = dtCount
        }
        if !snap.currentModel.isEmpty {
            self.currentModel = snap.currentModel
        }
        if let models = snap.availableModels, !models.isEmpty {
            self.availableModels = models
        }
        if let cmds = snap.slashCommands, !cmds.isEmpty {
            self.slashCommands = cmds
        }
        if let ccCur = snap.claudeCurrentModel, !ccCur.isEmpty {
            self.claudeCurrentModel = ccCur
        }
        if let ccModels = snap.claudeAvailableModels, !ccModels.isEmpty {
            self.claudeAvailableModels = ccModels
        }
        if let ccPerm = snap.claudePermissionMode, !ccPerm.isEmpty {
            self.claudePermissionMode = ccPerm
        }
        if let ccCmds = snap.claudeSlashCommands, !ccCmds.isEmpty {
            self.claudeSlashCommands = ccCmds
        }
        self.recalculateDerivedCounts()
        self.rebuildChatLookupCache()
    }

    private func restoreExtendedAndMigrateCacheAsync() {
        let needsMigration = !UserDefaults.standard.bool(forKey: Self.didMigrateCacheV2Key)
        let extURL = Self.extendedCacheURL
        let newBootURL = Self.statusCacheURL
        let legacyRoot = Self.legacyCachesRootURL
        let newChatsDir = Self.chatsCacheDirectoryURL
        let newMediaDir = Self.mediaCacheRootURL

        Self.cacheQueue.async(qos: .userInteractive) { [weak self] in
            Self.prepareStoreDirectoriesIfNeeded()

            if needsMigration {
                let fm = FileManager.default
                let legacyStatus = legacyRoot.appendingPathComponent("status_snapshot.json")
                if !fm.fileExists(atPath: newBootURL.path), fm.fileExists(atPath: legacyStatus.path) {
                    try? fm.copyItem(at: legacyStatus, to: newBootURL)
                }
                let legacyChatsDir = legacyRoot.appendingPathComponent("chats", isDirectory: true)
                if let chatFiles = try? fm.contentsOfDirectory(at: legacyChatsDir, includingPropertiesForKeys: nil) {
                    for file in chatFiles {
                        let dest = newChatsDir.appendingPathComponent(file.lastPathComponent)
                        if !fm.fileExists(atPath: dest.path) {
                            try? fm.copyItem(at: file, to: dest)
                        }
                    }
                }
                let legacyMediaDir = legacyRoot.appendingPathComponent("media", isDirectory: true)
                if let mediaFiles = try? fm.contentsOfDirectory(at: legacyMediaDir, includingPropertiesForKeys: nil) {
                    for file in mediaFiles {
                        let dest = newMediaDir.appendingPathComponent(file.lastPathComponent)
                        if !fm.fileExists(atPath: dest.path) {
                            try? fm.copyItem(at: file, to: dest)
                        }
                    }
                }
            }

            let loadedExt: CachedExtendedSnapshot? = {
                guard let data = try? Data(contentsOf: extURL, options: .mappedIfSafe) else { return nil }
                return try? JSONDecoder().decode(CachedExtendedSnapshot.self, from: data)
            }()

            Task { @MainActor [weak self] in
                guard let self else { return }
                if needsMigration {
                    UserDefaults.standard.set(true, forKey: Self.didMigrateCacheV2Key)
                }
                if let ext = loadedExt {
                    if self.accountStatus == nil, let acct = ext.accountStatus {
                        self.accountStatus = acct
                    }
                    if let map = ext.analyticsByRange, !map.isEmpty {
                        for (days, resp) in map where self.analyticsCacheByRange[days] == nil {
                            self.analyticsCacheByRange[days] = resp
                        }
                        if self.analytics == nil, let current = self.analyticsCacheByRange[self.analyticsRangeDays] {
                            self.analytics = current
                        }
                    }
                    if self.localPorts.isEmpty, let ports = ext.localPorts, !ports.isEmpty {
                        self.localPorts = ports
                    }
                    if let cTags = ext.chatETags {
                        for (k, v) in cTags where self.chatETags[k] == nil {
                            self.chatETags[k] = v
                        }
                    }
                    if let eTags = ext.endpointETags {
                        for (k, v) in eTags where self.endpointETags[k] == nil {
                            self.endpointETags[k] = v
                        }
                    }
                }
                self.scheduleTopChatsPrefetch()
            }
        }
    }

    private func makeBootSnapshot() -> CachedBootSnapshot {
        CachedBootSnapshot(
            hostName: hostName,
            activeChats: activeChats,
            recentChats: Array(recentChats.prefix(100)),
            todayChats: todayChats.isEmpty ? nil : Array(todayChats.prefix(150)),
            pinnedChats: pinnedChats,
            labeledChats: labeledChats.isEmpty ? nil : labeledChats,
            archivedChats: Array(archivedChats.prefix(40)),
            recentChatsTotal: recentChatsTotal,
            archivedChatsTotal: archivedChatsTotal,
            hasMoreArchivedChats: hasMoreArchivedChats,
            projects: projects,
            currentModel: currentModel,
            availableModels: availableModels.isEmpty ? nil : availableModels,
            slashCommands: slashCommands.isEmpty ? nil : slashCommands,
            claudeCurrentModel: claudeCurrentModel.isEmpty ? nil : claudeCurrentModel,
            claudeAvailableModels: claudeAvailableModels.isEmpty ? nil : claudeAvailableModels,
            claudePermissionMode: claudePermissionMode.isEmpty ? nil : claudePermissionMode,
            claudeSlashCommands: claudeSlashCommands.isEmpty ? nil : claudeSlashCommands,
            localPortsCount: localPortsCount,
            activeDevTunnelsCount: activeDevTunnelsCount
        )
    }

    private func makeExtendedSnapshot() -> CachedExtendedSnapshot {
        CachedExtendedSnapshot(
            accountStatus: accountStatus,
            analyticsByRange: analyticsCacheByRange.isEmpty ? nil : analyticsCacheByRange,
            localPorts: localPorts.isEmpty ? nil : Array(localPorts.prefix(40)),
            chatETags: chatETags.isEmpty ? nil : chatETags,
            endpointETags: endpointETags.isEmpty ? nil : endpointETags
        )
    }

    private func makeSyncStateSnapshot() -> PersistedReadSyncState {
        var epochs: [String: Double] = [:]
        epochs.reserveCapacity(locallySeenCompletedAt.count)
        for (cid, d) in locallySeenCompletedAt {
            epochs[cid] = d.timeIntervalSince1970
        }
        return PersistedReadSyncState(
            seenCompletedEpochs: epochs,
            seenCompletedModAt: locallySeenCompletedModAt,
            pendingReadSyncChatIds: Array(pendingReadSyncChatIds),
            pendingColorSyncByChatId: pendingColorSyncByChatId,
            colorTagsBackup: persistedColorTagsBackup,
            pendingDoneSyncByChatId: pendingDoneSyncByChatId,
            doneBackup: persistedDoneBackup
        )
    }

    private func persistStatusToDiskCache(immediate: Bool = false) {
        statusDiskPersistTask?.cancel()
        let snap = makeBootSnapshot()
        if immediate {
            Self.cacheQueue.async {
                Self.prepareStoreDirectoriesIfNeeded()
                if let data = try? JSONEncoder().encode(snap) {
                    try? data.write(to: Self.statusCacheURL, options: .atomic)
                }
            }
            return
        }
        statusDiskPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, let self else { return }
            let latest = self.makeBootSnapshot()
            Self.cacheQueue.async {
                Self.prepareStoreDirectoriesIfNeeded()
                if let data = try? JSONEncoder().encode(latest) {
                    try? data.write(to: Self.statusCacheURL, options: .atomic)
                }
            }
        }
    }

    private func scheduleExtendedCachePersist(immediate: Bool = false) {
        extendedCachePersistTask?.cancel()
        if immediate {
            let ext = makeExtendedSnapshot()
            Self.cacheQueue.async {
                Self.prepareStoreDirectoriesIfNeeded()
                if let data = try? JSONEncoder().encode(ext) {
                    try? data.write(to: Self.extendedCacheURL, options: .atomic)
                }
            }
            return
        }
        extendedCachePersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, let self else { return }
            let ext = self.makeExtendedSnapshot()
            Self.cacheQueue.async {
                Self.prepareStoreDirectoriesIfNeeded()
                if let data = try? JSONEncoder().encode(ext) {
                    try? data.write(to: Self.extendedCacheURL, options: .atomic)
                }
            }
        }
    }

    private func scheduleSyncStatePersist(immediate: Bool = false) {
        syncStatePersistTask?.cancel()
        if immediate {
            let state = makeSyncStateSnapshot()
            Self.cacheQueue.async {
                Self.prepareStoreDirectoriesIfNeeded()
                if let data = try? JSONEncoder().encode(state) {
                    try? data.write(to: Self.syncStateURL, options: .atomic)
                }
            }
            return
        }
        syncStatePersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            let state = self.makeSyncStateSnapshot()
            Self.cacheQueue.async {
                Self.prepareStoreDirectoriesIfNeeded()
                if let data = try? JSONEncoder().encode(state) {
                    try? data.write(to: Self.syncStateURL, options: .atomic)
                }
            }
        }
    }

    /// Immediately flushes any pending debounced disk writes (drafts, boot snapshot, extended cache, sync state)
    /// when the app resigns active, enters background, or prepares for an update.
    func flushPendingDiskWrites() {
        if draftDiskPersistTask != nil {
            draftDiskPersistTask?.cancel()
            draftDiskPersistTask = nil
            persistDraftsToDisk(immediate: true)
        }
        if statusDiskPersistTask != nil {
            statusDiskPersistTask?.cancel()
            statusDiskPersistTask = nil
            persistStatusToDiskCache(immediate: true)
        }
        if extendedCachePersistTask != nil {
            extendedCachePersistTask?.cancel()
            extendedCachePersistTask = nil
            scheduleExtendedCachePersist(immediate: true)
        }
        if syncStatePersistTask != nil {
            syncStatePersistTask?.cancel()
            syncStatePersistTask = nil
            scheduleSyncStatePersist(immediate: true)
        }
    }

    /// Low-priority bounded LRU cleanup so disk storage stays compact and fast forever.
    private func scheduleStorageMaintenance() {
        let protectedChatIds = Set(
            pinnedChats.map(\.id)
                + activeChats.map(\.id)
                + recentChats.prefix(100).map(\.id)
                + archivedChats.prefix(30).map(\.id)
        )
        let chatsDir = Self.chatsCacheDirectoryURL
        let mediaDir = Self.mediaCacheRootURL
        Self.cacheQueue.async(qos: .background) {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.contentModificationDateKey]

            if let chatFiles = try? fm.contentsOfDirectory(at: chatsDir, includingPropertiesForKeys: keys),
               chatFiles.count > 180 {
                let sorted = chatFiles.sorted { lhs, rhs in
                    let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return lDate > rDate
                }
                for file in sorted.dropFirst(180) {
                    let name = file.deletingPathExtension().lastPathComponent
                    let rawId = name.hasPrefix("chat_") ? String(name.dropFirst(5)) : name
                    if !protectedChatIds.contains(rawId) {
                        try? fm.removeItem(at: file)
                    }
                }
            }

            if let mediaFiles = try? fm.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: keys),
               mediaFiles.count > 250 {
                let sorted = mediaFiles.sorted { lhs, rhs in
                    let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return lDate > rDate
                }
                for file in sorted.dropFirst(250) {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    /// Zero-latency RAM lookup for full chat stream (messages + live thinking + pending questions + ETag).
    func cachedChatStream(for chatId: String) -> CachedChatStream? {
        chatStreamsMemoryCache[chatId]
    }

    /// Zero-latency RAM lookup (no main-thread disk I/O).
    func cachedMessages(for chatId: String) -> [WatchMessage] {
        chatStreamsMemoryCache[chatId]?.messages ?? []
    }

    /// Async disk cache fallback for chats not yet in RAM (never blocks MainActor).
    func loadCachedChatStreamAsync(for chatId: String) async -> CachedChatStream? {
        if let inMem = chatStreamsMemoryCache[chatId],
           (!inMem.messages.isEmpty || !(inMem.pendingQuestions ?? []).isEmpty || inMem.agentError != nil) {
            return inMem
        }
        let primaryURL = Self.chatCacheURL(for: chatId)
        let safe = chatId.replacingOccurrences(of: "/", with: "_")
        let legacyURL = Self.legacyCachesRootURL
            .appendingPathComponent("chats", isDirectory: true)
            .appendingPathComponent("chat_\(safe).json")
        let loaded: CachedChatStream? = await Task.detached(priority: .userInitiated) {
            for candidate in [primaryURL, legacyURL] {
                if let data = try? Data(contentsOf: candidate, options: .mappedIfSafe),
                   let stream = try? JSONDecoder().decode(CachedChatStream.self, from: data),
                   (!stream.messages.isEmpty || !(stream.pendingQuestions ?? []).isEmpty || stream.agentError != nil) {
                    return stream
                }
            }
            return nil
        }.value
        if let loaded {
            storeStreamInMemoryCache(chatId: chatId, stream: loaded)
        }
        return loaded
    }

    func loadCachedMessagesAsync(for chatId: String) async -> [WatchMessage] {
        (await loadCachedChatStreamAsync(for: chatId))?.messages ?? []
    }

    private func persistChatStreamToDiskCache(chatId: String, stream: CachedChatStream) {
        guard !stream.messages.isEmpty || !(stream.pendingQuestions ?? []).isEmpty || stream.agentError != nil else { return }
        let url = Self.chatCacheURL(for: chatId)
        Self.cacheQueue.async {
            Self.prepareStoreDirectoriesIfNeeded()
            if let data = try? JSONEncoder().encode(stream) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - Persistent Outbox & Drafts (Never lose typed text or photos on disconnect)

    private static let outboxQueue = DispatchQueue(label: "com.solotounicorn.AntigravityRemote.Outbox", qos: .userInitiated)

    nonisolated private static var outboxRootURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("AntigravityOutbox", isDirectory: true)
    }

    nonisolated private static var outboxFilesURL: URL {
        outboxRootURL.appendingPathComponent("files", isDirectory: true)
    }

    nonisolated private static var outboxIndexURL: URL {
        outboxRootURL.appendingPathComponent("outbox.json")
    }

    nonisolated private static var draftsIndexURL: URL {
        outboxRootURL.appendingPathComponent("drafts.json")
    }

    private let outboxThumbCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 60
        return cache
    }()

    private func restoreOutboxAndDraftsAsync() {
        let outboxURL = Self.outboxIndexURL
        let draftsURL = Self.draftsIndexURL
        let filesURL = Self.outboxFilesURL
        Self.outboxQueue.async(qos: .userInteractive) { [weak self] in
            let fm = FileManager.default
            var loadedOutbox: [OutboxMessage]? = nil
            var outboxChanged = false
            if let data = try? Data(contentsOf: outboxURL),
               var loaded = try? JSONDecoder().decode([OutboxMessage].self, from: data) {
                for idx in loaded.indices where loaded[idx].status == .sending {
                    loaded[idx].status = .failed
                    loaded[idx].lastError = loaded[idx].unconfirmedRuntime == nil ? "Send interrupted" : OutboxNotice.interrupted
                    outboxChanged = true
                }
                loadedOutbox = loaded
            }
            var loadedDrafts: [String: SavedChatDraft]? = nil
            if let data = try? Data(contentsOf: draftsURL),
               let drafts = try? JSONDecoder().decode([String: SavedChatDraft].self, from: data) {
                loadedDrafts = drafts
            }
            if !fm.fileExists(atPath: filesURL.path) {
                try? fm.createDirectory(at: filesURL, withIntermediateDirectories: true)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let loadedOutbox {
                    if self.outboxMessages.isEmpty {
                        self.outboxMessages = loadedOutbox
                        self.rebuildFailedOutboxCache()
                    }
                    if outboxChanged {
                        self.persistOutboxToDisk()
                    }
                }
                if let loadedDrafts {
                    for (k, v) in loadedDrafts where self.chatDrafts[k] == nil {
                        self.chatDrafts[k] = v
                    }
                }
                self.didRestoreDrafts = true
            }
        }
    }

    private func persistOutboxToDisk() {
        rebuildFailedOutboxCache()
        let snapshot = outboxMessages
        Self.outboxQueue.async {
            try? FileManager.default.createDirectory(at: Self.outboxRootURL, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: Self.outboxIndexURL, options: .atomic)
            }
        }
    }

    private func persistDraftsToDisk(immediate: Bool = false) {
        draftDiskPersistTask?.cancel()
        let snapshot = chatDrafts
        if immediate {
            Self.outboxQueue.async {
                try? FileManager.default.createDirectory(at: Self.outboxRootURL, withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: Self.draftsIndexURL, options: .atomic)
                }
            }
            return
        }
        draftDiskPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            let latest = self.chatDrafts
            Self.outboxQueue.async {
                try? FileManager.default.createDirectory(at: Self.outboxRootURL, withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(latest) {
                    try? data.write(to: Self.draftsIndexURL, options: .atomic)
                }
            }
            self.cleanupOrphanedOutboxFiles()
        }
    }

    private func sanitizedDiskFileName(id: UUID, originalName: String) -> String {
        let safe = originalName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        return "\(id.uuidString)_\(safe)"
    }

    private func persistAttachmentToDisk(_ att: PendingAttachment) -> PersistedAttachmentRef {
        let fileName = sanitizedDiskFileName(id: att.id, originalName: att.name)
        let fileURL = Self.outboxFilesURL.appendingPathComponent(fileName)
        let data = att.data
        inMemoryAttachmentData[fileName] = data
        Self.outboxQueue.async {
            let fm = FileManager.default
            if !fm.fileExists(atPath: fileURL.path) {
                try? fm.createDirectory(at: Self.outboxFilesURL, withIntermediateDirectories: true)
                try? data.write(to: fileURL, options: .atomic)
            }
        }
        if let thumb = att.thumbnail {
            outboxThumbCache.setObject(thumb, forKey: fileName as NSString)
        }
        return PersistedAttachmentRef(
            id: att.id,
            name: att.name,
            fileNameOnDisk: fileName,
            byteCount: att.data.count
        )
    }

    func loadAttachmentData(for ref: PersistedAttachmentRef) -> Data? {
        if let inMem = inMemoryAttachmentData[ref.fileNameOnDisk] {
            return inMem
        }
        let url = Self.outboxFilesURL.appendingPathComponent(ref.fileNameOnDisk)
        return try? Data(contentsOf: url)
    }

    func outboxThumbnail(for ref: PersistedAttachmentRef) -> UIImage? {
        let key = ref.fileNameOnDisk as NSString
        if let cached = outboxThumbCache.object(forKey: key) {
            return cached
        }
        guard let data = loadAttachmentData(for: ref), let img = UIImage(data: data) else {
            return nil
        }
        outboxThumbCache.setObject(img, forKey: key)
        return img
    }

    func loadOutboxAttachments(for message: OutboxMessage) -> [PendingAttachment] {
        message.attachments.compactMap { ref in
            guard let data = loadAttachmentData(for: ref) else { return nil }
            let thumb = outboxThumbnail(for: ref)
            return PendingAttachment(id: ref.id, name: ref.name, data: data, thumbnail: thumb)
        }
    }

    private func cleanupOrphanedOutboxFiles() {
        var referenced = Set<String>()
        for msg in outboxMessages {
            for att in msg.attachments {
                referenced.insert(att.fileNameOnDisk)
            }
        }
        for draft in chatDrafts.values {
            for att in draft.attachments {
                referenced.insert(att.fileNameOnDisk)
            }
        }
        inMemoryAttachmentData = inMemoryAttachmentData.filter { referenced.contains($0.key) }
        Self.outboxQueue.async {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: Self.outboxFilesURL, includingPropertiesForKeys: nil) else {
                return
            }
            for url in items {
                if !referenced.contains(url.lastPathComponent) {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    func outboxMessages(for chatId: String) -> [OutboxMessage] {
        outboxMessages.filter { $0.chatId == chatId }
    }

    func failedOutboxCount(for chatId: String) -> Int {
        failedOutboxCountCache[chatId] ?? 0
    }

    var totalFailedOutboxCount: Int {
        failedOutboxCountCache.values.reduce(0, +)
    }

    func hasDraft(for chatId: String) -> Bool {
        guard let draft = chatDrafts[chatId] else { return false }
        return draft.hasAnySavedContent
    }

    func draftBadgeLabel(for chatId: String) -> String? {
        guard let draft = chatDrafts[chatId], draft.hasAnySavedContent else { return nil }
        let selectedCount = draft.selectedListItems.count
        let hasText = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (draft.slashCommandName?.isEmpty == false)
            || !draft.attachments.isEmpty
        if selectedCount > 0 && hasText {
            return "Draft · \(selectedCount) selected"
        }
        if selectedCount > 0 {
            return "\(selectedCount) selected"
        }
        return "Draft"
    }

    func draftPreviewSnippet(for chatId: String) -> String? {
        guard let draft = chatDrafts[chatId], draft.hasAnySavedContent else { return nil }
        let trimmed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cmd = draft.slashCommandName, !cmd.isEmpty {
            return trimmed.isEmpty ? "/\(cmd)" : "/\(cmd) \(trimmed)"
        }
        if !trimmed.isEmpty {
            return trimmed.replacingOccurrences(of: "\n", with: " ")
        }
        if let firstSel = draft.selectedListItems.first {
            let extra = draft.selectedListItems.count > 1 ? " (+\(draft.selectedListItems.count - 1))" : ""
            return "☑ \(firstSel.plainText)\(extra)"
        }
        if let firstWriteIn = draft.writeInByQuestion.values.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return firstWriteIn
        }
        if !draft.attachments.isEmpty {
            return "📎 \(draft.attachments.count) attachment\(draft.attachments.count == 1 ? "" : "s")"
        }
        return nil
    }

    struct UnsentNewChatDraftSummary: Identifiable, Equatable {
        let key: String
        let projectId: String
        let projectName: String
        let snippet: String
        let attachmentCount: Int
        let updatedAt: Date
        var id: String { key }
    }

    func unsentNewChatDrafts() -> [UnsentNewChatDraftSummary] {
        var out: [UnsentNewChatDraftSummary] = []
        for (key, draft) in chatDrafts where (key == "__new_chat__" || key.hasPrefix("__new_chat__:")) && draft.hasAnySavedContent {
            let pid: String = {
                if let explicit = draft.projectId, !explicit.isEmpty { return explicit }
                if key.hasPrefix("__new_chat__:") {
                    return String(key.dropFirst("__new_chat__:".count))
                }
                return "outside-of-project"
            }()
            let projName: String = {
                if pid.isEmpty || pid == "outside-of-project" { return "Global" }
                return projects.first(where: { $0.projectId == pid || $0.id == pid })?.name ?? "Project"
            }()
            let snippet = draftPreviewSnippet(for: key) ?? "Draft note"
            out.append(
                UnsentNewChatDraftSummary(
                    key: key,
                    projectId: pid,
                    projectName: projName,
                    snippet: snippet,
                    attachmentCount: draft.attachments.count,
                    updatedAt: draft.updatedAt
                )
            )
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    static func newChatDraftKey(for projectId: String) -> String {
        let normalized = projectId.isEmpty ? "outside-of-project" : projectId
        return "__new_chat__:\(normalized)"
    }

    struct LoadedChatDraftState {
        var text: String
        var slashCommandName: String?
        var projectId: String?
        var attachments: [PendingAttachment]
        var selectedListItems: [AGYSelectableListItem]
        var selectingMessageIds: Set<String>
        var selectedOptionsByQ: [Int: Set<Int>]
        var writeInByQ: [Int: String]
    }

    func saveChatState(
        chatId: String,
        projectId: String? = nil,
        text: String,
        slashCommandName: String? = nil,
        attachments: [PendingAttachment] = [],
        selectedListItems: [AGYSelectableListItem] = [],
        selectingMessageIds: Set<String> = [],
        selectedOptionsByQ: [Int: Set<Int>] = [:],
        writeInByQ: [Int: String] = [:],
        immediate: Bool = false
    ) {
        let cleanCmd = slashCommandName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCmd = (cleanCmd?.isEmpty == false) ? cleanCmd : nil
        var compactOptions: [Int: [Int]] = [:]
        for (qIdx, set) in selectedOptionsByQ where !set.isEmpty {
            compactOptions[qIdx] = set.sorted()
        }
        var compactWriteIn: [Int: String] = [:]
        for (qIdx, str) in writeInByQ where !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            compactWriteIn[qIdx] = str
        }
        let sortedSelectingIds = selectingMessageIds.sorted()
        let refs = attachments.map { persistAttachmentToDisk($0) }

        let draft = SavedChatDraft(
            chatId: chatId,
            projectId: projectId,
            text: text,
            slashCommandName: normalizedCmd,
            attachments: refs,
            selectedListItems: selectedListItems,
            selectingMessageIds: sortedSelectingIds,
            selectedOptionsByQuestion: compactOptions,
            writeInByQuestion: compactWriteIn,
            updatedAt: Date()
        )

        if !draft.hasAnySavedContent {
            if chatDrafts.removeValue(forKey: chatId) != nil {
                persistDraftsToDisk(immediate: immediate)
            }
            return
        }

        if let existing = chatDrafts[chatId],
           existing.text == draft.text,
           existing.slashCommandName == draft.slashCommandName,
           existing.projectId == draft.projectId,
           existing.attachments == draft.attachments,
           existing.selectedListItems == draft.selectedListItems,
           existing.selectingMessageIds == draft.selectingMessageIds,
           existing.selectedOptionsByQuestion == draft.selectedOptionsByQuestion,
           existing.writeInByQuestion == draft.writeInByQuestion {
            if immediate {
                persistDraftsToDisk(immediate: true)
            }
            return
        }

        chatDrafts[chatId] = draft
        persistDraftsToDisk(immediate: immediate)
    }

    func loadChatState(for chatId: String) -> LoadedChatDraftState {
        guard let draft = chatDrafts[chatId] else {
            return LoadedChatDraftState(
                text: "",
                slashCommandName: nil,
                projectId: nil,
                attachments: [],
                selectedListItems: [],
                selectingMessageIds: [],
                selectedOptionsByQ: [:],
                writeInByQ: [:]
            )
        }
        let attachments: [PendingAttachment] = draft.attachments.compactMap { ref in
            guard let data = loadAttachmentData(for: ref) else { return nil }
            let thumb = outboxThumbnail(for: ref)
            return PendingAttachment(id: ref.id, name: ref.name, data: data, thumbnail: thumb)
        }
        var optsByQ: [Int: Set<Int>] = [:]
        for (qIdx, arr) in draft.selectedOptionsByQuestion where !arr.isEmpty {
            optsByQ[qIdx] = Set(arr)
        }
        return LoadedChatDraftState(
            text: draft.text,
            slashCommandName: draft.slashCommandName,
            projectId: draft.projectId,
            attachments: attachments,
            selectedListItems: draft.selectedListItems,
            selectingMessageIds: Set(draft.selectingMessageIds),
            selectedOptionsByQ: optsByQ,
            writeInByQ: draft.writeInByQuestion
        )
    }

    func saveDraft(chatId: String, text: String, attachments: [PendingAttachment]) {
        let existing = chatDrafts[chatId]
        saveChatState(
            chatId: chatId,
            projectId: existing?.projectId,
            text: text,
            slashCommandName: existing?.slashCommandName,
            attachments: attachments,
            selectedListItems: existing?.selectedListItems ?? [],
            selectingMessageIds: Set(existing?.selectingMessageIds ?? []),
            selectedOptionsByQ: (existing?.selectedOptionsByQuestion ?? [:]).mapValues { Set($0) },
            writeInByQ: existing?.writeInByQuestion ?? [:]
        )
    }

    func loadDraft(for chatId: String) -> (text: String, attachments: [PendingAttachment]) {
        let state = loadChatState(for: chatId)
        return (state.text, state.attachments)
    }

    func clearDraft(for chatId: String, cleanupFiles: Bool = true) {
        guard chatDrafts.removeValue(forKey: chatId) != nil else { return }
        persistDraftsToDisk(immediate: true)
        if cleanupFiles {
            cleanupOrphanedOutboxFiles()
        }
    }

    /// `keepsDraft` is for messages written outside the chat, whose own unsent text has to stay.
    func enqueueOutboxMessage(
        chatId: String,
        projectId: String,
        text: String,
        attachments: [PendingAttachment],
        forceSend: Bool = false,
        keepsDraft: Bool = false
    ) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return nil }

        let refs = attachments.map { persistAttachmentToDisk($0) }
        let msg = OutboxMessage(
            id: UUID(),
            chatId: chatId,
            projectId: projectId,
            text: trimmed,
            attachments: refs,
            createdAt: Date(),
            status: .sending,
            lastError: nil,
            forceSend: forceSend
        )
        outboxMessages.append(msg)
        if !keepsDraft { clearDraft(for: chatId, cleanupFiles: false) }
        persistOutboxToDisk()
        if isChatDone(chatId) {
            Task { _ = await self.setChatDone(chatId: chatId, done: false) }
        }
        return msg.id
    }

    @discardableResult
    func sendOutboxMessage(id: UUID) async -> Bool {
        await attemptSendOutboxMessage(id: id)
    }

    @discardableResult
    func enqueueAndSend(
        chatId: String,
        projectId: String,
        text: String,
        attachments: [PendingAttachment],
        forceSend: Bool = false
    ) async -> Bool {
        guard let id = enqueueOutboxMessage(
            chatId: chatId,
            projectId: projectId,
            text: text,
            attachments: attachments,
            forceSend: forceSend
        ) else { return false }
        return await attemptSendOutboxMessage(id: id)
    }

    @discardableResult
    func retryOutboxMessage(id: UUID) async -> Bool {
        guard let idx = outboxMessages.firstIndex(where: { $0.id == id }) else { return false }
        guard outboxMessages[idx].status != .sending else { return false }
        outboxMessages[idx].status = .sending
        outboxMessages[idx].lastError = nil
        persistOutboxToDisk()
        return await attemptSendOutboxMessage(id: id)
    }

    var connectedRuntime: BridgeRuntime { isUsingCloudFallback ? .cloud : .mac }

    func canOfferCloud(for message: OutboxMessage) -> Bool {
        message.pin.offersCloud(
            isCloudAllowed: isCloudFallbackAllowed,
            isConnectedToMac: isConnected && !isUsingCloudFallback
        )
    }

    /// The person decided not to wait for the Mac, knowing that it may have the message already.
    @discardableResult
    func sendOutboxMessageToCloud(id: UUID) async -> Bool {
        guard let idx = outboxMessages.firstIndex(where: { $0.id == id }),
              outboxMessages[idx].status == .failed else { return false }
        let before = outboxMessages[idx].pin
        let cloudPin = OutboxPin.forCloud()
        outboxMessages[idx].pin = cloudPin
        outboxMessages[idx].status = .sending
        outboxMessages[idx].lastError = nil
        persistOutboxToDisk()
        if await deliverOutboxMessage(id: id, pinnedTo: .cloud, isFirstTryOfPin: true) { return true }
        guard let after = outboxMessages.firstIndex(where: { $0.id == id }) else { return false }
        outboxMessages[after].pin = before.afterFailedCloudSend(
            cloudPin: cloudPin,
            cloudMayHaveIt: outboxMessages[after].unconfirmedRuntime == .cloud
        )
        persistOutboxToDisk()
        return false
    }

    @discardableResult
    func retryAllFailedOutboxMessages(for chatId: String) async -> Int {
        let ids = outboxMessages
            .filter { $0.chatId == chatId && $0.status == .failed && $0.pin.canRetry(on: connectedRuntime) }
            .map(\.id)
        var sentCount = 0
        for id in ids {
            if await retryOutboxMessage(id: id) {
                sentCount += 1
            } else if !isConnected {
                break
            }
        }
        return sentCount
    }

    func removeOutboxMessage(id: UUID, cleanupFiles: Bool = true) {
        outboxMessages.removeAll { $0.id == id }
        persistOutboxToDisk()
        if cleanupFiles {
            cleanupOrphanedOutboxFiles()
        }
    }

    private func attemptSendOutboxMessage(id: UUID) async -> Bool {
        guard let msg = outboxMessages.first(where: { $0.id == id }) else { return false }

        // If currently offline, do one quick connectivity check before failing fast
        if !isConnected {
            await refreshStatus()
            if !isConnected {
                markOutboxFailed(id: id, error: "Cannot reach Mac")
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return false
            }
        }

        // If the app dies during the attempt, this is where the message may have arrived.
        setOutboxRuntime(id: id, msg.unconfirmedRuntime ?? connectedRuntime)
        return await deliverOutboxMessage(id: id, pinnedTo: msg.unconfirmedRuntime)
    }

    /// `pinnedTo` is the only runtime to try. `isFirstTryOfPin` means nothing was sent there yet, so a
    /// failure to connect leaves no doubt behind.
    private func deliverOutboxMessage(id: UUID, pinnedTo: BridgeRuntime?, isFirstTryOfPin: Bool = false) async -> Bool {
        guard let msg = outboxMessages.first(where: { $0.id == id }) else { return false }
        let key = msg.pin.key

        if !msg.attachments.isEmpty {
            var allOK = true
            var lastErr: String?
            var runtime = pinnedTo
            let wasInDoubt = pinnedTo != nil && !isFirstTryOfPin
            var isUnconfirmed = wasInDoubt
            for (index, ref) in msg.attachments.enumerated() {
                guard let data = loadAttachmentData(for: ref), !data.isEmpty else {
                    allOK = false
                    lastErr = "File \"\(ref.name)\" not found"
                    break
                }
                let isLast = (index == msg.attachments.count - 1)
                let action = SendAction(key: "\(key).\(index)", onlyRuntime: runtime, isUnconfirmed: wasInDoubt)
                let res = await uploadFile(
                    chatId: msg.chatId,
                    projectId: msg.projectId,
                    fileData: data,
                    filename: ref.name,
                    caption: isLast ? msg.text : "",
                    autoSend: isLast,
                    forceSend: isLast ? msg.forceSend : false,
                    action: action
                )
                // The files of one message are staged on one runtime.
                runtime = action.answeredBy ?? action.onlyRuntime
                isUnconfirmed = action.isUnconfirmed
                if !res.ok {
                    allOK = false
                    lastErr = res.error
                    break
                }
            }
            if allOK {
                removeOutboxMessage(id: id, cleanupFiles: true)
                return true
            } else {
                setOutboxRuntime(id: id, isUnconfirmed ? runtime : nil)
                markOutboxFailed(id: id, error: lastErr ?? "File upload failed")
                return false
            }
        } else {
            let action = SendAction(
                key: key,
                onlyRuntime: pinnedTo,
                isUnconfirmed: pinnedTo != nil && !isFirstTryOfPin
            )
            let res = await sendMessage(
                chatId: msg.chatId,
                projectId: msg.projectId,
                text: msg.text,
                forceSend: msg.forceSend ? true : nil,
                action: action
            )
            if res.ok {
                removeOutboxMessage(id: id, cleanupFiles: true)
                return true
            } else {
                setOutboxRuntime(id: id, action.isUnconfirmed ? action.onlyRuntime : nil)
                markOutboxFailed(id: id, error: res.error ?? "Failed to send")
                return false
            }
        }
    }

    private func setOutboxRuntime(id: UUID, _ runtime: BridgeRuntime?) {
        guard let idx = outboxMessages.firstIndex(where: { $0.id == id }),
              outboxMessages[idx].unconfirmedRuntime != runtime else { return }
        outboxMessages[idx].unconfirmedRuntime = runtime
        persistOutboxToDisk()
    }

    private func markOutboxFailed(id: UUID, error: String) {
        guard let idx = outboxMessages.firstIndex(where: { $0.id == id }) else { return }
        outboxMessages[idx].status = .failed
        outboxMessages[idx].lastError = error
        persistOutboxToDisk()
    }

    private let mediaImageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 80
        return cache
    }()

    nonisolated private static var mediaCacheRootURL: URL {
        cacheRootURL.appendingPathComponent("media", isDirectory: true)
    }

    private static func mediaDiskCacheURL(for key: String) -> URL {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return mediaCacheRootURL.appendingPathComponent(String(format: "img_%016llx.bin", hash))
    }

    private static func buildMediaURL(base: String, pathWithQuery: String) -> URL? {
        let joined = "\(base)\(pathWithQuery)"
        if let direct = URL(string: joined) {
            return direct
        }
        if let encoded = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            return URL(string: encoded)
        }
        return nil
    }

    /// Downloads (and 2-tier caches in RAM + Disk) an attached image from AntigravityHUD with Bearer auth,
    /// automatic LAN <-> Remote Tunnel failover, and external HTTPS image support.
    /// Image decoding & display preparation happen completely off the main thread.
    func fetchMediaImage(relativePath: String, maxWidth: Int? = 900) async -> UIImage? {
        let trimmedPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return nil }

        let isExternalHTTP = trimmedPath.hasPrefix("http://") || trimmedPath.hasPrefix("https://")
        let suffix: String
        if !isExternalHTTP, let maxWidth, maxWidth > 0 {
            suffix = trimmedPath.contains("?") ? "&maxWidth=\(maxWidth)" : "?maxWidth=\(maxWidth)"
        } else {
            suffix = ""
        }
        let fullPath = "\(trimmedPath)\(suffix)"
        let cacheKeyString = fullPath
        let cacheKey = cacheKeyString as NSString
        if let cached = mediaImageCache.object(forKey: cacheKey) {
            return cached
        }

        // Fast disk cache hit (off main thread!)
        let diskURL = Self.mediaDiskCacheURL(for: cacheKeyString)
        if let diskImage: UIImage = await Task.detached(priority: .userInitiated, operation: {
            guard let data = try? Data(contentsOf: diskURL),
                  let raw = UIImage(data: data) else { return nil }
            return raw.preparingForDisplay() ?? raw
        }).value {
            mediaImageCache.setObject(diskImage, forKey: cacheKey)
            return diskImage
        }

        var fetchedData: Data?
        if isExternalHTTP {
            guard let externalURL = URL(string: fullPath)
                ?? fullPath.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:)) else {
                return nil
            }
            var req = URLRequest(url: externalURL)
            req.timeoutInterval = 20.0
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               !data.isEmpty {
                fetchedData = data
            }
        } else {
            let lan = lanBaseURLString
            let mesh = effectiveTailscaleBaseURLString
            let remote = remoteBaseURLString
            let cloud = cloudBaseURLString

            func buildMediaCandidates() -> [String] {
                var list: [String] = []
                if cloudFallbackMode == .preferCloud, !cloud.isEmpty {
                    list.append(cloud)
                }
                for candidate in orderedMacCandidateBases() where !list.contains(candidate) {
                    list.append(candidate)
                }
                if !cloud.isEmpty && !list.contains(cloud) {
                    if activeTransport == .cloudFallback {
                        // Try Cloud first when on Cloud runtime, while still falling back to Mac for Mac-local `brain/` photos
                        list.removeAll { $0 == cloud }
                        list.insert(cloud, at: 0)
                    } else {
                        list.append(cloud)
                    }
                }
                return list
            }

            for attempt in 0..<2 where fetchedData == nil {
                if attempt == 1 {
                    try? await Task.sleep(nanoseconds: 550_000_000)
                }
                let candidateBases = buildMediaCandidates()
                for base in candidateBases {
                    guard let url = Self.buildMediaURL(base: base, pathWithQuery: fullPath) else { continue }
                    let isLAN = ((base == lan || base == mesh) && base != remote && base != cloud)
                    let useFastLAN = isLAN && candidateBases.count > 1
                    let reqTimeout: TimeInterval = useFastLAN ? 2.5 : 20.0
                    let activeSession = useFastLAN ? lanSession : session
                    do {
                        let (data, response) = try await activeSession.data(for: makeRequest(url: url, timeout: reqTimeout))
                        guard let http = response as? HTTPURLResponse else { continue }
                        if Self.isGatewayOrMacSleepingStatus(http.statusCode) {
                            markEndpointFailed(base)
                            continue
                        }
                        if http.statusCode == 200, !data.isEmpty {
                            markEndpointHealthy(base)
                            fetchedData = data
                            break
                        }
                    } catch {
                        markEndpointFailed(base)
                        continue
                    }
                }
            }
        }

        guard let data = fetchedData else { return nil }
        let mediaRoot = Self.mediaCacheRootURL
        let decodedImage: UIImage? = await Task.detached(priority: .userInitiated) {
            try? FileManager.default.createDirectory(at: mediaRoot, withIntermediateDirectories: true)
            try? data.write(to: diskURL, options: .atomic)
            guard let raw = UIImage(data: data) else { return nil }
            return raw.preparingForDisplay() ?? raw
        }.value
        guard let image = decodedImage else { return nil }
        mediaImageCache.setObject(image, forKey: cacheKey)
        return image
    }

    func slashCommands(for engine: AgentEngine) -> [WatchSlashCommand] {
        engine == .claudeCode ? claudeSlashCommands : slashCommands
    }

    func currentModel(for engine: AgentEngine) -> String {
        engine == .claudeCode ? claudeCurrentModel : currentModel
    }

    /// The chat's own model when it was started with one, the engine's default otherwise.
    func currentModel(forChat chatId: String, engine: AgentEngine) -> String {
        chatModels[chatId] ?? currentModel(for: engine)
    }

    func rememberModel(_ model: String, forChat chatId: String) {
        chatModels[chatId] = model
        UserDefaults.standard.set(try? JSONEncoder().encode(chatModels), forKey: ChatModelMemory.storageKey)
    }

    func fetchSlashCommands(projectId: String? = nil, engine: AgentEngine? = nil, forceRefresh: Bool = false) async {
        let projKey = projectId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cacheKey = "\(projKey)|\(engine?.rawValue ?? "both")"
        if !forceRefresh, let last = slashCommandsFetchedAt[cacheKey], Date().timeIntervalSince(last) < 60 {
            return
        }
        var comps = URLComponents(string: "\(baseURLString)/api/commands")
        var qItems: [URLQueryItem] = []
        if !projKey.isEmpty {
            qItems.append(URLQueryItem(name: "projectId", value: projKey))
        }
        if let engine {
            qItems.append(URLQueryItem(name: "engine", value: engine.rawValue))
        }
        if !qItems.isEmpty {
            comps?.queryItems = qItems
        }
        guard let url = comps?.url else { return }
        var req = makeRequest(url: url)
        let etagKey = "commands:\(cacheKey)"
        if !forceRefresh, !self.slashCommands.isEmpty, let tag = endpointETags[etagKey] {
            req.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 304 {
                slashCommandsFetchedAt[cacheKey] = Date()
                return
            }
            guard http.statusCode == 200 else { return }
            if let newTag = http.value(forHTTPHeaderField: "ETag"), !newTag.isEmpty {
                endpointETags[etagKey] = newTag
            }
            let decoded = try await Self.decodeInBackground(SlashCommandsResponse.self, from: data)
            slashCommandsFetchedAt[cacheKey] = Date()
            var changed = false
            if engine == .claudeCode || decoded.engine == "claude_code" {
                let ccList = decoded.claudeCommands ?? decoded.commands ?? []
                if !ccList.isEmpty && self.claudeSlashCommands != ccList {
                    self.claudeSlashCommands = ccList
                    changed = true
                }
            } else {
                if let list = decoded.commands, !list.isEmpty, self.slashCommands != list {
                    self.slashCommands = list
                    changed = true
                }
                if let ccList = decoded.claudeCommands, !ccList.isEmpty, self.claudeSlashCommands != ccList {
                    self.claudeSlashCommands = ccList
                    changed = true
                }
            }
            if changed {
                self.persistStatusToDiskCache()
            }
        } catch {
            // Keep default built-ins or last cached list on transient error
        }
    }

    func fetchModels(forceRefresh: Bool = false) async {
        let suffix = forceRefresh ? "?refresh=1" : ""
        guard let url = URL(string: "\(baseURLString)/api/models\(suffix)") else { return }
        var req = makeRequest(url: url)
        let etagKey = "models"
        if !forceRefresh, !self.availableModels.isEmpty, let tag = endpointETags[etagKey] {
            req.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 304 { return }
            guard http.statusCode == 200 else { return }
            if let newTag = http.value(forHTTPHeaderField: "ETag"), !newTag.isEmpty {
                endpointETags[etagKey] = newTag
            }
            let decoded = try await Self.decodeInBackground(ModelsResponse.self, from: data)
            var changed = false
            if let cur = decoded.currentModel, !cur.isEmpty, self.currentModel != cur {
                self.currentModel = cur
                changed = true
            }
            if let list = decoded.models, !list.isEmpty, self.availableModels != list {
                self.availableModels = list
                changed = true
            }
            if let ccAvail = decoded.claudeAvailable, self.claudeAvailable != ccAvail {
                self.claudeAvailable = ccAvail
                changed = true
            }
            if let ccCur = decoded.claudeCurrentModel, !ccCur.isEmpty, self.claudeCurrentModel != ccCur {
                self.claudeCurrentModel = ccCur
                changed = true
            }
            if let ccPerm = decoded.claudePermissionMode, !ccPerm.isEmpty, self.claudePermissionMode != ccPerm {
                self.claudePermissionMode = ccPerm
                changed = true
            }
            if let ccList = decoded.claudeModels, !ccList.isEmpty, self.claudeAvailableModels != ccList {
                self.claudeAvailableModels = ccList
                changed = true
            }
            if changed {
                self.persistStatusToDiskCache()
            }
        } catch {
            // Ignore transient network errors
        }
    }

    func fetchAccountStatus(forceRefresh: Bool = false) async {
        let suffix = forceRefresh ? "?refresh=1" : ""
        guard let url = URL(string: "\(baseURLString)/api/account\(suffix)") else { return }
        isLoadingAccount = true
        defer { isLoadingAccount = false }

        var req = makeRequest(url: url, timeout: 8.0)
        let etagKey = "account"
        if !forceRefresh, self.accountStatus != nil, let tag = endpointETags[etagKey] {
            req.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }

        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 304 {
                self.accountError = nil
                return
            }
            let decoded = try await Self.decodeInBackground(AccountStatusResponse.self, from: data)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), decoded.ok {
                if let newTag = http.value(forHTTPHeaderField: "ETag"), !newTag.isEmpty {
                    endpointETags[etagKey] = newTag
                }
                let changed = (self.accountStatus != decoded)
                self.accountStatus = decoded
                self.accountError = nil
                if changed {
                    self.scheduleExtendedCachePersist()
                    self.syncSnapshotToSharedStore(forceWidgetReload: true)
                }
            } else {
                self.accountError = decoded.error ?? "Account status unavailable"
            }
        } catch {
            if self.accountStatus == nil {
                self.accountError = "Could not load account status"
            }
        }
    }

    func selectDefaultEngine(_ engine: AgentEngine) async {
        if self.selectedLaunchEngine != engine {
            self.selectedLaunchEngine = engine
        }
        let body = try? JSONSerialization.data(withJSONObject: ["engine": engine.rawValue])
        _ = await performActionWithCloudFailover(
            pathAndQuery: "/api/engine/select",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: body,
            timeout: 6.0,
            allowCloudFallback: true
        )
    }

    func selectClaudePermissionMode(_ mode: String) async -> (ok: Bool, error: String?) {
        let clean = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return (false, "Empty permission mode") }
        self.claudePermissionMode = clean
        let fallbackModel = claudeCurrentModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "default"
            : claudeCurrentModel
        return await selectModel(fallbackModel, engine: .claudeCode, permissionMode: clean)
    }

    func selectModel(
        _ modelName: String,
        engine: AgentEngine = .antigravity,
        permissionMode: String? = nil
    ) async -> (ok: Bool, error: String?) {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty model name") }

        isSwitchingModel = true
        defer { isSwitchingModel = false }

        var payload: [String: Any] = [
            "model": trimmed,
            "engine": engine.rawValue
        ]
        if let permissionMode, !permissionMode.isEmpty {
            payload["permissionMode"] = permissionMode
        }
        let bodyData = try? JSONSerialization.data(withJSONObject: payload)

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: "/api/model/select",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: bodyData,
            timeout: 8.0,
            allowCloudFallback: true
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SelectModelResponse.self, from: res.data)
        if res.http.statusCode == 200, decoded?.ok == true {
            let updatedModel = (decoded?.currentModel?.isEmpty == false) ? decoded!.currentModel! : trimmed
            if engine == .claudeCode {
                self.claudeCurrentModel = updatedModel
                if let pm = decoded?.permissionMode, !pm.isEmpty {
                    self.claudePermissionMode = pm
                }
            } else {
                self.currentModel = updatedModel
            }
            self.endpointETags.removeValue(forKey: "models")
            self.persistStatusToDiskCache()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return (true, nil)
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, decoded?.error ?? "Failed to switch model")
        }
    }

    func sendMessage(
        chatId: String,
        projectId: String,
        text: String,
        model: String? = nil,
        forceSend: Bool? = nil,
        action: SendAction? = nil
    ) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty message") }

        var payload: [String: Any] = [
            "text": trimmed,
            "projectId": projectId
        ]
        let chatEngine = AgentEngine.from(chat(byId: chatId)?.engine, chatId: chatId)
        let chosenModel = (model ?? currentModel(forChat: chatId, engine: chatEngine)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosenModel.isEmpty {
            payload["model"] = chosenModel
        }
        if let forceSend {
            payload["forceSend"] = forceSend
        }
        let bodyData = try? JSONSerialization.data(withJSONObject: payload)

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: "/api/chat/\(chatId)/send",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: bodyData,
            timeout: 15.0,
            allowCloudFallback: true,
            action: action
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true {
            generator.notificationOccurred(.success)
            invalidateChatETag(for: chatId)
            Task { await self.refreshStatus() }
            return (true, nil)
        } else if res.usedCloud && res.http.statusCode == 404 {
            generator.notificationOccurred(.error)
            return (false, "MacBook is asleep and this thread exists only on Mac. Start a new Cloud chat or wake Mac.")
        } else {
            generator.notificationOccurred(.error)
            return (false, decoded?.error ?? "Failed to send")
        }
    }

    func cancelQueuedMessage(chatId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty message") }
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/cancel-queued") else {
            return (false, "Invalid URL")
        }

        let payload: [String: Any] = [
            "projectId": projectId,
            "text": trimmed
        ]

        var req = makeRequest(url: url, method: "POST", timeout: 10.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            let generator = UINotificationFeedbackGenerator()
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                generator.notificationOccurred(.success)
                invalidateChatETag(for: chatId)
                Task { await self.refreshStatus() }
                return (true, nil)
            } else {
                generator.notificationOccurred(.error)
                return (false, decoded?.error ?? "Failed to remove from queue")
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Cannot reach Mac")
        }
    }

    func sendQueuedMessageNow(chatId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty message") }
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/send-queued") else {
            return (false, "Invalid URL")
        }

        let payload: [String: Any] = [
            "projectId": projectId,
            "text": trimmed
        ]

        var req = makeRequest(url: url, method: "POST", timeout: 10.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            let generator = UINotificationFeedbackGenerator()
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                generator.notificationOccurred(.success)
                invalidateChatETag(for: chatId)
                Task { await self.refreshStatus() }
                return (true, nil)
            } else {
                generator.notificationOccurred(.error)
                return (false, decoded?.error ?? "Failed to force-send queued message")
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Cannot reach Mac")
        }
    }

    /// Sends one answer, once, naming the question it belongs to. `shownOnCloud` says which computer
    /// showed the question, for answers that start from a notification instead of an open chat.
    func answerQuestion(
        chatId: String,
        projectId: String,
        answers: [QuestionAnswerPayload],
        action: String = "submit",
        questionId: String?,
        shownOnCloud: Bool? = nil
    ) async -> QuestionApproval.Outcome {
        let outcome = await deliverAnswer(
            chatId: chatId,
            projectId: projectId,
            answers: answers,
            action: action,
            questionId: questionId,
            shownOnCloud: shownOnCloud
        )
        UINotificationFeedbackGenerator().notificationOccurred(outcome.isAccepted ? .success : .error)
        if outcome != .unreachable {
            invalidateChatETag(for: chatId)
            Task { await self.refreshStatus() }
        }
        return outcome
    }

    private func deliverAnswer(
        chatId: String,
        projectId: String,
        answers: [QuestionAnswerPayload],
        action: String,
        questionId: String?,
        shownOnCloud: Bool?
    ) async -> QuestionApproval.Outcome {
        guard let live = await reachableBaseForAnswer(shownOnCloud: shownOnCloud),
              let url = URL(string: "\(live.base)/api/chat/\(chatId)/answer") else {
            return .unreachable
        }
        if let shownOnCloud, shownOnCloud != live.isCloud { return .otherRuntime }

        let answersArray: [[String: Any]] = answers.map { item in
            [
                "optionIndices": item.optionIndices,
                "writeIn": item.writeIn,
                "skip": item.skip
            ]
        }
        var payload: [String: Any] = [
            "projectId": projectId,
            "action": action,
            "answers": answersArray
        ]
        if let questionId = QuestionApproval.cleanId(questionId) {
            payload["questionId"] = questionId
        }

        var req = makeRequest(url: url, method: "POST", timeout: 12.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            return QuestionApproval.outcome(
                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                ok: decoded?.ok == true,
                code: decoded?.code,
                error: decoded?.error
            )
        } catch {
            return QuestionApproval.outcome(forTransportError: error)
        }
    }

    /// A read that is safe to repeat finds the address that works right now. The answer itself must
    /// not be retried on a second address, the first one may already have delivered it.
    private func reachableBaseForAnswer(shownOnCloud: Bool?) async -> (base: String, isCloud: Bool)? {
        let path = "/api/ping"
        if shownOnCloud == true {
            // After a cold launch the app does not know yet that it was on the cloud, so ask it directly.
            let cloud = cloudBaseURLString
            guard !cloud.isEmpty, let url = URL(string: cloud + path),
                  let (_, response) = try? await session.data(for: makeRequest(url: url, timeout: 6.0)),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return (cloud, true)
        }
        guard let ping = await performActionWithCloudFailover(
            pathAndQuery: path,
            method: "GET",
            contentType: nil,
            timeout: 6.0,
            allowCloudFallback: false
        ), ping.http.statusCode == 200,
              let liveURL = ping.http.url?.absoluteString, liveURL.hasSuffix(path) else { return nil }
        return (String(liveURL.dropLast(path.count)), ping.usedCloud)
    }

    func openOnMac(chatId: String, projectId: String) async {
        if isUsingCloudFallback {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            let notice = "MacBook is offline — running in 24/7 Cloud"
            pairingNotice = notice
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if self.pairingNotice == notice {
                    self.pairingNotice = nil
                }
            }
            return
        }
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/open") else { return }
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["projectId": projectId])
        _ = try? await session.data(for: req)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func stopChat(chatId: String, projectId: String) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/stop") else {
            return (false, "Invalid URL")
        }
        var req = makeRequest(url: url, method: "POST", timeout: 10.0)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["projectId": projectId])

        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            let generator = UINotificationFeedbackGenerator()
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                self.locallyStoppedChatIds[chatId] = Date()
                generator.notificationOccurred(.success)
                invalidateChatETag(for: chatId)
                Task { await self.refreshStatus() }
                return (true, nil)
            } else {
                generator.notificationOccurred(.error)
                return (false, decoded?.error ?? "Failed to stop generation")
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Cannot reach Mac")
        }
    }

    func retryChat(chatId: String, projectId: String = "") async -> (ok: Bool, error: String?) {
        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else {
            return (false, "Invalid URL")
        }

        let resolvedProjectId = projectId.isEmpty
            ? (chat(byId: chatId)?.projectId ?? "")
            : projectId
        let bodyData = try? JSONSerialization.data(withJSONObject: ["projectId": resolvedProjectId])

        let path = "/api/chat/\(chatId)/retry"
        let action = sendMemory.action(pathAndQuery: path, body: bodyData)
        defer { if let action { sendMemory.settle(action) } }
        for base in candidates {
            guard let url = URL(string: "\(base)\(path)") else { continue }
            var req = makeRequest(url: url, method: "POST", timeout: 12.0)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData

            let hop = SendHop(request: req, runtime: runtime(of: base), session: session)
            if let (data, http) = await SendDelivery.run([hop], action: action).answer {
                let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
                if http.statusCode == 200, decoded?.ok == true {
                    if var cached = chatStreamsMemoryCache[chatId] {
                        cached.agentError = nil
                        cached.etag = nil
                        chatStreamsMemoryCache[chatId] = cached
                        persistChatStreamToDiskCache(chatId: chatId, stream: cached)
                    }
                    invalidateChatETag(for: chatId)
                    if let existing = chat(byId: chatId) {
                        let retrying = existing.withRetrying()
                        if let aIdx = activeChats.firstIndex(where: { $0.id == chatId }) {
                            activeChats[aIdx] = retrying
                        } else {
                            activeChats.insert(retrying, at: 0)
                        }
                        recentChats.removeAll { $0.id == chatId }
                        pinnedChats = pinnedChats.map { $0.id == chatId ? retrying : $0 }
                        projects = projects.map { group in
                            guard group.chats.contains(where: { $0.id == chatId }) else { return group }
                            let nextChats = group.chats.map { $0.id == chatId ? retrying : $0 }
                            return group.replacingChats(
                                nextChats,
                                activeCount: nextChats.filter(\.isLiveActive).count,
                                totalCount: group.totalCount
                            )
                        }
                        recalculateDerivedCounts()
                        rebuildChatLookupCache()
                        persistStatusToDiskCache()
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    Task { await self.refreshStatus() }
                    return (true, nil)
                }
            }
        }

        UINotificationFeedbackGenerator().notificationOccurred(.error)
        if action?.isUnconfirmed == true {
            return (false, "The retry may have started already. Check the chat before trying again.")
        }
        return (false, "Failed to retry — check connection to Mac")
    }

    func sendVoice(
        chatId: String,
        projectId: String,
        audioData: Data,
        lang: String = "en-US",
        command: String? = nil,
        transcribeOnly: Bool = false
    ) async -> (ok: Bool, text: String?, transcribedOnly: Bool, error: String?) {
        var comps = URLComponents()
        comps.path = "/api/chat/\(chatId)/voice"
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "lang", value: lang)
        ]
        if let command, !command.isEmpty {
            queryItems.append(URLQueryItem(name: "command", value: command))
        }
        if transcribeOnly {
            queryItems.append(URLQueryItem(name: "transcribeOnly", value: "1"))
        }
        comps.queryItems = queryItems
        guard let pathAndQuery = comps.string else { return (false, nil, false, "Invalid URL") }

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: pathAndQuery,
            method: "POST",
            contentType: "audio/mp4",
            body: audioData,
            timeout: 40.0,
            allowCloudFallback: true,
            isUpload: true
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, nil, false, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true {
            if decoded?.transcribedOnly != true {
                generator.notificationOccurred(.success)
                invalidateChatETag(for: chatId)
                Task { await self.refreshStatus() }
            }
            return (true, decoded?.text, decoded?.transcribedOnly == true, nil)
        } else {
            generator.notificationOccurred(.error)
            return (false, decoded?.text, false, decoded?.error ?? "Transcription error")
        }
    }

    func createChatWithVoice(
        projectId: String,
        audioData: Data,
        lang: String = "en-US",
        engine: AgentEngine? = nil
    ) async -> (ok: Bool, chatId: String?, text: String?, error: String?) {
        let resolvedEngine = engine ?? selectedLaunchEngine
        var comps = URLComponents()
        comps.path = "/api/chat/new/voice"
        comps.queryItems = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "lang", value: lang),
            URLQueryItem(name: "engine", value: resolvedEngine.rawValue)
        ]
        guard let pathAndQuery = comps.string else { return (false, nil, nil, "Invalid URL") }

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: pathAndQuery,
            method: "POST",
            contentType: "audio/mp4",
            body: audioData,
            timeout: 40.0,
            allowCloudFallback: true,
            isUpload: true
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, nil, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true {
            generator.notificationOccurred(.success)
            await refreshStatus()
            let cid = (decoded?.chatId?.isEmpty == false) ? decoded?.chatId : nil
            return (true, cid, decoded?.text, nil)
        } else {
            generator.notificationOccurred(.error)
            return (false, nil, decoded?.text, decoded?.error ?? "Transcription error")
        }
    }

    /// Dictation for composers that do not have a conversation yet (the New Chat sheet).
    /// Calls the per-chat voice route in transcribe-only mode: that branch returns the
    /// transcript before the chat id is ever touched, so nothing is created or sent.
    func transcribeVoiceForNewChat(
        projectId: String,
        audioData: Data,
        lang: String = "en-US"
    ) async -> (ok: Bool, text: String?, error: String?) {
        let res = await sendVoice(
            chatId: "__dictation__",
            projectId: projectId,
            audioData: audioData,
            lang: lang,
            command: nil,
            transcribeOnly: true
        )
        let spoken = (res.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard res.ok, !spoken.isEmpty else {
            return (false, nil, res.error ?? "Speech not recognized")
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return (true, spoken, nil)
    }

    func performWalkTalkRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String = "GET",
        contentType: String? = nil,
        body: Data? = nil,
        timeout: TimeInterval = 25.0
    ) async -> Data? {
        var candidates = readSyncCandidateBaseURLs()
        if candidates.isEmpty {
            _ = await discoverAndApplyRendezvousEndpoint(force: false)
            candidates = readSyncCandidateBaseURLs()
        }

        let action = method == "POST" ? sendMemory.action(pathAndQuery: path, body: body) : nil
        defer { if let action { sendMemory.settle(action) } }

        for base in candidates where !base.isEmpty {
            var comps = URLComponents(string: "\(base)\(path)")
            if !queryItems.isEmpty {
                comps?.queryItems = queryItems
            }
            guard let url = comps?.url else { continue }
            var req = makeRequest(url: url, method: method, timeout: timeout)
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = body

            let activeSession = (body != nil) ? uploadSession : session
            let hop = SendHop(request: req, runtime: runtime(of: base), session: activeSession)
            if let (data, http) = await SendDelivery.run([hop], action: action).answer,
               // A turn the server answered with an error is over, so it is not repeated elsewhere.
               (200..<300).contains(http.statusCode) || http.statusCode == 422 || (action != nil && http.statusCode >= 500) {
                return data
            }
        }

        // One cloud-rendezvous recovery attempt if Quick Tunnel rotated while walking on cellular
        if await discoverAndApplyRendezvousEndpoint(force: true),
           !remoteBaseURLString.isEmpty {
            var comps = URLComponents(string: "\(remoteBaseURLString)\(path)")
            if !queryItems.isEmpty {
                comps?.queryItems = queryItems
            }
            if let url = comps?.url {
                var req = makeRequest(url: url, method: method, timeout: timeout)
                if let contentType {
                    req.setValue(contentType, forHTTPHeaderField: "Content-Type")
                }
                req.httpBody = body
                let retrySession = (body != nil) ? uploadSession : session
                let hop = SendHop(request: req, runtime: .mac, session: retrySession)
                if let (data, http) = await SendDelivery.run([hop], action: action).answer,
                   ((200..<300).contains(http.statusCode) || http.statusCode == 422) {
                    return data
                }
            }
        }

        return action?.unconfirmedAnswer?.data
    }

    func fetchArtifacts(chatId: String) async -> [ChatArtifactItem] {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/artifacts") else { return [] }
        let req = makeRequest(url: url, timeout: 8.0)
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return [] }
            let decoded = try JSONDecoder().decode(ChatArtifactsResponse.self, from: data)
            return decoded.artifacts ?? []
        } catch {
            return []
        }
    }

    func fetchArtifactContent(chatId: String, name: String) async -> String? {
        var comps = URLComponents(string: "\(baseURLString)/api/chat/\(chatId)/artifact")
        comps?.queryItems = [URLQueryItem(name: "name", value: name)]
        guard let url = comps?.url else { return nil }
        let req = makeRequest(url: url, timeout: 10.0)
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(ChatArtifactContentResponse.self, from: data)
            return decoded.content
        } catch {
            return nil
        }
    }

    func fetchGitDiff(chatId: String, projectId: String) async -> ChatGitDiffResponse? {
        var comps = URLComponents(string: "\(baseURLString)/api/chat/\(chatId)/diff")
        comps?.queryItems = [URLQueryItem(name: "projectId", value: projectId)]
        guard let url = comps?.url else { return nil }
        let req = makeRequest(url: url, timeout: 12.0)
        do {
            let (data, _) = try await session.data(for: req)
            return try JSONDecoder().decode(ChatGitDiffResponse.self, from: data)
        } catch {
            return nil
        }
    }

    func createChat(
        projectId: String,
        text: String,
        model: String? = nil,
        engine: AgentEngine? = nil,
        permissionMode: String? = nil
    ) async -> (ok: Bool, chatId: String?, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, nil, "Empty message") }
        let resolvedEngine = engine ?? selectedLaunchEngine

        var payload: [String: Any] = [
            "text": trimmed,
            "projectId": projectId,
            "engine": resolvedEngine.rawValue
        ]
        let defaultForEngine = (resolvedEngine == .claudeCode) ? claudeCurrentModel : currentModel
        let chosenModel = (model ?? defaultForEngine).trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosenModel.isEmpty {
            payload["model"] = chosenModel
        }
        if resolvedEngine == .claudeCode {
            let perm = (permissionMode ?? claudePermissionMode).trimmingCharacters(in: .whitespacesAndNewlines)
            if !perm.isEmpty {
                payload["permissionMode"] = perm
            }
        }
        let bodyData = try? JSONSerialization.data(withJSONObject: payload)

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: "/api/chat/new",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: bodyData,
            timeout: 18.0,
            allowCloudFallback: true
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true {
            generator.notificationOccurred(.success)
            Task { await self.refreshStatus() }
            let cid = (decoded?.chatId?.isEmpty == false) ? decoded?.chatId : nil
            return (true, cid, nil)
        } else {
            generator.notificationOccurred(.error)
            return (false, nil, decoded?.error ?? "Failed to create chat")
        }
    }

    func handoffChat(
        chatId: String,
        projectId: String = "",
        targetEngine: AgentEngine? = nil,
        extraPrompt: String? = nil
    ) async -> (ok: Bool, newChatId: String?, engine: AgentEngine, error: String?) {
        let resolvedProjectId = projectId.isEmpty ? (chat(byId: chatId)?.projectId ?? "") : projectId
        let currentEngine = AgentEngine.from(chat(byId: chatId)?.engine, chatId: chatId)
        let target = targetEngine ?? currentEngine.opposite

        var payload: [String: Any] = [
            "projectId": resolvedProjectId,
            "targetEngine": target.rawValue
        ]
        if let extraPrompt, !extraPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["text"] = extraPrompt
        }
        let defaultModel = (target == .claudeCode) ? claudeCurrentModel : currentModel
        if !defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["model"] = defaultModel
        }
        let bodyData = try? JSONSerialization.data(withJSONObject: payload)

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: "/api/chat/\(chatId)/handoff",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: bodyData,
            timeout: 22.0,
            allowCloudFallback: true
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, nil, target, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true,
           let newCid = decoded?.chatId, !newCid.isEmpty {
            generator.notificationOccurred(.success)
            await refreshStatus()
            return (true, newCid, target, nil)
        } else {
            generator.notificationOccurred(.error)
            return (false, nil, target, decoded?.error ?? "Failed to continue in \(target.label)")
        }
    }

    func uploadFile(
        chatId: String,
        projectId: String,
        fileData: Data,
        filename: String,
        caption: String = "",
        autoSend: Bool = true,
        model: String? = nil,
        forceSend: Bool = false,
        action: SendAction? = nil
    ) async -> (ok: Bool, error: String?) {
        guard !fileData.isEmpty else { return (false, "Empty file") }
        var comps = URLComponents()
        comps.path = "/api/chat/\(chatId)/upload"
        var qItems = [
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "caption", value: caption),
            URLQueryItem(name: "autoSend", value: autoSend ? "1" : "0")
        ]
        if forceSend {
            qItems.append(URLQueryItem(name: "forceSend", value: "1"))
        }
        let chatEngine = AgentEngine.from(chat(byId: chatId)?.engine, chatId: chatId)
        let chosenModel = (model ?? currentModel(forChat: chatId, engine: chatEngine)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosenModel.isEmpty {
            qItems.append(URLQueryItem(name: "model", value: chosenModel))
        }
        comps.queryItems = qItems
        guard let pathAndQuery = comps.string else {
            return (false, "Invalid URL")
        }

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: pathAndQuery,
            method: "POST",
            contentType: "application/octet-stream",
            body: fileData,
            timeout: 45.0,
            allowCloudFallback: true,
            isUpload: true,
            action: action
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true {
            generator.notificationOccurred(.success)
            invalidateChatETag(for: chatId)
            Task { await self.refreshStatus() }
            return (true, nil)
        } else {
            generator.notificationOccurred(.error)
            return (false, decoded?.error ?? "Failed to upload file")
        }
    }

    func uploadFileToNewChat(
        projectId: String,
        fileData: Data,
        filename: String,
        caption: String = "",
        autoSend: Bool = true,
        resetNewChat: Bool = true,
        model: String? = nil,
        engine: AgentEngine? = nil
    ) async -> (ok: Bool, chatId: String?, error: String?) {
        guard !fileData.isEmpty else { return (false, nil, "Empty file") }
        let resolvedEngine = engine ?? selectedLaunchEngine
        var comps = URLComponents()
        comps.path = "/api/chat/new/upload"
        var qItems = [
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "caption", value: caption),
            URLQueryItem(name: "autoSend", value: autoSend ? "1" : "0"),
            URLQueryItem(name: "reset", value: resetNewChat ? "1" : "0"),
            URLQueryItem(name: "engine", value: resolvedEngine.rawValue)
        ]
        let defaultForEngine = (resolvedEngine == .claudeCode) ? claudeCurrentModel : currentModel
        let chosenModel = (model ?? defaultForEngine).trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosenModel.isEmpty {
            qItems.append(URLQueryItem(name: "model", value: chosenModel))
        }
        comps.queryItems = qItems
        guard let pathAndQuery = comps.string else {
            return (false, nil, "Invalid URL")
        }

        guard let res = await performActionWithCloudFailover(
            pathAndQuery: pathAndQuery,
            method: "POST",
            contentType: "application/octet-stream",
            body: fileData,
            timeout: 45.0,
            allowCloudFallback: true,
            isUpload: true
        ) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, nil, isCloudFallbackAllowed ? "Cannot reach Mac or Cloud runtime" : "Cannot reach Mac")
        }

        let decoded = try? JSONDecoder().decode(SendResponse.self, from: res.data)
        let generator = UINotificationFeedbackGenerator()
        if res.http.statusCode == 200, decoded?.ok == true {
            if autoSend {
                generator.notificationOccurred(.success)
                await refreshStatus()
            }
            let cid = (decoded?.chatId?.isEmpty == false) ? decoded?.chatId : nil
            return (true, cid, nil)
        } else {
            generator.notificationOccurred(.error)
            return (false, nil, decoded?.error ?? "Failed to upload file")
        }
    }

    // MARK: - Notifications & Background Refresh (iPhone + Apple Watch Mirroring)

    func installNotificationCenterDelegate() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        guard !didInstallNotificationDelegate else { return }
        didInstallNotificationDelegate = true

        let approveAction = UNNotificationAction(
            identifier: "APPROVE_ACTION",
            title: "Approve / Yes",
            options: []
        )
        let skipAction = UNNotificationAction(
            identifier: "SKIP_ACTION",
            title: "Skip",
            options: []
        )
        let replyAction = UNTextInputNotificationAction(
            identifier: "REPLY_ACTION",
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply to agent..."
        )
        let openAction = UNNotificationAction(
            identifier: "OPEN_ACTION",
            title: "Open chat",
            options: [.foreground]
        )

        let waitingCategory = UNNotificationCategory(
            identifier: QuestionApproval.approvableCategory,
            actions: [approveAction, replyAction, skipAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let choiceCategory = UNNotificationCategory(
            identifier: QuestionApproval.choiceCategory,
            actions: [replyAction, skipAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let replyOnlyCategory = UNNotificationCategory(
            identifier: QuestionApproval.replyOnlyCategory,
            actions: [replyAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        let completedCategory = UNNotificationCategory(
            identifier: "AGENT_COMPLETED",
            actions: [replyAction, openAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([waitingCategory, choiceCategory, replyOnlyCategory, completedCategory])
    }

    func configureNotifications() {
        installNotificationCenterDelegate()
        requestNotificationPermission()
    }

    func requestNotificationPermission() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor in
                self.notificationsAuthorized = granted
                if !granted {
                    self.refreshNotificationAuthStatus()
                }
            }
        }
    }

    /// Asks for notifications only once a Mac has actually been paired, and only once per install.
    /// On a brand new launch there is nothing to notify about yet, so the system alert would land on
    /// an empty offline list with no explanation of what the app even does.
    func requestNotificationPermissionAfterPairing() {
        guard !isUnpaired else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.didAskForNotificationsKey) else { return }
        defaults.set(true, forKey: Self.didAskForNotificationsKey)
        requestNotificationPermission()
    }

    func refreshNotificationAuthStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            let ok = status == .authorized || status == .provisional
            let denied = status == .denied
            Task { @MainActor in
                self.notificationsAuthorized = ok
                self.notificationsDenied = denied
            }
        }
    }

    /// Sends the user to this app's page in Settings, the only place a refused permission can be
    /// turned back on.
    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func sendTestNotification() {
        let sampleChat = activeChats.first ?? todayChats.first ?? recentChats.first ?? pinnedChats.first
        let content = UNMutableNotificationContent()
        if let sampleChat {
            content.title = "🟠 Waiting for reply · \(sampleChat.projectName)"
            content.subtitle = sampleChat.title
            content.body = "Tap this test notification to open the chat directly."
            content.targetContentIdentifier = sampleChat.id
            content.userInfo = [
                "chatId": sampleChat.id,
                "projectId": sampleChat.projectId,
                "projectName": sampleChat.projectName,
                "title": sampleChat.title,
                "phase": sampleChat.phase,
                "deepLink": "antigravity-remote://chat/\(sampleChat.id)",
                "type": "test"
            ]
        } else {
            content.title = "🟠 Waiting for reply · \(ProductName.display)"
            content.subtitle = "Test Notification"
            content.body = "Notifications on iPhone and Apple Watch are working!"
        }
        content.threadIdentifier = Self.notificationStackThreadId
        content.sound = .default
        content.categoryIdentifier = QuestionApproval.replyOnlyCategory
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1.0, repeats: false)
        let req = UNNotificationRequest(identifier: "agy-test-\(UUID().uuidString)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req)
    }

    private func postAgentNotification(chat: WatchChatItem, isWaiting: Bool) {
        let content = UNMutableNotificationContent()
        let errText = (chat.errorText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !errText.isEmpty && isWaiting {
            content.title = "⚠️ Error · \(chat.projectName)"
            content.subtitle = chat.title
            content.body = errText
            content.categoryIdentifier = chat.shownQuestion.notificationCategory
        } else if isWaiting {
            content.title = "🟠 Waiting for reply · \(chat.projectName)"
            content.subtitle = chat.title
            let qText = (chat.pendingQuestionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            content.body = qText.isEmpty ? "Agent is waiting for your input" : qText
            content.categoryIdentifier = chat.shownQuestion.notificationCategory
        } else {
            content.title = "✅ Done · \(chat.projectName)"
            content.subtitle = chat.title
            if let summary = chat.displaySummary {
                if let action = chat.displayActionNeeded {
                    content.body = "\(summary)\n⚡ \(action)"
                } else {
                    content.body = summary
                }
            } else {
                content.body = "Agent finished the task"
            }
            content.categoryIdentifier = "AGENT_COMPLETED"
        }
        content.sound = .default
        // Shared threadIdentifier stacks all Antigravity alerts into a single Lock Screen / Notification Center stack;
        // per-chat deep-link routing uses userInfo["chatId"] + targetContentIdentifier.
        content.threadIdentifier = Self.notificationStackThreadId
        content.targetContentIdentifier = chat.id
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        content.userInfo = [
            "chatId": chat.id,
            "projectId": chat.projectId,
            "projectName": chat.projectName,
            "title": chat.title,
            "phase": isWaiting ? "waitingForUser" : "idle",
            "pendingQuestionText": chat.pendingQuestionText ?? "",
            "errorText": chat.errorText ?? "",
            "deepLink": "antigravity-remote://chat/\(chat.id)",
            "type": isWaiting ? "waiting" : "completed"
        ]
        if isWaiting {
            content.userInfo.merge(chat.shownQuestion.userInfo) { _, new in new }
            content.userInfo["shownOnCloud"] = isUsingCloudFallback
        }

        let center = UNUserNotificationCenter.current()
        let oppositeReqId = "agy-\(isWaiting ? "done" : "wait")-\(chat.id)"
        center.removeDeliveredNotifications(withIdentifiers: [oppositeReqId])
        center.removePendingNotificationRequests(withIdentifiers: [oppositeReqId])

        let reqId = "agy-\(isWaiting ? "wait" : "done")-\(chat.id)"
        let request = UNNotificationRequest(identifier: reqId, content: content, trigger: nil)
        center.add(request)
    }

    func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgRefreshTaskId, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self.scheduleNextBackgroundRefresh()
                var didComplete = false
                let finishOnce: @MainActor (Bool) -> Void = { success in
                    guard !didComplete else { return }
                    didComplete = true
                    refreshTask.setTaskCompleted(success: success)
                }

                let workTask = Task { @MainActor in
                    await self.refreshStatus()
                    finishOnce(self.isConnected)
                }
                refreshTask.expirationHandler = {
                    workTask.cancel()
                    Task { @MainActor in
                        finishOnce(false)
                    }
                }
            }
        }
    }

    func scheduleNextBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.bgRefreshTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    func handleBecomeActive() {
        endBackgroundGracePolling()
        deferredBecomeActiveWorkItem?.cancel()
        if showInstantNewChat {
            // Give Frame 1 + keyboard animation 100% main-thread priority on Action Button quick-launch.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.refreshNotificationAuthStatus()
                self.requestNotificationPermissionAfterPairing()
                self.startPolling()
            }
            deferredBecomeActiveWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        } else {
            refreshNotificationAuthStatus()
            requestNotificationPermissionAfterPairing()
            startPolling()
        }
    }

    func handleEnterBackground() {
        deferredBecomeActiveWorkItem?.cancel()
        deferredBecomeActiveWorkItem = nil
        flushPendingDiskWrites()
        scheduleNextBackgroundRefresh()

        // Keep live SSE stream & audio bridge continuously active in pocket while Walk-and-Talk is running
        if WalkAndTalkSessionManager.shared.isSessionActive {
            return
        }

        // Keep live SSE stream & fast status sync running across the iOS background task window (~28s)
        // so completions, approvals, or Mac read-clears right after locking iPhone update Watch & Live Activity immediately.
        endBackgroundGracePolling()
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "AntigravityStatusGracePoll") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                await self.refreshStatus()
                self.stopPolling()
                self.endBackgroundGracePolling()
            }
        }
        if bgTaskId == .invalid {
            stopPolling()
            return
        }
        bgGracePollTask = Task { [weak self] in
            for idx in 0..<10 {
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                if Task.isCancelled { break }
                let remaining = await MainActor.run { UIApplication.shared.backgroundTimeRemaining }
                if remaining < 5.0 {
                    await self?.refreshStatus()
                    break
                }
                let sseAlive = await MainActor.run { self?.isSSEConnected == true }
                if !sseAlive || idx % 2 == 1 {
                    await self?.refreshStatus()
                }
            }
            await MainActor.run {
                guard let self else { return }
                if UIApplication.shared.applicationState != .active && !WalkAndTalkSessionManager.shared.isSessionActive {
                    self.stopPolling()
                }
                self.endBackgroundGracePolling()
            }
        }
    }

    private func endBackgroundGracePolling() {
        bgGracePollTask?.cancel()
        bgGracePollTask = nil
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
    }

    // MARK: - Apple Watch Config & Live Widget Snapshot Sync (WatchConnectivity)

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        wc.delegate = self
        wc.activate()
    }

    private func buildWatchContextDictionary(snapshotJSON: String? = nil) -> [String: Any] {
        var ctx: [String: Any] = [
            "hostAddress": hostAddress,
            "tailscaleAddress": tailscaleAddress,
            "remoteURL": remoteURL,
            "authToken": authToken,
            "rendezvousGistId": rendezvousGistId,
            "cloudFallbackURL": cloudFallbackURL,
            "cloudAuthToken": cloudAuthToken,
            "cloudFallbackMode": cloudFallbackMode.rawValue
        ]
        if let snapshotJSON {
            ctx["widgetSnapshotJSON"] = snapshotJSON
        } else if let existing = SharedBridgeStore.loadSnapshot(),
                  let encoded = SharedBridgeStore.encodeWatchSyncJSONString(snapshot: existing, source: "iphone") {
            ctx["widgetSnapshotJSON"] = encoded
        }
        return ctx
    }

    private func syncSettingsToWatch() {
        guard !isApplyingPairing else { return }
        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        guard wc.activationState == .activated, wc.isPaired, wc.isWatchAppInstalled else { return }
        try? wc.updateApplicationContext(buildWatchContextDictionary())
    }

    private func pushSnapshotToWatchIfNeeded(
        _ snapshot: SharedWidgetSnapshot,
        countsSignature: String,
        force: Bool = false
    ) {
        if !force && countsSignature == suppressWatchEchoForSignature {
            suppressWatchEchoForSignature = ""
            lastPushedWatchSnapshotSig = countsSignature
            return
        }
        guard force || countsSignature != lastPushedWatchSnapshotSig else { return }
        lastPushedWatchSnapshotSig = countsSignature

        guard WCSession.isSupported() else { return }
        let wc = WCSession.default
        guard wc.activationState == .activated, wc.isPaired, wc.isWatchAppInstalled else { return }
        guard let encoded = SharedBridgeStore.encodeWatchSyncJSONString(snapshot: snapshot, source: "iphone") else {
            return
        }

        try? wc.updateApplicationContext(buildWatchContextDictionary(snapshotJSON: encoded))

        let triplet = "\(snapshot.isConnected)|\(snapshot.effectiveRunningCount)|\(snapshot.effectiveWaitingCount)|\(snapshot.effectiveCompletedCount)"
        let tripletChanged = (triplet != lastPushedWatchComplicationTriplet)
        if tripletChanged {
            lastPushedWatchComplicationTriplet = triplet
        }

        let payload: [String: Any] = [
            "widgetSnapshotJSON": encoded,
            "ts": snapshot.updatedAt.timeIntervalSince1970
        ]

        if wc.isReachable {
            wc.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        } else if (tripletChanged || force),
                  Date().timeIntervalSince(lastWatchComplicationPushAt) >= 4.0,
                  wc.remainingComplicationUserInfoTransfers > 0 {
            lastWatchComplicationPushAt = Date()
            wc.transferCurrentComplicationUserInfo(payload)
        }
    }

    func pinChat(chatId: String, pinned: Bool? = nil) async -> (ok: Bool, pinned: Bool, error: String?) {
        let currentPinned = chat(byId: chatId)?.pinned ?? pinnedChats.contains(where: { $0.id == chatId })
        let targetPinned = pinned ?? !currentPinned
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/pin") else {
            return (false, currentPinned, "Invalid URL")
        }

        // Optimistically reflect pin/unpin immediately across Pinned, Active, Recent, and Projects
        let prevPinned = self.pinnedChats
        let prevActive = self.activeChats
        let prevRecent = self.recentChats
        let prevProjects = self.projects

        self.locallyPinnedOverrides[chatId] = (pinned: targetPinned, at: Date())
        let sourceChat = chat(byId: chatId)
        self.activeChats = self.activeChats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
        self.recentChats = self.recentChats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
        self.todayChats = self.todayChats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
        self.labeledChats = self.labeledChats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
        if !self.engineRecentChats.isEmpty {
            self.engineRecentChats = self.engineRecentChats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
        }
        if !self.searchedRecentChats.isEmpty {
            self.searchedRecentChats = self.searchedRecentChats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
        }
        self.projects = self.projects.map { group in
            guard group.chats.contains(where: { $0.id == chatId }) else { return group }
            let nextChats = group.chats.map { $0.id == chatId ? $0.withPinned(targetPinned) : $0 }
            return group.replacingChats(
                nextChats,
                activeCount: group.activeCount,
                totalCount: group.totalCount
            )
        }
        if targetPinned {
            var nextPinned = self.pinnedChats.filter { $0.id != chatId }
            if let item = sourceChat {
                nextPinned.insert(item.withPinned(true), at: 0)
            }
            self.pinnedChats = nextPinned
        } else {
            self.pinnedChats.removeAll { $0.id == chatId }
        }
        rebuildChatLookupCache()
        persistStatusToDiskCache()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        var req = makeRequest(url: url, method: "POST", timeout: 8.0)
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["pinned": targetPinned])
        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                let confirmedPinned = decoded?.pinned ?? targetPinned
                self.locallyPinnedOverrides[chatId] = (pinned: confirmedPinned, at: Date())
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Task { await self.refreshStatus() }
                return (true, confirmedPinned, nil)
            } else {
                // Revert optimistic change on server error
                self.locallyPinnedOverrides.removeValue(forKey: chatId)
                self.pinnedChats = prevPinned
                self.activeChats = prevActive
                self.recentChats = prevRecent
                self.projects = prevProjects
                rebuildChatLookupCache()
                persistStatusToDiskCache()
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return (false, currentPinned, decoded?.error ?? (targetPinned ? "Failed to pin" : "Failed to unpin"))
            }
        } catch {
            self.locallyPinnedOverrides.removeValue(forKey: chatId)
            self.pinnedChats = prevPinned
            self.activeChats = prevActive
            self.recentChats = prevRecent
            self.projects = prevProjects
            rebuildChatLookupCache()
            persistStatusToDiskCache()
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, currentPinned, "Cannot reach Mac")
        }
    }

    func setChatColor(chatId: String, color: String?) async -> (ok: Bool, color: String?, error: String?) {
        let normalizedTarget = ChatColorTag.from(color)?.rawValue
        let previousColor = chat(byId: chatId)?.resolvedColorTag?.rawValue
        let candidates = readSyncCandidateBaseURLs()
        guard !candidates.isEmpty else {
            return (false, previousColor, "Invalid URL")
        }

        self.locallyColoredOverrides[chatId] = (color: normalizedTarget, at: Date())
        self.pendingColorSyncByChatId[chatId] = normalizedTarget ?? ""
        if let normalizedTarget {
            self.persistedColorTagsBackup[chatId] = normalizedTarget
            self.serverChatColors[chatId] = normalizedTarget
        } else {
            self.persistedColorTagsBackup.removeValue(forKey: chatId)
            self.serverChatColors.removeValue(forKey: chatId)
        }
        let sourceChat = chat(byId: chatId)
        self.activeChats = self.activeChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        self.recentChats = self.recentChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        self.todayChats = self.todayChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        if !self.engineRecentChats.isEmpty {
            self.engineRecentChats = self.engineRecentChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        }
        if !self.searchedRecentChats.isEmpty {
            self.searchedRecentChats = self.searchedRecentChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        }
        self.pinnedChats = self.pinnedChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        if let normalizedTarget {
            if self.labeledChats.contains(where: { $0.id == chatId }) {
                self.labeledChats = self.labeledChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
            } else if let sourceChat {
                self.labeledChats.insert(sourceChat.withColorTag(normalizedTarget), at: 0)
            }
        } else {
            self.labeledChats.removeAll { $0.id == chatId }
        }
        self.archivedChats = self.archivedChats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
        self.projects = self.projects.map { group in
            guard group.chats.contains(where: { $0.id == chatId }) else { return group }
            let nextChats = group.chats.map { $0.id == chatId ? $0.withColorTag(normalizedTarget) : $0 }
            return group.replacingChats(
                nextChats,
                activeCount: group.activeCount,
                totalCount: group.totalCount
            )
        }
        rebuildChatLookupCache()
        persistStatusToDiskCache()
        scheduleSyncStatePersist()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let payloadData = try? JSONSerialization.data(withJSONObject: [
            "color": normalizedTarget ?? "",
            "ts": nowMs
        ])
        for base in candidates {
            guard let url = URL(string: "\(base)/api/chat/\(chatId)/color") else { continue }
            var req = makeRequest(url: url, method: "POST", timeout: 7.0)
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = payloadData
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               let decoded = try? JSONDecoder().decode(SendResponse.self, from: data),
               decoded.ok == true {
                let confirmedColor = ChatColorTag.from(decoded.color)?.rawValue
                self.locallyColoredOverrides[chatId] = (color: confirmedColor, at: Date())
                self.pendingColorSyncByChatId.removeValue(forKey: chatId)
                if let confirmedColor {
                    self.persistedColorTagsBackup[chatId] = confirmedColor
                    self.serverChatColors[chatId] = confirmedColor
                } else {
                    self.persistedColorTagsBackup.removeValue(forKey: chatId)
                    self.serverChatColors.removeValue(forKey: chatId)
                }
                self.scheduleSyncStatePersist()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Task { await self.refreshStatus() }
                return (true, confirmedColor, nil)
            }
        }

        // Keep color tag saved locally on iPhone & auto-sync to Mac when connection returns
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return (true, normalizedTarget, nil)
    }

    func setChatDone(chatId: String, done: Bool) async -> (ok: Bool, done: Bool, error: String?) {
        guard !chatId.isEmpty else {
            return (false, false, "Empty chatId")
        }

        self.locallyDoneOverrides[chatId] = (done: done, at: Date())
        self.pendingDoneSyncByChatId[chatId] = done
        if done {
            self.persistedDoneBackup[chatId] = true
            self.serverChatDone[chatId] = true
            // Marking a chat Done also clears any unread green Completed dot so it's cleanly triaged
            self.markCompletedAsSeenLocally(chatId: chatId)
        } else {
            self.persistedDoneBackup.removeValue(forKey: chatId)
            self.serverChatDone.removeValue(forKey: chatId)
        }

        self.activeChats = self.activeChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        self.recentChats = self.recentChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        self.todayChats = self.todayChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        if !self.engineRecentChats.isEmpty {
            self.engineRecentChats = self.engineRecentChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        }
        if !self.searchedRecentChats.isEmpty {
            self.searchedRecentChats = self.searchedRecentChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        }
        self.pinnedChats = self.pinnedChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        self.labeledChats = self.labeledChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        self.archivedChats = self.archivedChats.map { $0.id == chatId ? $0.withDone(done) : $0 }
        self.projects = self.projects.map { group in
            guard group.chats.contains(where: { $0.id == chatId }) else { return group }
            let nextChats = group.chats.map { $0.id == chatId ? $0.withDone(done) : $0 }
            return group.replacingChats(
                nextChats,
                activeCount: group.activeCount,
                totalCount: group.totalCount
            )
        }
        rebuildChatLookupCache()
        persistStatusToDiskCache()
        scheduleSyncStatePersist()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let candidates = readSyncCandidateBaseURLs()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let payloadData = try? JSONSerialization.data(withJSONObject: [
            "done": done,
            "ts": nowMs
        ])
        for base in candidates {
            guard let url = URL(string: "\(base)/api/chat/\(chatId)/done") else { continue }
            var req = makeRequest(url: url, method: "POST", timeout: 7.0)
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = payloadData
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               let decoded = try? JSONDecoder().decode(SendResponse.self, from: data),
               decoded.ok == true {
                let confirmedDone = decoded.done ?? done
                self.locallyDoneOverrides[chatId] = (done: confirmedDone, at: Date())
                self.pendingDoneSyncByChatId.removeValue(forKey: chatId)
                if confirmedDone {
                    self.persistedDoneBackup[chatId] = true
                    self.serverChatDone[chatId] = true
                } else {
                    self.persistedDoneBackup.removeValue(forKey: chatId)
                    self.serverChatDone.removeValue(forKey: chatId)
                }
                self.scheduleSyncStatePersist()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Task { await self.refreshStatus() }
                return (true, confirmedDone, nil)
            }
        }

        // Saved locally on iPhone & will sync automatically when Mac reconnects
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return (true, done, nil)
    }

    func archiveChat(chatId: String) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/archive") else {
            return (false, "Invalid URL")
        }

        // Optimistically remove chat immediately from Active, Recent, Pinned, and Projects
        let prevActive = self.activeChats
        let prevRecent = self.recentChats
        let prevPinned = self.pinnedChats
        let prevRecentTotal = self.recentChatsTotal
        let prevProjects = self.projects
        let prevArchivedTotal = self.archivedChatsTotal

        self.locallyArchivedAt[chatId] = Date()
        self.locallyRestoredChats.removeValue(forKey: chatId)
        self.locallyPinnedOverrides.removeValue(forKey: chatId)
        let removedRecent = self.recentChats.contains(where: { $0.id == chatId })
        self.activeChats.removeAll { $0.id == chatId }
        self.recentChats.removeAll { $0.id == chatId }
        self.todayChats.removeAll { $0.id == chatId }
        if !self.engineRecentChats.isEmpty {
            self.engineRecentChats.removeAll { $0.id == chatId }
        }
        if !self.searchedRecentChats.isEmpty {
            self.searchedRecentChats.removeAll { $0.id == chatId }
        }
        self.pinnedChats.removeAll { $0.id == chatId }
        self.labeledChats.removeAll { $0.id == chatId }
        if removedRecent && self.recentChatsTotal > 0 {
            self.recentChatsTotal -= 1
        }
        self.projects = self.projects.compactMap { group in
            let nextChats = group.chats.filter { $0.id != chatId }
            if nextChats.count == group.chats.count { return group }
            let isNamedProject = !group.projectId.isEmpty && group.projectId != "outside-of-project"
            if nextChats.isEmpty && !isNamedProject { return nil }
            let nextTotal = group.totalCount.map { max(nextChats.count, $0 - 1) }
            return group.replacingChats(
                nextChats,
                activeCount: nextChats.filter(\.isLiveActive).count,
                totalCount: nextTotal
            )
        }
        self.archivedChatsTotal += 1
        recalculateDerivedCounts()
        rebuildChatLookupCache()
        persistStatusToDiskCache()

        let req = makeRequest(url: url, method: "POST", timeout: 8.0)
        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Task { await self.refreshStatus() }
                return (true, nil)
            } else {
                // Revert optimistic removal on server error
                self.locallyArchivedAt.removeValue(forKey: chatId)
                self.activeChats = prevActive
                self.recentChats = prevRecent
                self.pinnedChats = prevPinned
                self.recentChatsTotal = prevRecentTotal
                self.projects = prevProjects
                self.archivedChatsTotal = prevArchivedTotal
                recalculateDerivedCounts()
                rebuildChatLookupCache()
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return (false, decoded?.error ?? "Failed to archive")
            }
        } catch {
            self.locallyArchivedAt.removeValue(forKey: chatId)
            self.activeChats = prevActive
            self.recentChats = prevRecent
            self.pinnedChats = prevPinned
            self.recentChatsTotal = prevRecentTotal
            self.projects = prevProjects
            self.archivedChatsTotal = prevArchivedTotal
            recalculateDerivedCounts()
            rebuildChatLookupCache()
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Cannot reach Mac")
        }
    }

    func fetchArchivedChats(reset: Bool = true, query: String? = nil) async {
        if isLoadingArchivedChats { return }
        let offset = reset ? 0 : archivedChats.count
        let pageSize = 40
        var comps = URLComponents(string: "\(baseURLString)/api/archived-chats")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "offset", value: "\(offset)"),
            URLQueryItem(name: "limit", value: "\(pageSize)")
        ]
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            items.append(URLQueryItem(name: "q", value: q))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return }

        isLoadingArchivedChats = true
        defer { isLoadingArchivedChats = false }

        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var req = makeRequest(url: url, method: "GET", timeout: 10.0)
        let etagKey = "archived:\(offset):\(pageSize):\(trimmedQuery)"
        if reset && offset == 0 && trimmedQuery.isEmpty && !self.archivedChats.isEmpty,
           let tag = endpointETags[etagKey] {
            req.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 304 { return }
            guard http.statusCode == 200 else { return }
            if let newTag = http.value(forHTTPHeaderField: "ETag"), !newTag.isEmpty {
                endpointETags[etagKey] = newTag
            }
            let decoded = try await Self.decodeInBackground(RecentChatsPageResponse.self, from: data)
            if reset {
                self.archivedChats = decoded.chats
            } else {
                let existingIds = Set(self.archivedChats.map(\.id))
                let appended = decoded.chats.filter { !existingIds.contains($0.id) }
                self.archivedChats.append(contentsOf: appended)
            }
            if trimmedQuery.isEmpty {
                self.archivedChatsTotal = decoded.total
            }
            self.hasMoreArchivedChats = decoded.hasMore
            rebuildChatLookupCache()
            if reset && trimmedQuery.isEmpty {
                persistStatusToDiskCache()
            }
        } catch {
            // Keep existing list on transient error
        }
    }

    func unarchiveChat(chatId: String) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/unarchive") else {
            return (false, "Invalid URL")
        }

        let prevArchived = self.archivedChats
        let prevTotal = self.archivedChatsTotal
        let prevRecent = self.recentChats
        let prevRecentTotal = self.recentChatsTotal
        let prevProjects = self.projects

        let restoredSource = self.archivedChats.first(where: { $0.id == chatId }) ?? chatByIdCache[chatId]
        self.locallyArchivedAt.removeValue(forKey: chatId)
        self.archivedChats.removeAll { $0.id == chatId }
        if self.archivedChatsTotal > 0 {
            self.archivedChatsTotal -= 1
        }

        if let restoredSource, !self.activeChats.contains(where: { $0.id == chatId }) {
            let idleCopy = Self.makeIdleCopy(of: restoredSource)
            self.locallyRestoredChats[chatId] = (chat: idleCopy, at: Date())
            var nextRecent = self.recentChats.filter { $0.id != chatId }
            nextRecent.insert(idleCopy, at: 0)
            self.recentChats = nextRecent
            self.recentChatsTotal = max(self.recentChatsTotal + 1, nextRecent.count)

            let targetProjectKey = idleCopy.projectName.isEmpty ? "Global" : idleCopy.projectName
            self.projects = self.projects.map { group in
                let matchesProject = (!idleCopy.projectId.isEmpty && group.projectId == idleCopy.projectId)
                    || group.name == targetProjectKey
                guard matchesProject else { return group }
                var nextChats = group.chats.filter { $0.id != chatId }
                let firstIdleIdx = nextChats.firstIndex(where: { $0.phase == "idle" }) ?? nextChats.count
                nextChats.insert(idleCopy, at: firstIdleIdx)
                let nextTotal = group.totalCount.map { max(nextChats.count, $0 + 1) }
                return group.replacingChats(
                    nextChats,
                    activeCount: group.activeCount,
                    totalCount: nextTotal
                )
            }
        }
        rebuildChatLookupCache()
        persistStatusToDiskCache()

        let req = makeRequest(url: url, method: "POST", timeout: 8.0)
        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Task { await self.refreshStatus() }
                return (true, nil)
            } else {
                self.locallyRestoredChats.removeValue(forKey: chatId)
                self.archivedChats = prevArchived
                self.archivedChatsTotal = prevTotal
                self.recentChats = prevRecent
                self.recentChatsTotal = prevRecentTotal
                self.projects = prevProjects
                rebuildChatLookupCache()
                persistStatusToDiskCache()
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return (false, decoded?.error ?? "Failed to restore chat")
            }
        } catch {
            self.locallyRestoredChats.removeValue(forKey: chatId)
            self.archivedChats = prevArchived
            self.archivedChatsTotal = prevTotal
            self.recentChats = prevRecent
            self.recentChatsTotal = prevRecentTotal
            self.projects = prevProjects
            rebuildChatLookupCache()
            persistStatusToDiskCache()
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Cannot reach Mac")
        }
    }

    func deleteChat(chatId: String) async -> (ok: Bool, error: String?) {
        guard let url = URL(string: "\(baseURLString)/api/chat/\(chatId)/delete") else {
            return (false, "Invalid URL")
        }

        let prevArchived = self.archivedChats
        let prevArchivedTotal = self.archivedChatsTotal
        let prevActive = self.activeChats
        let prevRecent = self.recentChats
        let prevPinned = self.pinnedChats
        let prevProjects = self.projects

        self.locallyArchivedAt[chatId] = Date()
        self.locallyRestoredChats.removeValue(forKey: chatId)
        self.locallyPinnedOverrides.removeValue(forKey: chatId)
        let wasArchived = self.archivedChats.contains(where: { $0.id == chatId })
        self.archivedChats.removeAll { $0.id == chatId }
        if wasArchived && self.archivedChatsTotal > 0 {
            self.archivedChatsTotal -= 1
        }
        self.activeChats.removeAll { $0.id == chatId }
        self.recentChats.removeAll { $0.id == chatId }
        self.todayChats.removeAll { $0.id == chatId }
        if !self.engineRecentChats.isEmpty {
            self.engineRecentChats.removeAll { $0.id == chatId }
        }
        if !self.searchedRecentChats.isEmpty {
            self.searchedRecentChats.removeAll { $0.id == chatId }
        }
        self.pinnedChats.removeAll { $0.id == chatId }
        self.labeledChats.removeAll { $0.id == chatId }
        self.projects = self.projects.compactMap { group in
            let nextChats = group.chats.filter { $0.id != chatId }
            if nextChats.count == group.chats.count { return group }
            let isNamedProject = !group.projectId.isEmpty && group.projectId != "outside-of-project"
            if nextChats.isEmpty && !isNamedProject { return nil }
            let nextTotal = group.totalCount.map { max(nextChats.count, $0 - 1) }
            return group.replacingChats(
                nextChats,
                activeCount: nextChats.filter(\.isLiveActive).count,
                totalCount: nextTotal
            )
        }
        recalculateDerivedCounts()
        rebuildChatLookupCache()

        let req = makeRequest(url: url, method: "POST", timeout: 10.0)
        do {
            let (data, response) = try await session.data(for: req)
            let decoded = try? JSONDecoder().decode(SendResponse.self, from: data)
            if let http = response as? HTTPURLResponse, http.statusCode == 200, decoded?.ok == true {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Task { await self.refreshStatus() }
                return (true, nil)
            } else {
                self.locallyArchivedAt.removeValue(forKey: chatId)
                self.archivedChats = prevArchived
                self.archivedChatsTotal = prevArchivedTotal
                self.activeChats = prevActive
                self.recentChats = prevRecent
                self.pinnedChats = prevPinned
                self.projects = prevProjects
                recalculateDerivedCounts()
                rebuildChatLookupCache()
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return (false, decoded?.error ?? "Failed to delete chat")
            }
        } catch {
            self.locallyArchivedAt.removeValue(forKey: chatId)
            self.archivedChats = prevArchived
            self.archivedChatsTotal = prevArchivedTotal
            self.activeChats = prevActive
            self.recentChats = prevRecent
            self.pinnedChats = prevPinned
            self.projects = prevProjects
            recalculateDerivedCounts()
            rebuildChatLookupCache()
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return (false, "Cannot reach Mac")
        }
    }
}

extension iOSBridgeClient: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated {
            let received = session.receivedApplicationContext
            Task { @MainActor in
                if !received.isEmpty {
                    self.handleWatchIncomingPayload(received)
                }
                self.syncSettingsToWatch()
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.handleWatchIncomingPayload(applicationContext)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            self.handleWatchIncomingPayload(message)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        Task { @MainActor in
            self.handleWatchIncomingPayload(userInfo)
        }
    }

    @MainActor
    private func handleWatchIncomingPayload(_ payload: [String: Any]) {
        if let jsonStr = payload["watchSyncedSnapshotJSON"] as? String,
           let parsed = SharedBridgeStore.decodeWatchSyncJSONString(jsonStr),
           parsed.source == "watch" {
            let existing = SharedBridgeStore.loadSnapshot()
            let isFresher = existing.map { parsed.snapshot.updatedAt >= $0.updatedAt.addingTimeInterval(-1.0) } ?? true
            if isFresher {
                var merged = parsed.snapshot
                if merged.projects.isEmpty, let prevProjects = existing?.projects, !prevProjects.isEmpty {
                    merged.projects = prevProjects
                }
                if merged.modelQuotas.isEmpty, let prevQuotas = existing?.modelQuotas, !prevQuotas.isEmpty {
                    merged.modelQuotas = prevQuotas
                }
                if merged.accountTier == nil {
                    merged.accountTier = existing?.accountTier
                }
                let sig = SharedBridgeStore.statusCountsSignature(for: merged)
                self.suppressWatchEchoForSignature = sig
                self.lastPushedWatchSnapshotSig = sig
                self.lastReloadedWidgetCountsSig = sig
                SharedBridgeStore.saveSnapshot(merged)
                LiveActivityManager.shared.syncFromWidgetSnapshot(merged)
                WidgetCenter.shared.reloadAllTimelines()

                if !isSSEConnected && Date().timeIntervalSince(lastSuccessfulStatusSyncAt) > 2.5 {
                    Task {
                        await self.refreshStatus()
                    }
                }
            }
        }
        handleWatchOpenChatRequest(payload)
    }

    @MainActor
    private func observeRemotePhoneOpenRequest(_ req: PhoneOpenChatRequest?) {
        if !hasInitializedPhoneOpenSeq {
            hasInitializedPhoneOpenSeq = true
            lastObservedPhoneOpenSeq = req?.seq ?? 0
            return
        }
        guard let req, req.seq > lastObservedPhoneOpenSeq else { return }
        lastObservedPhoneOpenSeq = req.seq
        if let tsMs = req.tsMs {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            if abs(nowMs - tsMs) > 25_000 {
                return
            }
        }
        handleWatchOpenChatRequest([
            "openChatOnPhone": req.chatId,
            "projectId": req.projectId ?? "",
            "title": req.title ?? "",
            "category": req.category ?? "",
            "badge": req.badge ?? ""
        ])
    }

    @MainActor
    func cycleStatusCategoryFromWatch(category: StatusCounterCategory) async {
        func matchingChats(in list: [WatchChatItem]) -> [WatchChatItem] {
            switch category {
            case .running:
                return list.filter(\.isWorking)
            case .waiting:
                return list.filter(\.isWaiting)
            case .completed:
                return list.filter(\.isCompleted)
            }
        }

        if !isSSEConnected || Date().timeIntervalSince(lastSuccessfulStatusSyncAt) > 2.0 {
            await refreshStatus()
        }

        var candidates = matchingChats(in: activeChats)
        if candidates.isEmpty {
            await refreshStatus()
            candidates = matchingChats(in: activeChats)
        }
        if candidates.isEmpty {
            candidates = activeChats.filter { $0.isWaiting || $0.isCompleted || $0.isWorking }
        }
        guard !candidates.isEmpty else {
            syncSnapshotToSharedStore(forceWidgetReload: true)
            LiveActivityManager.shared.sync(activeChats: activeChats, hostName: hostName)
            return
        }

        var cycleState = SharedBridgeStore.loadCycleState()
        let prevId = cycleState.lastByCategory[category.rawValue] ?? cycleState.focusedChatId
        let chosenIndex: Int
        if candidates.count == 1 {
            chosenIndex = 0
        } else if !prevId.isEmpty,
                  let idx = candidates.firstIndex(where: { $0.id == prevId }) {
            chosenIndex = (idx + 1) % candidates.count
        } else {
            chosenIndex = 0
        }

        let chosen = candidates[chosenIndex]
        cycleState.focusedChatId = chosen.id
        cycleState.focusedCategory = category.rawValue
        cycleState.lastByCategory[category.rawValue] = chosen.id
        cycleState.updatedAt = Date()
        SharedBridgeStore.saveCycleState(cycleState)

        let badge = candidates.count > 1 ? "\(chosenIndex + 1)/\(candidates.count)" : ""
        handleWatchOpenChatRequest([
            "openChatOnPhone": chosen.id,
            "projectId": chosen.projectId,
            "title": chosen.title,
            "projectName": chosen.projectName,
            "category": category.rawValue,
            "badge": badge
        ])
        syncSnapshotToSharedStore(forceWidgetReload: true)
        LiveActivityManager.shared.sync(activeChats: activeChats, hostName: hostName)
    }

    @MainActor
    func openFocusedChatFromWatch(explicitChatId: String = "") async {
        let cleanExplicit = explicitChatId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isSSEConnected || Date().timeIntervalSince(lastSuccessfulStatusSyncAt) > 2.0 || activeChats.isEmpty {
            await refreshStatus()
        }
        let cycleState = SharedBridgeStore.loadCycleState()
        let targetId = !cleanExplicit.isEmpty ? cleanExplicit : cycleState.focusedChatId
        let chosen = (!targetId.isEmpty ? chat(byId: targetId) : nil)
            ?? activeChats.first(where: { $0.isWaiting })
            ?? activeChats.first(where: { $0.isCompleted })
            ?? activeChats.first(where: { $0.isWorking })
            ?? recentChats.first
        syncSnapshotToSharedStore(forceWidgetReload: true)
        LiveActivityManager.shared.sync(activeChats: activeChats, hostName: hostName)
        guard let chosen else { return }
        handleWatchOpenChatRequest([
            "openChatOnPhone": chosen.id,
            "projectId": chosen.projectId,
            "title": chosen.title,
            "projectName": chosen.projectName
        ])
    }

    @MainActor
    private func handleWatchOpenChatRequest(_ payload: [String: Any]) {
        guard let rawChatId = payload["openChatOnPhone"] as? String else { return }
        let chatId = rawChatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatId.isEmpty else { return }

        let now = Date()
        if chatId == lastWatchOpenChatId && now.timeIntervalSince(lastWatchOpenChatAt) < 0.75 {
            return
        }
        lastWatchOpenChatId = chatId
        lastWatchOpenChatAt = now

        let projectId = (payload["projectId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawTitle = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawProjectName = (payload["projectName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let badge = (payload["badge"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let existingChat = chat(byId: chatId)
        let resolvedTitle = !rawTitle.isEmpty ? rawTitle : (existingChat?.title ?? "Chat")
        let resolvedProject = !rawProjectName.isEmpty ? rawProjectName : (existingChat?.projectName ?? "Antigravity")

        let hint = existingChat ?? WatchChatItem(
            id: chatId,
            title: resolvedTitle,
            projectName: resolvedProject,
            projectId: projectId,
            stepCount: 0,
            activeSubagents: 0,
            currentAction: "",
            actionIcon: "bubble.left",
            phase: "idle",
            startedAt: "",
            lastModifiedAt: "",
            pendingQuestionText: nil
        )
        routeToChat(chatId: chatId, hint: hint)

        if UIApplication.shared.applicationState == .active {
            UISelectionFeedbackGenerator().selectionChanged()
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["agy-watch-open-active"])
        } else {
            let content = UNMutableNotificationContent()
            let prefix = badge.isEmpty ? resolvedProject : "\(badge) · \(resolvedProject)"
            content.title = prefix
            content.subtitle = resolvedTitle
            content.body = "Selected from Apple Watch — tap to open"
            content.sound = nil
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = Self.notificationStackThreadId
            content.targetContentIdentifier = chatId
            content.userInfo = [
                "chatId": chatId,
                "projectId": projectId,
                "projectName": resolvedProject,
                "title": resolvedTitle,
                "deepLink": "antigravity-remote://chat/\(chatId)"
            ]
            let request = UNNotificationRequest(
                identifier: "agy-watch-open-active",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }
    }
}

extension iOSBridgeClient: UNUserNotificationCenterDelegate {
    nonisolated private static func extractChatId(from notification: UNNotification) -> String {
        let request = notification.request
        let content = request.content
        let info = content.userInfo

        if let raw = (info["chatId"] as? String) ?? (info["chat_id"] as? String) ?? (info["conversationId"] as? String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let target = content.targetContentIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !target.isEmpty {
            if target.contains("://"), let url = URL(string: target) {
                let pathId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !pathId.isEmpty { return pathId }
            } else {
                return target
            }
        }
        for key in ["deepLink", "click", "url"] {
            if let rawURL = info[key] as? String,
               let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let pathId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let queryId = comps?.queryItems?.first(where: { $0.name == "id" || $0.name == "chatId" })?.value ?? ""
                let resolved = (!pathId.isEmpty ? pathId : queryId).trimmingCharacters(in: .whitespacesAndNewlines)
                if !resolved.isEmpty { return resolved }
            }
        }
        let threadId = content.threadIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !threadId.isEmpty && threadId != Self.notificationStackThreadId {
            return threadId
        }
        let reqId = request.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["agy-wait-", "agy-done-"] where reqId.hasPrefix(prefix) {
            let rest = String(reqId.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return rest }
        }
        return ""
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let chatId = Self.extractChatId(from: notification)
        let isAnswerNotice = (notification.request.content.userInfo["type"] as? String) == "answer-failed"
        let viewingSameChat = await MainActor.run {
            guard !chatId.isEmpty, !isAnswerNotice else { return false }
            return self.isActivelyViewingChat(chatId)
        }
        if viewingSameChat {
            return []
        }
        return [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleIncomingNotificationResponse(response, completionHandler: completionHandler)
            }
        } else {
            Task { @MainActor in
                self.handleIncomingNotificationResponse(response, completionHandler: completionHandler)
            }
        }
    }

    @MainActor
    func handleIncomingNotificationResponse(
        _ response: UNNotificationResponse,
        completionHandler: (() -> Void)? = nil
    ) {
        let now = Date()
        recentHandledNotificationKeys = recentHandledNotificationKeys.filter { now.timeIntervalSince($0.value) < 3.0 }
        let dedupKey = "\(response.notification.request.identifier)|\(response.actionIdentifier)"
        let isBackgroundButtonAction = (
            response.actionIdentifier == "APPROVE_ACTION"
            || response.actionIdentifier == "SKIP_ACTION"
            || response.actionIdentifier == "REPLY_ACTION"
        )
        if let prev = recentHandledNotificationKeys[dedupKey], now.timeIntervalSince(prev) < 1.5 {
            if !isBackgroundButtonAction {
                let chatId = Self.extractChatId(from: response.notification)
                if !chatId.isEmpty && pendingDeepLinkChatId != chatId {
                    routeToChat(chatId: chatId)
                }
            }
            completionHandler?()
            return
        }
        recentHandledNotificationKeys[dedupKey] = now

        let content = response.notification.request.content
        let info = content.userInfo
        let chatId = Self.extractChatId(from: response.notification)
        let projectId = info["projectId"] as? String ?? ""
        let notifType = info["type"] as? String ?? ""

        if response.actionIdentifier == "APPROVE_ACTION", !chatId.isEmpty {
            Task { @MainActor in
                await self.performNotificationApprove(chatId: chatId, projectId: projectId, content: content)
                completionHandler?()
            }
            return
        }

        if response.actionIdentifier == "SKIP_ACTION", !chatId.isEmpty {
            Task { @MainActor in
                await self.performNotificationSkip(chatId: chatId, projectId: projectId, content: content)
                completionHandler?()
            }
            return
        }

        if response.actionIdentifier == "REPLY_ACTION",
           let textResp = response as? UNTextInputNotificationResponse {
            let replyText = textResp.userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !replyText.isEmpty && !chatId.isEmpty {
                Task { @MainActor in
                    await self.performNotificationReply(chatId: chatId, projectId: projectId, content: content, replyText: replyText)
                    completionHandler?()
                }
                return
            }
            completionHandler?()
            return
        }

        if !chatId.isEmpty {
            let hintTitle = (info["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (content.subtitle.isEmpty ? "Chat" : content.subtitle)
            let hintProject = (info["projectName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Antigravity"
            let hintPhase = (info["phase"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (notifType == "waiting" ? "waitingForUser" : "idle")
            let hintQuestion = (info["pendingQuestionText"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let hintError = (info["errorText"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let hintItem = WatchChatItem(
                id: chatId,
                title: hintTitle,
                projectName: hintProject,
                projectId: projectId,
                stepCount: 0,
                activeSubagents: 0,
                currentAction: "",
                actionIcon: "bubble.left",
                phase: hintPhase,
                startedAt: "",
                lastModifiedAt: "",
                pendingQuestionText: hintQuestion,
                errorText: hintError
            )
            self.routeToChat(chatId: chatId, hint: hintItem)
        } else if let rawURL = (info["deepLink"] as? String) ?? (info["click"] as? String) ?? (info["url"] as? String),
                  let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            _ = self.handlePairingURL(url)
        }
        completionHandler?()
    }

    @MainActor
    private func performNotificationApprove(chatId: String, projectId: String, content: UNNotificationContent) async {
        let shown = QuestionApproval.ShownQuestion(userInfo: content.userInfo)
        guard case .submit(let questionId, let optionIndex) = shown.approveDecision else {
            reportUnansweredQuestion(chatId: chatId, content: content, message: QuestionApproval.openChatMessage)
            return
        }
        let outcome = await self.answerQuestion(
            chatId: chatId,
            projectId: projectId,
            answers: [QuestionAnswerPayload(optionIndices: [optionIndex], writeIn: "", skip: false)],
            questionId: questionId,
            shownOnCloud: content.userInfo["shownOnCloud"] as? Bool
        )
        if let message = QuestionApproval.message(for: outcome, action: .approve, onCloud: content.userInfo["shownOnCloud"] as? Bool == true) {
            reportUnansweredQuestion(chatId: chatId, content: content, message: message)
        }
    }

    @MainActor
    private func performNotificationSkip(chatId: String, projectId: String, content: UNNotificationContent) async {
        guard let questionId = QuestionApproval.ShownQuestion(userInfo: content.userInfo).questionId else {
            reportUnansweredQuestion(chatId: chatId, content: content, message: QuestionApproval.openChatMessage)
            return
        }
        let outcome = await self.answerQuestion(
            chatId: chatId,
            projectId: projectId,
            answers: [],
            action: "skip",
            questionId: questionId,
            shownOnCloud: content.userInfo["shownOnCloud"] as? Bool
        )
        if let message = QuestionApproval.message(for: outcome, action: .skip, onCloud: content.userInfo["shownOnCloud"] as? Bool == true) {
            reportUnansweredQuestion(chatId: chatId, content: content, message: message)
        }
    }

    @MainActor
    private func performNotificationReply(chatId: String, projectId: String, content: UNNotificationContent, replyText: String) async {
        let info = content.userInfo
        let questionId = QuestionApproval.ShownQuestion(userInfo: info).questionId
        let hasError = (info["errorText"] as? String)?.isEmpty == false
        let onCloud = info["shownOnCloud"] as? Bool == true
        let action = onCloud ? SendAction(onlyRuntime: .cloud) : nil
        guard (info["type"] as? String) == "waiting", questionId != nil || !hasError else {
            _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: replyText, action: action)
            return
        }
        let outcome = await self.answerQuestion(
            chatId: chatId,
            projectId: projectId,
            answers: [QuestionAnswerPayload(optionIndices: [], writeIn: replyText, skip: false)],
            questionId: questionId,
            shownOnCloud: content.userInfo["shownOnCloud"] as? Bool
        )
        if questionId == nil, case .failed = outcome {
            // An older bridge without ids, where the chat waits with no dialog to fill in.
            _ = await self.sendMessage(chatId: chatId, projectId: projectId, text: replyText, action: action)
            return
        }
        if let message = QuestionApproval.message(for: outcome, action: .answer, onCloud: content.userInfo["shownOnCloud"] as? Bool == true) {
            // The typed text comes back in the notice, so nothing the person wrote is lost.
            reportUnansweredQuestion(chatId: chatId, content: content, message: "\(message)\nYour reply: \(replyText)")
        }
    }

    /// Says what happened and leads to the chat: right away when the app is open, on tap otherwise.
    @MainActor
    private func reportUnansweredQuestion(chatId: String, content source: UNNotificationContent, message: String) {
        let content = UNMutableNotificationContent()
        content.title = (source.userInfo["projectName"] as? String) ?? ProductName.display
        content.subtitle = source.subtitle
        content.body = message
        content.sound = .default
        content.threadIdentifier = Self.notificationStackThreadId
        content.targetContentIdentifier = chatId
        content.userInfo = [
            "chatId": chatId,
            "projectId": (source.userInfo["projectId"] as? String) ?? "",
            "projectName": (source.userInfo["projectName"] as? String) ?? "",
            "title": (source.userInfo["title"] as? String) ?? "",
            "deepLink": "antigravity-remote://chat/\(chatId)",
            "type": "answer-failed"
        ]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "agy-answer-\(chatId)", content: content, trigger: nil)
        )
        routeToChat(chatId: chatId)
    }
}
