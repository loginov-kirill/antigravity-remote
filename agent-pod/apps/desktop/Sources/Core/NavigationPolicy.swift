import Foundation

enum NavigationDecision: Equatable {
    /// Load it inside the web view.
    case allow
    /// Hand it to the user's default browser (or mail app) and do not load it here.
    case openExternally(URL)
    /// Drop it.
    case cancel
}

/// The web view only ever shows the daemon's own origin. Everything else leaves the app.
struct NavigationPolicy: Sendable, Equatable {
    let origin: URL

    /// True for addresses served by the daemon this app is paired with: same scheme, host and port.
    func isInsideOrigin(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == origin.scheme?.lowercased(),
              let host = url.host?.lowercased(), host == origin.host?.lowercased(),
              url.user == nil, url.password == nil
        else { return false }
        return effectivePort(url) == effectivePort(origin)
    }

    /// Only these may be handed to another app. Custom schemes could start arbitrary programs.
    static func isSafeExternal(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https" || scheme == "mailto"
    }

    /// - Parameters:
    ///   - isMainFrame: false for a navigation inside an embedded frame, such as a preview.
    ///   - opensNewWindow: true for `target=_blank` links and `window.open`.
    func decide(url: URL?, isMainFrame: Bool, opensNewWindow: Bool) -> NavigationDecision {
        guard let url else { return .cancel }
        if opensNewWindow {
            // There are no pop-up windows. A new window always means the default browser.
            return NavigationPolicy.isSafeExternal(url) ? .openExternally(url) : .cancel
        }
        if isMainFrame {
            if isInsideOrigin(url) { return .allow }
            return NavigationPolicy.isSafeExternal(url) ? .openExternally(url) : .cancel
        }
        // Frames embedded by the web app (previews of local dev servers) may browse on their own,
        // but only with web schemes.
        switch url.scheme?.lowercased() {
        case "http", "https", "about", "blob", "data":
            return .allow
        default:
            return .cancel
        }
    }

    private func effectivePort(_ url: URL) -> Int {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }
}

/// Caps how many links may be handed to the browser in a short time, so a looping script
/// in a page cannot flood the user with tabs.
struct OpenRateLimiter: Sendable {
    let limit: Int
    let window: TimeInterval
    private var stamps: [TimeInterval] = []

    init(limit: Int = 6, window: TimeInterval = 10) {
        self.limit = limit
        self.window = window
    }

    mutating func allow(at now: TimeInterval) -> Bool {
        stamps.removeAll { now - $0 > window }
        guard stamps.count < limit else { return false }
        stamps.append(now)
        return true
    }
}
