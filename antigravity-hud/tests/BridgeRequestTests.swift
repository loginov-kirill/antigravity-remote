import Foundation

/// The LAN request signature and the memory of repeated sends (`src/BridgeRequestGuard.swift`).
/// The signature vectors are shared with `antigravity-watch/Tests/RequestSignatureTests.swift`.
enum BridgeRequestTests {
    private typealias Ledger = IdempotencyLedger<String>

    private static func runSignatureTests() {
        TestRunner.group("LAN request signature")
        let data = Data(Fixtures.text("request_signatures.json").utf8)
        let vectors = (try? JSONSerialization.jsonObject(with: data)) as? [[String: String]] ?? []
        TestRunner.check("the shared vectors load", vectors.count >= 5)
        for v in vectors {
            let hex = BridgeRequestSignature.hex(
                method: v["method"] ?? "", path: v["path"] ?? "", timestamp: v["timestamp"] ?? "",
                nonce: v["nonce"] ?? "", token: v["token"] ?? ""
            )
            TestRunner.equal(v["name"] ?? "?", hex, v["signature"] ?? "")
        }
    }

    private static func describe(_ admission: Ledger.Admission) -> String {
        switch admission {
        case .run: return "run"
        case .joined: return "joined"
        case .replay(let response): return "replay \(response)"
        }
    }

    private static func runLedgerTests() {
        TestRunner.group("Repeated sends")
        let start = Date(timeIntervalSince1970: 1_798_632_400)
        var ledger = Ledger(lifetime: 600, capacity: 3)
        var received: [String] = []
        func admit(_ id: String, action: String? = nil, at seconds: TimeInterval = 0) -> String {
            describe(ledger.admit(id: id, action: action ?? id, now: start.addingTimeInterval(seconds)) { received.append($0) })
        }
        func finish(_ id: String, _ response: String, ok: Bool = true, at seconds: TimeInterval = 0) {
            ledger.finish(id: id, response: response, succeeded: ok, now: start.addingTimeInterval(seconds)).forEach { $0(response) }
        }

        TestRunner.equal("the first copy runs", admit("a"), "run")
        TestRunner.equal("a copy that arrives meanwhile waits", admit("a", at: 3), "joined")
        TestRunner.equal("nothing is answered before the first one ends", received, [])
        finish("a", "first", at: 5)
        TestRunner.equal("the waiting copy gets the first result", received, ["first"])
        TestRunner.equal("a later copy gets it too", admit("a", at: 599), "replay first")
        TestRunner.equal("after ten minutes the key is forgotten", admit("a", at: 606), "run")

        TestRunner.equal("a failed send", admit("b"), "run")
        finish("b", "failed", ok: false)
        TestRunner.equal("runs again on Retry", admit("b", at: 1), "run")

        _ = admit("m.0", action: "m")
        finish("m.0", "staged")
        _ = admit("m.1", action: "m")
        finish("m.1", "failed", ok: false)
        TestRunner.equal("a failed last file makes the first one upload again", admit("m.0", action: "m", at: 1), "run")

        ledger = Ledger(lifetime: 600, capacity: 3)
        _ = admit("running")
        for i in 0..<5 {
            _ = admit("k\(i)", at: Double(i))
            finish("k\(i)", "r\(i)", at: Double(i))
        }
        TestRunner.equal("the memory is bounded", ledger.count, 3)
        TestRunner.equal("the oldest result goes first", admit("k0", at: 6), "run")
        TestRunner.equal("a running send is never dropped", admit("running", at: 6), "joined")

        TestRunner.group("Which requests are remembered")
        func scoped(_ method: String, _ key: String?) -> Bool { Ledger.scope(method: method, path: "/api/chat/new", key: key) != nil }
        TestRunner.check("a send with a key", scoped("POST", "0D5E8A1C-uuid"))
        TestRunner.check("not an older app without a key", !scoped("POST", nil))
        TestRunner.check("not a GET", !scoped("GET", "0D5E8A1C-uuid"))
        TestRunner.check("not an oversized key", !scoped("POST", String(repeating: "x", count: 129)))
        TestRunner.check(
            "the same key on another route is another request",
            Ledger.scope(method: "POST", path: "/a", key: "12345678")?.id != Ledger.scope(method: "POST", path: "/b", key: "12345678")?.id
        )
        TestRunner.check("ok:false with status 200 is a failure", !Ledger.isSuccess(status: 200, body: Data(#"{"ok":false}"#.utf8)))
        TestRunner.check("a plain 200 is a success", Ledger.isSuccess(status: 200, body: Data(#"{"ok":true}"#.utf8)))
        TestRunner.check("a 500 is a failure", !Ledger.isSuccess(status: 500, body: Data(#"{"ok":true}"#.utf8)))
        TestRunner.check(
            "a send that may have arrived is not run again for a repeat",
            Ledger.isSettled(status: 500, body: Data(#"{"ok":false,"mayHaveArrived":true}"#.utf8))
        )
        TestRunner.check("a send that surely failed is", !Ledger.isSettled(status: 500, body: Data(#"{"ok":false}"#.utf8)))
    }

    static func run() {
        runSignatureTests()
        runLedgerTests()
    }
}
