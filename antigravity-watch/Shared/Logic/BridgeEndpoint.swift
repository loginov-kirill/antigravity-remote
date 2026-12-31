import Foundation

/// Address handling shared by the apps, the widgets and the share extension.
///
/// Everything under `Shared/Logic` imports Foundation and CryptoKit only, so `make test-apps` can
/// compile it on macOS without an Xcode project.
public struct BridgeEndpoint: Equatable, Sendable {
    /// `scheme://host[:port][/path]`, rebuilt from the parsed parts so the address that was checked is
    /// the address that gets used.
    public let baseURL: String
    /// Scheme, host and port. Two endpoints with the same origin are the same server.
    public let origin: String
    /// What a person is asked to confirm. Always the ASCII form, so a lookalike letter shows as `xn--`.
    public let displayHost: String

    public init?(_ raw: String, defaultHTTPS: Bool = false) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["http://", "https://"] where trimmed.lowercased().hasPrefix(scheme) {
            trimmed = scheme + trimmed.dropFirst(scheme.count)
        }
        let normalized = Self.normalizedBaseURL(from: trimmed, defaultHTTPS: defaultHTTPS)
        guard !normalized.isEmpty,
              normalized.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !normalized.contains("\\"),
              let comps = URLComponents(string: normalized),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              comps.user == nil, comps.password == nil, comps.query == nil, comps.fragment == nil,
              let host = comps.encodedHost?.lowercased(), !host.isEmpty else {
            return nil
        }
        let port = comps.port ?? (scheme == "https" ? 443 : 80)
        let shownHost = comps.port.map { "\(host):\($0)" } ?? host
        var path = comps.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }

        self.baseURL = "\(scheme)://\(shownHost)\(path)"
        self.origin = "\(scheme)://\(host):\(port)"
        self.displayHost = shownHost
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
}
