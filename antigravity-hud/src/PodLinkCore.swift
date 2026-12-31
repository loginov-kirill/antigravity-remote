import Foundation

// MARK: - Pod Link Rules (Foundation only, covered by `make test`)

/// The decisions behind opening a Claude Code chat in Pod, kept free of AppKit and networking so
/// the logic suite can run them. `PodLink.swift` does the actual reading, asking and opening.
enum PodLinkCore {
    static let scheme = "agentpod"
    static let bundleId = "dev.pod.desktop"
    static let origin = "http://127.0.0.1:7717"

    /// Where a click on a Claude Code chat should go.
    enum Target: Equatable {
        /// Pod knows the chat and can be asked to show it.
        case pod
        /// Pod cannot show it, and nothing is running: Claude Desktop or Terminal, as before.
        case legacy
        /// Pod cannot show it, and a process is still working on it: never start a second writer.
        case blocked
    }

    static func target(podId: String?, hasHandler: Bool, isLive: Bool) -> Target {
        if podId != nil && hasHandler { return .pod }
        return isLive ? .blocked : .legacy
    }

    /// The pairing token out of `~/.agent-pod/token.json`. Same rule as the daemon: 32 random
    /// bytes as lowercase hex. Anything else is treated as no token at all.
    static func token(from data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = object["token"] as? String,
              token.utf8.count == 64,
              token.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else { return nil }
        return token
    }

    /// Pod's own id for a Claude Code session, from the body of `GET /api/state`.
    /// The same Claude session can be listed twice after an import, so a chat that is not archived wins.
    static func podSessionId(inState data: Data, claudeSessionId: String) -> String? {
        guard !claudeSessionId.isEmpty,
              let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sessions = state["sessions"] as? [[String: Any]] else { return nil }
        let matches = sessions.filter { ($0["claudeSessionId"] as? String) == claudeSessionId }
        let best = matches.first { ($0["archived"] as? Bool) != true } ?? matches.first
        guard let id = best?["id"] as? String, isSessionId(id) else { return nil }
        return id
    }

    /// Same rule as `DeepLink` in the Pod shell, so a link is only built when Pod will accept it.
    static func isSessionId(_ id: String) -> Bool {
        (1...100).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x5F || byte == 0x2D
        }
    }

    static func deepLink(_ podSessionId: String) -> URL? {
        guard isSessionId(podSessionId) else { return nil }
        return URL(string: "\(scheme)://session/\(podSessionId)")
    }

    /// Whether an app's Info.plist claims the Pod link scheme. A Pod.app built before the scheme
    /// existed does not, and must not be handed a link it would ignore.
    static func declaresScheme(_ info: [String: Any]) -> Bool {
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return types.contains { ($0["CFBundleURLSchemes"] as? [String] ?? []).contains(scheme) }
    }

    /// The pid named by one `~/.claude/sessions/<pid>.json` marker when it says that session is in
    /// the middle of a turn: working, or holding one open for an answer. The caller still has to check that the pid is alive.
    static func busyPid(inSessionMarker data: Data, claudeSessionId: String) -> Int32? {
        guard let marker = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (marker["sessionId"] as? String) == claudeSessionId,
              let status = marker["status"] as? String, status == "busy" || status == "waiting",
              let pid = (marker["pid"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
        return pid
    }
}
