import CryptoKit
import Foundation
import Security

// MARK: - Shared Models (App + Home Screen Widgets + Share Extension)

public enum CloudFallbackMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case preferCloud
    case macOnly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto:
            return "Auto (Mac Primary, Cloud When Asleep)"
        case .preferCloud:
            return "Cloud Only (Force 24/7 Cloud)"
        case .macOnly:
            return "Mac Only (No Cloud Fallback)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .preferCloud: return "Cloud"
        case .macOnly: return "Mac Only"
        }
    }
}

public struct MacOnlyToolCapability: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let icon: String

    public init(id: String, title: String, detail: String, icon: String) {
        self.id = id
        self.title = title
        self.detail = detail
        self.icon = icon
    }
}

public enum MacOnlyToolsCatalog {
    public static let compactSummary = "Social Chrome :9222, Xcode/iPhone USB, Mac CoreAudio & Keychain"

    public static let cloudReadySummary = "Coding & Git, Web Search, Gmail/Calendar/Drive, YouGile, Telegram, Lifelog, Cognee RAG, Sentry/VocaAI/Stores"

    public static let defaultCapabilities: [MacOnlyToolCapability] = [
        MacOnlyToolCapability(
            id: "social_chrome_9222",
            title: "Social & Marketplace Chrome (:9222)",
            detail: "X, LinkedIn, Instagram, Threads, Facebook, Zalo & WhatsApp browser actions (residential IP anti-ban lock)",
            icon: "safari.fill"
        ),
        MacOnlyToolCapability(
            id: "xcode_iphone_usb",
            title: "Xcode & iPhone Hardware Deploy",
            detail: "xcodebuild, physical iOS/watchOS device installs, Simulator & USB WebDriverAgent (iphone MCP)",
            icon: "hammer.fill"
        ),
        MacOnlyToolCapability(
            id: "mac_coreaudio_mlx",
            title: "Mac CoreAudio & Apple Silicon ML",
            detail: "Mac room mic tap, local Metal mlx-audio Whisper/Kokoro & Desktop HUD / Electron CDP",
            icon: "waveform.and.mic"
        ),
        MacOnlyToolCapability(
            id: "macos_keychain_local",
            title: "macOS Keychain & Local Mac Ports",
            detail: "Keychain-bound desktop cookies, local Apple Health exports & Mac localhost dev previews",
            icon: "key.horizontal.fill"
        )
    ]

    public static var defaultDisplayLines: [String] {
        defaultCapabilities.map { "\($0.title): \($0.detail)" }
    }
}

public struct RendezvousEndpointBeacon: Codable, Equatable, Sendable {
    public let v: Int
    public let url: String
    public let lan: String
    public let mesh: String?
    public let host: String
    public let ts: Double
    public let cloud: String?
    public let role: String?

    enum CodingKeys: String, CodingKey {
        case v, url, lan, mesh, host, ts, cloud, role
    }

    public init(
        v: Int = 1,
        url: String,
        lan: String,
        mesh: String? = nil,
        host: String,
        ts: Double,
        cloud: String? = nil,
        role: String? = nil
    ) {
        self.v = v
        self.url = url
        self.lan = lan
        self.mesh = mesh
        self.host = host
        self.ts = ts
        self.cloud = cloud
        self.role = role
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        self.url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.lan = try c.decodeIfPresent(String.self, forKey: .lan) ?? ""
        self.mesh = try c.decodeIfPresent(String.self, forKey: .mesh)
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? "Mac"
        self.ts = try c.decodeIfPresent(Double.self, forKey: .ts) ?? 0
        self.cloud = try c.decodeIfPresent(String.self, forKey: .cloud)
        self.role = try c.decodeIfPresent(String.self, forKey: .role)
    }

    public var isCloudBeacon: Bool {
        role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "cloud"
    }
}

public struct SharedBridgeCredentials: Codable, Equatable, Sendable {
    public var hostAddress: String
    public var tailscaleAddress: String
    public var remoteURL: String
    public var authToken: String
    public var hostName: String
    public var preferInternet: Bool
    public var rendezvousGistId: String
    public var cloudFallbackURL: String
    public var cloudAuthToken: String
    public var cloudFallbackMode: CloudFallbackMode

    enum CodingKeys: String, CodingKey {
        case hostAddress, tailscaleAddress, remoteURL, authToken, hostName, preferInternet, rendezvousGistId
        case cloudFallbackURL, cloudAuthToken, cloudFallbackMode
    }

    public init(
        hostAddress: String = "",
        tailscaleAddress: String = "",
        remoteURL: String = "",
        authToken: String = SharedBridgeStore.defaultBootstrapAuthToken,
        hostName: String = "Mac",
        preferInternet: Bool = false,
        rendezvousGistId: String = SharedBridgeStore.defaultRendezvousGistId,
        cloudFallbackURL: String = SharedBridgeStore.defaultCloudFallbackURL,
        cloudAuthToken: String = "",
        cloudFallbackMode: CloudFallbackMode = .auto
    ) {
        self.hostAddress = hostAddress
        self.tailscaleAddress = tailscaleAddress
        self.remoteURL = remoteURL
        self.authToken = authToken
        self.hostName = hostName
        self.preferInternet = preferInternet
        self.rendezvousGistId = rendezvousGistId
        self.cloudFallbackURL = cloudFallbackURL
        self.cloudAuthToken = cloudAuthToken
        self.cloudFallbackMode = cloudFallbackMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.hostAddress = try c.decodeIfPresent(String.self, forKey: .hostAddress) ?? ""
        self.tailscaleAddress = try c.decodeIfPresent(String.self, forKey: .tailscaleAddress) ?? ""
        self.remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL) ?? ""
        let rawToken = (try c.decodeIfPresent(String.self, forKey: .authToken) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.authToken = rawToken.isEmpty ? SharedBridgeStore.defaultBootstrapAuthToken : rawToken
        self.hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? "Mac"
        self.preferInternet = try c.decodeIfPresent(Bool.self, forKey: .preferInternet) ?? false
        let rawGist = (try c.decodeIfPresent(String.self, forKey: .rendezvousGistId) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.rendezvousGistId = rawGist.isEmpty ? SharedBridgeStore.defaultRendezvousGistId : rawGist
        let rawCloud = (try c.decodeIfPresent(String.self, forKey: .cloudFallbackURL) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloudFallbackURL = rawCloud.isEmpty ? SharedBridgeStore.defaultCloudFallbackURL : rawCloud
        self.cloudAuthToken = (try c.decodeIfPresent(String.self, forKey: .cloudAuthToken) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloudFallbackMode = try c.decodeIfPresent(CloudFallbackMode.self, forKey: .cloudFallbackMode) ?? .auto
    }

    public static func isTailscaleMeshEndpoint(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let hostPart: String
        if let comps = URLComponents(string: lower.contains("://") ? lower : "http://\(lower)"),
           let h = comps.host {
            hostPart = h
        } else {
            hostPart = String(lower.split(separator: ":").first ?? "")
        }
        if hostPart.hasSuffix(".ts.net") { return true }
        let octets = hostPart.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets[0] == 100, octets[1] >= 64, octets[1] <= 127 {
            return true
        }
        return false
    }

    public static func normalizedBaseURL(from raw: String, defaultHTTPS: Bool = false) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        if defaultHTTPS {
            let lower = trimmed.lowercased()
            let looksLocal = lower.hasPrefix("127.")
                || lower.hasPrefix("localhost")
                || lower.hasPrefix("192.168.")
                || lower.hasPrefix("10.")
                || lower.contains(".local")
                || isTailscaleMeshEndpoint(lower)
            return looksLocal ? "http://\(trimmed)" : "https://\(trimmed)"
        }
        return "http://\(trimmed)"
    }

    public var lanBaseURL: String { Self.normalizedBaseURL(from: hostAddress) }
    public var tailscaleBaseURL: String { Self.normalizedBaseURL(from: tailscaleAddress) }
    public var remoteBaseURL: String { Self.normalizedBaseURL(from: remoteURL) }
    public var cloudBaseURL: String { Self.normalizedBaseURL(from: cloudFallbackURL, defaultHTTPS: true) }

    public var effectiveCloudAuthToken: String {
        let overrideToken = cloudAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return overrideToken.isEmpty ? authToken.trimmingCharacters(in: .whitespacesAndNewlines) : overrideToken
    }

    public var isCloudFallbackAllowed: Bool {
        cloudFallbackMode != .macOnly && !cloudBaseURL.isEmpty
    }

    public var candidateBaseURLs: [(base: String, isLAN: Bool)] {
        let mesh = tailscaleBaseURL
        let lan = lanBaseURL
        let remote = remoteBaseURL
        var list: [(String, Bool)] = []
        // Tailscale WireGuard mesh works across both AP-isolated Wi-Fi and 5G/LTE with <15ms latency
        if !mesh.isEmpty {
            list.append((mesh, true))
        }
        if preferInternet {
            if !remote.isEmpty && !list.contains(where: { $0.0 == remote }) { list.append((remote, false)) }
            if !lan.isEmpty && !list.contains(where: { $0.0 == lan }) { list.append((lan, true)) }
        } else {
            if !lan.isEmpty && !list.contains(where: { $0.0 == lan }) { list.append((lan, true)) }
            if !remote.isEmpty && !list.contains(where: { $0.0 == remote }) { list.append((remote, false)) }
        }
        return list
    }

    public var isConfigured: Bool {
        !tailscaleBaseURL.isEmpty || !lanBaseURL.isEmpty || !remoteBaseURL.isEmpty || (isCloudFallbackAllowed && !cloudBaseURL.isEmpty)
    }
}

public struct SharedChatSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let projectName: String
    public let projectId: String
    public let phase: String
    public let currentAction: String
    public let stepCount: Int
    public let activeSubagents: Int
    public let pendingQuestionText: String?

    public var isWaiting: Bool { phase == "waitingForUser" }
    public var isRunning: Bool { phase == "running" }
    public var isBackgroundTask: Bool { phase == "backgroundTask" }
    public var isWorking: Bool { isRunning || isBackgroundTask }
    public var isCompleted: Bool { phase == "completed" }

    enum CodingKeys: String, CodingKey {
        case id, title, projectName, projectId, phase, currentAction, stepCount, activeSubagents, pendingQuestionText
    }

    public init(
        id: String,
        title: String,
        projectName: String,
        projectId: String,
        phase: String,
        currentAction: String,
        stepCount: Int,
        activeSubagents: Int = 0,
        pendingQuestionText: String? = nil
    ) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.projectId = projectId
        self.phase = phase
        self.currentAction = currentAction
        self.stepCount = stepCount
        self.activeSubagents = activeSubagents
        self.pendingQuestionText = pendingQuestionText
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Chat"
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "Global"
        self.projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        self.phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "idle"
        self.currentAction = try c.decodeIfPresent(String.self, forKey: .currentAction) ?? ""
        self.stepCount = try c.decodeIfPresent(Int.self, forKey: .stepCount) ?? 0
        self.activeSubagents = try c.decodeIfPresent(Int.self, forKey: .activeSubagents) ?? 0
        self.pendingQuestionText = try c.decodeIfPresent(String.self, forKey: .pendingQuestionText)
    }
}

public struct SharedProjectSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let projectId: String
    public let activeCount: Int
    public let totalCount: Int

    public init(id: String, name: String, projectId: String, activeCount: Int, totalCount: Int) {
        self.id = id
        self.name = name
        self.projectId = projectId
        self.activeCount = activeCount
        self.totalCount = totalCount
    }
}

public struct SharedModelQuota: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let shortName: String
    public let remainingFraction: Double
    public let remainingPercent: Int
    public let resetTime: String?

    public init(
        id: String,
        name: String,
        shortName: String,
        remainingFraction: Double,
        remainingPercent: Int,
        resetTime: String?
    ) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.remainingFraction = remainingFraction
        self.remainingPercent = remainingPercent
        self.resetTime = resetTime
    }

    public static func deriveShortName(from fullName: String) -> String {
        let lower = fullName.lowercased()
        if lower.contains("neon") { return "Neon" }
        if lower.contains("helium") { return "Helium" }
        if lower.contains("hydrogen") { return "Hydrogen" }
        if lower.contains("carbon") { return "Carbon" }
        if lower.contains("pro") { return "Pro" }
        if lower.contains("flash") { return "Flash" }
        if lower.contains("claude") { return "Claude" }
        return fullName
            .replacingOccurrences(of: "Gemini 4 ", with: "")
            .replacingOccurrences(of: "Gemini 3 ", with: "")
            .replacingOccurrences(of: "Gemini 2.5 ", with: "")
            .replacingOccurrences(of: "Gemini ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum StatusCounterCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case running
    case waiting
    case completed

    public var id: String { rawValue }

    public static func from(_ raw: String) -> StatusCounterCategory {
        StatusCounterCategory(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .running
    }

    public func matches(_ chat: SharedChatSummary) -> Bool {
        switch self {
        case .running:
            return chat.isWorking
        case .waiting:
            return chat.isWaiting
        case .completed:
            return chat.isCompleted
        }
    }
}

public struct SharedStatusCycleState: Codable, Equatable, Sendable {
    public var focusedChatId: String
    public var focusedCategory: String
    public var lastByCategory: [String: String]
    public var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case focusedChatId, focusedCategory, lastByCategory, updatedAt
    }

    public init(
        focusedChatId: String = "",
        focusedCategory: String = "",
        lastByCategory: [String: String] = [:],
        updatedAt: Date = Date()
    ) {
        self.focusedChatId = focusedChatId
        self.focusedCategory = focusedCategory
        self.lastByCategory = lastByCategory
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.focusedChatId = try c.decodeIfPresent(String.self, forKey: .focusedChatId) ?? ""
        self.focusedCategory = try c.decodeIfPresent(String.self, forKey: .focusedCategory) ?? ""
        self.lastByCategory = try c.decodeIfPresent([String: String].self, forKey: .lastByCategory) ?? [:]
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

public struct SharedWidgetSnapshot: Codable, Equatable, Sendable {
    public var hostName: String
    public var isConnected: Bool
    public var isCloudFallback: Bool
    public var unavailableMacToolsSummary: String?
    public var activeCount: Int
    public var runningCount: Int
    public var waitingCount: Int
    public var completedCount: Int
    public var localPortsCount: Int
    public var activeDevTunnelsCount: Int
    public var activeChats: [SharedChatSummary]
    public var recentChats: [SharedChatSummary]
    public var projects: [SharedProjectSummary]
    public var modelQuotas: [SharedModelQuota]
    public var accountTier: String?
    public var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case hostName, isConnected, isCloudFallback, unavailableMacToolsSummary
        case activeCount, runningCount, waitingCount, completedCount
        case localPortsCount, activeDevTunnelsCount
        case activeChats, recentChats, projects, modelQuotas
        case accountTier, updatedAt
    }

    public init(
        hostName: String = "Mac",
        isConnected: Bool = false,
        isCloudFallback: Bool = false,
        unavailableMacToolsSummary: String? = nil,
        activeCount: Int = 0,
        runningCount: Int? = nil,
        waitingCount: Int = 0,
        completedCount: Int? = nil,
        localPortsCount: Int = 0,
        activeDevTunnelsCount: Int = 0,
        activeChats: [SharedChatSummary] = [],
        recentChats: [SharedChatSummary] = [],
        projects: [SharedProjectSummary] = [],
        modelQuotas: [SharedModelQuota] = [],
        accountTier: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.hostName = hostName
        self.isConnected = isConnected
        self.isCloudFallback = isCloudFallback
        self.unavailableMacToolsSummary = unavailableMacToolsSummary
        self.activeCount = activeCount
        self.waitingCount = waitingCount
        self.runningCount = runningCount ?? activeChats.filter(\.isWorking).count
        self.completedCount = completedCount ?? activeChats.filter(\.isCompleted).count
        self.localPortsCount = localPortsCount
        self.activeDevTunnelsCount = activeDevTunnelsCount
        self.activeChats = activeChats
        self.recentChats = recentChats
        self.projects = projects
        self.modelQuotas = modelQuotas
        self.accountTier = accountTier
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? "Mac"
        self.isConnected = try c.decodeIfPresent(Bool.self, forKey: .isConnected) ?? false
        self.isCloudFallback = try c.decodeIfPresent(Bool.self, forKey: .isCloudFallback) ?? false
        self.unavailableMacToolsSummary = try c.decodeIfPresent(String.self, forKey: .unavailableMacToolsSummary)
        let decodedChats = try c.decodeIfPresent([SharedChatSummary].self, forKey: .activeChats) ?? []
        let decodedActive = try c.decodeIfPresent(Int.self, forKey: .activeCount) ?? 0
        let decodedWaiting = try c.decodeIfPresent(Int.self, forKey: .waitingCount) ?? decodedChats.filter(\.isWaiting).count
        self.activeCount = decodedActive
        self.waitingCount = decodedWaiting
        self.runningCount = try c.decodeIfPresent(Int.self, forKey: .runningCount)
            ?? (decodedChats.isEmpty ? max(0, decodedActive - decodedWaiting) : decodedChats.filter(\.isWorking).count)
        self.completedCount = try c.decodeIfPresent(Int.self, forKey: .completedCount)
            ?? decodedChats.filter(\.isCompleted).count
        self.localPortsCount = try c.decodeIfPresent(Int.self, forKey: .localPortsCount) ?? 0
        self.activeDevTunnelsCount = try c.decodeIfPresent(Int.self, forKey: .activeDevTunnelsCount) ?? 0
        self.activeChats = decodedChats
        self.recentChats = try c.decodeIfPresent([SharedChatSummary].self, forKey: .recentChats) ?? []
        self.projects = try c.decodeIfPresent([SharedProjectSummary].self, forKey: .projects) ?? []
        self.modelQuotas = try c.decodeIfPresent([SharedModelQuota].self, forKey: .modelQuotas) ?? []
        self.accountTier = try c.decodeIfPresent(String.self, forKey: .accountTier)
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public var effectiveRunningCount: Int {
        max(runningCount, activeChats.filter(\.isWorking).count)
    }

    public var effectiveWaitingCount: Int {
        max(waitingCount, activeChats.filter(\.isWaiting).count)
    }

    public var effectiveCompletedCount: Int {
        max(completedCount, activeChats.filter(\.isCompleted).count)
    }

    public func candidates(for category: StatusCounterCategory) -> [SharedChatSummary] {
        activeChats.filter { category.matches($0) }
    }

    public static let placeholder = SharedWidgetSnapshot(
        hostName: "MacBook Pro",
        isConnected: true,
        activeCount: 2,
        waitingCount: 1,
        localPortsCount: 2,
        activeDevTunnelsCount: 1,
        activeChats: [
            SharedChatSummary(
                id: "preview-1",
                title: "Refactor dashboard widgets & share sheet",
                projectName: "Antigravity",
                projectId: "antigravity",
                phase: "waitingForUser",
                currentAction: "Ready to deploy changes?",
                stepCount: 12,
                pendingQuestionText: "Ready to deploy changes?"
            ),
            SharedChatSummary(
                id: "preview-2",
                title: "Optimize live port discovery scanner",
                projectName: "agent-orchestrator",
                projectId: "agent-orchestrator",
                phase: "running",
                currentAction: "Running Swift build...",
                stepCount: 7
            )
        ],
        recentChats: [],
        projects: [
            SharedProjectSummary(id: "agent-orchestrator", name: "agent-orchestrator", projectId: "agent-orchestrator", activeCount: 1, totalCount: 14),
            SharedProjectSummary(id: "antigravity", name: "Antigravity", projectId: "antigravity", activeCount: 1, totalCount: 9),
            SharedProjectSummary(id: "web-app", name: "web-app", projectId: "web-app", activeCount: 0, totalCount: 5)
        ],
        modelQuotas: [
            SharedModelQuota(id: "neon", name: "Gemini 4 Neon", shortName: "Neon", remainingFraction: 0.84, remainingPercent: 84, resetTime: nil),
            SharedModelQuota(id: "hydrogen", name: "Gemini 4 Hydrogen", shortName: "Hydrogen", remainingFraction: 0.96, remainingPercent: 96, resetTime: nil),
            SharedModelQuota(id: "carbon", name: "Gemini 4 Carbon", shortName: "Carbon", remainingFraction: 0.62, remainingPercent: 62, resetTime: nil)
        ],
        accountTier: "Pro",
        updatedAt: Date()
    )
}

// MARK: - Keychain-Backed Shared Store (Works across Main App, Widgets, and Share Extension)

public enum SharedBridgeStore {
    public static let defaultBootstrapAuthToken = ""
    public static let defaultRendezvousGistId = ""
    public static let defaultCloudFallbackURL = ""

    private static let serviceName = "com.solotounicorn.AntigravityRemote.bridge"
    private static let sharedGroupSuffix = "com.solotounicorn.AntigravityRemote.shared"
    private static let fallbackTeamPrefix = ""
    private static let credentialsAccount = "bridgeCredentialsV1"
    private static let snapshotAccount = "widgetSnapshotV1"
    private static let cycleStateAccount = "statusCycleStateV1"

    private static let lock = NSLock()
    private static var cachedAccessGroup: String??

    private static func resolvedAccessGroup() -> String? {
        lock.lock()
        if let cached = cachedAccessGroup {
            lock.unlock()
            return cached
        }
        lock.unlock()

        // Discover the exact AppIdentifierPrefix from our own bundle's default keychain group
        let probeAccount = "__agy_prefix_probe__"
        let probeQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: probeAccount,
            kSecReturnAttributes as String: true
        ]

        var result: AnyObject?
        var status = SecItemCopyMatching(probeQuery as CFDictionary, &result)
        if status == errSecItemNotFound {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: probeAccount,
                kSecValueData as String: Data("1".utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
            _ = SecItemAdd(addQuery as CFDictionary, nil)
            status = SecItemCopyMatching(probeQuery as CFDictionary, &result)
        }

        var group: String? = fallbackTeamPrefix.isEmpty ? nil : "\(fallbackTeamPrefix).\(sharedGroupSuffix)"
        if status == errSecSuccess,
           let dict = result as? [String: Any],
           let defaultGroup = dict[kSecAttrAccessGroup as String] as? String,
           let dotIdx = defaultGroup.firstIndex(of: ".") {
            let prefix = String(defaultGroup[..<dotIdx])
            if !prefix.isEmpty {
                group = "\(prefix).\(sharedGroupSuffix)"
            }
        }

        lock.lock()
        cachedAccessGroup = group
        lock.unlock()
        return group
    }

    private static func writeData(_ data: Data, account: String) {
        let group = resolvedAccessGroup()
        if let group, writeData(data, account: account, accessGroup: group) {
            return
        }
        _ = writeData(data, account: account, accessGroup: nil)
    }

    private static func writeData(_ data: Data, account: String, accessGroup: String?) -> Bool {
        var baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            baseQuery[kSecAttrAccessGroup as String] = accessGroup
        }

        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess
        }
        return false
    }

    private static func readData(account: String) -> Data? {
        if let group = resolvedAccessGroup(),
           let data = readData(account: account, accessGroup: group) {
            return data
        }
        return readData(account: account, accessGroup: nil)
    }

    private static func readData(account: String, accessGroup: String?) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return data
    }

    // MARK: - Credentials

    public static func saveCredentials(_ creds: SharedBridgeCredentials) {
        guard let data = try? JSONEncoder().encode(creds) else { return }
        writeData(data, account: credentialsAccount)
    }

    public static func loadCredentials() -> SharedBridgeCredentials {
        guard let data = readData(account: credentialsAccount),
              var decoded = try? JSONDecoder().decode(SharedBridgeCredentials.self, from: data) else {
            return SharedBridgeCredentials()
        }
        if decoded.authToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.authToken = defaultBootstrapAuthToken
        }
        if decoded.rendezvousGistId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.rendezvousGistId = defaultRendezvousGistId
        }
        if decoded.cloudFallbackURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.cloudFallbackURL = defaultCloudFallbackURL
        }
        return decoded
    }

    // MARK: - Snapshot

    public static func saveSnapshot(_ snapshot: SharedWidgetSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        writeData(data, account: snapshotAccount)
    }

    public static func loadSnapshot() -> SharedWidgetSnapshot? {
        guard let data = readData(account: snapshotAccount) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SharedWidgetSnapshot.self, from: data)
    }

    // MARK: - MacBook-Style 3-Status Counter Cycle State (Blue Running · Orange Waiting · Green Completed)

    public static func saveCycleState(_ state: SharedStatusCycleState) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }
        writeData(data, account: cycleStateAccount)
    }

    public static func loadCycleState() -> SharedStatusCycleState {
        guard let data = readData(account: cycleStateAccount) else {
            return SharedStatusCycleState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(SharedStatusCycleState.self, from: data)) ?? SharedStatusCycleState()
    }

    public static func cycleNextChat(
        in snapshot: SharedWidgetSnapshot,
        category: StatusCounterCategory
    ) -> (chat: SharedChatSummary, index: Int, total: Int)? {
        let candidates = snapshot.candidates(for: category)
        guard !candidates.isEmpty else { return nil }

        var state = loadCycleState()
        let prevId = state.lastByCategory[category.rawValue] ?? state.focusedChatId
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
        state.focusedChatId = chosen.id
        state.focusedCategory = category.rawValue
        state.lastByCategory[category.rawValue] = chosen.id
        state.updatedAt = Date()
        saveCycleState(state)
        return (chosen, chosenIndex + 1, candidates.count)
    }

    public static func resolveFocusedChat(
        in snapshot: SharedWidgetSnapshot
    ) -> (chat: SharedChatSummary, category: StatusCounterCategory, index: Int, total: Int)? {
        let allRelevant = snapshot.activeChats.filter { $0.isWaiting || $0.isCompleted || $0.isWorking }
        guard !allRelevant.isEmpty else { return nil }

        let state = loadCycleState()
        if !state.focusedChatId.isEmpty,
           let matched = allRelevant.first(where: { $0.id == state.focusedChatId }) {
            let cat: StatusCounterCategory = matched.isWaiting ? .waiting : (matched.isCompleted ? .completed : .running)
            let list = snapshot.candidates(for: cat)
            let idx = (list.firstIndex(where: { $0.id == matched.id }) ?? 0) + 1
            return (matched, cat, idx, max(1, list.count))
        }

        let primary = allRelevant.first(where: { $0.isWaiting })
            ?? allRelevant.first(where: { $0.isCompleted })
            ?? allRelevant.first(where: { $0.isRunning })
            ?? allRelevant[0]
        let cat: StatusCounterCategory = primary.isWaiting ? .waiting : (primary.isCompleted ? .completed : .running)
        let list = snapshot.candidates(for: cat)
        let idx = (list.firstIndex(where: { $0.id == primary.id }) ?? 0) + 1
        return (primary, cat, idx, max(1, list.count))
    }
}

// MARK: - Encrypted Cloud Rendezvous Resolver (Zero-QR Auto-Discovery over Internet)

public enum SharedRendezvousCrypto {
    public static func deriveSymmetricKey(authToken: String) -> SymmetricKey {
        let ikm = SymmetricKey(data: Data(authToken.utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("AntigravityRendezvousSaltV1".utf8),
            info: Data("AES256GCM-Beacon".utf8),
            outputByteCount: 32
        )
    }

    public static func deriveNtfyTopic(authToken: String) -> String {
        let topicKey = SymmetricKey(data: Data("AntigravityRendezvousTopicV1".utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(authToken.utf8), using: topicKey)
        let hex = mac.prefix(14).map { String(format: "%02x", $0) }.joined()
        return "agy-rv-\(hex)"
    }

    public static func decryptBeacon(from rawText: String, authToken: String) -> RendezvousEndpointBeacon? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cleanToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return nil }

        let encString: String
        if trimmed.hasPrefix("v1:") {
            encString = trimmed
        } else if let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let enc = obj["enc"] as? String,
                  enc.hasPrefix("v1:") {
            encString = enc
        } else {
            return nil
        }

        let b64 = String(encString.dropFirst(3))
        guard let combinedData = Data(base64Encoded: b64) else { return nil }
        let key = deriveSymmetricKey(authToken: cleanToken)
        guard let sealedBox = try? AES.GCM.SealedBox(combined: combinedData),
              let plainData = try? AES.GCM.open(sealedBox, using: key),
              let decoded = try? JSONDecoder().decode(RendezvousEndpointBeacon.self, from: plainData),
              !decoded.url.isEmpty else {
            return nil
        }
        return decoded
    }
}

public actor SharedRendezvousResolver {
    public static let shared = SharedRendezvousResolver()

    private var inFlightTask: Task<RendezvousEndpointBeacon?, Never>?
    private var inFlightToken: String = ""
    private var lastNtfyFetchAt: Date = .distantPast
    private var lastGitHubFetchAt: Date = .distantPast
    private var cachedBeacon: RendezvousEndpointBeacon?

    public func resolveLatestEndpoint(
        authToken: String,
        gistId: String = SharedBridgeStore.defaultRendezvousGistId,
        force: Bool = false
    ) async -> RendezvousEndpointBeacon? {
        let cleanToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanToken.count >= 16 else { return nil }
        let cleanGist = gistId.trimmingCharacters(in: .whitespacesAndNewlines)

        if let existing = inFlightTask, inFlightToken == cleanToken {
            return await existing.value
        }

        let now = Date()
        let allowNtfy = force || now.timeIntervalSince(lastNtfyFetchAt) >= 8.0
        let allowGitHub = !cleanGist.isEmpty && (
            (force && now.timeIntervalSince(lastGitHubFetchAt) >= 12.0)
            || now.timeIntervalSince(lastGitHubFetchAt) >= 65.0
        )

        if !allowNtfy && !allowGitHub {
            return cachedBeacon
        }

        if allowNtfy { lastNtfyFetchAt = now }
        if allowGitHub { lastGitHubFetchAt = now }

        let task = Task<RendezvousEndpointBeacon?, Never> {
            let topic = SharedRendezvousCrypto.deriveNtfyTopic(authToken: cleanToken)
            async let ntfyBeacon: RendezvousEndpointBeacon? = allowNtfy
                ? Self.fetchFromNtfy(topic: topic, authToken: cleanToken)
                : nil
            async let gistBeacon: RendezvousEndpointBeacon? = allowGitHub
                ? Self.fetchFromGitHubGist(gistId: cleanGist, authToken: cleanToken)
                : nil

            let (nRes, gRes) = await (ntfyBeacon, gistBeacon)
            let candidates = [nRes, gRes].compactMap { $0 }
            return candidates.max(by: { $0.ts < $1.ts })
        }

        inFlightTask = task
        inFlightToken = cleanToken
        let resolved = await task.value
        if inFlightToken == cleanToken {
            inFlightTask = nil
        }
        if let resolved {
            if cachedBeacon == nil || resolved.ts >= (cachedBeacon?.ts ?? 0) {
                cachedBeacon = resolved
            }
            return cachedBeacon
        }
        return cachedBeacon
    }

    private static func fetchFromNtfy(topic: String, authToken: String) async -> RendezvousEndpointBeacon? {
        guard let url = URL(string: "https://ntfy.sh/\(topic)/json?poll=1&since=12h") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 6.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let sess = URLSession(configuration: cfg)
        defer { sess.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        guard let (data, resp) = try? await sess.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        var newest: RendezvousEndpointBeacon?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let lineData = String(line).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  (obj["event"] as? String) == "message",
                  let msg = obj["message"] as? String,
                  let beacon = SharedRendezvousCrypto.decryptBeacon(from: msg, authToken: authToken) else {
                continue
            }
            if newest == nil || beacon.ts > (newest?.ts ?? 0) {
                newest = beacon
            }
        }
        return newest
    }

    private static func fetchFromGitHubGist(gistId: String, authToken: String) async -> RendezvousEndpointBeacon? {
        guard let url = URL(string: "https://api.github.com/gists/\(gistId)") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5.0
        cfg.timeoutIntervalForResource = 7.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let sess = URLSession(configuration: cfg)
        defer { sess.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        guard let (data, resp) = try? await sess.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = obj["files"] as? [String: Any] else {
            return nil
        }

        for (_, fileVal) in files {
            if let fileDict = fileVal as? [String: Any],
               let content = fileDict["content"] as? String,
               let beacon = SharedRendezvousCrypto.decryptBeacon(from: content, authToken: authToken) {
                return beacon
            }
        }
        return nil
    }
}

// MARK: - Lightweight Standalone Bridge API (for Widgets & Share Extension)

public enum SharedBridgeAPI {
    private static let fastLANSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.0
        cfg.timeoutIntervalForResource = 4.0
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private static let remoteSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12.0
        cfg.timeoutIntervalForResource = 25.0
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private static func makeRequest(
        url: URL,
        method: String = "GET",
        authToken: String,
        timeout: TimeInterval? = nil
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout {
            req.timeoutInterval = timeout
        }
        let tok = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tok.isEmpty {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private static func performWithFailover(
        pathAndQuery: String,
        method: String = "GET",
        contentType: String? = nil,
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) async -> (data: Data, statusCode: Int, usedBase: String, isCloud: Bool)? {
        var creds = SharedBridgeStore.loadCredentials()

        func tryCloudCandidate() async -> (data: Data, statusCode: Int, usedBase: String, isCloud: Bool)? {
            let cloudBase = creds.cloudBaseURL
            guard creds.isCloudFallbackAllowed, !cloudBase.isEmpty,
                  let url = URL(string: "\(cloudBase)\(pathAndQuery)") else {
                return nil
            }
            var req = makeRequest(url: url, method: method, authToken: creds.effectiveCloudAuthToken, timeout: timeout)
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = body
            if let (data, resp) = try? await remoteSession.data(for: req),
               let http = resp as? HTTPURLResponse {
                if http.statusCode == 401 {
                    return (data, 401, cloudBase, true)
                }
                if (200..<500).contains(http.statusCode) {
                    return (data, http.statusCode, cloudBase, true)
                }
            }
            return nil
        }

        if creds.cloudFallbackMode == .preferCloud, !creds.cloudBaseURL.isEmpty {
            return await tryCloudCandidate()
        }

        if creds.remoteBaseURL.isEmpty {
            if let beacon = await SharedRendezvousResolver.shared.resolveLatestEndpoint(
                authToken: creds.authToken,
                gistId: creds.rendezvousGistId,
                force: false
            ) {
                let normalizedBeaconURL = SharedBridgeCredentials.normalizedBaseURL(from: beacon.url, defaultHTTPS: true)
                var didChange = false
                if beacon.isCloudBeacon {
                    if !normalizedBeaconURL.isEmpty && creds.cloudBaseURL != normalizedBeaconURL {
                        creds.cloudFallbackURL = normalizedBeaconURL
                        didChange = true
                    }
                } else {
                    if !normalizedBeaconURL.isEmpty && normalizedBeaconURL != creds.cloudBaseURL {
                        creds.remoteURL = normalizedBeaconURL
                        didChange = true
                    }
                    if !beacon.lan.isEmpty && beacon.lan != "127.0.0.1:17389" {
                        creds.hostAddress = beacon.lan
                        didChange = true
                    }
                    if !beacon.host.isEmpty {
                        creds.hostName = beacon.host
                        didChange = true
                    }
                }
                if let cloudFromBeacon = beacon.cloud {
                    let cleanCloud = SharedBridgeCredentials.normalizedBaseURL(from: cloudFromBeacon, defaultHTTPS: true)
                    if !cleanCloud.isEmpty && creds.cloudBaseURL != cleanCloud {
                        creds.cloudFallbackURL = cleanCloud
                        didChange = true
                    }
                }
                if didChange {
                    SharedBridgeStore.saveCredentials(creds)
                }
            }
        }

        let candidates = creds.candidateBaseURLs
        for candidate in candidates {
            guard let url = URL(string: "\(candidate.base)\(pathAndQuery)") else { continue }
            var req = makeRequest(url: url, method: method, authToken: creds.authToken, timeout: timeout)
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = body
            let sess = (candidate.isLAN && candidates.count > 1 && method == "GET") ? fastLANSession : remoteSession
            do {
                let (data, resp) = try await sess.data(for: req)
                guard let http = resp as? HTTPURLResponse else { continue }
                if http.statusCode == 401 {
                    return (data, 401, candidate.base, false)
                }
                if (200..<500).contains(http.statusCode) {
                    return (data, http.statusCode, candidate.base, false)
                }
            } catch {
                continue
            }
        }

        // Self-heal rotated Mac Quick Tunnel URL via Encrypted Cloud Rendezvous and retry immediately
        if let beacon = await SharedRendezvousResolver.shared.resolveLatestEndpoint(
            authToken: creds.authToken,
            gistId: creds.rendezvousGistId,
            force: false
        ) {
            if let cloudFromBeacon = beacon.cloud {
                let cleanCloud = SharedBridgeCredentials.normalizedBaseURL(from: cloudFromBeacon, defaultHTTPS: true)
                if !cleanCloud.isEmpty && creds.cloudBaseURL != cleanCloud {
                    creds.cloudFallbackURL = cleanCloud
                    SharedBridgeStore.saveCredentials(creds)
                }
            }
            if let meshFromBeacon = beacon.mesh {
                let cleanMesh = SharedBridgeCredentials.normalizedBaseURL(from: meshFromBeacon)
                if !cleanMesh.isEmpty && creds.tailscaleBaseURL != cleanMesh {
                    creds.tailscaleAddress = cleanMesh
                    SharedBridgeStore.saveCredentials(creds)
                }
            }
            let freshRemote = SharedBridgeCredentials.normalizedBaseURL(from: beacon.url, defaultHTTPS: true)
            if !beacon.isCloudBeacon && !freshRemote.isEmpty && freshRemote != creds.remoteBaseURL && freshRemote != creds.cloudBaseURL {
                creds.remoteURL = freshRemote
                if !beacon.lan.isEmpty && beacon.lan != "127.0.0.1:17389" { creds.hostAddress = beacon.lan }
                if !beacon.host.isEmpty { creds.hostName = beacon.host }
                creds.preferInternet = true
                SharedBridgeStore.saveCredentials(creds)

                if let url = URL(string: "\(freshRemote)\(pathAndQuery)") {
                    var req = makeRequest(url: url, method: method, authToken: creds.authToken, timeout: timeout)
                    if let contentType {
                        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
                    }
                    req.httpBody = body
                    if let (data, resp) = try? await remoteSession.data(for: req),
                       let http = resp as? HTTPURLResponse,
                       (200..<500).contains(http.statusCode) {
                        return (data, http.statusCode, freshRemote, false)
                    }
                }
            }
        }

        // Transparent fallback to 24/7 Cloud runtime when MacBook is asleep or offline
        if let cloudRes = await tryCloudCandidate() {
            return cloudRes
        }

        return nil
    }

    // MARK: - Status + Quotas Refresh

    public static func fetchStatusAndSaveSnapshot() async -> SharedWidgetSnapshot? {
        guard let res = await performWithFailover(pathAndQuery: "/api/status", method: "GET"),
              res.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
              (obj["ok"] as? Bool) == true else {
            if var existing = SharedBridgeStore.loadSnapshot(), existing.isConnected {
                existing.isConnected = false
                existing.updatedAt = Date()
                SharedBridgeStore.saveSnapshot(existing)
            }
            return nil
        }

        if !res.isCloud,
           let advertisedCloud = (obj["cloudFallbackURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !advertisedCloud.isEmpty {
            var creds = SharedBridgeStore.loadCredentials()
            let cleanCloud = SharedBridgeCredentials.normalizedBaseURL(from: advertisedCloud, defaultHTTPS: true)
            if !cleanCloud.isEmpty && creds.cloudBaseURL != cleanCloud {
                creds.cloudFallbackURL = cleanCloud
                SharedBridgeStore.saveCredentials(creds)
            }
        }

        let existing = SharedBridgeStore.loadSnapshot()
        let hostName = (obj["hostName"] as? String) ?? existing?.hostName ?? "Mac"
        let activeCount = (obj["activeCount"] as? Int) ?? 0
        let waitingCount = (obj["waitingCount"] as? Int) ?? 0
        let serverCompletedCount = obj["completedCount"] as? Int
        let localPortsCount = (obj["localPortsCount"] as? Int) ?? 0
        let activeDevTunnelsCount = (obj["activeDevTunnelsCount"] as? Int) ?? 0
        let runtimeRole = (obj["runtimeRole"] as? String)?.lowercased() ?? ""
        let runtimeMode = (obj["runtimeMode"] as? String)?.lowercased() ?? ""
        let serverFlaggedCloud = (obj["isCloudRuntime"] as? Bool) == true
            || runtimeRole == "cloud"
            || runtimeMode.contains("cloud")
            || runtimeMode.contains("linux")
            || runtimeMode.contains("hetzner")
        let isCloud = res.isCloud || serverFlaggedCloud
        let unavailableList = (obj["unavailableMacTools"] as? [String])?.filter { !$0.isEmpty } ?? []
        let unavailableSummary: String? = isCloud
            ? (unavailableList.isEmpty ? MacOnlyToolsCatalog.compactSummary : unavailableList.joined(separator: ", "))
            : nil

        let parseChats: ([[String: Any]]?, Int) -> [SharedChatSummary] = { arr, cap in
            (arr ?? []).prefix(cap).compactMap { item in
                guard let id = item["id"] as? String else { return nil }
                let phase = (item["phase"] as? String) ?? "idle"
                let rawAction = (item["currentAction"] as? String) ?? ""
                let rawSummary = ((item["summaryText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedAction = ((phase == "completed" || phase == "idle") && !rawSummary.isEmpty) ? rawSummary : rawAction
                return SharedChatSummary(
                    id: id,
                    title: (item["title"] as? String) ?? "Chat",
                    projectName: (item["projectName"] as? String) ?? "Global",
                    projectId: (item["projectId"] as? String) ?? "",
                    phase: phase,
                    currentAction: resolvedAction,
                    stepCount: (item["stepCount"] as? Int) ?? 0,
                    activeSubagents: (item["activeSubagents"] as? Int) ?? 0,
                    pendingQuestionText: item["pendingQuestionText"] as? String
                )
            }
        }

        let activeChats = parseChats(obj["chats"] as? [[String: Any]], 40)
        let recentChats = parseChats(obj["recentChats"] as? [[String: Any]], 8)
        let runningCount = max(activeChats.filter(\.isWorking).count, max(0, activeCount - waitingCount))
        let completedCount = serverCompletedCount ?? activeChats.filter(\.isCompleted).count

        let projects: [SharedProjectSummary] = ((obj["projects"] as? [[String: Any]]) ?? []).prefix(12).compactMap { p in
            guard let name = p["name"] as? String else { return nil }
            let pid = (p["projectId"] as? String) ?? name
            let id = (p["id"] as? String) ?? pid
            return SharedProjectSummary(
                id: id,
                name: name,
                projectId: pid,
                activeCount: (p["activeCount"] as? Int) ?? 0,
                totalCount: (p["totalCount"] as? Int) ?? 0
            )
        }

        let snapshot = SharedWidgetSnapshot(
            hostName: hostName,
            isConnected: true,
            isCloudFallback: isCloud,
            unavailableMacToolsSummary: unavailableSummary,
            activeCount: activeCount,
            runningCount: runningCount,
            waitingCount: waitingCount,
            completedCount: completedCount,
            localPortsCount: localPortsCount,
            activeDevTunnelsCount: activeDevTunnelsCount,
            activeChats: activeChats,
            recentChats: recentChats,
            projects: projects,
            modelQuotas: existing?.modelQuotas ?? [],
            accountTier: existing?.accountTier,
            updatedAt: Date()
        )
        SharedBridgeStore.saveSnapshot(snapshot)
        return snapshot
    }

    public static func fetchAccountQuotasAndSave() async -> SharedWidgetSnapshot? {
        guard let res = await performWithFailover(pathAndQuery: "/api/account", method: "GET"),
              res.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
              (obj["ok"] as? Bool) == true else {
            return nil
        }

        var snapshot = SharedBridgeStore.loadSnapshot() ?? SharedWidgetSnapshot()
        if let acct = obj["account"] as? [String: Any] {
            snapshot.accountTier = (acct["tierName"] as? String) ?? (acct["planName"] as? String) ?? snapshot.accountTier
        }
        if let rawQuotas = obj["modelQuotas"] as? [[String: Any]] {
            snapshot.modelQuotas = rawQuotas.prefix(6).compactMap { q in
                guard let name = q["name"] as? String else { return nil }
                let id = (q["id"] as? String) ?? name
                let frac = (q["remainingFraction"] as? Double) ?? 1.0
                let pct = (q["remainingPercent"] as? Int) ?? Int(round(frac * 100))
                return SharedModelQuota(
                    id: id,
                    name: name,
                    shortName: SharedModelQuota.deriveShortName(from: name),
                    remainingFraction: frac,
                    remainingPercent: pct,
                    resetTime: q["resetTime"] as? String
                )
            }
        }
        snapshot.isConnected = true
        snapshot.updatedAt = Date()
        SharedBridgeStore.saveSnapshot(snapshot)
        return snapshot
    }

    // MARK: - Interactive Widget Actions

    public static func approveOrAnswerQuestion(
        chatId: String,
        projectId: String,
        optionIndices: [Int] = [0],
        writeIn: String = "",
        action: String = "submit"
    ) async -> (ok: Bool, error: String?) {
        let payload: [String: Any] = [
            "projectId": projectId,
            "action": action,
            "answers": [[
                "optionIndices": optionIndices,
                "writeIn": writeIn,
                "skip": action == "skip"
            ]]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let res = await performWithFailover(
                pathAndQuery: "/api/chat/\(chatId)/answer",
                method: "POST",
                contentType: "application/json; charset=utf-8",
                body: body,
                timeout: 12.0
              ) else {
            return (false, "Cannot reach Mac")
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        if res.statusCode == 200 && (obj["ok"] as? Bool) == true {
            return (true, nil)
        }
        // Fallback: if question modal wasn't active, send "Yes, continue"
        if action == "submit" && writeIn.isEmpty {
            return await sendMessage(chatId: chatId, projectId: projectId, text: "Yes, continue")
        }
        return (false, (obj["error"] as? String) ?? "Failed to submit answer")
    }

    public static func stopChat(chatId: String, projectId: String) async -> (ok: Bool, error: String?) {
        let body = try? JSONSerialization.data(withJSONObject: ["projectId": projectId])
        guard let res = await performWithFailover(
            pathAndQuery: "/api/chat/\(chatId)/stop",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: body,
            timeout: 10.0
        ) else {
            return (false, "Cannot reach Mac")
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        if res.statusCode == 200 && (obj["ok"] as? Bool) == true {
            return (true, nil)
        }
        return (false, (obj["error"] as? String) ?? "Failed to stop")
    }

    // MARK: - Share Extension Direct Send & Upload

    public static func sendMessage(chatId: String, projectId: String, text: String) async -> (ok: Bool, error: String?) {
        let body = try? JSONSerialization.data(withJSONObject: [
            "projectId": projectId,
            "text": text
        ])
        guard let res = await performWithFailover(
            pathAndQuery: "/api/chat/\(chatId)/send",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: body,
            timeout: 15.0
        ) else {
            return (false, "Cannot reach Mac")
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        if res.statusCode == 200 && (obj["ok"] as? Bool) == true {
            return (true, nil)
        }
        return (false, (obj["error"] as? String) ?? "Failed to send message")
    }

    public static func createChat(projectId: String, text: String) async -> (ok: Bool, chatId: String?, error: String?) {
        let body = try? JSONSerialization.data(withJSONObject: [
            "projectId": projectId,
            "text": text
        ])
        guard let res = await performWithFailover(
            pathAndQuery: "/api/chat/new",
            method: "POST",
            contentType: "application/json; charset=utf-8",
            body: body,
            timeout: 18.0
        ) else {
            return (false, nil, "Cannot reach Mac")
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        if res.statusCode == 200 && (obj["ok"] as? Bool) == true {
            let cid = obj["chatId"] as? String
            return (true, cid?.isEmpty == false ? cid : nil, nil)
        }
        return (false, nil, (obj["error"] as? String) ?? "Failed to create chat")
    }

    public static func uploadFileToExistingChat(
        chatId: String,
        projectId: String,
        fileData: Data,
        filename: String,
        caption: String,
        autoSend: Bool
    ) async -> (ok: Bool, error: String?) {
        var comps = URLComponents()
        comps.path = "/api/chat/\(chatId)/upload"
        comps.queryItems = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "caption", value: caption),
            URLQueryItem(name: "autoSend", value: autoSend ? "1" : "0")
        ]
        guard let pathAndQuery = comps.string,
              let res = await performWithFailover(
                pathAndQuery: pathAndQuery,
                method: "POST",
                contentType: "application/octet-stream",
                body: fileData,
                timeout: 45.0
              ) else {
            return (false, "Cannot reach Mac")
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        if res.statusCode == 200 && (obj["ok"] as? Bool) == true {
            return (true, nil)
        }
        return (false, (obj["error"] as? String) ?? "Failed to upload file")
    }

    public static func uploadFileToNewChat(
        projectId: String,
        fileData: Data,
        filename: String,
        caption: String,
        autoSend: Bool,
        resetNewChat: Bool
    ) async -> (ok: Bool, chatId: String?, error: String?) {
        var comps = URLComponents()
        comps.path = "/api/chat/new/upload"
        comps.queryItems = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "caption", value: caption),
            URLQueryItem(name: "autoSend", value: autoSend ? "1" : "0"),
            URLQueryItem(name: "reset", value: resetNewChat ? "1" : "0")
        ]
        guard let pathAndQuery = comps.string,
              let res = await performWithFailover(
                pathAndQuery: pathAndQuery,
                method: "POST",
                contentType: "application/octet-stream",
                body: fileData,
                timeout: 45.0
              ) else {
            return (false, nil, "Cannot reach Mac")
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        if res.statusCode == 200 && (obj["ok"] as? Bool) == true {
            let cid = obj["chatId"] as? String
            return (true, cid?.isEmpty == false ? cid : nil, nil)
        }
        return (false, nil, (obj["error"] as? String) ?? "Failed to upload file")
    }

    public static func requestOpenChatOnPhone(
        chatId: String,
        projectId: String = "",
        title: String = "",
        category: String = "",
        badge: String = ""
    ) async -> Bool {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }
        let payload: [String: Any] = [
            "chatId": cleanId,
            "projectId": projectId,
            "title": title,
            "category": category,
            "badge": badge
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let res = await performWithFailover(
                pathAndQuery: "/api/phone/open-chat",
                method: "POST",
                contentType: "application/json; charset=utf-8",
                body: body,
                timeout: 6.0
              ) else {
            return false
        }
        let obj = (try? JSONSerialization.jsonObject(with: res.data) as? [String: Any]) ?? [:]
        return res.statusCode == 200 && (obj["ok"] as? Bool) == true
    }
}
