import Foundation
import AppKit

/// One Antigravity Desktop client profile.
///
/// A profile is one Electron `--user-data-dir`, which is what separates the signed-in Google
/// account, the window set, and the DevTools port. Every profile launched from the same app
/// bundle shares `~/.gemini/antigravity` (projects, conversations, brain artifacts, SQLite WAL),
/// so chats and project lists stay identical across clients while accounts stay separate.
struct AntigravityProfile: Sendable, Equatable {
    let id: String
    let label: String
    let colorName: String
    let userDataDir: String
    /// `HOME` the client runs under. Equals the real home unless the profile is fully isolated.
    let homeDir: String
    let isPrimary: Bool

    /// Root of the Antigravity store this client reads (`<home>/.gemini`).
    var geminiHome: String { "\(homeDir)/.gemini" }

    var devToolsPortFile: String { "\(userDataDir)/DevToolsActivePort" }
    var appStorageFile: String { "\(userDataDir)/app_storage.json" }
    var singletonLockFile: String { "\(userDataDir)/SingletonLock" }

    /// Main process PID, read from the Electron singleton lock (`<hostname>-<pid>`).
    var runningPID: Int32? {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: singletonLockFile),
              let dashIdx = dest.lastIndex(of: "-") else {
            return nil
        }
        let pidPart = String(dest[dest.index(after: dashIdx)...])
        guard let pid = Int32(pidPart), pid > 0, kill(pid, 0) == 0 else { return nil }
        return pid
    }

    var devToolsPort: Int? {
        guard let content = try? String(contentsOfFile: devToolsPortFile, encoding: .utf8),
              let firstLine = content.components(separatedBy: .newlines).first,
              let port = Int(firstLine.trimmingCharacters(in: .whitespaces)),
              port > 0 else {
            return nil
        }
        return port
    }
}

/// One CDP-addressable renderer window, tagged with the profile that owns it.
struct AntigravityWindowTarget: Sendable {
    let profileId: String
    let profileLabel: String
    let port: Int
    let targetId: String
    let url: String
    let title: String
    let wsURL: URL

    /// Conversation id currently rendered in this window (`/c/<uuid>`), when any.
    var openConversationId: String {
        guard let comps = URLComponents(string: url), comps.path.hasPrefix("/c/") else { return "" }
        return String(comps.path.dropFirst(3)).components(separatedBy: "/").first ?? ""
    }

    /// Project section currently rendered in this window (`?section=<projectId>`), when any.
    var openSection: String {
        guard let comps = URLComponents(string: url) else { return "" }
        return comps.queryItems?.first(where: { $0.name == "section" })?.value ?? ""
    }
}

/// A `language_server_real --standalone` backend, one per running client profile.
struct AntigravityLanguageServerProcess: Sendable {
    let pid: Int32
    let csrfToken: String
    let appDataDirName: String
}

/// Discovers every Antigravity Desktop client on this Mac and routes CDP work to the right one.
///
/// The HUD used to hardcode three `DevToolsActivePort` paths and always talk to whichever
/// instance answered first, which silently hijacked the window the user was looking at and made
/// multi-account setups unusable. This registry enumerates all profiles, ranks their windows per
/// conversation, and remembers which client last served a chat so mobile actions keep landing in
/// the same place without the phone ever choosing a client.
final class AntigravityProfiles: @unchecked Sendable {
    static let shared = AntigravityProfiles()

    private let lock = NSLock()
    private var cachedProfiles: [AntigravityProfile] = []
    private var cachedProfilesAt: TimeInterval = -1
    private var cachedDataRoots: [String] = []
    private var cachedDataRootsAt: TimeInterval = -1
    private var cachedAccounts: [String: (mtime: Date, username: String)] = [:]
    private var stickyProfileByChat: [String: String] = [:]
    private var snapshotCache: [[String: Any]] = []
    private var snapshotCacheAt: TimeInterval = -1

    private static let stickyDefaultsKey = "chatProfileBindingsV1"
    private static let profilesTTL: TimeInterval = 4.0
    private static let dataRootsTTL: TimeInterval = 20.0
    private static let snapshotTTL: TimeInterval = 3.0
    private static let stickyMaxEntries = 400

    private init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.stickyDefaultsKey) as? [String: String] {
            stickyProfileByChat = saved.filter { !$0.key.isEmpty && !$0.value.isEmpty }
        }
    }

    // MARK: - Paths

    private static var home: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// Shared profile registry, written by `agy-profiles` and read by the HUD.
    /// It lives in `~/.gemini/config` so every profile (and the cloud replica) sees the same file.
    static var registryPath: String {
        "\(home)/.gemini/config/agy_profiles.json"
    }

    // MARK: - Profile Discovery

    /// All known client profiles: registry entries first, then any `Application Support/Antigravity*`
    /// directory that looks like a real Electron user-data dir.
    func profiles() -> [AntigravityProfile] {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        if now - cachedProfilesAt < Self.profilesTTL, !cachedProfiles.isEmpty {
            let cached = cachedProfiles
            lock.unlock()
            return cached
        }
        lock.unlock()

        let discovered = Self.discoverProfiles()

        lock.lock()
        cachedProfiles = discovered
        cachedProfilesAt = now
        lock.unlock()
        return discovered
    }

    private static func discoverProfiles() -> [AntigravityProfile] {
        let fm = FileManager.default
        let supportRoot = "\(home)/Library/Application Support"
        let defaultUserData = "\(supportRoot)/Antigravity"

        var byUserDataDir: [String: AntigravityProfile] = [:]
        var order: [String] = []

        func add(_ profile: AntigravityProfile) {
            let key = URL(fileURLWithPath: profile.userDataDir).standardizedFileURL.path
            if byUserDataDir[key] == nil { order.append(key) }
            byUserDataDir[key] = profile
        }

        // 1. Registry entries (authoritative labels, colors and isolated-home profiles)
        if let data = fm.contents(atPath: registryPath),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let entries = root["profiles"] as? [[String: Any]] {
            for entry in entries {
                let rawId = (entry["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawId.isEmpty else { continue }
                let userData = expandTilde(entry["userDataDir"] as? String ?? "\(supportRoot)/Antigravity-\(rawId)")
                let homeDir = expandTilde(entry["homeDir"] as? String ?? home)
                add(AntigravityProfile(
                    id: rawId,
                    label: (entry["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultLabel(forId: rawId),
                    colorName: (entry["color"] as? String) ?? defaultColor(forId: rawId),
                    userDataDir: userData,
                    homeDir: homeDir,
                    isPrimary: (entry["primary"] as? Bool) ?? (userData == defaultUserData)
                ))
            }
        }

        // 2. Filesystem fallback so a client launched by hand is still reachable
        var candidateDirs: [String] = [defaultUserData]
        if let children = try? fm.contentsOfDirectory(atPath: supportRoot) {
            for child in children.sorted() where child.hasPrefix("Antigravity") {
                // Skip our own HUD bundle and the IDE's own backup copies
                if child == "AntigravityHUD" || child.hasSuffix("-backup") { continue }
                candidateDirs.append("\(supportRoot)/\(child)")
            }
        }
        for dir in candidateDirs {
            let key = URL(fileURLWithPath: dir).standardizedFileURL.path
            guard byUserDataDir[key] == nil else { continue }
            // A real Electron user-data dir has a live DevTools port or a populated storage file
            let hasPort = fm.fileExists(atPath: "\(dir)/DevToolsActivePort")
            let hasSession = fm.fileExists(atPath: "\(dir)/Session Storage") || fm.fileExists(atPath: "\(dir)/Local Storage")
            guard hasPort || hasSession else { continue }
            let id = profileId(forUserDataDir: dir, defaultUserData: defaultUserData)
            add(AntigravityProfile(
                id: id,
                label: defaultLabel(forId: id),
                colorName: defaultColor(forId: id),
                userDataDir: dir,
                homeDir: home,
                isPrimary: key == URL(fileURLWithPath: defaultUserData).standardizedFileURL.path
            ))
        }

        var result = order.compactMap { byUserDataDir[$0] }
        if result.isEmpty {
            result = [AntigravityProfile(
                id: "main",
                label: "Main",
                colorName: "blue",
                userDataDir: defaultUserData,
                homeDir: home,
                isPrimary: true
            )]
        }
        // Primary first, then registry/filesystem order
        return result.sorted { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            return false
        }
    }

    private static func profileId(forUserDataDir dir: String, defaultUserData: String) -> String {
        if dir == defaultUserData { return "main" }
        let name = (dir as NSString).lastPathComponent
        let suffix = name
            .replacingOccurrences(of: "Antigravity", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -_"))
        return suffix.isEmpty ? "main" : suffix.lowercased()
    }

    private static func defaultLabel(forId id: String) -> String {
        id == "main" ? "Main" : "Client \(id.uppercased())"
    }

    private static func defaultColor(forId id: String) -> String {
        let palette = ["blue", "purple", "teal", "orange", "pink", "green"]
        if id == "main" { return palette[0] }
        let hash = abs(id.hashValue) % max(1, palette.count - 1)
        return palette[1 + hash]
    }

    private static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~") else { return path }
        return home + String(path.dropFirst(1))
    }

    /// Live DevTools ports paired with their owning profile, primary first.
    ///
    /// A client that exited uncleanly leaves its `DevToolsActivePort` file behind, so ports are
    /// only returned for profiles with a live process. Dialling a stale port would otherwise cost
    /// a connection timeout on every phone action.
    func liveEndpoints() -> [(profile: AntigravityProfile, port: Int)] {
        var seenPorts = Set<Int>()
        var out: [(profile: AntigravityProfile, port: Int)] = []
        var sawRunningProfile = false
        for profile in profiles() {
            guard let port = profile.devToolsPort, !seenPorts.contains(port) else { continue }
            if profile.runningPID != nil {
                sawRunningProfile = true
            }
            seenPorts.insert(port)
            out.append((profile, port))
        }
        guard sawRunningProfile else {
            // No singleton lock resolved (unusual lock layout): fall back to every port file
            return out
        }
        return out.filter { $0.profile.runningPID != nil }
    }

    /// Flat port list for call sites that only need "any reachable client".
    static func liveDevToolsPorts() -> [Int] {
        shared.liveEndpoints().map(\.port)
    }

    /// PID of the frontmost Antigravity client, if one is focused right now.
    @MainActor
    static func frontmostProfileId() -> String? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let frontPID = front.processIdentifier
        for profile in shared.profiles() where profile.runningPID == frontPID {
            return profile.id
        }
        return nil
    }

    // MARK: - Window Enumeration & Routing

    /// Every renderer window across every live client profile.
    static func windows(session: URLSession) async -> [AntigravityWindowTarget] {
        var out: [AntigravityWindowTarget] = []
        for endpoint in shared.liveEndpoints() {
            guard let listURL = URL(string: "http://127.0.0.1:\(endpoint.port)/json"),
                  let (data, _) = try? await session.data(from: listURL),
                  let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }
            for target in targets {
                let type = target["type"] as? String ?? ""
                let url = target["url"] as? String ?? ""
                guard type == "page",
                      !url.hasPrefix("devtools://"),
                      !url.hasPrefix("plugin://"),
                      let wsStr = target["webSocketDebuggerUrl"] as? String,
                      let wsURL = URL(string: wsStr) else {
                    continue
                }
                out.append(AntigravityWindowTarget(
                    profileId: endpoint.profile.id,
                    profileLabel: endpoint.profile.label,
                    port: endpoint.port,
                    targetId: target["id"] as? String ?? "",
                    url: url,
                    title: target["title"] as? String ?? "",
                    wsURL: wsURL
                ))
            }
        }
        return out
    }

    /// Windows ordered by how well each one can serve a conversation, best first.
    ///
    /// A window that already renders the chat wins outright, then the window showing the chat's
    /// project, then the client that last served this chat, then the primary client. Callers walk
    /// the list and stop at the first window that accepts the command.
    static func rankedWindows(
        conversationId: String,
        projectId: String,
        session: URLSession,
        preferredProfileId: String? = nil
    ) async -> [AntigravityWindowTarget] {
        let all = await windows(session: session)
        guard all.count > 1 else { return all }

        let convId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        let section = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let sticky = convId.isEmpty ? nil : shared.stickyProfile(forChat: convId)

        // Learn from what the windows currently display, so the next action routes the same way
        if !convId.isEmpty, let owner = all.first(where: { $0.url.contains(convId) }) {
            shared.bindChat(convId, toProfile: owner.profileId)
        }

        func score(_ window: AntigravityWindowTarget) -> Int {
            var value = 0
            if !convId.isEmpty, window.url.contains(convId) { value += 10_000 }
            if !section.isEmpty, section != "outside-of-project", window.url.contains(section) { value += 5_000 }
            if let preferredProfileId, preferredProfileId == window.profileId { value += 3_000 }
            if let sticky, sticky == window.profileId { value += 2_000 }
            if window.profileId == "main" { value += 10 }
            return value
        }

        return all.enumerated()
            .sorted { lhs, rhs in
                let ls = score(lhs.element)
                let rs = score(rhs.element)
                if ls != rs { return ls > rs }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Remembers which client served a chat so later mobile actions stay on the same window.
    func bindChat(_ chatId: String, toProfile profileId: String) {
        let chat = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chat.isEmpty, !profileId.isEmpty else { return }
        lock.lock()
        if stickyProfileByChat[chat] == profileId {
            lock.unlock()
            return
        }
        stickyProfileByChat[chat] = profileId
        if stickyProfileByChat.count > Self.stickyMaxEntries {
            // Cheap bound: drop an arbitrary slice, bindings are re-learned on the next action
            let excess = stickyProfileByChat.count - Self.stickyMaxEntries
            for key in stickyProfileByChat.keys.prefix(excess) {
                stickyProfileByChat.removeValue(forKey: key)
            }
        }
        let snapshot = stickyProfileByChat
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: Self.stickyDefaultsKey)
    }

    func stickyProfile(forChat chatId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return stickyProfileByChat[chatId]
    }

    // MARK: - Shared Data Roots

    /// Antigravity data roots to read conversations from, symlink-resolved and de-duplicated.
    ///
    /// Profiles normally share `~/.gemini/antigravity`, so this usually returns one real root even
    /// with several clients running. Isolated-home profiles symlink their store back to the shared
    /// one, which resolution collapses here instead of showing every chat twice.
    func dataRoots() -> [String] {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        if now - cachedDataRootsAt < Self.dataRootsTTL, !cachedDataRoots.isEmpty {
            let cached = cachedDataRoots
            lock.unlock()
            return cached
        }
        lock.unlock()

        let fm = FileManager.default
        let home = Self.home
        var geminiHomes: [String] = ["\(home)/.gemini"]
        for profile in profiles() where !geminiHomes.contains(profile.geminiHome) {
            geminiHomes.append(profile.geminiHome)
        }

        var candidates: [String] = []
        for geminiHome in geminiHomes {
            candidates.append("\(geminiHome)/antigravity")
            candidates.append("\(geminiHome)/antigravity-ide")
            if let children = try? fm.contentsOfDirectory(atPath: geminiHome) {
                for child in children.sorted() where child.hasPrefix("antigravity") {
                    // `-backup` holds pre-migration copies; `-cli` is the headless CLI store
                    if child.hasSuffix("-backup") || child == "antigravity-cli" { continue }
                    candidates.append("\(geminiHome)/\(child)")
                }
            }
        }

        var resolvedSeen = Set<String>()
        var roots: [String] = []
        for candidate in candidates {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue else { continue }
            let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().standardizedFileURL.path
            guard !resolvedSeen.contains(resolved) else { continue }
            resolvedSeen.insert(resolved)
            roots.append(candidate)
        }
        if roots.isEmpty {
            roots = ["\(home)/.gemini/antigravity", "\(home)/.gemini/antigravity-ide"]
        }

        lock.lock()
        cachedDataRoots = roots
        cachedDataRootsAt = now
        lock.unlock()
        return roots
    }

    // MARK: - Language Servers

    /// Every standalone `language_server_real` backend with its own CSRF token.
    ///
    /// One runs per client profile, so pairing a token with the wrong instance's HTTPS port fails
    /// authentication. Callers must keep each token with the ports of its own PID.
    static func languageServers(psOutput: String) -> [AntigravityLanguageServerProcess] {
        var out: [AntigravityLanguageServerProcess] = []
        for rawLine in psOutput.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("language_server_real"),
                  !line.contains("multicall"),
                  let tokenRange = line.range(of: "--csrf_token ") else {
                continue
            }
            guard let firstSpace = line.firstIndex(of: " "),
                  let pid = Int32(line[..<firstSpace].trimmingCharacters(in: .whitespaces)) else {
                continue
            }
            let token = line[tokenRange.upperBound...].split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            guard !token.isEmpty else { continue }

            var appDataDirName = "antigravity"
            if let dirRange = line.range(of: "--app_data_dir ") {
                let value = line[dirRange.upperBound...].split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
                if !value.isEmpty { appDataDirName = value }
            }
            out.append(AntigravityLanguageServerProcess(pid: pid, csrfToken: token, appDataDirName: appDataDirName))
        }
        return out
    }

    // MARK: - Account Labels

    /// Google account last signed into a profile, read from its own Electron storage.
    func accountUsername(for profile: AntigravityProfile) -> String {
        let path = profile.appStorageFile
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else {
            return ""
        }
        lock.lock()
        if let cached = cachedAccounts[profile.id], cached.mtime == mtime {
            let value = cached.username
            lock.unlock()
            return value
        }
        lock.unlock()

        var username = ""
        if let data = FileManager.default.contents(atPath: path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = obj["jetski.onboarding.lastLoginUsername"] as? String {
            username = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        lock.lock()
        cachedAccounts[profile.id] = (mtime, username)
        lock.unlock()
        return username
    }

    // MARK: - API Snapshot

    /// Profile list for `/api/profiles` and `/api/status`, cheap enough for the status poll path.
    func snapshotPayload(frontmostProfileId: String? = nil) -> [[String: Any]] {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        if now - snapshotCacheAt < Self.snapshotTTL, !snapshotCache.isEmpty {
            let cached = snapshotCache
            lock.unlock()
            return cached
        }
        lock.unlock()

        let payload: [[String: Any]] = profiles().map { profile in
            let pid = profile.runningPID
            var entry: [String: Any] = [
                "id": profile.id,
                "label": profile.label,
                "color": profile.colorName,
                "isPrimary": profile.isPrimary,
                "isRunning": pid != nil,
                "account": accountUsername(for: profile),
                "sharesChats": profile.homeDir == Self.home
            ]
            if let pid { entry["pid"] = Int(pid) }
            // Only report a port the client is actually serving, not a leftover from a crash
            if pid != nil, let port = profile.devToolsPort { entry["devToolsPort"] = port }
            if let frontmostProfileId { entry["isFrontmost"] = frontmostProfileId == profile.id }
            return entry
        }

        lock.lock()
        snapshotCache = payload
        snapshotCacheAt = now
        lock.unlock()
        return payload
    }

    // MARK: - Launch & Focus

    /// Brings a client profile forward, starting it if it is not running yet.
    ///
    /// Used by the HUD menu and by `/api/clients/launch`, so a client that was closed can be
    /// woken from the phone without walking to the Mac.
    @MainActor
    @discardableResult
    static func launch(profileId: String, activate: Bool = true) -> Bool {
        guard let profile = shared.profiles().first(where: { $0.id == profileId }) else { return false }

        if let pid = profile.runningPID, let app = NSRunningApplication(processIdentifier: pid) {
            if activate {
                app.activate(options: [.activateAllWindows])
            }
            return true
        }

        let bundlePath = "/Applications/Antigravity.app"
        guard FileManager.default.fileExists(atPath: bundlePath) else { return false }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        config.createsNewApplicationInstance = true
        config.arguments = ["--user-data-dir=\(profile.userDataDir)"]
        if profile.homeDir != home {
            config.environment = ["HOME": profile.homeDir]
        }

        try? FileManager.default.createDirectory(atPath: profile.userDataDir, withIntermediateDirectories: true)
        // A fresh user-data dir otherwise replays the IDE install wizard on every launch
        let storageFile = profile.appStorageFile
        if !FileManager.default.fileExists(atPath: storageFile) {
            try? #"{"ide-install-wizard-shown":"true"}"#.write(toFile: storageFile, atomically: true, encoding: .utf8)
        }

        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: bundlePath),
            configuration: config,
            completionHandler: nil
        )
        shared.invalidate()
        return true
    }

    /// Drops cached discovery so the next call re-reads ports, PIDs and registry entries.
    func invalidate() {
        lock.lock()
        cachedProfilesAt = -1
        cachedDataRootsAt = -1
        snapshotCacheAt = -1
        lock.unlock()
    }
}
