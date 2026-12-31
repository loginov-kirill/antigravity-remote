import Foundation

/// The rules for opening a Claude Code chat in Pod: what counts as a token, which Pod session a
/// Claude session maps to, and where a click goes when Pod cannot take it.
enum PodLinkTests {
    static func run() {
        tokenShape()
        stateMatching()
        targets()
        links()
        busyMarkers()
    }

    private static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func tokenShape() {
        TestRunner.group("Pod link: token")
        let good = String(repeating: "0a1b2c3d", count: 8)
        TestRunner.equal("64 lowercase hex", PodLinkCore.token(from: json(["token": good, "createdAt": 1])), good)
        TestRunner.equal("uppercase", PodLinkCore.token(from: json(["token": good.uppercased()])), nil)
        TestRunner.equal("too short", PodLinkCore.token(from: json(["token": String(good.dropLast())])), nil)
        TestRunner.equal("too long", PodLinkCore.token(from: json(["token": good + "0"])), nil)
        TestRunner.equal("not hex", PodLinkCore.token(from: json(["token": String(good.dropLast()) + "g"])), nil)
        TestRunner.equal("header injection", PodLinkCore.token(from: json(["token": String(good.dropLast(2)) + "\r\n"])), nil)
        TestRunner.equal("not a string", PodLinkCore.token(from: json(["token": 7])), nil)
        TestRunner.equal("no token field", PodLinkCore.token(from: json(["other": good])), nil)
        TestRunner.equal("not JSON", PodLinkCore.token(from: Data(good.utf8)), nil)
        TestRunner.equal("empty file", PodLinkCore.token(from: Data()), nil)
    }

    private static func stateMatching() {
        TestRunner.group("Pod link: finding the session")
        let state = json(["sessions": [
            ["id": "ses_null", "claudeSessionId": NSNull(), "archived": false],
            ["id": "ses_old", "claudeSessionId": "c-1", "archived": true],
            ["id": "ses_new", "claudeSessionId": "c-1", "archived": false],
            ["id": "ses_shelved", "claudeSessionId": "c-2", "archived": true],
            ["id": "bad/id", "claudeSessionId": "c-3", "archived": false],
            ["claudeSessionId": "c-4"]
        ]])
        func find(_ id: String) -> String? { PodLinkCore.podSessionId(inState: state, claudeSessionId: id) }
        TestRunner.equal("a chat that is not archived wins", find("c-1"), "ses_new")
        TestRunner.equal("an archived chat is better than none", find("c-2"), "ses_shelved")
        TestRunner.equal("unknown chat", find("c-9"), nil)
        TestRunner.equal("an empty id never matches a null one", find(""), nil)
        TestRunner.equal("a Pod id that cannot be linked", find("c-3"), nil)
        TestRunner.equal("a session without an id", find("c-4"), nil)
        TestRunner.equal("bad JSON", PodLinkCore.podSessionId(inState: Data("<html>".utf8), claudeSessionId: "c-1"), nil)
        TestRunner.equal("no sessions", PodLinkCore.podSessionId(inState: json(["ok": true]), claudeSessionId: "c-1"), nil)
    }

    private static func targets() {
        TestRunner.group("Pod link: where a click goes")
        let cases: [(String?, Bool, Bool, PodLinkCore.Target)] = [
            ("ses_1", true, false, .pod),
            ("ses_1", true, true, .pod),
            ("ses_1", false, false, .legacy),
            ("ses_1", false, true, .blocked),
            (nil, true, false, .legacy),
            (nil, true, true, .blocked),
            (nil, false, false, .legacy),
            (nil, false, true, .blocked)
        ]
        for (podId, hasHandler, isLive, expected) in cases {
            TestRunner.equal(
                "known \(podId != nil), handler \(hasHandler), live \(isLive)",
                PodLinkCore.target(podId: podId, hasHandler: hasHandler, isLive: isLive),
                expected
            )
        }
    }

    private static func links() {
        TestRunner.group("Pod link: address")
        TestRunner.equal("session link", PodLinkCore.deepLink("ses_a-1")?.absoluteString, "agentpod://session/ses_a-1")
        TestRunner.equal("bad characters", PodLinkCore.deepLink("a b"), nil)
        TestRunner.equal("empty", PodLinkCore.deepLink(""), nil)
        TestRunner.equal("too long", PodLinkCore.deepLink(String(repeating: "a", count: 101)), nil)
        TestRunner.check("a Pod.app with the scheme", PodLinkCore.declaresScheme(["CFBundleURLTypes": [["CFBundleURLSchemes": ["agentpod"]]]]))
        TestRunner.check("a Pod.app from before the scheme", !PodLinkCore.declaresScheme(["CFBundleName": "Pod"]))
    }

    private static func busyMarkers() {
        TestRunner.group("Pod link: busy session markers")
        func pid(_ marker: [String: Any]) -> Int32? {
            PodLinkCore.busyPid(inSessionMarker: json(marker), claudeSessionId: "c-1")
        }
        TestRunner.equal("busy", pid(["pid": 42, "sessionId": "c-1", "status": "busy"]), 42)
        TestRunner.equal("waiting for an answer", pid(["pid": 42, "sessionId": "c-1", "status": "waiting"]), 42)
        TestRunner.equal("idle", pid(["pid": 42, "sessionId": "c-1", "status": "idle"]), nil)
        TestRunner.equal("another session", pid(["pid": 42, "sessionId": "c-2", "status": "busy"]), nil)
        TestRunner.equal("no pid", pid(["sessionId": "c-1", "status": "busy"]), nil)
    }
}
