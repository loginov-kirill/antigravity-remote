import Foundation

/// The LAN signature against the vectors the HUD suite checks too, and the rule for when the token
/// itself may be sent (`Shared/Logic/BridgeRequestSignature.swift`).
enum RequestSignatureTests {
    static func run() {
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

        TestRunner.group("Token or signature")
        func headers(_ url: String) -> [String: String] {
            var request = URLRequest(url: URL(string: url)!)
            BridgeRequestSignature.authorize(&request, token: " secret ")
            return request.allHTTPHeaderFields ?? [:]
        }
        for url in ["https://mac.example.com/api/status", "http://127.0.0.1:17389/api/status", "http://100.80.1.2:17389/", "http://mac.tail.ts.net:17389/"] {
            TestRunner.equal("token to \(url)", headers(url)["Authorization"], "Bearer secret")
        }
        for url in ["http://192.168.1.20:17389/api/status", "http://mac.local:17389/", "http://100.128.0.1/", "http://ts.net.evil.example/"] {
            let sent = headers(url)
            TestRunner.check("signature to \(url)", sent["Authorization"] == nil && sent["X-Bridge-Sig"]?.count == 64)
        }
    }
}
