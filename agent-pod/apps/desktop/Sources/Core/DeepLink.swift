import Foundation

/// Links other apps on this Mac use to show a session: `agentpod://session/<id>`.
/// Any app or web page can send one, so it can only name a session to look at, nothing else.
enum DeepLink {
    static let scheme = "agentpod"

    static func sessionId(from url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme, parts.host?.lowercased() == "session",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.hasPrefix("/")
        else { return nil }
        let id = String(parts.percentEncodedPath.dropFirst())
        return isWellFormed(id) ? id : nil
    }

    /// `^[A-Za-z0-9_-]{1,100}$`
    private static func isWellFormed(_ id: String) -> Bool {
        (1...100).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x5F || byte == 0x2D
        }
    }
}
