import Foundation

/// An Approve tap may only answer the question the person saw.
/// Guards the stale notification that approved a later prompt because answers carried no identity.
enum QuestionIdentityTests {
    private static func question(_ text: String, _ options: [String], multi: Bool = false) -> [String: Any] {
        ["index": 0, "question": text, "isMultiSelect": multi, "options": options]
    }

    static func run() {
        TestRunner.group("question identity: stable ids")

        let deploy = [question("Deploy now?", ["Yes", "No"])]
        func id(_ chat: String = "c1", _ step: Int? = 7, _ ordinal: Int = 0, _ qs: [[String: Any]]? = nil) -> String? {
            AGYDerive.antigravityQuestionId(conversationId: chat, stepIndex: step, toolOrdinal: ordinal, questions: qs ?? deploy)
        }
        // A literal, because the id must survive a HUD restart and `Hasher` would not.
        TestRunner.equal("same prompt gives the same id in every process", id(), "agy:d1cd9def2592e3f3")
        TestRunner.check("same words at a later step are a new question", id() != id("c1", 9))
        TestRunner.check("second ask in one step is a new question", id() != id("c1", 7, 1))
        TestRunner.check("another chat is a new question", id() != id("c2"))
        TestRunner.check("a reused step index with other text is a new question", id() != id("c1", 7, 0, [question("Delete?", ["Yes", "No"])]))
        TestRunner.equal("no question, no id", id("c1", 7, 0, []), nil)
        TestRunner.equal("claude id", AGYDerive.claudeQuestionId(requestId: "r1", toolUseId: "t1"), "cc:r1:t1")

        let two = AGYDerive.attachQuestionId("x", to: deploy + deploy)
        TestRunner.check("every entry of a prompt carries the id", two.allSatisfy { ($0["questionId"] as? String) == "x" })
        TestRunner.check("no id leaves entries alone", AGYDerive.attachQuestionId(nil, to: deploy)[0]["questionId"] == nil)
        TestRunner.check("one single-select question", AGYDerive.isSingleChoicePrompt(deploy))
        TestRunner.check("two questions need the chat", !AGYDerive.isSingleChoicePrompt(deploy + deploy))
        TestRunner.check("multi-select needs the chat", !AGYDerive.isSingleChoicePrompt([question("Pick", ["A"], multi: true)]))

        TestRunner.group("question identity: which answers pass")

        TestRunner.equal("matching id", AGYDerive.refusalForAnswer(requestedId: "a", pendingId: "a"), nil)
        TestRunner.equal("another question is pending", AGYDerive.refusalForAnswer(requestedId: "a", pendingId: "b"), .changed)
        TestRunner.equal("nothing is pending", AGYDerive.refusalForAnswer(requestedId: "a", pendingId: nil), .notPending)
        TestRunner.equal("second tap", AGYDerive.refusalForAnswer(requestedId: "a", pendingId: "a", justAnswered: true), .notPending)
        TestRunner.equal("old build without an id", AGYDerive.refusalForAnswer(requestedId: nil, pendingId: "b"), nil)
        TestRunner.equal("blank id counts as an old build", AGYDerive.refusalForAnswer(requestedId: " ", pendingId: "b"), nil)
        TestRunner.equal("wire code", AGYDerive.QuestionAnswerResult.refused(.changed).code, "question_changed")

        TestRunner.group("question identity: dialog on screen")

        func shows(_ text: String, _ q: String, _ options: [String], navigated: Bool) -> Bool {
            AGYDerive.dialogShowsQuestion(dialogText: text, question: q, options: options, justNavigated: navigated)
        }
        TestRunner.check("question text matches", shows("Deploy now?\nYes\nNo", "Deploy now?", ["Yes", "No"], navigated: true))
        TestRunner.check("rendered markdown matches", shows("Run make mac first?", "Run `make mac` **first**?", [], navigated: true))
        TestRunner.check("link targets are ignored", shows("See the plan and approve", "See [the plan](file:///tmp/p.md) and approve", [], navigated: true))
        TestRunner.check("previous chat with the same options is refused", !shows("Delete the branch?\nYes\nNo", "Deploy now?", ["Yes", "No"], navigated: true))
        TestRunner.check("same chat may match by options", shows("1 of 1\nYes\nNo", "Deploy now?", ["Yes", "No"], navigated: false))
        TestRunner.check("nothing matches", !shows("Pick a region\nParis", "Deploy now?", ["Yes", "No"], navigated: false))
    }
}
