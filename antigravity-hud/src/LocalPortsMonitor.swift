import Foundation
import Combine

struct LocalPortInfo: Identifiable, Equatable, Hashable {
    var id: Int { port }
    let port: Int
    let pid: Int
    let processName: String
    let displayName: String
    let commandLine: String
    let workingDirectory: String?
    let projectName: String?
    let bindAddress: String
    let isSystem: Bool
    var tunnelURL: String?
    var isTunnelStarting: Bool

    var localURL: String {
        "http://localhost:\(port)"
    }

    func toJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "port": port,
            "pid": pid,
            "processName": processName,
            "displayName": displayName,
            "commandLine": commandLine,
            "bindAddress": bindAddress,
            "isSystem": isSystem,
            "localURL": localURL,
            "isTunnelStarting": isTunnelStarting
        ]
        if let workingDirectory, !workingDirectory.isEmpty {
            dict["workingDirectory"] = workingDirectory
        }
        if let projectName, !projectName.isEmpty {
            dict["projectName"] = projectName
        }
        if let tunnelURL, !tunnelURL.isEmpty {
            dict["tunnelURL"] = tunnelURL
        }
        return dict
    }
}

@MainActor
final class LocalPortsMonitor: ObservableObject {
    static let shared = LocalPortsMonitor()

    @Published private(set) var devPorts: [LocalPortInfo] = []
    @Published private(set) var allPorts: [LocalPortInfo] = []
    @Published private(set) var lastUpdatedAt: Date? = nil
    @Published private(set) var isRefreshing = false

    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var inFlightRefresh: Task<[LocalPortInfo], Never>?

    private init() {
        RemoteTunnelManager.shared.$devTunnelMap
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reapplyTunnelOverlay()
            }
            .store(in: &cancellables)

        RemoteTunnelManager.shared.$startingDevPorts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reapplyTunnelOverlay()
            }
            .store(in: &cancellables)
    }

    func start() {
        guard timer == nil else { return }
        Task { _ = await refreshNow() }
        timer = Timer.scheduledTimer(withTimeInterval: 4.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = await self?.refreshNow()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @discardableResult
    func refreshNow() async -> [LocalPortInfo] {
        if let existing = inFlightRefresh {
            return await existing.value
        }

        isRefreshing = true
        let bridgePort = Int(WatchBridgeServer.shared.port)
        let tunnelsSnapshot = RemoteTunnelManager.shared.devTunnelMap
        let startingSnapshot = RemoteTunnelManager.shared.startingDevPorts

        let task = Task<[LocalPortInfo], Never> {
            let scanned = await Task.detached(priority: .utility) {
                Self.scanListeningTCPPorts(
                    bridgePort: bridgePort,
                    activeTunnels: tunnelsSnapshot,
                    startingPorts: startingSnapshot
                )
            }.value
            return scanned
        }

        inFlightRefresh = task
        let scanned = await task.value
        inFlightRefresh = nil
        isRefreshing = false

        applyScannedPorts(scanned)
        return self.devPorts
    }

    private func applyScannedPorts(_ scanned: [LocalPortInfo]) {
        let liveTunnels = RemoteTunnelManager.shared.devTunnelMap
        let starting = RemoteTunnelManager.shared.startingDevPorts

        let merged = scanned.map { item -> LocalPortInfo in
            var copy = item
            copy.tunnelURL = liveTunnels[item.port]
            copy.isTunnelStarting = starting.contains(item.port)
            return copy
        }

        let sortedAll = merged.sorted { lhs, rhs in
            let lHasTunnel = lhs.tunnelURL != nil || lhs.isTunnelStarting
            let rHasTunnel = rhs.tunnelURL != nil || rhs.isTunnelStarting
            if lHasTunnel != rHasTunnel { return lHasTunnel }
            if lhs.isSystem != rhs.isSystem { return !lhs.isSystem }
            return lhs.port < rhs.port
        }

        let filteredDev = sortedAll.filter { !$0.isSystem || $0.tunnelURL != nil || $0.isTunnelStarting }

        let countChanged = (filteredDev.count != self.devPorts.count)
        if sortedAll != self.allPorts {
            self.allPorts = sortedAll
        }
        if filteredDev != self.devPorts {
            self.devPorts = filteredDev
        }
        self.lastUpdatedAt = Date()

        if countChanged {
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    private func reapplyTunnelOverlay() {
        guard !allPorts.isEmpty else { return }
        applyScannedPorts(allPorts)
    }

    // MARK: - Background Port Scanner (lsof + ps)

    private struct RawPortBinding {
        let port: Int
        let pid: Int
        let lsofCommand: String
        let bindAddress: String
    }

    private nonisolated static func scanListeningTCPPorts(
        bridgePort: Int,
        activeTunnels: [Int: String],
        startingPorts: Set<Int>
    ) -> [LocalPortInfo] {
        guard let lsofOutput = runProcess("/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-sTCP:LISTEN"]) else {
            return []
        }

        var byPort: [Int: RawPortBinding] = [:]
        let lines = lsofOutput.split(separator: "\n", omittingEmptySubsequences: true)
        for lineSub in lines.dropFirst() {
            let line = String(lineSub)
            guard let parsed = parseLsofListenLine(line) else { continue }
            if parsed.port == bridgePort { continue }
            // Prefer IPv4 / localhost binding when both IPv4 & IPv6 listeners exist for the same port
            if let existing = byPort[parsed.port] {
                if existing.bindAddress == "*" && parsed.bindAddress == "127.0.0.1" {
                    byPort[parsed.port] = parsed
                }
            } else {
                byPort[parsed.port] = parsed
            }
        }

        guard !byPort.isEmpty else { return [] }

        let uniquePids = Array(Set(byPort.values.map(\.pid))).sorted()
        let psInfo = fetchProcessInfo(pids: uniquePids)
        let cwdInfo = fetchWorkingDirectories(pids: uniquePids)

        var results: [LocalPortInfo] = []
        results.reserveCapacity(byPort.count)

        for (port, binding) in byPort {
            let info = psInfo[binding.pid]
            let procName = info?.comm ?? unescapeLsofName(binding.lsofCommand)
            let cmdLine = info?.args ?? procName
            let cwd = cwdInfo[binding.pid]
            let projectName = inferProjectName(cwd: cwd, commandLine: cmdLine)

            let isSys = isSystemOrInternalListener(
                port: port,
                processName: procName,
                commandLine: cmdLine,
                cwd: cwd
            )
            let label = friendlyDisplayName(processName: procName, commandLine: cmdLine, port: port)

            results.append(LocalPortInfo(
                port: port,
                pid: binding.pid,
                processName: procName,
                displayName: label,
                commandLine: String(cmdLine.prefix(220)),
                workingDirectory: cwd,
                projectName: projectName,
                bindAddress: binding.bindAddress,
                isSystem: isSys,
                tunnelURL: activeTunnels[port],
                isTunnelStarting: startingPorts.contains(port)
            ))
        }

        return results
    }

    private nonisolated static func parseLsofListenLine(_ line: String) -> RawPortBinding? {
        // Example:
        // python3.1 43534 developer        3u  IPv4 0x... 0t0  TCP 127.0.0.1:8099 (LISTEN)
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 9 else { return nil }
        guard let pid = Int(parts[1]) else { return nil }
        let cmd = String(parts[0])

        // Find the token immediately before "(LISTEN)" or containing ":" after "TCP"
        guard let tcpIdx = parts.firstIndex(of: "TCP"), tcpIdx + 1 < parts.count else {
            return nil
        }
        let endpoint = String(parts[tcpIdx + 1])
        guard let colonIdx = endpoint.lastIndex(of: ":") else { return nil }
        let portStr = String(endpoint[endpoint.index(after: colonIdx)...])
        guard let port = Int(portStr), (1...65535).contains(port) else { return nil }

        let hostPart = String(endpoint[..<colonIdx])
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
        let bindAddr = hostPart.isEmpty ? "*" : hostPart

        return RawPortBinding(port: port, pid: pid, lsofCommand: cmd, bindAddress: bindAddr)
    }

    private nonisolated static func unescapeLsofName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\x20", with: " ")
    }

    private nonisolated static func fetchProcessInfo(pids: [Int]) -> [Int: (comm: String, args: String)] {
        guard !pids.isEmpty else { return [:] }
        let pidArg = pids.map(String.init).joined(separator: ",")
        guard let output = runProcess("/bin/ps", arguments: ["-p", pidArg, "-o", "pid=,comm=,args="]) else {
            return [:]
        }

        var map: [Int: (comm: String, args: String)] = [:]
        for lineSub in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = lineSub.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let firstSpace = trimmed.firstIndex(where: { $0.isWhitespace }) else { continue }
            guard let pid = Int(trimmed[..<firstSpace]) else { continue }
            let rest = trimmed[firstSpace...].trimmingCharacters(in: .whitespaces)
            let tokens = rest.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            let rawComm = tokens.first.map(String.init) ?? ""
            let comm = (rawComm as NSString).lastPathComponent
            let args = tokens.count > 1 ? String(tokens[1]).trimmingCharacters(in: .whitespaces) : rawComm
            map[pid] = (comm: comm.isEmpty ? rawComm : comm, args: args)
        }
        return map
    }

    private nonisolated static func fetchWorkingDirectories(pids: [Int]) -> [Int: String] {
        guard !pids.isEmpty else { return [:] }
        let pidArg = pids.map(String.init).joined(separator: ",")
        guard let output = runProcess("/usr/sbin/lsof", arguments: ["-a", "-d", "cwd", "-Fn", "-p", pidArg]) else {
            return [:]
        }

        var map: [Int: String] = [:]
        var currentPid: Int? = nil
        for lineSub in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(lineSub)
            if line.hasPrefix("p"), let pid = Int(line.dropFirst()) {
                currentPid = pid
            } else if line.hasPrefix("n"), let pid = currentPid {
                let path = String(line.dropFirst())
                if !path.isEmpty && path != "/" {
                    map[pid] = path
                }
            }
        }
        return map
    }

    private nonisolated static func inferProjectName(cwd: String?, commandLine: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let cwd, !cwd.isEmpty, cwd != "/", cwd != home {
            let base = (cwd as NSString).lastPathComponent
            if !base.isEmpty && base != "Users" && base != "Applications" {
                return base
            }
        }
        // Fallback: check if commandLine references a folder under ~/Projects/<name>
        let markers = ["/Projects/", "/Developer/", "/Code/", "/Repos/", "/workspace/"]
        for marker in markers {
            if let range = commandLine.range(of: marker) {
                let tail = commandLine[range.upperBound...]
                let proj = tail.split(separator: "/").first.map(String.init)
                if let proj, !proj.isEmpty {
                    return proj
                }
            }
        }
        return nil
    }

    private nonisolated static func isSystemOrInternalListener(
        port: Int,
        processName: String,
        commandLine: String,
        cwd: String?
    ) -> Bool {
        let p = processName.lowercased()
        let cmd = commandLine.lowercased()

        // Explicit macOS / IDE / peripheral / tunnel internal daemons
        let ignoredExactOrPrefix = [
            "controlcenter", "controlce", "rapportd", "sharingd", "airplayxpchelper",
            "mdnsresponder", "identityservicesd", "cloudd", "nsurlsessiond",
            "antigravity", "antigravi", "antigravityhud",
            "language_server", "language_", "sidecar-web", "sidecar-w",
            "cloudflared", "cloudflar",
            "logipluginservice", "logiplugi", "logioptionsplus",
            "spokenly", "adb", "usbmuxd", "cupsd", "remotepairingd",
            "code helper", "code\\x20h", "electron", "cursor",
            "figma_agent", "raycast", "spotify", "discord", "slack", "telegram", "zoom.us"
        ]

        for prefix in ignoredExactOrPrefix {
            if p == prefix || p.hasPrefix(prefix) {
                // Keep Electron/Node dev apps if launched from a project folder on a standard dev port
                if prefix == "electron", port < 49152, let cwd, cwd.contains("/Projects/") {
                    return false
                }
                return true
            }
        }

        if cmd.contains("antigravity.app")
            || cmd.contains("antigravityhud")
            || cmd.contains("cloudflared")
            || cmd.contains("language_server")
            || cmd.contains("sidecar-web")
            || cmd.contains("visual studio code.app")
            || cmd.contains("logipluginservice")
            || cmd.contains("/system/library/")
            || cmd.contains("/usr/libexec/") {
            return true
        }

        // Known macOS AirPlay Receiver ports owned by system
        if (port == 5000 || port == 7000) && p.contains("control") {
            return true
        }

        // Ephemeral high ports (>= 49152) are almost always internal IPC unless explicitly a dev runtime
        if port >= 49152 {
            let knownDevRuntimes = ["node", "bun", "deno", "python", "uvicorn", "gunicorn", "ruby", "rails", "php", "go", "cargo", "vite", "next", "hugo", "jekyll", "caddy", "nginx"]
            let isKnownDev = knownDevRuntimes.contains { p.contains($0) || cmd.contains($0) }
            if !isKnownDev {
                return true
            }
        }

        return false
    }

    private nonisolated static func friendlyDisplayName(processName: String, commandLine: String, port: Int) -> String {
        let p = processName.lowercased()
        let cmd = commandLine.lowercased()

        if cmd.contains("next-server") || cmd.contains("next dev") || cmd.contains("next/dist") { return "Next.js" }
        if cmd.contains("vite") { return "Vite" }
        if cmd.contains("nuxt") { return "Nuxt" }
        if cmd.contains("astro") { return "Astro" }
        if cmd.contains("remix") { return "Remix" }
        if cmd.contains("storybook") { return "Storybook" }
        if cmd.contains("webpack") { return "Webpack" }
        if cmd.contains("esbuild") { return "esbuild" }
        if cmd.contains("expo") || cmd.contains("metro") { return "Expo / Metro" }
        if cmd.contains("uvicorn") { return "Uvicorn" }
        if cmd.contains("gunicorn") { return "Gunicorn" }
        if cmd.contains("manage.py runserver") || cmd.contains("django") { return "Django" }
        if cmd.contains("flask") { return "Flask" }
        if cmd.contains("streamlit") { return "Streamlit" }
        if cmd.contains("gradio") { return "Gradio" }
        if cmd.contains("jupyter") { return "Jupyter" }
        if cmd.contains("http.server") { return "Python HTTP" }
        if cmd.contains("fastapi") { return "FastAPI" }
        if p.hasPrefix("python") { return "Python" }
        if p == "bun" || cmd.contains("/bun ") { return "Bun" }
        if p == "deno" { return "Deno" }
        if p == "node" || p.hasPrefix("node") { return "Node.js" }
        if p == "ruby" || cmd.contains("rails") || cmd.contains("puma") { return cmd.contains("rails") ? "Rails" : "Ruby" }
        if p == "php" || cmd.contains("artisan") { return cmd.contains("artisan") ? "Laravel" : "PHP" }
        if p == "nginx" { return "Nginx" }
        if p == "caddy" { return "Caddy" }
        if p == "hugo" { return "Hugo" }
        if p.contains("postgres") { return "PostgreSQL" }
        if p.contains("redis") { return "Redis" }
        if p.contains("mongod") { return "MongoDB" }
        if p.contains("mysql") { return "MySQL" }
        if p.contains("docker") || p.contains("com.docker") || p.contains("orbstack") || p.contains("colima") { return "Docker" }
        if p == "ollama" { return "Ollama" }
        if p == "java" || cmd.contains("spring") || cmd.contains("gradle") { return "Java" }
        if p == "go" || cmd.contains("go-build") { return "Go" }

        let cleaned = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Local Server :\(port)" : cleaned
    }

    private nonisolated static func runProcess(_ path: String, arguments: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments

        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
