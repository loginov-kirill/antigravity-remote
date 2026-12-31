import Foundation

/// Which chats the extra large widget shows (`Shared/Logic/DashboardChatOrder.swift`).
enum DashboardChatOrderTests {
    private struct Chat: Identifiable {
        let id: String
        let phase: String
    }

    private static func pick(_ active: [Chat], _ recent: [Chat] = [], limit: Int = 8) -> [String] {
        DashboardChatOrder.pick(
            active: active, recent: recent, limit: limit,
            isWaiting: { $0.phase == "waiting" }, isWorking: { $0.phase == "running" }
        ).map(\.id)
    }

    static func run() {
        let active = [
            Chat(id: "done", phase: "completed"), Chat(id: "run", phase: "running"),
            Chat(id: "ask1", phase: "waiting"), Chat(id: "ask2", phase: "waiting")
        ]
        TestRunner.group("Chats in the extra large widget")
        TestRunner.equal("waiting chats come first", pick(active), ["ask1", "ask2", "run", "done"])
        TestRunner.equal("a waiting chat is never the one cut off", pick(active, limit: 2), ["ask1", "ask2"])
        TestRunner.equal("recent chats fill the rest", pick(active, [Chat(id: "old", phase: "idle")]), ["ask1", "ask2", "run", "done", "old"])
        TestRunner.equal("a chat in both lists shows once", pick([active[1]], [active[1]]), ["run"])
        TestRunner.equal("a recent chat never jumps the queue", pick([active[0]], [active[2]]), ["done", "ask1"])
        TestRunner.equal("nothing to show", pick([]), [])
    }
}
