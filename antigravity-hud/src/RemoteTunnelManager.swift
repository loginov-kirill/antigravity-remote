import AppKit
import CryptoKit
import Foundation
import Network
import Security

/// Manages a zero-config Cloudflare Quick Tunnel (`cloudflared`) so the iPhone / Apple Watch
/// app can connect securely to AntigravityHUD over the internet.
@MainActor
final class RemoteTunnelManager: ObservableObject {
    static let shared = RemoteTunnelManager()

    enum TunnelState: Equatable {
        case stopped
        case installing
        case starting
        case verifying(url: String)
        case running(url: String)
        case error(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        var publicURL: String? {
            if case .running(let url) = self { return url }
            return nil
        }

        var statusLabel: String {
            switch self {
            case .stopped: return "Off"
            case .installing: return "Downloading cloudflared..."
            case .starting: return "Connecting to tunnel..."
            case .verifying: return "Verifying HTTPS tunnel..."
            case .running: return "Online (HTTPS)"
            case .error(let msg): return "Error: \(msg)"
            }
        }
    }

    nonisolated private static let tokenKey = "remoteBridgeAuthToken"
    nonisolated private static let enabledKey = "remoteTunnelEnabled"
    nonisolated private static let permanentURLKey = "remotePermanentTunnelURL"
    nonisolated private static let cfTokenKey = "remoteCloudflareTunnelToken"
    nonisolated private static let rendezvousGistKey = "remoteRendezvousGistId"
    nonisolated private static let defaultRendezvousGistId = ""
    nonisolated private static let cloudFallbackURLKey = "remoteCloudFallbackURL"
    nonisolated private static let defaultCloudFallbackURL = ""
    nonisolated private static let lastQuickTunnelURLKey = "remoteLastQuickTunnelURL"
    nonisolated private static let lastQuickTunnelPIDKey = "remoteLastQuickTunnelPID"

    @Published private(set) var state: TunnelState = .stopped {
        didSet {
            WatchBridgeServer.shared.updateCachedEndpoints(
                tunnelURL: state.publicURL ?? "",
                cloudFallbackURL: normalizedCloudFallbackURL() ?? ""
            )
        }
    }
    @Published var isTunnelEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isTunnelEnabled, forKey: Self.enabledKey)
            AntigravityMonitor.shared.updateSleepAssertion()
            if isTunnelEnabled {
                start()
            } else {
                stop()
            }
        }
    }
    @Published var permanentTunnelURL: String {
        didSet {
            UserDefaults.standard.set(permanentTunnelURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.permanentURLKey)
        }
    }
    @Published var cloudflareTunnelToken: String {
        didSet {
            UserDefaults.standard.set(cloudflareTunnelToken.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.cfTokenKey)
        }
    }
    @Published var rendezvousGistId: String {
        didSet {
            let trimmed = rendezvousGistId.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: Self.rendezvousGistKey)
            Self.saveIdentityBackup(authToken: authToken, gistId: trimmed, cloudFallbackURL: cloudFallbackURL)
        }
    }
    @Published var cloudFallbackURL: String {
        didSet {
            let trimmed = cloudFallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: Self.cloudFallbackURLKey)
            Self.saveIdentityBackup(authToken: authToken, gistId: rendezvousGistId, cloudFallbackURL: trimmed)
            WatchBridgeServer.shared.updateCachedEndpoints(
                tunnelURL: state.publicURL ?? "",
                cloudFallbackURL: normalizedCloudFallbackURL() ?? ""
            )
            if let url = state.publicURL {
                publishRendezvousBeacon(publicURL: url, force: true)
            }
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }
    @Published private(set) var authToken: String
    @Published private(set) var isCheckingHealth: Bool = false
    @Published private(set) var lastVerifiedAt: Date? = nil
    @Published private(set) var lastBeaconSyncedAt: Date? = nil

    private var process: Process?
    private var adoptedPID: Int32?
    private var outputPipe: Pipe?
    private var restartTask: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var healthCheckTask: Task<Void, Never>?
    private var edgeDropRecoveryTask: Task<Void, Never>?
    private var beaconPublishTask: Task<Void, Never>?
    private var startupTimeoutTask: Task<Void, Never>?
    private var networkDebounceTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkSignature: String?
    private var lastPublishedBeaconSignature: String?
    private var lastBeaconPublishedAt: Date?
    private var pendingURL: String?
    /// Local port the running `cloudflared` was pointed at. The bridge can land on a fallback
    /// port when 17389 is taken, and a tunnel aimed at the old port still reports "Online" while
    /// serving nothing. `nil` for a Named Tunnel, whose ingress lives in Cloudflare and not here.
    private var tunnelTargetPort: UInt16?
    private var isStopping = false
    private var consecutiveFailures = 0

    private init() {
        let backup = Self.loadIdentityBackup()
        let resolvedToken: String
        if let saved = UserDefaults.standard.string(forKey: Self.tokenKey), saved.count >= 24 {
            resolvedToken = saved
        } else if let backupToken = backup.authToken, backupToken.count >= 24 {
            resolvedToken = backupToken
            UserDefaults.standard.set(backupToken, forKey: Self.tokenKey)
        } else {
            let fresh = Self.generateSecureToken()
            UserDefaults.standard.set(fresh, forKey: Self.tokenKey)
            resolvedToken = fresh
        }
        self.authToken = resolvedToken

        let udGist = (UserDefaults.standard.string(forKey: Self.rendezvousGistKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedGist = !udGist.isEmpty
            ? udGist
            : ((backup.gistId?.isEmpty == false) ? backup.gistId! : Self.defaultRendezvousGistId)
        self.rendezvousGistId = resolvedGist
        UserDefaults.standard.set(resolvedGist, forKey: Self.rendezvousGistKey)

        let udCloud = (UserDefaults.standard.string(forKey: Self.cloudFallbackURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCloud = !udCloud.isEmpty
            ? udCloud
            : ((backup.cloudFallbackURL?.isEmpty == false) ? backup.cloudFallbackURL! : Self.defaultCloudFallbackURL)
        self.cloudFallbackURL = resolvedCloud
        UserDefaults.standard.set(resolvedCloud, forKey: Self.cloudFallbackURLKey)

        Self.saveIdentityBackup(authToken: resolvedToken, gistId: resolvedGist, cloudFallbackURL: resolvedCloud)

        self.permanentTunnelURL = UserDefaults.standard.string(forKey: Self.permanentURLKey) ?? ""
        self.cloudflareTunnelToken = UserDefaults.standard.string(forKey: Self.cfTokenKey) ?? ""

        if UserDefaults.standard.object(forKey: Self.enabledKey) != nil {
            self.isTunnelEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        } else {
            // Off until someone asks for it. On first launch nothing is paired yet, so a tunnel
            // buys the user nothing and costs them a cloudflared download, a public
            // *.trycloudflare.com address pointing at this Mac, and a beacon on ntfy.sh, none of
            // which they agreed to. The toggle sits at the top of Connect iPhone, which is where
            // someone who wants it is already looking. Wi-Fi and Bonjour still work without it.
            self.isTunnelEnabled = false
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
        }

        WatchBridgeServer.shared.updateCachedEndpoints(
            tunnelURL: state.publicURL ?? "",
            cloudFallbackURL: normalizedCloudFallbackURL() ?? ""
        )
        setupSystemObservers()
    }

    // MARK: - Token Management

    func regenerateToken() {
        let fresh = Self.generateSecureToken()
        UserDefaults.standard.set(fresh, forKey: Self.tokenKey)
        self.authToken = fresh
        Self.saveIdentityBackup(authToken: fresh, gistId: rendezvousGistId, cloudFallbackURL: cloudFallbackURL)
        if let url = state.publicURL {
            publishRendezvousBeacon(publicURL: url, force: true)
        }
    }

    nonisolated static func generateSecureToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    /// Thread-safe accessor for WatchBridgeServer request authentication.
    nonisolated static func currentAuthToken() -> String {
        UserDefaults.standard.string(forKey: tokenKey) ?? ""
    }

    // MARK: - Pairing Payloads

    func normalizedCloudFallbackURL() -> String? {
        var raw = cloudFallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty else { return nil }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            let lower = raw.lowercased()
            let looksLocal = lower.hasPrefix("127.")
                || lower.hasPrefix("localhost")
                || lower.hasPrefix("192.168.")
                || lower.hasPrefix("10.")
                || lower.contains(".local")
            raw = looksLocal ? "http://\(raw)" : "https://\(raw)"
        }
        return raw
    }

    /// Deep-link URI encoded into the QR code for AntigravityRemote iOS app & iPhone Camera.
    var pairingURI: String {
        var comps = URLComponents()
        comps.scheme = "antigravity-remote"
        comps.host = "pair"

        var items: [URLQueryItem] = []
        if let url = state.publicURL {
            items.append(URLQueryItem(name: "url", value: url))
        }
        let lanIP = WatchBridgeServer.localIPAddress() ?? "127.0.0.1"
        items.append(URLQueryItem(name: "lan", value: "\(lanIP):\(WatchBridgeServer.shared.port)"))
        if let meshURL = WatchBridgeServer.tailscaleEndpointURL(port: WatchBridgeServer.shared.port) {
            items.append(URLQueryItem(name: "mesh", value: meshURL))
        }
        items.append(URLQueryItem(name: "token", value: authToken))
        let gist = rendezvousGistId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !gist.isEmpty {
            items.append(URLQueryItem(name: "gist", value: gist))
        }
        if let cloudURL = normalizedCloudFallbackURL() {
            items.append(URLQueryItem(name: "cloud", value: cloudURL))
        }
        items.append(URLQueryItem(name: "name", value: Host.current().localizedName ?? "Mac"))
        comps.queryItems = items

        return comps.string ?? ""
    }

    /// Pairing page (`PairingPage`) through the HTTPS tunnel, with the token it hands to the app.
    private var tunnelPairingPageURL: String? {
        guard let url = state.publicURL else { return nil }
        return "\(url)/?token=\(authToken)"
    }

    /// Same page over plain Wi-Fi. This is what a phone can reach with the internet tunnel
    /// off, which is how a fresh install starts.
    private var lanPairingPageURL: String? {
        guard WatchBridgeServer.shared.isRunning,
              let ip = WatchBridgeServer.localIPAddress() else { return nil }
        return "http://\(ip):\(WatchBridgeServer.shared.port)/?token=\(authToken)"
    }

    /// Best pairing page URL to hand a phone camera: the HTTPS tunnel when it is up, because that
    /// one also works on cellular, otherwise the LAN address.
    var pairingPageURL: String? {
        tunnelPairingPageURL ?? lanPairingPageURL
    }

    // MARK: - Lifecycle & Self-Healing

    private var isStaticCustomURLOnly: Bool {
        normalizedPermanentURL() != nil && cloudflareTunnelToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func startIfEnabled() {
        if isTunnelEnabled {
            start()
        }
    }

    func start() {
        restartTask?.cancel()
        restartTask = nil
        healthCheckTask?.cancel()
        healthCheckTask = nil
        isCheckingHealth = false
        isStopping = false

        if let proc = process, proc.isRunning {
            startWatchdogIfNeeded()
            return
        }
        if let pid = adoptedPID, kill(pid, 0) == 0, state.isRunning {
            startWatchdogIfNeeded()
            return
        }

        let customURL = normalizedPermanentURL()
        let cfToken = cloudflareTunnelToken.trimmingCharacters(in: .whitespacesAndNewlines)

        // If user set a permanent URL (e.g. Tailscale / reverse proxy) without a Cloudflare token, publish it directly.
        if let customURL, cfToken.isEmpty {
            self.lastVerifiedAt = Date()
            self.transitionToRunning(url: customURL)
            return
        }

        startWatchdogIfNeeded()

        Task {
            // Seamlessly adopt an already-running cloudflared process (both Named Tunnel and Quick Tunnel)
            // across HUD upgrades/restarts so active mobile clients never lose their live tunnel connection,
            // unless it was spawned with legacy `--token` CLI arguments (which must rotate once to `TUNNEL_TOKEN` env).
            let savedPID = Int32(UserDefaults.standard.integer(forKey: Self.lastQuickTunnelPIDKey))
            let savedURL = (UserDefaults.standard.string(forKey: Self.lastQuickTunnelURLKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesExpectedURL = (customURL == nil) || (savedURL == customURL)
            if savedPID > 0, !savedURL.isEmpty, matchesExpectedURL,
               Self.isAdoptableCloudflaredProcess(pid: savedPID) {
                let ok = await Self.probeTunnelReachable(url: savedURL, token: self.authToken, timeout: 4.0)
                if ok && !self.isStopping && self.isTunnelEnabled {
                    self.adoptedPID = savedPID
                    self.consecutiveFailures = 0
                    self.lastVerifiedAt = Date()
                    self.transitionToRunning(url: savedURL)
                    return
                }
            }

            guard let binaryPath = await resolveOrInstallCloudflared() else {
                self.state = .error("Failed to download cloudflared")
                return
            }
            guard !self.isStopping && self.isTunnelEnabled else { return }
            self.launchCloudflared(at: binaryPath, namedToken: cfToken.isEmpty ? nil : cfToken, fixedURL: customURL)
        }
    }

    private func normalizedPermanentURL() -> String? {
        var raw = permanentTunnelURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty else { return nil }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            raw = "https://\(raw)"
        }
        return raw
    }

    func restart() {
        restartMainTunnel()
    }

    /// The local bridge ended up on a different port than the one `cloudflared` was launched
    /// against, so the tunnel is forwarding to a port nothing listens on. Relaunch it.
    func handleBridgePortChange(to newPort: UInt16) {
        guard isTunnelEnabled, !isStopping else { return }
        guard let target = tunnelTargetPort, target != newPort else { return }
        restartMainTunnel()
    }

    /// Restarts only the main remote bridge tunnel while keeping any active localhost dev preview tunnels intact.
    func restartMainTunnel() {
        stopMainTunnel()
        isTunnelEnabled = true
        start()
    }

    func stop() {
        stopMainTunnel()
        stopAllDevTunnels()
    }

    private func stopMainTunnel() {
        isStopping = true
        restartTask?.cancel()
        restartTask = nil
        verifyTask?.cancel()
        verifyTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        healthCheckTask?.cancel()
        healthCheckTask = nil
        edgeDropRecoveryTask?.cancel()
        edgeDropRecoveryTask = nil
        startupTimeoutTask?.cancel()
        startupTimeoutTask = nil
        isCheckingHealth = false
        lastVerifiedAt = nil
        pendingURL = nil

        if let pipe = outputPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            outputPipe = nil
        }

        if let proc = process {
            proc.terminationHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
            process = nil
        }

        if let pid = adoptedPID {
            if kill(pid, 0) == 0 {
                kill(pid, SIGTERM)
            }
            adoptedPID = nil
        }
        UserDefaults.standard.removeObject(forKey: Self.lastQuickTunnelPIDKey)
        UserDefaults.standard.removeObject(forKey: Self.lastQuickTunnelURLKey)
        tunnelTargetPort = nil

        state = .stopped
    }

    /// Verifies that the active tunnel URL is actually reachable over HTTPS and automatically
    /// regenerates a fresh tunnel & QR code if it went stale (e.g. after Mac sleep, network change, or expiry).
    func ensureHealthyTunnel(interactive: Bool = false) {
        guard isTunnelEnabled, !isStopping else { return }
        guard !isStaticCustomURLOnly else { return }

        switch state {
        case .stopped, .error:
            start()
            return
        case .installing, .starting, .verifying:
            return
        case .running(let url):
            // If process died silently, immediately regenerate
            let hasAliveProcess = (process?.isRunning == true) || (adoptedPID != nil && kill(adoptedPID!, 0) == 0)
            guard hasAliveProcess else {
                adoptedPID = nil
                restartMainTunnel()
                return
            }

            // Skip redundant probe if we just verified this tunnel recently
            let freshnessWindow: TimeInterval = interactive ? 15 : 30
            if let verifiedAt = lastVerifiedAt, Date().timeIntervalSince(verifiedAt) < freshnessWindow {
                return
            }

            // Deduplicate concurrent health checks
            if healthCheckTask != nil {
                if interactive {
                    isCheckingHealth = true
                }
                return
            }

            if interactive {
                isCheckingHealth = true
            }

            let token = authToken
            healthCheckTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.isCheckingHealth = false
                    self.healthCheckTask = nil
                }

                var reachable = await Self.probeTunnelReachable(url: url, token: token, timeout: 4.5)
                if !reachable && !Task.isCancelled && !self.isStopping {
                    // One quick retry to avoid restarting on a single transient packet drop
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled, !self.isStopping else { return }
                    reachable = await Self.probeTunnelReachable(url: url, token: token, timeout: 4.5)
                }

                guard !Task.isCancelled, !self.isStopping else { return }
                guard case .running(let currentURL) = self.state, currentURL == url else { return }

                if reachable {
                    self.lastVerifiedAt = Date()
                } else {
                    self.restartMainTunnel()
                }
            }
        }
    }

    private func setupSystemObservers() {
        // Re-verify (and auto-regenerate if expired) whenever the Mac wakes from sleep
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isTunnelEnabled else { return }
                // Wait briefly for Wi-Fi / DNS to reconnect after wake
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard self.isTunnelEnabled, !self.isStopping else { return }
                self.lastVerifiedAt = nil
                self.ensureHealthyTunnel(interactive: false)
            }
        }

        // Re-verify whenever the Mac switches Wi-Fi networks or regains internet connectivity
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let statusStr = path.status == .satisfied ? "up" : "down"
            let ifaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let sig = "\(statusStr):\(ifaces)"

            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.lastNetworkSignature
                self.lastNetworkSignature = sig
                guard previous != nil, previous != sig, path.status == .satisfied else { return }
                guard self.isTunnelEnabled, !self.isStopping else { return }

                self.networkDebounceTask?.cancel()
                self.networkDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard let self, !Task.isCancelled, self.isTunnelEnabled, !self.isStopping else { return }
                    self.lastVerifiedAt = nil
                    self.ensureHealthyTunnel(interactive: false)
                    if let url = self.state.publicURL {
                        self.publishRendezvousBeacon(publicURL: url, force: false)
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        self.pathMonitor = monitor
    }

    private func startWatchdogIfNeeded() {
        guard watchdogTask == nil else { return }
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 45_000_000_000) // Verify tunnel health every 45 seconds
                guard let self, !Task.isCancelled else { return }
                if self.isTunnelEnabled && !self.isStopping {
                    self.ensureHealthyTunnel(interactive: false)
                    if let url = self.state.publicURL {
                        let staleBeacon = self.lastBeaconPublishedAt.map { Date().timeIntervalSince($0) >= 3000 } ?? true
                        self.publishRendezvousBeacon(publicURL: url, force: staleBeacon)
                    }
                }
            }
        }
    }

    private static func probeTunnelReachable(url: String, token: String, timeout: TimeInterval) async -> Bool {
        guard let pingURL = URL(string: "\(url)/api/ping") else { return false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 1.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let probeSession = URLSession(configuration: cfg)
        defer { probeSession.invalidateAndCancel() }

        var req = URLRequest(url: pingURL)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        if let (_, resp) = try? await probeSession.data(for: req),
           let http = resp as? HTTPURLResponse,
           http.statusCode == 200 {
            return true
        }
        return false
    }

    nonisolated private static func inspectCloudflaredCommandLine(pid: Int32) -> String? {
        guard pid > 0, kill(pid, 0) == 0 else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-p", "\(pid)", "-o", "command="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let cmd = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  cmd.contains("cloudflared") else {
                return nil
            }
            return cmd
        } catch {
            return nil
        }
    }

    nonisolated private static func isAdoptableCloudflaredProcess(pid: Int32) -> Bool {
        guard let cmd = inspectCloudflaredCommandLine(pid: pid) else { return false }
        // Never adopt a legacy process that exposed `--token` in its argv; replace it with `TUNNEL_TOKEN` env.
        return !cmd.contains("--token")
    }

    /// Terminates any orphaned main-bridge `cloudflared` processes left over from previous HUD crashes or `pkill` restarts,
    /// without killing on-demand localhost dev preview tunnels or unrelated system tunnels.
    private func cleanupOrphanedCloudflaredProcesses() {
        let savedPID = Int32(UserDefaults.standard.integer(forKey: Self.lastQuickTunnelPIDKey))
        if savedPID > 0, Self.inspectCloudflaredCommandLine(pid: savedPID) != nil {
            kill(savedPID, SIGTERM)
        }
        // Sweep the default port too: a crashed HUD can leave a tunnel pointed at 17389 while this
        // one has fallen forward to the next port.
        var ports = [WatchBridgeServer.shared.port]
        if !ports.contains(WatchBridgeServer.defaultPort) {
            ports.append(WatchBridgeServer.defaultPort)
        }
        for port in ports {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            proc.arguments = ["-f", "127.0.0.1:\(port)"]
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    // MARK: - cloudflared Binary Management

    private var managedBinaryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD/bin/cloudflared")
    }

    private func findExistingCloudflared() -> String? {
        let candidates = [
            managedBinaryURL.path,
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared"
        ]
        let fm = FileManager.default
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func resolveOrInstallCloudflared() async -> String? {
        if let existing = findExistingCloudflared() {
            return existing
        }

        state = .installing
        let binDir = managedBinaryURL.deletingLastPathComponent()
        let destPath = managedBinaryURL.path

        return await Task.detached(priority: .userInitiated) { () -> String? in
            let fm = FileManager.default
            try? fm.createDirectory(at: binDir, withIntermediateDirectories: true)

            #if arch(arm64)
            let downloadURL = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-arm64.tgz"
            #else
            let downloadURL = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-amd64.tgz"
            #endif

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [
                "-c",
                "curl -fsSL \"\(downloadURL)\" | tar -xz -C \"\(binDir.path)\" && chmod +x \"\(destPath)\""
            ]
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 && fm.isExecutableFile(atPath: destPath) {
                    return destPath
                }
            } catch {}
            return nil
        }.value
    }

    // MARK: - Process Execution & Output Parsing

    private func launchCloudflared(at binaryPath: String, namedToken: String? = nil, fixedURL: String? = nil) {
        cleanupOrphanedCloudflaredProcesses()
        verifyTask?.cancel()
        verifyTask = nil
        state = .starting
        pendingURL = fixedURL

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        if let token = namedToken, !token.isEmpty {
            // Pass Cloudflare Named Tunnel secret via TUNNEL_TOKEN environment variable so it is NEVER visible in `ps aux`.
            var env = ProcessInfo.processInfo.environment
            env["TUNNEL_TOKEN"] = token
            proc.environment = env
            // A Named Tunnel resolves its own ingress server-side, so there is no local port here
            // to keep in sync.
            self.tunnelTargetPort = nil
            proc.arguments = [
                "tunnel",
                "--no-autoupdate",
                "run"
            ]
        } else {
            let targetPort = WatchBridgeServer.shared.port
            self.tunnelTargetPort = targetPort
            proc.arguments = [
                "tunnel",
                "--url", "http://127.0.0.1:\(targetPort)",
                "--no-autoupdate"
            ]
        }

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        self.outputPipe = pipe
        self.process = proc

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                self?.processLogChunk(chunk)
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                pipe.fileHandleForReading.readabilityHandler = nil
                guard self.process === terminated else { return }
                self.process = nil
                self.outputPipe = nil

                if self.isStopping || !self.isTunnelEnabled {
                    self.state = .stopped
                    return
                }

                self.consecutiveFailures += 1
                let delaySeconds = min(30, max(3, self.consecutiveFailures * 3))
                self.state = .error("Reconnecting in \(delaySeconds)s...")
                self.restartTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.start()
                }
            }
        }

        do {
            try proc.run()
            startupTimeoutTask?.cancel()
            startupTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self, !Task.isCancelled, !self.isStopping, self.isTunnelEnabled else { return }
                if self.process === proc && self.pendingURL == nil && !self.state.isRunning {
                    self.restartMainTunnel()
                }
            }
        } catch {
            self.process = nil
            self.outputPipe = nil
            self.state = .error(error.localizedDescription)
        }
    }

    private func processLogChunk(_ chunk: String) {
        // Extract https://<slug>.trycloudflare.com
        if pendingURL == nil, let url = Self.extractTryCloudflareURL(from: chunk) {
            pendingURL = url
            startupTimeoutTask?.cancel()
            startupTimeoutTask = nil
            startTunnelVerification(for: url)
        }

        if chunk.contains("Registered tunnel connection"), let url = pendingURL {
            edgeDropRecoveryTask?.cancel()
            edgeDropRecoveryTask = nil
            if verifyTask == nil && !state.isRunning {
                startTunnelVerification(for: url)
            }
        }

        if state.isRunning && (chunk.contains("Unregistered tunnel connection")
            || chunk.contains("serve tunnel error")
            || chunk.contains("Connection terminated")) {
            edgeDropRecoveryTask?.cancel()
            edgeDropRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled, self.isTunnelEnabled, !self.isStopping else { return }
                self.lastVerifiedAt = nil
                self.ensureHealthyTunnel(interactive: false)
            }
        }
    }

    private func transitionToRunning(url: String) {
        self.state = .running(url: url)
        AntigravityMonitor.shared.updateSleepAssertion()
        WatchBridgeServer.shared.broadcastStatusUpdate()
        self.publishRendezvousBeacon(publicURL: url, force: true)
    }

    // MARK: - Encrypted Cloud Rendezvous Beacon (Zero-QR Auto-Discovery for iPhone)

    private struct RendezvousBeaconPayload: Codable {
        let v: Int
        let url: String
        let lan: String
        let mesh: String?
        let host: String
        let ts: Double
        let cloud: String?
        let role: String?
    }

    nonisolated private static var identityBackupURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD/bridge_identity.json")
    }

    nonisolated private static func loadIdentityBackup() -> (authToken: String?, gistId: String?, cloudFallbackURL: String?) {
        guard let data = try? Data(contentsOf: identityBackupURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return (nil, nil, nil)
        }
        return (obj["authToken"], obj["gistId"], obj["cloudFallbackURL"])
    }

    nonisolated private static func saveIdentityBackup(authToken: String, gistId: String, cloudFallbackURL: String = "") {
        let url = identityBackupURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: String] = [
            "authToken": authToken,
            "gistId": gistId,
            "cloudFallbackURL": cloudFallbackURL
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    nonisolated private static func deriveRendezvousSymmetricKey(authToken: String) -> SymmetricKey {
        let ikm = SymmetricKey(data: Data(authToken.utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("AntigravityRendezvousSaltV1".utf8),
            info: Data("AES256GCM-Beacon".utf8),
            outputByteCount: 32
        )
    }

    nonisolated static func deriveNtfyRendezvousTopic(authToken: String) -> String {
        let topicKey = SymmetricKey(data: Data("AntigravityRendezvousTopicV1".utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(authToken.utf8), using: topicKey)
        let hex = mac.prefix(14).map { String(format: "%02x", $0) }.joined()
        return "agy-rv-\(hex)"
    }

    nonisolated private static func encryptBeaconEnvelope(
        url: String,
        lan: String,
        mesh: String?,
        host: String,
        cloud: String?,
        authToken: String
    ) -> String? {
        let now = Date().timeIntervalSince1970
        let beacon = RendezvousBeaconPayload(
            v: 1,
            url: url,
            lan: lan,
            mesh: mesh,
            host: host,
            ts: now,
            cloud: cloud,
            role: "mac"
        )
        guard let plainData = try? JSONEncoder().encode(beacon) else { return nil }
        let key = deriveRendezvousSymmetricKey(authToken: authToken)
        guard let sealed = try? AES.GCM.seal(plainData, using: key),
              let combined = sealed.combined else { return nil }
        let encString = "v1:\(combined.base64EncodedString())"
        let envelope: [String: Any] = [
            "v": 1,
            "enc": encString,
            "updatedAt": Int(now)
        ]
        guard let envData = try? JSONSerialization.data(withJSONObject: envelope, options: []),
              let envString = String(data: envData, encoding: .utf8) else { return nil }
        return envString
    }

    func publishRendezvousBeacon(publicURL: String, force: Bool = false) {
        let cleanURL = publicURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return }
        let token = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.count >= 16 else { return }

        let lanIP = WatchBridgeServer.localIPAddress() ?? "127.0.0.1"
        let lanEndpoint = "\(lanIP):\(WatchBridgeServer.shared.port)"
        let meshURL = WatchBridgeServer.tailscaleEndpointURL(port: WatchBridgeServer.shared.port)
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let cloudURL = normalizedCloudFallbackURL()
        let sig = "\(cleanURL)|\(lanEndpoint)|\(meshURL ?? "")|\(cloudURL ?? "")|\(token)"

        if !force,
           sig == lastPublishedBeaconSignature,
           let lastAt = lastBeaconPublishedAt,
           Date().timeIntervalSince(lastAt) < 2700 {
            return
        }

        lastPublishedBeaconSignature = sig
        lastBeaconPublishedAt = Date()

        guard let envelopeJSON = Self.encryptBeaconEnvelope(
            url: cleanURL,
            lan: lanEndpoint,
            mesh: meshURL,
            host: hostName,
            cloud: cloudURL,
            authToken: token
        ) else { return }

        let gistId = rendezvousGistId.trimmingCharacters(in: .whitespacesAndNewlines)
        let ntfyTopic = Self.deriveNtfyRendezvousTopic(authToken: token)

        beaconPublishTask?.cancel()
        beaconPublishTask = Task.detached(priority: .utility) { [weak self] in
            async let ntfyOK = Self.publishBeaconToNtfy(topic: ntfyTopic, envelopeJSON: envelopeJSON)
            async let gistOK = Self.publishBeaconToGitHubGist(gistId: gistId, envelopeJSON: envelopeJSON)
            let (nRes, gRes) = await (ntfyOK, gistOK)
            if nRes || gRes {
                await MainActor.run { [weak self] in
                    self?.lastBeaconSyncedAt = Date()
                }
            }
        }
    }

    nonisolated private static func publishBeaconToNtfy(topic: String, envelopeJSON: String) async -> Bool {
        guard let url = URL(string: "https://ntfy.sh/\(topic)") else { return false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 10.0
        let sess = URLSession(configuration: cfg)
        defer { sess.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Antigravity Rendezvous", forHTTPHeaderField: "Title")
        req.setValue("low", forHTTPHeaderField: "Priority")
        req.setValue("yes", forHTTPHeaderField: "Cache")
        req.httpBody = Data(envelopeJSON.utf8)

        if let (_, resp) = try? await sess.data(for: req),
           let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode) {
            return true
        }
        return false
    }

    nonisolated private static func publishBeaconToGitHubGist(gistId: String, envelopeJSON: String) async -> Bool {
        guard !gistId.isEmpty else { return false }
        let ghCandidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/gh").path,
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh"
        ]
        let fm = FileManager.default
        guard let ghPath = ghCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return false
        }

        let patchBody: [String: Any] = [
            "files": [
                "agy-rendezvous-v1.json": [
                    "content": envelopeJSON
                ]
            ]
        ]
        guard let inputData = try? JSONSerialization.data(withJSONObject: patchBody, options: []) else {
            return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ghPath)
        proc.arguments = ["api", "--method", "PATCH", "/gists/\(gistId)", "--input", "-"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = outPipe

        do {
            try proc.run()
            try? inPipe.fileHandleForWriting.write(contentsOf: inputData)
            try? inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Verifies that public DNS + Cloudflare edge + local WatchBridgeServer are reachable over HTTPS
    /// before exposing the QR code. Prevents iOS cellular DNS from negatively caching NXDOMAIN.
    private func startTunnelVerification(for url: String) {
        guard !isStopping else { return }
        if case .running(let current) = state, current == url { return }

        state = .verifying(url: url)
        verifyTask?.cancel()

        let token = authToken
        verifyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let pingURL = URL(string: "\(url)/api/ping") else {
                self.consecutiveFailures = 0
                self.lastVerifiedAt = Date()
                self.transitionToRunning(url: url)
                return
            }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 4.0
            cfg.timeoutIntervalForResource = 5.0
            cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let probeSession = URLSession(configuration: cfg)
            defer { probeSession.invalidateAndCancel() }

            // Wait briefly for Cloudflare edge registration & initial DNS propagation
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            for _ in 0..<20 {
                if Task.isCancelled || self.isStopping || self.pendingURL != url { return }

                var req = URLRequest(url: pingURL)
                req.httpMethod = "GET"
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

                if let (_, resp) = try? await probeSession.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   http.statusCode == 200 {
                    guard !Task.isCancelled, !self.isStopping, self.pendingURL == url else { return }
                    self.consecutiveFailures = 0
                    self.lastVerifiedAt = Date()
                    if let pid = self.process?.processIdentifier, pid > 0 {
                        UserDefaults.standard.set(Int(pid), forKey: Self.lastQuickTunnelPIDKey)
                        UserDefaults.standard.set(url, forKey: Self.lastQuickTunnelURLKey)
                    }
                    self.transitionToRunning(url: url)
                    return
                }

                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }

            // Fallback: if local Mac DNS was slow/blocked but cloudflared is still alive, surface the URL
            if !Task.isCancelled, !self.isStopping, self.pendingURL == url, self.process?.isRunning == true {
                self.consecutiveFailures = 0
                self.lastVerifiedAt = nil
                self.transitionToRunning(url: url)
            }
        }
    }

    nonisolated private static func extractTryCloudflareURL(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"https://[a-zA-Z0-9-]+\.trycloudflare\.com"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    // MARK: - On-Demand Localhost Dev Port Tunnels (Preview Mac localhost apps on iPhone over Internet)

    private struct DevTunnelEntry {
        let port: Int
        let url: String
        let process: Process
        let pipe: Pipe
        var lastAccessedAt: Date
    }

    private var devTunnels: [Int: DevTunnelEntry] = [:]
    private var inFlightDevTunnels: [Int: Task<(ok: Bool, url: String?, error: String?)?, Never>] = [:]
    @Published private(set) var devTunnelMap: [Int: String] = [:]
    @Published private(set) var startingDevPorts: Set<Int> = []
    private static let maxDevTunnels = 6
    private static let devTunnelIdleTTL: TimeInterval = 2 * 60 * 60 // 2 hours

    private func publishDevTunnelState() {
        let nextMap = devTunnels.mapValues(\.url)
        if nextMap != devTunnelMap {
            devTunnelMap = nextMap
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    func activeDevTunnels() -> [[String: Any]] {
        pruneDeadAndIdleDevTunnels()
        return devTunnels.values
            .sorted { $0.port < $1.port }
            .map { ["port": $0.port, "url": $0.url] }
    }

    func closeDevTunnel(port: Int) {
        inFlightDevTunnels[port]?.cancel()
        inFlightDevTunnels.removeValue(forKey: port)
        startingDevPorts.remove(port)
        if let entry = devTunnels.removeValue(forKey: port) {
            entry.pipe.fileHandleForReading.readabilityHandler = nil
            try? entry.pipe.fileHandleForReading.close()
            entry.process.terminationHandler = nil
            if entry.process.isRunning {
                entry.process.terminate()
            }
        }
        publishDevTunnelState()
    }

    func stopAllDevTunnels() {
        for (_, task) in inFlightDevTunnels {
            task.cancel()
        }
        inFlightDevTunnels.removeAll()
        startingDevPorts.removeAll()
        for (_, entry) in devTunnels {
            entry.pipe.fileHandleForReading.readabilityHandler = nil
            try? entry.pipe.fileHandleForReading.close()
            entry.process.terminationHandler = nil
            if entry.process.isRunning {
                entry.process.terminate()
            }
        }
        devTunnels.removeAll()
        publishDevTunnelState()
    }

    private func pruneDeadAndIdleDevTunnels() {
        let now = Date()
        var toRemove: [Int] = []
        for (port, entry) in devTunnels {
            if !entry.process.isRunning || now.timeIntervalSince(entry.lastAccessedAt) > Self.devTunnelIdleTTL {
                toRemove.append(port)
            }
        }
        for port in toRemove {
            closeDevTunnel(port: port)
        }
    }

    /// Opens (or reuses) a public HTTPS Cloudflare Quick Tunnel for a local dev server on `localhost:<port>`.
    func openDevTunnel(port: Int) async -> (ok: Bool, url: String?, error: String?) {
        guard (1...65535).contains(port) else {
            return (false, nil, "Invalid port \(port)")
        }
        if port == Int(WatchBridgeServer.shared.port) {
            return (false, nil, "Port \(port) is reserved for \(ProductName.notchApp)")
        }

        pruneDeadAndIdleDevTunnels()

        // Verify something is actually listening on localhost:<port>
        guard let targetHost = await Self.probeLocalPort(port) else {
            closeDevTunnel(port: port)
            return (false, nil, "Nothing is running on localhost:\(port) on your Mac")
        }

        // Reuse existing live tunnel immediately
        if var existing = devTunnels[port], existing.process.isRunning {
            existing.lastAccessedAt = Date()
            devTunnels[port] = existing
            return (true, existing.url, nil)
        }

        // Dedupe concurrent requests for the same port
        if let pending = inFlightDevTunnels[port] {
            if let res = await pending.value {
                return res
            }
            return (false, nil, "Tunnel startup cancelled")
        }

        // Evict oldest dev tunnel if we hit the cap
        if devTunnels.count >= Self.maxDevTunnels,
           let oldestPort = devTunnels.values.min(by: { $0.lastAccessedAt < $1.lastAccessedAt })?.port {
            closeDevTunnel(port: oldestPort)
        }

        let task = Task<(ok: Bool, url: String?, error: String?)?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            guard let binaryPath = await self.resolveOrInstallCloudflared() else {
                return (false, nil, "Failed to locate or download cloudflared")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binaryPath)
            proc.arguments = [
                "tunnel",
                "--url", "http://\(targetHost):\(port)",
                "--no-autoupdate"
            ]

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            final class DevTunnelLogState: @unchecked Sendable {
                private let lock = NSLock()
                private var _url: String?
                private var _registered = false

                func ingest(_ chunk: String) {
                    lock.lock()
                    defer { lock.unlock() }
                    if _url == nil, let found = RemoteTunnelManager.extractTryCloudflareURL(from: chunk) {
                        _url = found
                    }
                    if chunk.contains("Registered tunnel connection") {
                        _registered = true
                    }
                }

                func currentURL() -> String? {
                    lock.lock()
                    defer { lock.unlock() }
                    return _url
                }

                func isRegistered() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return _registered
                }
            }

            let logState = DevTunnelLogState()

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                logState.ingest(chunk)
            }

            proc.terminationHandler = { [weak self] terminated in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let current = self.devTunnels[port], current.process === terminated {
                        self.closeDevTunnel(port: port)
                    }
                }
            }

            do {
                try proc.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                return (false, nil, "Failed to launch cloudflared: \(error.localizedDescription)")
            }

            // Wait up to 15s for cloudflared to emit the trycloudflare.com URL
            var publicURL: String? = nil
            for _ in 0..<75 {
                if Task.isCancelled || !proc.isRunning { break }
                publicURL = logState.currentURL()
                if publicURL != nil { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            guard let url = publicURL, proc.isRunning, !Task.isCancelled else {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                if proc.isRunning { proc.terminate() }
                return (false, nil, "Timed out creating HTTPS tunnel for localhost:\(port)")
            }

            // Wait briefly for edge registration + DNS propagation so Safari doesn't cache NXDOMAIN
            for _ in 0..<15 {
                if Task.isCancelled || !proc.isRunning { break }
                if logState.isRegistered() { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }

            await Self.waitUntilPublicTunnelReachable(urlString: url, process: proc)

            guard proc.isRunning, !Task.isCancelled else {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                if proc.isRunning { proc.terminate() }
                return (false, nil, "Tunnel stopped unexpectedly for localhost:\(port)")
            }

            self.devTunnels[port] = DevTunnelEntry(
                port: port,
                url: url,
                process: proc,
                pipe: pipe,
                lastAccessedAt: Date()
            )
            self.publishDevTunnelState()
            return (true, url, nil)
        }

        inFlightDevTunnels[port] = task
        startingDevPorts.insert(port)
        let result = await task.value
        inFlightDevTunnels.removeValue(forKey: port)
        startingDevPorts.remove(port)
        publishDevTunnelState()
        return result ?? (false, nil, "Tunnel startup failed")
    }

    private static func waitUntilPublicTunnelReachable(urlString: String, process: Process) async {
        guard let probeURL = URL(string: "\(urlString)/") else { return }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 4.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let probeSession = URLSession(configuration: cfg)
        defer { probeSession.invalidateAndCancel() }

        try? await Task.sleep(nanoseconds: 1_000_000_000)

        for _ in 0..<10 {
            if Task.isCancelled || !process.isRunning { return }
            var req = URLRequest(url: probeURL)
            req.httpMethod = "HEAD"
            if let (_, resp) = try? await probeSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode != 530 {
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Checks whether a local server is accepting TCP connections on 127.0.0.1:<port> or [::1]:<port>.
    private static func probeLocalPort(_ port: Int) async -> String? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        if await canConnectTCP(host: NWEndpoint.Host("127.0.0.1"), port: nwPort) {
            return "127.0.0.1"
        }
        if await canConnectTCP(host: NWEndpoint.Host("::1"), port: nwPort) {
            return "[::1]"
        }
        return nil
    }

    private static func canConnectTCP(host: NWEndpoint.Host, port: NWEndpoint.Port) async -> Bool {
        await withCheckedContinuation { continuation in
            let conn = NWConnection(host: host, port: port, using: .tcp)
            let lock = NSLock()
            var finished = false
            let finish: (Bool) -> Void = { ok in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                conn.cancel()
                continuation.resume(returning: ok)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }

            let queue = DispatchQueue.global(qos: .userInitiated)
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.8) {
                finish(false)
            }
        }
    }
}
