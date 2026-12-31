import AppKit
import Foundation

// MARK: - Pod Daemon Client

/// Where the daemon listens and where its token is. Only the harness in `tools/` uses anything but `live`.
struct PodEndpoint: Sendable {
    let origin: String
    let tokenFile: URL

    static let live = PodEndpoint(
        origin: PodLinkCore.origin,
        tokenFile: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-pod/token.json")
    )

    /// Read for every use, never kept.
    func readToken() -> String? {
        (try? Data(contentsOf: tokenFile)).flatMap(PodLinkCore.token(from:))
    }
}

/// Talks to the Pod daemon on this Mac. The token is read again for every call, so a rotated token
/// never needs a HUD restart. It travels in the Authorization header only: never in an address,
/// an error or a log line. Sends no Origin header, which is how the daemon tells an app from a page.
struct PodClient: Sendable {
    enum Failure: Error {
        case noToken
        case badRequest
        /// No connection, so the daemon cannot have seen the request.
        case unreachable
        /// The connection broke or timed out. A request that changes something may have arrived.
        case unconfirmed
        /// `message` is the daemon's own explanation, when it gave one.
        case http(Int, message: String?)
    }

    var timeout: TimeInterval = 1.5
    var endpoint = PodEndpoint.live

    func get(_ path: String) async throws -> Data {
        try await send(method: "GET", path: path, body: nil)
    }

    /// `path` is everything after the origin, for example `/api/state`.
    func send(method: String, path: String, body: Data?) async throws -> Data {
        guard let token = endpoint.readToken() else { throw Failure.noToken }
        guard let url = URL(string: endpoint.origin + path) else { throw Failure.badRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        // The request timeout restarts with every chunk. This one caps the whole call.
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: RedirectRefuser(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let neverSent = (error as? URLError).map { PodTransport.provesNothingWasSent($0.code) } ?? false
            throw neverSent ? Failure.unreachable : Failure.unconfirmed
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.http(status, message: PodTransport.errorMessage(from: data)) }
        return data
    }
}

/// The daemon never redirects its API. Following one could carry the token to another address.
final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - Opening Chats In Pod

enum PodLink {
    /// `defaults write com.solotounicorn.AntigravityHUD openClaudeChatsInPodV1 -bool false`
    /// brings the old behaviour back without a new build.
    static let enabledDefaultsKey = "openClaudeChatsInPodV1"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    /// Shows a Claude Code chat in Pod. False when Pod is off, unknown to this Mac, too old to take
    /// links, or does not have the chat: the caller then falls back to what it did before.
    static func open(claudeSessionId: String) async -> Bool {
        guard isEnabled else { return false }
        let state: Data
        do {
            state = try await PodClient().get("/api/state")
        } catch {
            NSLog("[AGY] The cockpit did not answer, opening the chat the old way (%@)", String(describing: error))
            return false
        }
        let podId = PodLinkCore.podSessionId(inState: state, claudeSessionId: claudeSessionId)
        let app = await linkHandler()
        guard PodLinkCore.target(podId: podId, hasHandler: app != nil, isLive: false) == .pod,
              let podId, let app, let link = PodLinkCore.deepLink(podId) else { return false }
        do {
            _ = try await NSWorkspace.shared.open([link], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return true
        } catch {
            NSLog("[AGY] The cockpit did not take the chat link: %@", error.localizedDescription)
            return false
        }
    }

    /// The Pod.app to hand a link to. Builds in other checkouts share the bundle id, so when Pod is
    /// already running the link goes to that copy, or nowhere when that copy predates the scheme:
    /// launching a second Pod next to it would be worse than the old behaviour.
    @MainActor
    private static func linkHandler() -> URL? {
        guard let probe = PodLinkCore.deepLink("probe"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: probe),
              Bundle(url: handler)?.bundleIdentifier == PodLinkCore.bundleId else { return nil }
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: PodLinkCore.bundleId).first,
              let bundleURL = running.bundleURL else { return handler }
        let plist = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              PodLinkCore.declaresScheme(info) else { return nil }
        return bundleURL
    }

    /// Whether some `claude` process is in the middle of a turn on this session, whoever started it.
    static func hasBusyProcess(claudeSessionId: String) -> Bool {
        sessionMarkers().contains { data in
            guard let pid = PodLinkCore.busyPid(inSessionMarker: data, claudeSessionId: claudeSessionId) else { return false }
            return kill(pid, 0) == 0 || errno == EPERM
        }
    }

    /// Whether some `claude` process has this session open at all, also between turns.
    static func hasOpenProcess(claudeSessionId: String) -> Bool {
        sessionMarkers().contains { data in
            guard let owner = PodOwnership.owner(inSessionMarker: data, claudeSessionId: claudeSessionId),
                  let started = ClaudeSessionSupervisor.startTimeSec(pid: owner.pid) else { return false }
            return started <= owner.lastSeen.timeIntervalSince1970 + 2
        }
    }

    private static func sessionMarkers() -> [Data] {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { try? Data(contentsOf: $0) }
    }
}

// MARK: - Opening The Cockpit

extension PodLink {
    /// Brings Pod forward: the app when it is installed, else its page in the browser.
    @MainActor
    static func openCockpit() {
        let workspace = NSWorkspace.shared
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: PodLinkCore.bundleId).first?.bundleURL
        guard let app = running ?? workspace.urlForApplication(withBundleIdentifier: PodLinkCore.bundleId) else {
            if let page = URL(string: PodLinkCore.origin) { workspace.open(page) }
            return
        }
        workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard error != nil, let page = URL(string: PodLinkCore.origin) else { return }
            NSWorkspace.shared.open(page)
        }
    }
}
