import Foundation

/// A pairing QR code, link or typed address, parsed once so that the decision about it and the
/// change it makes can never read two different values.
public struct PairingLink: Equatable, Sendable {
    public enum Form: Equatable, Sendable {
        /// `antigravity-remote://pair?...`, what Antigravity HUD puts in its QR code.
        case pairingCode
        /// `https://host/?token=...`, the web dashboard link.
        case webLink
        /// `192.168.1.20:17389` or `mac.local:17389`.
        case bareAddress
    }

    public let form: Form
    public var remote: BridgeEndpoint?
    public var lan: BridgeEndpoint?
    public var mesh: BridgeEndpoint?
    public var cloud: BridgeEndpoint?
    /// `role=cloud`: the token belongs to the cloud runtime, not to the Mac.
    public var isCloudRole = false
    public var token: String?
    public var gistId: String?
    public var name: String?

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }

        // `mac.local:17389` also parses as a URL whose scheme is `mac.local`, so look for `://` first.
        guard trimmed.contains("://") else {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[0].contains("/"),
                  let port = Int(parts[1]), (1...65535).contains(port),
                  let endpoint = BridgeEndpoint(trimmed) else { return nil }
            form = .bareAddress
            lan = endpoint
            return
        }

        guard let comps = URLComponents(string: trimmed), let scheme = comps.scheme?.lowercased() else { return nil }
        let query = Dictionary(
            (comps.queryItems ?? []).map { ($0.name, ($0.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) },
            uniquingKeysWith: { _, last in last }
        ).filter { !$0.value.isEmpty }
        let role = (query["role"] ?? query["mode"] ?? "").lowercased()

        switch scheme {
        case "antigravity-remote":
            guard comps.host?.lowercased() == "pair" else { return nil }
            form = .pairingCode
            isCloudRole = role.contains("cloud")
            var malformed = false
            func endpoint(_ value: String?, defaultHTTPS: Bool = false) -> BridgeEndpoint? {
                guard let value else { return nil }
                let parsed = BridgeEndpoint(value, defaultHTTPS: defaultHTTPS)
                if parsed == nil { malformed = true }
                return parsed
            }
            if isCloudRole {
                cloud = endpoint(query["url"], defaultHTTPS: true)
            } else {
                remote = endpoint(query["url"])
                lan = endpoint(query["lan"])
                mesh = endpoint(query["mesh"])
            }
            if let explicitCloud = endpoint(query["cloud"] ?? query["cloudUrl"], defaultHTTPS: true) {
                cloud = explicitCloud
            }
            guard !malformed, !endpoints.isEmpty else { return nil }
            // The id goes into a GitHub API path, so anything but a plain id is dropped.
            gistId = query["gist"].flatMap { id in
                id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? id : nil
            }
            name = query["name"]
        case "http", "https":
            form = .webLink
            var bare = comps
            bare.query = nil
            bare.fragment = nil
            bare.path = ""
            guard let endpoint = BridgeEndpoint(bare.string ?? ""),
                  query["token"] != nil || role.contains("cloud") || Self.looksLikeBridge(comps) else { return nil }
            if scheme == "https" { remote = endpoint } else { lan = endpoint }
        default:
            return nil
        }
        token = query["token"]
    }

    var macEndpoints: [BridgeEndpoint] { [remote, lan, mesh].compactMap { $0 } }
    var endpoints: [BridgeEndpoint] { macEndpoints + [cloud].compactMap { $0 } }

    /// Keeps an unrelated QR code, such as a login page, from being taken for a pairing code.
    private static func looksLikeBridge(_ comps: URLComponents) -> Bool {
        let host = (comps.host ?? "").lowercased()
        return host.hasSuffix(".trycloudflare.com")
            || host.hasSuffix(".ts.net")
            || host.hasSuffix(".local")
            || host == "127.0.0.1"
            || host == "localhost"
            || host.hasPrefix("192.168.")
            || host.hasPrefix("10.")
            || comps.port == 17389
    }
}

/// The part of the stored credentials a pairing link may touch.
public struct PairingState: Equatable, Sendable {
    public var remoteURL: String
    public var hostAddress: String
    public var tailscaleAddress: String
    public var cloudFallbackURL: String
    public var rendezvousGistId: String
    public var authToken: String
    public var cloudAuthToken: String

    public init(
        remoteURL: String = "",
        hostAddress: String = "",
        tailscaleAddress: String = "",
        cloudFallbackURL: String = "",
        rendezvousGistId: String = "",
        authToken: String = "",
        cloudAuthToken: String = ""
    ) {
        self.remoteURL = remoteURL
        self.hostAddress = hostAddress
        self.tailscaleAddress = tailscaleAddress
        self.cloudFallbackURL = cloudFallbackURL
        self.rendezvousGistId = rendezvousGistId
        self.authToken = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloudAuthToken = cloudAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasStoredToken: Bool { !authToken.isEmpty || !cloudAuthToken.isEmpty }

    var knownMacOrigins: Set<String> {
        Set([remoteURL, hostAddress, tailscaleAddress].compactMap { BridgeEndpoint($0)?.origin })
    }

    var knownCloudOrigins: Set<String> {
        Set([BridgeEndpoint(cloudFallbackURL, defaultHTTPS: true)?.origin].compactMap { $0 })
    }
}

public enum PairingOrigin: Sendable {
    /// Any web page, message, notification or the system camera can send one of these.
    case external
    /// The scanner inside the app.
    case scannedInApp
    /// Typed or pasted into the pairing screen. A bare address there means the same as editing the
    /// address in Settings.
    case typedInApp
}

public struct PairingPlan: Equatable, Sendable {
    public let state: PairingState
    public let hostName: String?
    /// `true` for the tunnel, `false` for the local network, `nil` to keep the current transport.
    public let prefersInternet: Bool?
    /// Hosts this app has not talked to before, in the ASCII form.
    public let newHosts: [String]
    let replacesToken: Bool
    let changesGist: Bool
    let wasPaired: Bool
    let allHosts: [String]

    var changesTrust: Bool { !newHosts.isEmpty || replacesToken || changesGist }

    public var confirmationTitle: String {
        wasPaired ? "Change the paired Mac?" : "Connect to this Mac?"
    }

    public var confirmationMessage: String {
        let hosts = (newHosts.isEmpty ? allHosts : newHosts).joined(separator: "\n")
        var lines = [newHosts.isEmpty ? "A link wants to replace the pairing key for:" : "A link wants this app to connect to:"]
        lines.append(hosts)
        if changesGist, wasPaired {
            lines.append("It also changes where the app looks up the address of your Mac.")
        }
        lines.append("Your messages will go there. Continue only if you opened a pairing code from your own Mac.")
        return lines.joined(separator: "\n\n")
    }
}

public enum PairingDecision: Equatable, Sendable {
    case apply(PairingPlan)
    case confirm(PairingPlan)
    case reject(String)
}

public enum PairingPolicy {
    public static let missingKeyMessage =
        "This link has no pairing key, so nothing was changed. Scan the code from Connect iPhone in \(ProductName.notchApp)."

    /// Decides what a link may change.
    ///
    /// 1. A stored token is never paired with a host it was not stored for. A link that names a new
    ///    host or a new lookup gist has to bring its own token.
    /// 2. A link from outside the app that changes a host, the token or the gist needs a confirmation.
    public static func decide(_ link: PairingLink, origin: PairingOrigin, current: PairingState) -> PairingDecision {
        let newMac = link.macEndpoints.filter { !current.knownMacOrigins.contains($0.origin) }
        let newCloud = [link.cloud].compactMap { $0 }.filter { !current.knownCloudOrigins.contains($0.origin) }
        let changesGist = link.gistId.map { $0 != current.rendezvousGistId } ?? false
        let isTypedAddress = origin == .typedInApp && link.form == .bareAddress

        if link.token == nil, current.hasStoredToken, !isTypedAddress,
           !newMac.isEmpty || !newCloud.isEmpty || changesGist {
            return .reject(missingKeyMessage)
        }

        var next = current
        if let remote = link.remote { next.remoteURL = remote.baseURL }
        if let lan = link.lan {
            // Stored without the scheme, the way Settings shows it.
            next.hostAddress = link.form == .webLink || !lan.baseURL.hasPrefix("http://")
                ? lan.baseURL
                : String(lan.baseURL.dropFirst("http://".count))
        }
        if let mesh = link.mesh { next.tailscaleAddress = mesh.baseURL }
        if let cloud = link.cloud { next.cloudFallbackURL = cloud.baseURL }
        if let gistId = link.gistId { next.rendezvousGistId = gistId }

        if let token = link.token {
            if link.isCloudRole, !current.authToken.isEmpty {
                next.cloudAuthToken = token == current.authToken ? "" : token
            } else {
                next.authToken = token
                // The stored cloud token belongs to the previous cloud host.
                if link.isCloudRole || !newCloud.isEmpty { next.cloudAuthToken = "" }
            }
        }

        var newHosts: [String] = []
        for endpoint in newMac + newCloud where !newHosts.contains(endpoint.displayHost) {
            newHosts.append(endpoint.displayHost)
        }
        var allHosts: [String] = []
        for endpoint in link.endpoints where !allHosts.contains(endpoint.displayHost) {
            allHosts.append(endpoint.displayHost)
        }
        let prefersInternet: Bool? = link.remote != nil ? true : (link.lan != nil ? false : nil)

        func plan(hostName: String?) -> PairingPlan {
            PairingPlan(
                state: next,
                hostName: hostName,
                prefersInternet: prefersInternet,
                newHosts: newHosts,
                replacesToken: next.authToken != current.authToken || next.cloudAuthToken != current.cloudAuthToken,
                changesGist: changesGist,
                wasPaired: current.hasStoredToken,
                allHosts: allHosts
            )
        }
        let macName = link.isCloudRole ? nil : link.name
        let full = plan(hostName: macName)
        guard origin == .external else { return .apply(full) }
        return full.changesTrust ? .confirm(full) : .apply(plan(hostName: nil))
    }
}
