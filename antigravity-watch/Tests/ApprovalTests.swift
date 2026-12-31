import Foundation

/// Approve answers only the question the person saw, and a failure is never dressed up as success.
/// Guards the notification button that submitted option 0 to whatever was pending and, on any
/// error including a timeout, sent "Yes, continue" into the chat.
enum ApprovalTests {
    private static func approve(_ options: [String], id: String? = "q1", single: Bool = true) -> QuestionApproval.Decision {
        QuestionApproval.approve(questionId: id, options: options, isSingleChoice: single)
    }

    private static let yes = QuestionApproval.Decision.submit(questionId: "q1", optionIndex: 0)

    static func run() {
        TestRunner.group("approve: when one tap may answer")

        TestRunner.equal("tool permission", approve(["Allow once", "Always allow Bash (make:*) in this project", "Deny"]), yes)
        TestRunner.equal("file access", approve(["Allow once", "Allow directory access for this session", "Deny"]), yes)
        TestRunner.equal("every kind of suggestion at once", approve([
            "Allow once", "Switch to acceptEdits mode for this session", "Allow directory access in this project",
            "Always allow across all projects", "Deny"
        ]), yes)
        TestRunner.equal("permission from the cloud bridge", approve(["Allow once", "Always allow (addRules)", "Always allow (addDirectories)", "Deny"]), yes)
        TestRunner.equal("ask_permission from the cloud bridge", approve(["Approve", "Deny"]), yes)
        TestRunner.equal("permission without a way to refuse", approve(["Allow once", "Allow directory access"]), .openChat)
        TestRunner.equal("wide grant first", approve(["Allow directory access", "Allow once", "Deny"]), .openChat)
        TestRunner.equal("finished plan", approve(["Approve plan (Auto mode)", "Approve plan (Accept file edits)", "Request changes"]), yes)
        TestRunner.equal("plain yes", approve(["Yes", "No"]), yes)
        TestRunner.equal("yes with details", approve(["Yes, deploy (Recommended)", "No, wait"]), yes)
        TestRunner.equal("label with a description", approve(["Proceed (Recommended) · Runs the migration", "Cancel"]), yes)

        for word in ["Да", "Разрешить", "Подтвердить", "Одобрить"] {
            TestRunner.equal("Russian yes: \(word)", approve([word, "Нет"]), yes)
        }
        TestRunner.equal("Russian yes with details", approve(["Да, выкатить", "Отклонить"]), yes)
        for word in ["Нет", "Отклонить", "Запретить", "Не разрешать"] {
            TestRunner.equal("Russian no first: \(word)", approve([word, "Да"]), .openChat)
            TestRunner.check("is a refusal: \(word)", QuestionApproval.isRefusal(word))
            TestRunner.equal("closes a permission: \(word)", approve(["Allow once", "Allow for this session", word]), yes)
        }
        TestRunner.equal("two Russian ways to say yes", approve(["Да, на тесте", "Да, на проде", "Нет"]), .openChat)
        TestRunner.equal("a Russian word that only starts like yes", approve(["Данные за май", "Данные за июнь"]), .openChat)

        TestRunner.equal("region picker", approve(["Falkenstein (fsn1)", "Nuremberg (nbg1)"]), .openChat)
        TestRunner.equal("denial comes first", approve(["Deny", "Allow once"]), .openChat)
        TestRunner.equal("negation", approve(["Don't allow", "Allow"]), .openChat)
        TestRunner.equal("two ways to say yes", approve(["Yes, on staging", "Yes, on production", "No"]), .openChat)
        TestRunner.equal("a verb that picks a variant", approve(["Continue with Postgres", "Use SQLite"]), .openChat)
        TestRunner.equal("a merge side", approve(["Accept theirs", "Keep ours"]), .openChat)
        TestRunner.equal("a word that only starts like yes", approve(["Yesterday's build", "Today's build"]), .openChat)
        TestRunner.equal("free text question", approve([]), .openChat)
        TestRunner.equal("several questions or multi-select", approve(["Yes", "No"], single: false), .openChat)
        TestRunner.equal("no id from an older bridge", approve(["Yes", "No"], id: nil), .openChat)
        TestRunner.equal("blank id", approve(["Yes", "No"], id: "  "), .openChat)

        TestRunner.group("approve: notification payload")

        let shown = QuestionApproval.ShownQuestion(questionId: "q1", options: ["Yes", "No"], isSingleChoice: true)
        TestRunner.equal("payload survives the round trip", QuestionApproval.ShownQuestion(userInfo: shown.userInfo), shown)
        TestRunner.equal("approvable buttons", shown.notificationCategory, QuestionApproval.approvableCategory)
        let choice = QuestionApproval.ShownQuestion(questionId: "q1", options: ["Paris", "Berlin"], isSingleChoice: true)
        TestRunner.equal("a choice has no Approve button", choice.notificationCategory, QuestionApproval.choiceCategory)
        let old = QuestionApproval.ShownQuestion(userInfo: ["chatId": "c1"])
        TestRunner.equal("notification posted by an older build", old.approveDecision, .openChat)
        TestRunner.equal("no id leaves only Reply", old.notificationCategory, QuestionApproval.replyOnlyCategory)

        TestRunner.group("approve: response to outcome")

        func http(_ status: Int, ok: Bool = false, code: String? = nil, error: String? = nil) -> QuestionApproval.Outcome {
            QuestionApproval.outcome(statusCode: status, ok: ok, code: code, error: error)
        }
        TestRunner.equal("accepted", http(200, ok: true), .accepted)
        TestRunner.equal("200 without ok is not accepted", http(200), .failed("The answer was not accepted"))
        TestRunner.equal("answered elsewhere", http(409, code: "question_not_pending"), .alreadyAnswered)
        TestRunner.equal("a later question is pending", http(409, code: "question_changed"), .questionChanged)
        TestRunner.equal("unknown refusal keeps its text", http(409, code: "question_not_visible", error: "Not on screen"), .failed("Not on screen"))
        TestRunner.equal("bridge error", http(500, error: "Submit button is disabled"), .failed("Submit button is disabled"))
        TestRunner.equal("tunnel timeout", http(524), .noReply)

        func transport(_ code: URLError.Code) -> QuestionApproval.Outcome {
            QuestionApproval.outcome(forTransportError: URLError(code))
        }
        TestRunner.equal("offline", transport(.notConnectedToInternet), .unreachable)
        TestRunner.equal("refused connection", transport(.cannotConnectToHost), .unreachable)
        TestRunner.equal("timeout is unknown", transport(.timedOut), .noReply)
        TestRunner.equal("dropped connection is unknown", transport(.networkConnectionLost), .noReply)
        TestRunner.equal("cancelled task is unknown", QuestionApproval.outcome(forTransportError: CancellationError()), .noReply)

        TestRunner.group("approve: what the person reads")

        func text(_ outcome: QuestionApproval.Outcome, _ action: QuestionApproval.Action = .approve) -> String? {
            QuestionApproval.message(for: outcome, action: action)
        }
        TestRunner.equal("success stays quiet", text(.accepted), nil)
        TestRunner.equal("already answered", text(.alreadyAnswered), "This question was already answered")
        TestRunner.equal("offline", text(.unreachable), "Could not reach your Mac, nothing was approved")
        TestRunner.equal("offline skip", text(.unreachable, .skip), "Could not reach your Mac, nothing was skipped")
        TestRunner.equal("cloud offline", QuestionApproval.message(for: .unreachable, action: .approve, onCloud: true), "Could not reach the cloud, nothing was approved")
        TestRunner.check("the other computer is not called offline", text(.otherRuntime)?.contains("offline") == false)
        TestRunner.check("only acceptance counts as approved", [
            .alreadyAnswered, .questionChanged, .otherRuntime, .unreachable, .noReply, .failed("x")
        ].allSatisfy { (o: QuestionApproval.Outcome) in !o.isAccepted && text(o) != nil })
        TestRunner.check("a timeout claims nothing", text(.noReply)?.contains("approved") == false)
    }
}
