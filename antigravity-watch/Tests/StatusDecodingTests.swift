import Foundation

/// `/api/status` and send answers from older and newer servers (`AntigravityWatch/Models.swift`).
enum StatusDecodingTests {
    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(json.utf8))
    }

    static func run() {
        TestRunner.group("Status JSON")
        let chat = #"{"id":"cc:1","title":"T","projectName":"P","projectId":"p","stepCount":1,"activeSubagents":0,"currentAction":"","actionIcon":"bubble.left","phase":"waitingForUser","startedAt":"","lastModifiedAt":"2026-12-31T00:00:00Z","engine":"claude_code"}"#
        let full = decode(WatchStatusResponse.self, """
        {"ok":true,"hostName":"Mac","activeCount":1,"waitingCount":1,"completedCount":0,"timestamp":"2026-12-31T00:00:00Z","seq":7,
         "chats":[\(chat)],"recentChats":[],"projects":[],"someFutureField":{"a":1}}
        """)
        TestRunner.equal("sequence number", full?.seq, 7)
        TestRunner.equal("chat", full?.chats.first?.id, "cc:1")
        TestRunner.equal("a waiting chat is waiting", full?.chats.first?.isWaiting, true)
        let lite = decode(WatchStatusResponse.self, """
        {"ok":true,"seq":8,"hostName":"Cloud","timestamp":"","activeCount":0,"waitingCount":0,"completedCount":0,
         "runtimeMode":"hetzner-linux-bridge","chats":[{"id":"1"}],"recentChats":[]}
        """)
        TestRunner.equal("a chat with only an id gets defaults", lite?.chats.first?.phase, "idle")
        TestRunner.equal("a server without isCloudRuntime is still known as the cloud", lite?.reportsCloudRuntime, true)
        TestRunner.equal("the Mac is not", full?.reportsCloudRuntime, false)

        TestRunner.group("Send answers")
        TestRunner.equal("an error", decode(SendResponse.self, #"{"ok":false,"error":"nope"}"#)?.error, "nope")
        let action = SendAction()
        action.record(.unconfirmed, from: .cloud)
        let shown = decode(SendResponse.self, String(data: action.unconfirmedAnswer?.data ?? Data(), encoding: .utf8) ?? "")
        TestRunner.check("no answer reads like an error the screens already show", shown?.ok == false && shown?.error?.hasPrefix("The cloud may") == true)
    }
}
