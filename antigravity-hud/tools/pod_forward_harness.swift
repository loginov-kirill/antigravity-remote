// Runs the HUD's real Pod client (`PodLive.swift`, `PodClient`) against the daemon that
// `pod_forward_e2e.mjs` started. See there for how to run it.
import Foundation

private let env = ProcessInfo.processInfo.environment

private func setting(_ name: String) -> String {
    guard let value = env[name] else { fatalError("\(name) is not set, run this through pod_forward_e2e.mjs") }
    return value
}

private func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> Any = "") {
    TestRunner.check(name, condition, "\(detail())")
}

private func until(_ seconds: TimeInterval = 8, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }
    return condition()
}

/// What the stand-in for `claude` received.
private func received(_ event: String) -> [[String: Any]] {
    ((try? String(contentsOfFile: setting("E2E_LOG"), encoding: .utf8)) ?? "")
        .split(separator: "\n")
        .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        .filter { ($0["event"] as? String) == event }
}

private func texts() -> [String] { received("message").compactMap { $0["text"] as? String } }

@main
enum PodForwardHarness {
    static func main() async {
        let endpoint = PodEndpoint(origin: setting("E2E_ORIGIN"), tokenFile: URL(fileURLWithPath: setting("E2E_TOKEN_FILE")))
        precondition(!endpoint.origin.hasSuffix(":7717"), "never run this against the live daemon")
        let live = PodLive(endpoint: endpoint)
        let pod = PodForwarder(live: live, hudIsLive: { _ in false }, isOpenSomewhere: { PodLink.hasOpenProcess(claudeSessionId: $0) })
        let api = PodClient(timeout: 10, endpoint: endpoint)
        func post(_ path: String, _ body: [String: Any]) async -> [String: Any] {
            let data = try? await api.send(method: "POST", path: path, body: JSONSerialization.data(withJSONObject: body))
            return (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        }

        if !PodLive.isEnabled {
            TestRunner.group("switched off")
            let session = await post("/api/sessions", ["prompt": "hello"])
            check("the daemon itself works", session["id"] != nil, session)
            check("a reply stays with the HUD", await pod.send(claudeSessionId: "any", text: "x", force: false, attachmentPaths: []) == nil)
            TestRunner.summarize()
        }

        TestRunner.group("following Pod")
        live.start {}
        check("the socket connects", await until { live.current != nil })
        let podId = (await post("/api/sessions", ["prompt": "hello"]))["id"] as? String ?? ""
        func state() -> PodSession? {
            guard let mirror = live.current else { return nil }
            return mirror.claudeSessionIds.compactMap { mirror.session(claudeSessionId: $0) }.first { $0.id == podId }
        }
        func question() -> PodRequest? {
            state().flatMap { live.current?.openRequests(of: $0).first }
        }
        check("a new chat shows up finished", await until { state()?.phase == .completed }, state() as Any)
        guard let chat = state()?.claudeSessionId else { TestRunner.summarize() }
        func send(_ text: String, force: Bool = false, files: [String] = []) async -> PodForwardOutcome? {
            await pod.send(claudeSessionId: chat, text: text, force: force, attachmentPaths: files)
        }
        @Sendable func answer(_ index: Int, _ id: String?) async -> PodForwardOutcome? {
            await pod.answer(claudeSessionId: chat, answers: [PodAnswer(optionIndices: [index])], action: "submit", questionId: id)
        }

        TestRunner.group("answers")
        check("a reply goes to Pod", await send("permission please") == .done)
        check("the chat waits", await until { state()?.phase == .waiting && question() != nil })
        let asked = question()?.questionId
        check("an answer to another question is refused", await answer(0, "pod:req_old")?.code == "question_changed")
        check("nothing reached Claude Code", received("answer").isEmpty)
        async let one = answer(1, asked)
        async let two = answer(1, asked)
        let taps = await [one, two]
        check("of two taps one counts", taps.filter { $0 == .done }.count == 1 && taps.contains { $0?.code == "question_not_pending" }, taps)
        check("one answer arrives", await until { received("answer").count == 1 })
        let allowed = received("answer").first?["response"] as? [String: Any]
        check("it allows for good", allowed?["behavior"] as? String == "allow" && (allowed?["updatedPermissions"] as? [Any])?.count == 1, allowed as Any)
        check("the turn ends", await until { state()?.phase == .completed })
        check("a late tap is refused", await answer(1, asked)?.code == "question_not_pending")
        check("without a question there is nothing to answer", await answer(0, nil) == .nothingWaiting)

        _ = await send("question please")
        check("a question", await until { question()?.kind == .question })
        check("is answered", await answer(1, question()?.questionId) == .done)
        check("with its label", await until {
            let input = (received("answer").last?["response"] as? [String: Any])?["updatedInput"] as? [String: Any]
            return (input?["answers"] as? [String: String]) == ["Which database?": "SQLite"]
        })
        check("the turn ends", await until { state()?.phase == .completed })

        _ = await send("plan please")
        check("a plan", await until { question()?.kind == .plan })
        check("is sent back", await pod.answer(
            claudeSessionId: chat, answers: [PodAnswer(writeIn: "Smaller")], action: "submit", questionId: question()?.questionId
        ) == .done)
        check("with the reason", await until {
            let response = received("answer").last?["response"] as? [String: Any]
            return response?["behavior"] as? String == "deny" && (response?["message"] as? String)?.contains("Smaller") == true
        })
        check("the turn ends", await until { state()?.phase == .completed })

        TestRunner.group("a running turn")
        _ = await send("slow work")
        check("runs", await until { state()?.phase == .running && texts().contains("slow work") })
        _ = await send("first")
        _ = await send("second")
        check("replies queue up", await until { state()?.queue.map(\.text) == ["first", "second"] })
        check("one is taken back", await pod.cancelQueued(claudeSessionId: chat, text: "first") == .done)
        check("the other stays", await until { state()?.queue.map(\.text) == ["second"] })
        check("and goes out now", await pod.sendQueuedNow(claudeSessionId: chat, text: "second") == .done)
        check("ahead of the turn", await until { received("message").last?["text"] as? String == "second" && received("message").last?["priority"] as? String == "now" })
        check("the withdrawn one never arrives", !texts().contains("first"))
        check("the turn ends", await until { state()?.phase.isLive == false })

        _ = await send("slow again")
        check("runs again", await until { state()?.phase == .running && texts().contains("slow again") })
        check("stop", await pod.stop(claudeSessionId: chat) == .done)
        check("interrupts Claude Code", received("interrupt").count == 1)
        check("and the chat is quiet", await until { state()?.phase == .idle })
        check("stopping it again is harmless", await pod.stop(claudeSessionId: chat) == .done)

        let photo = NSTemporaryDirectory() + "e2e-\(UUID().uuidString).png"
        try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: photo))
        defer { try? FileManager.default.removeItem(atPath: photo) }
        check("a photo", await send("look", files: [photo]) == .done)
        check("arrives as an image", await until { received("message").last?["images"] as? Int == 1 })

        TestRunner.group("one writer")
        check("one claude process for the whole chat", received("start").count == 1, received("start"))
        let hudOwned = PodForwarder(live: live, hudIsLive: { _ in true }, isOpenSomewhere: { _ in true })
        _ = await until { state()?.phase.isLive == false }
        check("a chat the HUD runs stays there", await hudOwned.send(claudeSessionId: chat, text: "x", force: false, attachmentPaths: []) == nil)
        check("so does one Pod does not have", await pod.send(claudeSessionId: "unknown-chat", text: "x", force: false, attachmentPaths: []) == nil)
        let cold = PodForwarder(live: PodLive(endpoint: endpoint), hudIsLive: { _ in false }, isOpenSomewhere: { _ in true })
        check("a reply right after launch finds Pod without the socket", await cold.send(claudeSessionId: chat, text: "cold", force: false, attachmentPaths: []) == .done)

        TestRunner.group("no confirmation")
        for (name, origin) in [("silence", setting("E2E_SILENT")), ("a hang-up", setting("E2E_HANGUP"))] {
            var mute = PodForwarder(
                live: PodLive(endpoint: PodEndpoint(origin: origin, tokenFile: endpoint.tokenFile)),
                hudIsLive: { _ in false }, isOpenSomewhere: { _ in false }
            )
            mute.sendTimeout = 1.5
            let outcome = await mute.send(claudeSessionId: "silent-chat", text: "x", force: false, attachmentPaths: [])
            check("\(name) is reported, not repaired by the HUD", outcome == .unconfirmed, outcome as Any)
            let posts = try? await URLSession.shared.data(from: URL(string: origin + "/posts")!).0
            check("\(name): the message went out once", posts.map { String(decoding: $0, as: UTF8.self) } == "1", posts as Any)
        }

        TestRunner.group("Pod restarts")
        _ = await post("/api/pairing/rotate", [:])
        check("a rotated token is picked up", await until(12) { live.current != nil && state() != nil })
        check("and used for replies", await send("after rotation") == .done)
        check("the process has the chat open", PodLink.hasOpenProcess(claudeSessionId: chat))
        kill(Int32(setting("E2E_DAEMON_PID"))!, SIGTERM)
        check("a stopped daemon is noticed", await until(12) { live.current == nil })
        check("its processes end", await until(12) { !PodLink.hasOpenProcess(claudeSessionId: chat) })
        check("then the HUD may take over", await send("x") == nil)
        let blocked = PodForwarder(live: live, hudIsLive: { _ in false }, isOpenSomewhere: { _ in true })
        check("but not while a process is left", await blocked.send(claudeSessionId: chat, text: "x", force: false, attachmentPaths: []) == .busyElsewhere)
        TestRunner.summarize()
    }
}
