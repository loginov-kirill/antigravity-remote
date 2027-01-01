import Foundation

/// Tests for `Shared/Logic/SiteShotContext.swift`: address-bar OCR URL extraction, secret scrubbing,
/// localhost rewriting, domain-to-project matching, and prompt formatting.
enum SiteShotContextTests {
    static func run() {
        urlSanitization()
        addressBarExtraction()
        localhostRewriting()
        projectMatching()
        promptFormatting()
    }

    private static func urlSanitization() {
        TestRunner.group("Site screenshot: URL sanitization")

        TestRunner.equal(
            "bare domain gets https",
            SiteShotContext.sanitizeURL("storefront.dev/pricing")?.absoluteString,
            "https://storefront.dev/pricing"
        )
        TestRunner.equal(
            "localhost gets http",
            SiteShotContext.sanitizeURL("localhost:5173/checkout")?.absoluteString,
            "http://localhost:5173/checkout"
        )
        TestRunner.equal(
            "secret query values are hidden",
            SiteShotContext.sanitizeURL("https://app.acme.io/reset?token=abc123&tab=billing&api_key=xyz")?.absoluteString,
            "https://app.acme.io/reset?token=hidden&tab=billing&api_key=hidden"
        )
        TestRunner.equal(
            "credentials and secret hash fragments are dropped",
            SiteShotContext.sanitizeURL("https://user:pass@app.acme.io/home#access_token=secret99")?.absoluteString,
            "https://app.acme.io/home"
        )
        TestRunner.check("file names are rejected", SiteShotContext.sanitizeURL("screenshot.png") == nil)
        TestRunner.check("code files are rejected", SiteShotContext.sanitizeURL("ShotEditor.swift") == nil)
        TestRunner.check("plain numbers are rejected", SiteShotContext.sanitizeURL("13.45") == nil)
        TestRunner.check("javascript scheme is rejected", SiteShotContext.sanitizeURL("javascript://acme.io") == nil)
    }

    private static func addressBarExtraction() {
        TestRunner.group("Site screenshot: OCR address bar extraction")

        let safariBottom = [
            "13:08",
            "5G 92%",
            "AA • storefront.dev/collections/winter ↻",
            "⟨  ⟩  ↑  📖  ⧉"
        ]
        TestRunner.equal(
            "extracts Safari bottom address bar URL",
            SiteShotContext.extractAddressBarURL(from: safariBottom)?.absoluteString,
            "https://storefront.dev/collections/winter"
        )

        let chromeTop = [
            "9:41  LTE",
            "🔒 dashboard.acme.io",
            "Welcome back"
        ]
        TestRunner.equal(
            "extracts Chrome top omnibox domain",
            SiteShotContext.extractAddressBarURL(from: chromeTop)?.absoluteString,
            "https://dashboard.acme.io"
        )

        let localDev = [
            "localhost:3000/settings",
            "Settings"
        ]
        TestRunner.equal(
            "extracts localhost dev server URL",
            SiteShotContext.extractAddressBarURL(from: localDev)?.absoluteString,
            "http://localhost:3000/settings"
        )

        TestRunner.check(
            "returns nil when no browser address bar is visible",
            SiteShotContext.extractAddressBarURL(from: ["9:41", "Welcome to our store", "Buy Now"]) == nil
        )
    }

    private static func localhostRewriting() {
        TestRunner.group("Site screenshot: localhost rewriting")

        let local = URL(string: "http://localhost:3000/pricing?plan=pro")!
        let ports = [
            SiteShotContext.PortRoute(port: 3000, projectName: "storefront", tunnelURL: "https://bright-river.trycloudflare.com")
        ]
        TestRunner.equal(
            "uses active HTTPS dev tunnel when available and keeps path + query",
            SiteShotContext.resolveFetchableURL(local, macHostAddress: "192.168.1.20:17389", localPorts: ports).absoluteString,
            "https://bright-river.trycloudflare.com/pricing?plan=pro"
        )
        TestRunner.equal(
            "falls back to paired host address when no dev tunnel is open",
            SiteShotContext.resolveFetchableURL(local, macHostAddress: "192.168.1.20:17389", localPorts: []).absoluteString,
            "http://192.168.1.20:3000/pricing?plan=pro"
        )

        let publicURL = URL(string: "https://storefront.dev/about")!
        TestRunner.equal(
            "leaves public URLs untouched",
            SiteShotContext.resolveFetchableURL(publicURL, macHostAddress: "192.168.1.20:17389", localPorts: ports),
            publicURL
        )
    }

    private static func projectMatching() {
        TestRunner.group("Site screenshot: project matching & chips")

        let projects = [
            LaunchableProject(id: LaunchableProject.globalId, name: "Global", liveCount: 0),
            LaunchableProject(id: "p-store", name: "storefront.dev", liveCount: 0),
            LaunchableProject(id: "p-billing", name: "billing-portal", liveCount: 2),
            LaunchableProject(id: "p-docs", name: "docs-engine", liveCount: 0)
        ]

        TestRunner.equal(
            "matches exact domain project",
            SiteShotContext.matchProject(for: URL(string: "https://www.storefront.dev/cart")!, projects: projects)?.id,
            "p-store"
        )
        TestRunner.equal(
            "matches hyphenated project from domain stem",
            SiteShotContext.matchProject(for: URL(string: "https://app.billingportal.io/invoices")!, projects: projects)?.id,
            "p-billing"
        )

        let ports = [
            SiteShotContext.PortRoute(port: 5173, projectName: "docs-engine", tunnelURL: "https://calm-lake.trycloudflare.com")
        ]
        TestRunner.equal(
            "matches open port to its project",
            SiteShotContext.matchProject(for: URL(string: "http://localhost:5173/guide")!, projects: projects, localPorts: ports)?.id,
            "p-docs"
        )
        TestRunner.equal(
            "matches dev tunnel hostname to its project",
            SiteShotContext.matchProject(for: URL(string: "https://calm-lake.trycloudflare.com/api")!, projects: projects, localPorts: ports)?.id,
            "p-docs"
        )

        let chips = SiteShotContext.quickProjectChips(
            matched: projects[3],
            selected: QuickDestination(project: projects[1]),
            projects: projects,
            limit: 4
        )
        TestRunner.equal(
            "orders matched first, then selected, then active",
            chips.map(\.id),
            ["p-docs", "p-store", "p-billing", LaunchableProject.globalId]
        )
    }

    private static func promptFormatting() {
        TestRunner.group("Site screenshot: prompt formatting")

        let prompt = SiteShotContext.composePrompt(
            note: "Make this CTA button green and increase padding",
            pageURL: URL(string: "https://storefront.dev/pricing?token=secret123"),
            isFullPage: true,
            hasRedMarkup: true,
            includesCloseupCrop: true
        )
        TestRunner.check("starts with spoken note on line 1", prompt.hasPrefix("Make this CTA button green and increase padding\n\n"))
        TestRunner.check("includes sanitized URL without secret", prompt.contains("Page URL: https://storefront.dev/pricing?token=hidden"))
        TestRunner.check("mentions full-page overview and closeup crop", prompt.contains("1:1 closeup"))
    }
}
