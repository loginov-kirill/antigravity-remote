import Foundation

enum DaemonError: Error, Equatable {
    /// The daemon refused the token. It may have been rotated.
    case unauthorized
    case http(Int)
    /// No usable answer: connection refused, timeout, or a broken response.
    case unreachable
    case badResponse
}

/// Talks to the daemon's REST API over loopback. Stateless and safe to share.
struct DaemonClient: Sendable {
    enum PingResult: Sendable, Equatable {
        /// A Pod daemon answered.
        case pod(PingResponse)
        /// Something answered over HTTP, but it is not Pod.
        case foreign
        /// Nothing usable answered.
        case unreachable
    }

    let config: PodConfig
    private let session: URLSession

    init(config: PodConfig) {
        self.config = config
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        // Loopback must never be routed through a system proxy.
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration)
    }

    /// GET /api/ping, the only route that needs no token.
    func ping(timeout: TimeInterval = 1.5) async -> PingResult {
        var request = URLRequest(url: config.apiURL("ping"))
        request.timeoutInterval = timeout
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let ping = try? JSONDecoder().decode(PingResponse.self, from: data),
                  ping.ok, ping.name == "agent-pod"
            else { return .foreign }
            return .pod(ping)
        } catch {
            return .unreachable
        }
    }

    /// GET /api/state
    func state(token: Secret) async throws -> Snapshot {
        try await get("state", token: token, as: Snapshot.self)
    }

    /// GET /api/pairing
    func pairing(token: Secret) async throws -> PairingInfo {
        try await get("pairing", token: token, as: PairingInfo.self)
    }

    private func get<Body: Decodable>(_ path: String, token: Secret, as type: Body.Type) async throws -> Body {
        var request = URLRequest(url: config.apiURL(path))
        request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DaemonError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw DaemonError.badResponse }
        switch http.statusCode {
        case 200: break
        case 401: throw DaemonError.unauthorized
        default: throw DaemonError.http(http.statusCode)
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw DaemonError.badResponse
        }
    }
}
