import Foundation

/// What a pairing link may change (`Shared/Logic/PairingLink.swift`).
/// Guards the defect where `antigravity-remote://pair?url=https://evil.example` on any web page was
/// applied without a question, and the next request carried the stored token to that host.
enum PairingTests {
    private static let paired = PairingState(
        remoteURL: "https://mac.example.com",
        hostAddress: "192.168.1.20:17389",
        tailscaleAddress: "http://100.80.1.2:17389",
        cloudFallbackURL: "https://cloud.example.com",
        rendezvousGistId: "abc123",
        authToken: "mac-key",
        cloudAuthToken: "cloud-key"
    )

    private static func decide(_ raw: String, _ origin: PairingOrigin, _ state: PairingState = paired) -> PairingDecision {
        guard let link = PairingLink(raw) else { return .reject("unreadable") }
        return PairingPolicy.decide(link, origin: origin, current: state)
    }

    private static func plan(_ decision: PairingDecision) -> PairingPlan? {
        switch decision {
        case .apply(let plan), .confirm(let plan): return plan
        case .reject: return nil
        }
    }

    private static func isConfirm(_ d: PairingDecision) -> Bool { if case .confirm = d { return true } else { return false } }
    private static func isApply(_ d: PairingDecision) -> Bool { if case .apply = d { return true } else { return false } }
    private static func isReject(_ d: PairingDecision) -> Bool { if case .reject = d { return true } else { return false } }

    private static func runHostileLinks() {
        TestRunner.group("Links from a web page")
        for parameter in ["url=https://evil.example", "lan=203.0.113.9:17389", "mesh=evil.ts.net", "cloud=https://evil.example",
                          "cloudUrl=evil.example", "role=cloud&url=https://evil.example",
                          "url=https://mac.example.com&gist=def456"] {
            for origin in [PairingOrigin.external, .scannedInApp, .typedInApp] {
                let decision = decide("antigravity-remote://pair?\(parameter)", origin)
                TestRunner.check("without a key: \(parameter) (\(origin))", isReject(decision), "\(decision)")
            }
        }
        TestRunner.check("web link without a key", isReject(decide("https://evil.trycloudflare.com/", .external)))
        TestRunner.check("scanned bare address without a key", isReject(decide("evil.ts.net:17389", .scannedInApp)))

        let withKey = decide("antigravity-remote://pair?url=https://evil.example&token=theirs", .external)
        TestRunner.check("a new host with its own key asks first", isConfirm(withKey), "\(withKey)")
        TestRunner.equal("the question names the host", plan(withKey)?.newHosts, ["evil.example"])
        TestRunner.check("the text shows it", plan(withKey)?.confirmationMessage.contains("evil.example") == true)

        let two = decide("antigravity-remote://pair?url=https://mac.example.com&lan=evil.example:17389&cloud=https://evil2.example&token=mac-key", .external)
        TestRunner.equal("every new host is named", plan(two)?.newHosts, ["evil.example:17389", "evil2.example"])

        let keyOnly = decide("antigravity-remote://pair?url=https://mac.example.com&token=theirs", .external)
        TestRunner.check("replacing only the key asks first", isConfirm(keyOnly), "\(keyOnly)")

        let moved = decide("antigravity-remote://pair?cloud=https://mac.example.com&token=mac-key", .external)
        TestRunner.check("a Mac address used as the cloud is new there", isConfirm(moved), "\(moved)")

        let spoofed = decide("antigravity-remote://pair?url=https://mac.example.com@evil.example&token=theirs", .external)
        TestRunner.check("user info in front of the host is refused", isReject(spoofed), "\(spoofed)")
        TestRunner.equal(
            "a lookalike letter shows as punycode",
            PairingLink("antigravity-remote://pair?url=https://%D0%B0pple.com&token=t")?.remote?.displayHost,
            "xn--pple-43d.com"
        )
        TestRunner.equal("a gist id cannot leave its API path", PairingLink("antigravity-remote://pair?url=https://a.example&token=t&gist=../user")?.gistId, nil)
        TestRunner.check("only the pair action pairs", PairingLink("antigravity-remote://anything?url=https://evil.example&token=t") == nil)
    }

    private static func runStoredKeyTests() {
        TestRunner.group("The stored key stays with its host")
        let cloud = plan(decide("antigravity-remote://pair?cloud=https://evil.example&token=theirs", .external))
        TestRunner.equal("a new cloud host does not get the stored cloud key", cloud?.state.cloudAuthToken, "")
        TestRunner.equal("it gets the key of the link", cloud?.state.authToken, "theirs")
        let role = plan(decide("antigravity-remote://pair?role=cloud&url=https://new-cloud.example&token=theirs", .external))
        TestRunner.equal("a cloud code sets the cloud key", role?.state.cloudAuthToken, "theirs")
        TestRunner.equal("and leaves the Mac key alone", role?.state.authToken, "mac-key")
        let shared = plan(decide("antigravity-remote://pair?role=cloud&url=https://new-cloud.example&token=mac-key", .external))
        TestRunner.equal("a cloud code with the Mac key drops the old cloud key", shared?.state.cloudAuthToken, "")
    }

    private static func runLegitimatePairing() {
        TestRunner.group("Pairing that has to keep working")
        let code = "antigravity-remote://pair?url=https://mac.example.com&lan=192.168.1.77:17389"
            + "&mesh=http://100.80.1.2:17389&token=mac-key&gist=abc123&cloud=https://cloud.example.com&name=Studio"
        let camera = decide(code, .external, PairingState())
        TestRunner.check("first pairing from the system camera asks once", isConfirm(camera), "\(camera)")
        TestRunner.equal("and stores the key", plan(camera)?.state.authToken, "mac-key")
        TestRunner.equal("and the address the way Settings shows it", plan(camera)?.state.hostAddress, "192.168.1.77:17389")
        TestRunner.equal("and the name", plan(camera)?.hostName, "Studio")
        TestRunner.check("first pairing from the scanner needs no question", isApply(decide(code, .scannedInApp, PairingState())))

        let moved = decide(code, .scannedInApp)
        TestRunner.check("the same Mac on a new address, scanned in the app", isApply(moved), "\(moved)")
        TestRunner.equal("keeps the cloud key", plan(moved)?.state.cloudAuthToken, "cloud-key")
        TestRunner.equal("the same from the camera asks about the new address only", plan(decide(code, .external))?.newHosts, ["192.168.1.77:17389"])
        TestRunner.check("a new Mac with a new key, scanned in the app", isApply(decide("antigravity-remote://pair?lan=10.0.0.5:17389&token=other", .scannedInApp)))

        let same = decide("antigravity-remote://pair?url=https://MAC.example.com:443/&token=mac-key&name=Spoof", .external)
        TestRunner.check("opening the current code again changes nothing and asks nothing", isApply(same), "\(same)")
        TestRunner.equal("not even the name", plan(same)?.hostName, nil)

        TestRunner.check("a typed address behaves like the one in Settings", isApply(decide("192.168.1.99:17389", .typedInApp)))
        TestRunner.equal("mac.local:17389 is an address, not a URL scheme", PairingLink("mac.local:17389")?.lan?.baseURL, "http://mac.local:17389")
        TestRunner.equal("dashboard link", plan(decide("https://x.trycloudflare.com/?token=t", .scannedInApp))?.state.remoteURL, "https://x.trycloudflare.com")
    }

    private static func runForeignCodes() {
        TestRunner.group("Codes that are not ours")
        for raw in ["", "hello world", "https://accounts.google.com/login", "antigravity-remote://chat/123", "WIFI:S:home;;",
                    "antigravity-remote://pair?name=Mac", "antigravity-remote://pair?gist=def456", "javascript://192.168.1.2:17389",
                    "host:99999"] {
            TestRunner.check("refused: \(raw.isEmpty ? "<empty>" : raw)", PairingLink(raw) == nil)
        }
    }

    static func run() {
        runHostileLinks()
        runStoredKeyTests()
        runLegitimatePairing()
        runForeignCodes()
    }
}
