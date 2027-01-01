import Foundation

/// Pure URL extraction, localhost rewriting, project matching, and prompt formatting for browser
/// screenshots triggered from the hardware shortcut button.
enum SiteShotContext {
    struct PortRoute: Equatable {
        let port: Int
        let projectName: String?
        let tunnelURL: String?

        init(port: Int, projectName: String? = nil, tunnelURL: String? = nil) {
            self.port = port
            self.projectName = projectName
            self.tunnelURL = tunnelURL
        }
    }

    private static let secretParamPattern = try? NSRegularExpression(
        pattern: #"^(token|secret|passw.*|auth.*|session.*|sig|signature|jwt|otp|credential.*|api[_-]?key|access[_-]?token|refresh[_-]?token|key|code|state|sid|pin)$"#,
        options: [.caseInsensitive]
    )

    private static let nonWebExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "pdf", "zip", "tar", "gz",
        "swift", "py", "ts", "tsx", "js", "jsx", "mjs", "json", "md", "txt", "css", "mp4", "mov", "m4a"
    ]

    private static let commonTLDs: Set<String> = [
        "com", "app", "dev", "io", "ai", "org", "net", "co", "me", "sh", "xyz", "tech", "studio",
        "design", "cloud", "page", "site", "online", "store", "shop", "pro", "gg", "so", "to",
        "tv", "fm", "cc", "us", "uk", "eu", "de", "fr", "nl", "es", "it", "ch", "se", "no", "fi",
        "pl", "cz", "ca", "au", "nz", "jp", "kr", "sg", "hk", "vn", "in", "ae", "qa", "edu", "gov",
        "local", "internal", "test", "localhost", "vercel", "netlify", "pages", "workers"
    ]

    // MARK: - URL Parsing & Sanitization

    /// Turns a raw URL or browser address-bar string into a clean `http(s)` URL with secrets scrubbed.
    static func sanitizeURL(_ raw: String) -> URL? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: "\"'<>()[]{}«»“”‘’🔒•·|")
        candidate = candidate.trimmingCharacters(in: trimChars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !candidate.contains(where: \.isWhitespace) else { return nil }

        let lower = candidate.lowercased()
        if lower.contains("://") {
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        } else {
            let hostPart = candidate.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? candidate
            guard looksLikeBrowserHost(hostPart) else { return nil }
            let scheme = prefersHTTP(hostWithOptionalPort: hostPart) ? "http://" : "https://"
            candidate = scheme + candidate
        }

        guard var comps = URLComponents(string: candidate),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }

        let hostWithPort: String
        if let port = comps.port {
            guard (1...65535).contains(port) else { return nil }
            hostWithPort = "\(host):\(port)"
        } else {
            hostWithPort = host
        }
        guard looksLikeBrowserHost(hostWithPort) else { return nil }

        comps.scheme = scheme
        comps.host = host
        comps.user = nil
        comps.password = nil

        if let items = comps.queryItems, !items.isEmpty {
            comps.queryItems = items.map { item in
                guard isSecretParamName(item.name) else { return item }
                return URLQueryItem(name: item.name, value: "hidden")
            }
        }

        if let fragment = comps.fragment, !fragment.isEmpty, fragment.contains("=") {
            let fragLower = fragment.lowercased()
            if ["token", "secret", "key", "auth", "code", "jwt", "session", "passw"].contains(where: { fragLower.contains($0) }) {
                comps.fragment = nil
            }
        }

        return comps.url
    }

    /// Finds the active website URL among OCR lines captured from Safari or Chrome's address bar.
    static func extractAddressBarURL(from candidates: [String]) -> URL? {
        var best: (url: URL, score: Int)?
        for line in candidates {
            let tokens = line
                .replacingOccurrences(of: " — ", with: " ")
                .replacingOccurrences(of: " – ", with: " ")
                .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "•·|⟨⟩")))
            for rawToken in tokens {
                let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ",;\"'()[]{}<>🔒↻✕×"))
                guard cleaned.count >= 4, let url = sanitizeURL(cleaned) else { continue }
                var score = 10
                if cleaned.lowercased().hasPrefix("https://") || cleaned.lowercased().hasPrefix("http://") {
                    score += 8
                }
                if !url.path.isEmpty && url.path != "/" {
                    score += 6
                }
                if url.port != nil {
                    score += 4
                }
                if let current = best {
                    if score > current.score { best = (url, score) }
                } else {
                    best = (url, score)
                }
            }
        }
        return best?.url
    }

    /// Rewrites `localhost` / `127.0.0.1` URLs to an active dev-preview tunnel or the paired Mac host
    /// so an offscreen WebView on the phone can load and capture a local dev server's full page.
    static func resolveFetchableURL(_ url: URL, macHostAddress: String, localPorts: [PortRoute]) -> URL {
        guard let host = url.host?.lowercased(),
              host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0" else {
            return url
        }
        let targetPort = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        if let matchedTunnel = localPorts.first(where: { $0.port == targetPort && ($0.tunnelURL?.isEmpty == false) })?.tunnelURL,
           var tunnelComps = URLComponents(string: matchedTunnel),
           let origComps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if !origComps.path.isEmpty && origComps.path != "/" {
                tunnelComps.path = origComps.path
            }
            tunnelComps.queryItems = origComps.queryItems
            tunnelComps.fragment = origComps.fragment
            if let resolved = tunnelComps.url { return resolved }
        }

        if let macHost = extractHostOnly(from: macHostAddress),
           macHost != "localhost",
           macHost != "127.0.0.1",
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.scheme = "http"
            comps.host = macHost
            comps.port = url.port
            if let resolved = comps.url { return resolved }
        }
        return url
    }

    // MARK: - Smart Project Matching

    /// Picks the best-matching project for a website URL using open dev-server ports first and domain
    /// similarity second (for example `app.storefront.dev` -> `storefront`).
    static func matchProject(
        for url: URL,
        projects: [LaunchableProject],
        localPorts: [PortRoute] = []
    ) -> LaunchableProject? {
        let nonGlobal = projects.filter { $0.id != LaunchableProject.globalId && $0.name.lowercased() != "global" }
        guard !nonGlobal.isEmpty else { return nil }

        let host = (url.host ?? "").lowercased()
        if let urlPort = url.port,
           let portMatch = localPorts.first(where: { $0.port == urlPort }),
           let pName = portMatch.projectName,
           let found = findProject(named: pName, in: nonGlobal) {
            return found
        }

        for route in localPorts {
            guard let tunnelStr = route.tunnelURL,
                  let tunnelHost = URL(string: tunnelStr)?.host?.lowercased(),
                  !tunnelHost.isEmpty,
                  tunnelHost == host,
                  let pName = route.projectName,
                  let found = findProject(named: pName, in: nonGlobal) else {
                continue
            }
            return found
        }

        guard !host.isEmpty else { return nil }
        let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let flatHostWithTLD = flatten(cleanHost)
        let labels = cleanHost.split(separator: ".").map(String.init)
        let domainLabels = (labels.count > 1 ? Array(labels.dropLast()) : labels)
            .map(flatten)
            .filter { $0.count >= 3 && $0 != "www" && $0 != "app" && $0 != "web" }
        let flatDomainStem = domainLabels.joined()

        var best: (project: LaunchableProject, score: Int)?
        for project in nonGlobal {
            let rawLower = project.name.lowercased()
            let flatProj = flatten(rawLower)
            guard flatProj.count >= 3 else { continue }

            var score = 0
            if rawLower == cleanHost || flatProj == flatHostWithTLD {
                score = 50
            } else if !flatDomainStem.isEmpty && flatProj == flatDomainStem {
                score = 45
            } else if domainLabels.contains(flatProj) {
                score = 40
            } else if !flatDomainStem.isEmpty && flatDomainStem.contains(flatProj) {
                score = 30
            } else if domainLabels.contains(where: { $0.count >= 4 && flatProj.contains($0) }) {
                score = 22
            }

            if score > 0 {
                if let current = best {
                    if score > current.score || (score == current.score && project.name.count < current.project.name.count) {
                        best = (project, score)
                    }
                } else {
                    best = (project, score)
                }
            }
        }
        return best?.project
    }

    /// Fast 1-tap project chips ordered for thumb selection: domain-matched project first, currently
    /// selected project next, active projects next, and remaining projects up to `limit`.
    static func quickProjectChips(
        matched: LaunchableProject?,
        selected: QuickDestination?,
        projects: [LaunchableProject],
        limit: Int = 6
    ) -> [LaunchableProject] {
        guard limit > 0 else { return [] }
        var ordered: [LaunchableProject] = []
        var seen = Set<String>()

        func appendIfNew(_ item: LaunchableProject?) {
            guard let item, ordered.count < limit, seen.insert(item.id).inserted else { return }
            ordered.append(item)
        }

        appendIfNew(matched)
        if let selectedId = selected?.projectId {
            appendIfNew(projects.first(where: { $0.id == selectedId }))
        }
        for p in projects where p.id != LaunchableProject.globalId && p.liveCount > 0 {
            appendIfNew(p)
        }
        for p in projects where p.id != LaunchableProject.globalId {
            appendIfNew(p)
        }
        for p in projects where p.id == LaunchableProject.globalId {
            appendIfNew(p)
        }
        return ordered
    }

    // MARK: - Agent Prompt Formatting

    /// Builds the initial message sent with the marked screenshot. User words stay on line 1 so the
    /// chat title always reflects what the person dictated.
    static func composePrompt(
        note: String,
        pageURL: URL?,
        isFullPage: Bool,
        hasRedMarkup: Bool,
        includesCloseupCrop: Bool = false
    ) -> String {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let headline: String
        if !trimmed.isEmpty {
            headline = trimmed
        } else if hasRedMarkup {
            headline = "Update the red-highlighted elements on this web page."
        } else {
            headline = "Inspect this web page screenshot."
        }

        var contextLines: [String] = []
        if let pageURL, let safe = sanitizeURL(pageURL.absoluteString) {
            if !headline.contains(safe.absoluteString) {
                contextLines.append("Page URL: \(safe.absoluteString)")
            }
        }
        if hasRedMarkup {
            if includesCloseupCrop {
                contextLines.append("Screenshot context: Red ink markings highlight the exact UI elements to change (attached: full-page overview + 1:1 closeup of the marked area).")
            } else if isFullPage {
                contextLines.append("Screenshot context: Full-page capture with red ink markings highlighting the exact UI elements to change.")
            } else {
                contextLines.append("Screenshot context: Red ink markings highlight the exact UI elements to change.")
            }
        } else if isFullPage {
            contextLines.append("Screenshot context: Full-page mobile capture.")
        }

        guard !contextLines.isEmpty else { return headline }
        return headline + "\n\n" + contextLines.joined(separator: "\n")
    }

    // MARK: - Internal Helpers

    private static func findProject(named rawName: String, in projects: [LaunchableProject]) -> LaunchableProject? {
        let target = flatten(rawName)
        guard !target.isEmpty else { return nil }
        return projects.first { flatten($0.name) == target }
    }

    private static func flatten(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func isSecretParamName(_ name: String) -> Bool {
        guard let regex = secretParamPattern else { return false }
        let range = NSRange(name.startIndex..., in: name)
        return regex.firstMatch(in: name, range: range) != nil
    }

    private static func prefersHTTP(hostWithOptionalPort: String) -> Bool {
        let host = hostWithOptionalPort.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        if host == "localhost" || host.hasSuffix(".local") || isIPv4(host) {
            return true
        }
        return hostWithOptionalPort.contains(":")
    }

    private static func looksLikeBrowserHost(_ hostWithOptionalPort: String) -> Bool {
        let parts = hostWithOptionalPort.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0]).lowercased()
        guard !host.isEmpty else { return false }
        if parts.count == 2 {
            guard let port = Int(parts[1]), (1...65535).contains(port) else { return false }
        }
        if host == "localhost" { return true }
        if isIPv4(host) { return parts.count == 2 || host.hasPrefix("192.168.") || host.hasPrefix("10.") || host.hasPrefix("100.") || host == "127.0.0.1" }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2 else { return false }
        guard labels.allSatisfy({ label in
            !label.isEmpty
                && !label.hasPrefix("-")
                && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" }
        }) else {
            return false
        }

        let tld = labels.last ?? ""
        guard tld.count >= 2, tld.count <= 18, tld.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }) else {
            return false
        }
        if nonWebExtensions.contains(tld) {
            return false
        }
        if labels.count == 2 && !commonTLDs.contains(tld) && tld.count > 4 {
            return false
        }
        return true
    }

    private static func isIPv4(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { part in
            guard let n = Int(part), (0...255).contains(n) else { return false }
            return String(n) == part
        }
    }

    private static func extractHostOnly(from rawAddress: String) -> String? {
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let h = URLComponents(string: trimmed)?.host, !h.isEmpty {
            return h
        }
        let host = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        let withoutPort = host.split(separator: ":").first.map(String.init) ?? host
        return withoutPort.isEmpty ? nil : withoutPort
    }
}
