import Foundation

/// Chats that Pod owns: who may write to them, what the phone sees, and how its answers read in Pod's
/// protocol. The request bodies are checked against the daemon's own schemas in
/// `agent-pod/apps/server/test/hud-forwarding.test.ts`.
enum PodSessionTests {
    static func run() {
        ownership()
        markers()
        mirrorEvents()
        display()
        requests()
        answers()
        sending()
        bodies()
    }

    /// The daemon refuses a body with one unknown field, so both suites check these very bodies.
    private static func bodies() {
        TestRunner.group("Pod chats: request bodies")
        let fixtures = (try? JSONSerialization.jsonObject(with: Data(Fixtures.text("pod_request_bodies.json").utf8))) as? [[String: Any]] ?? []
        let photo = PodTransport.attachment(path: "/x/a.png", data: Data([1]))
        let built: [String: [String: Any]] = [
            "reply": PodTransport.messageBody(text: "hi", force: false, attachments: []),
            "forced reply with a photo": PodTransport.messageBody(text: "look", force: true, attachments: [photo]),
            "allow once": PodRequestResponse.permission(allow: true, suggestionId: nil, message: nil).body,
            "always allow": PodRequestResponse.permission(allow: true, suggestionId: "sug_1", message: nil).body,
            "deny with a reason": PodRequestResponse.permission(allow: false, suggestionId: nil, message: "use yarn").body,
            "answers": PodRequestResponse.question(["Which database?": "SQLite", "Which regions?": "EU, US"]).body,
            "skipped question": PodRequestResponse.questionSkipped.body,
            "approved plan": PodRequestResponse.plan(permissionMode: "auto", feedback: nil).body,
            "plan with changes": PodRequestResponse.plan(permissionMode: nil, feedback: "Smaller").body
        ]
        TestRunner.equal("every body has a fixture", Set(fixtures.compactMap { $0["name"] as? String }), Set(built.keys))
        for fixture in fixtures {
            let name = fixture["name"] as? String ?? "?"
            let same = NSDictionary(dictionary: built[name] ?? [:]).isEqual(to: fixture["body"] as? [String: Any] ?? ["missing": true])
            TestRunner.check(name, same, "\(built[name] ?? [:])")
        }
    }

    private static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func session(_ id: String, _ claudeId: String, _ phase: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "claudeSessionId": claudeId, "phase": phase, "workspaceId": "w1", "updatedAt": 1_000_000, "archived": false]
            .merging(extra) { _, new in new }
    }

    private static func event(_ type: String, _ fields: [String: Any]) -> Data {
        json(["seq": 1, "event": fields.merging(["type": type]) { a, _ in a }] as [String: Any])
    }

    private static func ownership() {
        TestRunner.group("Pod chats: who writes")
        let cases: [(String, PodReach, Bool, Bool, PodRoute)] = [
            ("Pod is working on it", .reachable(.running), false, true, .pod),
            ("Pod waits for an answer", .reachable(.waiting), false, true, .pod),
            ("Pod is working, a HUD process is attached too", .reachable(.running), true, true, .pod),
            ("the HUD has the process, Pod is idle", .reachable(.idle), true, true, .hud),
            ("idle in Pod", .reachable(.idle), false, true, .pod),
            ("finished in Pod", .reachable(.completed), false, false, .pod),
            ("failed in Pod", .reachable(.error), false, false, .pod),
            ("Pod does not have it", .reachable(nil), false, true, .hud),
            ("Pod is down, the HUD has it", .unreachable, true, true, .hud),
            ("Pod is down, somebody has it open", .unreachable, false, true, .refuse),
            ("Pod is down, nobody has it open", .unreachable, false, false, .hud),
            ("switched off or never installed", .notUsed, false, true, .hud)
        ]
        for (name, reach, hud, other, expected) in cases {
            TestRunner.equal(name, PodOwnership.route(reach: reach, hudIsLive: hud, otherProcessIsLive: other), expected)
        }
    }

    private static func markers() {
        TestRunner.group("Pod chats: open processes")
        func owner(_ marker: [String: Any]) -> (pid: Int32, lastSeen: Date)? {
            PodOwnership.owner(inSessionMarker: json(marker), claudeSessionId: "c-1")
        }
        let idle = owner(["pid": 42, "sessionId": "c-1", "status": "idle", "startedAt": 1000, "updatedAt": 5000])
        TestRunner.equal("an idle process owns its session too", idle?.pid, 42)
        TestRunner.equal("last sign of life", idle?.lastSeen.timeIntervalSince1970, 5)
        TestRunner.check("another session", owner(["pid": 42, "sessionId": "c-2", "updatedAt": 5000]) == nil)
        TestRunner.check("no time to compare with", owner(["pid": 42, "sessionId": "c-1"]) == nil)
    }

    private static func mirrorEvents() {
        TestRunner.group("Pod chats: following events")
        var mirror = PodMirror()
        let hello = event("hello", ["snapshot": [
            "sessions": [
                session("s1", "c-1", "idle"),
                session("s2", "c-2", "running", ["archived": true]),
                session("s3", "c-2", "idle"),
                session("s4", "c-4", "idle", ["archived": true]),
                session("s5", "c-4", "idle"),
                session("s6", "", "idle"),
                session("s7", "c-7", "running", ["engine": "antigravity"]),
                session("s8", "c-8", "something-new")
            ],
            "requests": [] as [Any],
            "workspaces": [["id": "w1", "path": "/work"]]
        ] as [String: Any]])
        let first = mirror.apply(frame: hello)
        TestRunner.check("hello is a snapshot", first?.isHello == true && first?.change == .status)
        TestRunner.equal("known chat", mirror.session(claudeSessionId: "c-1")?.id, "s1")
        TestRunner.equal("of two copies the live one counts", mirror.session(claudeSessionId: "c-2")?.id, "s2")
        TestRunner.equal("then the one that is not archived", mirror.session(claudeSessionId: "c-4")?.id, "s5")
        TestRunner.check("unnamed, foreign and unreadable sessions are skipped", Set(mirror.claudeSessionIds) == ["c-1", "c-2", "c-4"])
        TestRunner.equal("folder", mirror.session(claudeSessionId: "c-1").map(mirror.workspacePath), "/work")

        func upsert(_ raw: [String: Any]) -> PodMirror.Change? { mirror.apply(frame: event("session.upsert", ["session": raw]))?.change }
        TestRunner.equal("the same record again", upsert(session("s1", "c-1", "idle")), PodMirror.Change.none)
        TestRunner.equal("a new phase", upsert(session("s1", "c-1", "running")), .status)
        TestRunner.equal("an activity line can wait", upsert(session("s1", "c-1", "running", ["activity": "Reading"])), .detail)
        TestRunner.equal(
            "a queued message", upsert(session("s1", "c-1", "running", ["activity": "Reading", "queue": [["id": "m1", "text": " next "]]])), .status
        )
        TestRunner.equal("queued text is matched loosely", mirror.session(claudeSessionId: "c-1")?.queued(matching: "next")?.id, "m1")
        TestRunner.check("other text is not", mirror.session(claudeSessionId: "c-1")?.queued(matching: "nex") == nil)
        TestRunner.equal("a chat Claude Code just named", upsert(session("s6", "c-6", "running")), .status)
        TestRunner.equal("is found by that name", mirror.session(claudeSessionId: "c-6")?.id, "s6")

        func open(_ id: String, at ms: Int) -> PodMirror.Change? {
            let request: [String: Any] = ["kind": "permission", "id": id, "sessionId": "s1", "createdAt": ms, "toolName": "Bash", "summary": id]
            return mirror.apply(frame: event("request.open", ["request": request]))?.change
        }
        TestRunner.equal("a request", open("r2", at: 2000), .status)
        _ = open("r1", at: 1000)
        let s1 = mirror.session(claudeSessionId: "c-1")
        TestRunner.equal("the oldest request comes first", s1.map { mirror.openRequests(of: $0).map(\.id) }, ["r1", "r2"])
        TestRunner.equal("closing one", mirror.apply(frame: event("request.close", ["sessionId": "s1", "id": "r1"]))?.change, .status)
        TestRunner.equal("leaves the other", s1.map { mirror.openRequests(of: $0).map(\.id) }, ["r2"])
        TestRunner.equal("closing it twice", mirror.apply(frame: event("request.close", ["sessionId": "s1", "id": "r1"]))?.change, PodMirror.Change.none)

        _ = mirror.apply(frame: event("session.remove", ["id": "s1"]))
        TestRunner.check("a deleted chat is gone", mirror.session(claudeSessionId: "c-1") == nil)
        TestRunner.equal("events of no interest", mirror.apply(frame: event("terminal.upsert", [:]))?.change, PodMirror.Change.none)
        TestRunner.check("not a frame", mirror.apply(frame: Data("<html>".utf8)) == nil)
        TestRunner.check("a hello without a snapshot is no connection", mirror.apply(frame: event("hello", [:])) == nil)
    }

    private static func display() {
        TestRunner.group("Pod chats: what the lists show")
        func shown(_ phase: String, _ extra: [String: Any] = [:]) -> PodDisplay? {
            var mirror = PodMirror()
            mirror.load(snapshot: ["sessions": [session("s1", "c-1", phase, extra)]])
            return mirror.session(claudeSessionId: "c-1").map(mirror.display)
        }
        TestRunner.equal("running", shown("running"), PodDisplay(isRunning: true))
        TestRunner.equal("waiting", shown("waiting"), PodDisplay(isWaiting: true))
        TestRunner.equal("read already", shown("idle", ["completedAt": 900_000])?.isQuiet, true)
        TestRunner.equal("unread result", shown("completed", ["completedAt": 900_000])?.finishedAt, Date(timeIntervalSince1970: 900))
        TestRunner.equal("unread but put away", shown("completed", ["archived": true])?.isQuiet, true)
        TestRunner.equal(
            "failed", shown("error", ["lastError": "Out of quota", "completedAt": 900_000, "lastStartedAt": 800_000]),
            PodDisplay(finishedAt: Date(timeIntervalSince1970: 900), errorText: "Out of quota")
        )
        TestRunner.equal("a failure without a reason still shows", shown("error")?.errorText, "The last turn failed")

        // A restarted daemon marks the cut-off turn as failed but leaves the end time of the turn before.
        var mirror = PodMirror()
        let times: [String: Any] = ["completedAt": 500_000, "lastStartedAt": 800_000]
        mirror.load(snapshot: ["sessions": [session("s1", "c-1", "running", times)]])
        let seen = Date(timeIntervalSince1970: 1200)
        mirror.load(snapshot: ["sessions": [session("s1", "c-1", "error", times)]], now: seen)
        TestRunner.equal("cut off by a restart", mirror.session(claudeSessionId: "c-1").map(mirror.display)?.finishedAt, seen)

        guard let idle = PodSession(session("s1", "c-1", "idle")), let busy = PodSession(session("s1", "c-1", "running")) else {
            return TestRunner.check("sessions parse", false)
        }
        func movedOn(_ s: PodSession, _ seconds: TimeInterval) -> Bool {
            PodMirror.transcriptMovedOn(session: s, transcriptModifiedAt: Date(timeIntervalSince1970: seconds))
        }
        TestRunner.check("last lines of Pod's own turn", !movedOn(idle, 1005))
        TestRunner.check("continued in Terminal", movedOn(idle, 1100))
        TestRunner.check("Pod's own running turn", !movedOn(busy, 1100))
    }

    private static let permission: [String: Any] = [
        "kind": "permission", "id": "req_1", "sessionId": "s1", "createdAt": 1000, "toolName": "Bash", "summary": "npm test",
        "reason": "Needs access to /tmp", "suggestions": [["id": "sug_1", "label": "Always allow npm test in this project"]]
    ]
    private static let plan: [String: Any] = ["kind": "plan", "id": "req_2", "sessionId": "s1", "createdAt": 1000, "plan": "1. Do it"]
    private static let question: [String: Any] = [
        "kind": "question", "id": "req_3", "sessionId": "s1", "createdAt": 1000,
        "questions": [
            ["question": "Which database?", "header": "DB", "multiSelect": false,
             "options": [["label": "Postgres · 17", "description": "Known"], ["label": "SQLite", "description": ""]]],
            ["question": "Which regions?", "header": "R", "multiSelect": true,
             "options": [["label": "EU", "description": ""], ["label": "US", "description": ""]]]
        ] as [[String: Any]]
    ]

    private static func requests() {
        TestRunner.group("Pod chats: pending questions")
        let ask = PodRequest(permission)
        TestRunner.equal("permission text", ask?.prompts.first?.text, "Allow Claude Code to run npm test? (Needs access to /tmp)")
        TestRunner.equal("permission options", ask?.prompts.first?.options, ["Allow once", "Always allow npm test in this project", "Deny"])
        TestRunner.equal("the id comes from Pod's request", ask?.bridgeQuestions.first?["questionId"] as? String, "pod:req_1")
        TestRunner.check("one tap can answer it", AGYDerive.isSingleChoicePrompt(ask?.bridgeQuestions ?? []))
        TestRunner.equal(
            "plan options are the ones the phone knows", PodRequest(plan)?.prompts.first?.options,
            ["Approve plan (Auto mode)", "Approve plan (Accept file edits)", "Request changes"]
        )
        TestRunner.equal("plan text", PodRequest(plan)?.prompts.first?.text, "Approve plan?\n\n1. Do it")
        let asked = PodRequest(question)
        TestRunner.equal("option with its description", asked?.prompts.first?.options, ["Postgres · 17 · Known", "SQLite"])
        TestRunner.check("every question carries the id", asked?.bridgeQuestions.allSatisfy { ($0["questionId"] as? String) == "pod:req_3" } == true)
        TestRunner.check("two questions need the chat", !AGYDerive.isSingleChoicePrompt(asked?.bridgeQuestions ?? []))
        TestRunner.check("an id that could change the address", PodRequest(permission.merging(["id": "../x"]) { _, new in new }) == nil)
        TestRunner.check("a kind from a newer Pod", PodRequest(permission.merging(["kind": "poll"]) { _, new in new }) == nil)
    }

    private static func answers() {
        TestRunner.group("Pod chats: answers")
        func reply(_ raw: [String: Any], _ answers: [PodAnswer], _ action: String = "submit") -> PodRequestResponse? {
            PodRequest(raw).flatMap { PodRequestResponse.make(for: $0, answers: answers, action: action) }
        }
        func pick(_ indices: Int...) -> PodAnswer { PodAnswer(optionIndices: indices) }
        func say(_ text: String) -> PodAnswer { PodAnswer(writeIn: text) }

        TestRunner.equal("allow once", reply(permission, [pick(0)]), .permission(allow: true, suggestionId: nil, message: nil))
        TestRunner.equal("always allow", reply(permission, [pick(1)]), .permission(allow: true, suggestionId: "sug_1", message: nil))
        TestRunner.equal("deny", reply(permission, [pick(2)]), .permission(allow: false, suggestionId: nil, message: nil))
        TestRunner.equal("typed text denies with a reason", reply(permission, [say(" use yarn ")]), .permission(allow: false, suggestionId: nil, message: "use yarn"))
        TestRunner.equal("skip denies", reply(permission, [], "skip"), .permission(allow: false, suggestionId: nil, message: nil))
        TestRunner.equal("an empty answer is no approval", reply(permission, []), nil)
        TestRunner.equal("neither is an unknown option", reply(permission, [pick(3)]), nil)
        TestRunner.equal("nor a negative one", reply(permission, [pick(-1)]), nil)

        TestRunner.equal("plan, auto mode", reply(plan, [pick(0)]), .plan(permissionMode: "auto", feedback: nil))
        TestRunner.equal("plan, accept edits", reply(plan, [pick(1)]), .plan(permissionMode: "acceptEdits", feedback: nil))
        TestRunner.equal("plan, changes", reply(plan, [PodAnswer(optionIndices: [2], writeIn: "Smaller")]), .plan(permissionMode: nil, feedback: "Smaller"))
        TestRunner.equal("plan, typed text", reply(plan, [say("Smaller")]), .plan(permissionMode: nil, feedback: "Smaller"))
        TestRunner.equal("plan, nothing picked", reply(plan, [PodAnswer()]), nil)

        TestRunner.equal(
            "labels, not the shown text", reply(question, [pick(0), pick(0, 1)]),
            .question(["Which database?": "Postgres · 17", "Which regions?": "EU, US"])
        )
        TestRunner.equal("one answer covers one question", reply(question, [say("MySQL")]), .question(["Which database?": "MySQL"]))
        TestRunner.equal("question skipped", reply(question, [PodAnswer(skip: true)]), .questionSkipped)
        TestRunner.equal("nothing answered", reply(question, [PodAnswer(), PodAnswer()]), nil)
        TestRunner.equal("an option that is not there", reply(question, [pick(5)]), nil)

        TestRunner.check("a gone question is not a message", !PodForwardOutcome.refused(.notPending).asAnswer.allowsMessageInstead)
        TestRunner.check("nor is an unconfirmed answer", !PodForwardOutcome.unconfirmed.asAnswer.allowsMessageInstead)
        TestRunner.check("nor is one Pod turned down", !PodForwardOutcome.failed("Wrong kind").asAnswer.allowsMessageInstead)
        TestRunner.check("without a question the text is a message", PodForwardOutcome.nothingWaiting.asAnswer.allowsMessageInstead)
    }

    private static func sending() {
        TestRunner.group("Pod chats: sending")
        for code in [URLError.Code.cannotConnectToHost, .cannotFindHost] {
            TestRunner.check("no connection \(code.rawValue)", PodTransport.provesNothingWasSent(code))
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .badServerResponse, .cancelled] {
            TestRunner.check("may have arrived \(code.rawValue)", !PodTransport.provesNothingWasSent(code))
        }
        TestRunner.equal("Pod's reason", PodTransport.errorMessage(from: Data(#"{"error":{"code":"queue_full","message":"Too many"}}"#.utf8)), "Too many")
        TestRunner.equal("retry pauses", [0, 1, 3, 5, 99].map(PodTransport.retryDelay), [1, 2, 8, 30, 30])

        TestRunner.equal("a plain reply queues", PodTransport.messageBody(text: "hi", force: false, attachments: []) as? [String: String], ["text": "hi"])
        TestRunner.equal(
            "a forced one does not", PodTransport.messageBody(text: "hi", force: true, attachments: []) as? [String: String],
            ["text": "hi", "delivery": "now"]
        )
        let mb = 1024 * 1024
        let split = PodTransport.splitAttachments([("/a.png", 20 * mb), ("/b.mov", 11 * mb), ("/c.txt", 1), ("/gone", 0)])
        TestRunner.equal("files that fit travel along", split.inline, ["/a.png", "/c.txt"])
        TestRunner.equal("the rest is named", split.byPath, ["/b.mov", "/gone"])
        TestRunner.equal("in the text", PodTransport.text("Look", namingFiles: ["/b.mov"]), "Look\n\nAttached file: /b.mov")
        let photo = PodTransport.attachment(path: "/x/IMG.JPG", data: Data([1]))
        TestRunner.equal("photo kind", photo["kind"] as? String, "image")
        TestRunner.equal("photo type", photo["mediaType"] as? String, "image/jpeg")
        TestRunner.equal("other files", PodTransport.attachment(path: "/x/a.heic", data: Data([1]))["kind"] as? String, "file")
    }
}
