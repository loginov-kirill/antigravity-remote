import CryptoKit
import Foundation

/// The `X-Bridge-Sig` value for plain HTTP on the local network, where the token itself must not
/// travel. `antigravity-hud/src/BridgeRequestGuard.swift` computes the same value on the Mac, and
/// both suites check `antigravity-hud/tests/fixtures/request_signatures.json`.
public enum BridgeRequestSignature {
    public static func hex(method: String, path: String, timestamp: String, nonce: String, token: String) -> String {
        let rawPath = path.isEmpty ? "/" : path
        let canonicalPath = rawPath.removingPercentEncoding ?? rawPath
        let message = "agy-v1:\(method.uppercased()):\(canonicalPath):\(timestamp):\(nonce)"
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(token.utf8))
        )
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// `true` when the raw token may be sent: over TLS, to this device, or inside the Tailscale mesh.
    public static func mayCarryToken(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "https" { return true }
        let host = url.host?.lowercased() ?? ""
        if host == "127.0.0.1" || host == "localhost" || host == "::1" { return true }
        return BridgeEndpoint.isTailscaleMeshEndpoint(url.absoluteString)
    }

    public static func authorize(_ request: inout URLRequest, token rawToken: String, now: Date = Date()) {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let url = request.url else { return }
        guard !mayCarryToken(url) else {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return
        }
        let timestamp = String(Int64(now.timeIntervalSince1970))
        let nonce = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
        request.setValue(timestamp, forHTTPHeaderField: "X-Bridge-Ts")
        request.setValue(nonce, forHTTPHeaderField: "X-Bridge-Nonce")
        request.setValue(
            hex(method: request.httpMethod ?? "GET", path: url.path, timestamp: timestamp, nonce: nonce, token: token),
            forHTTPHeaderField: "X-Bridge-Sig"
        )
    }
}
