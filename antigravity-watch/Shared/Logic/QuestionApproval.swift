import Foundation

/// What Approve and Skip may do for the question a person sees, and what to tell them afterwards.
///
/// Pure and Foundation-only: the phone, the watch and the widget share it, and
/// `Tests/ApprovalTests.swift` compiles it without a device. Two rules hold everywhere:
/// an answer always names the question it was shown with, and a failed answer never turns into a
/// chat message or into a claim that something was approved.
public enum QuestionApproval {

    // MARK: - What a tap does

    public enum Decision: Equatable, Sendable {
        case submit(questionId: String, optionIndex: Int)
        case openChat
    }

    /// Approve is offered only for one single-select question whose first option is a clear yes.
    /// Everything else, including a payload from an older bridge without an id, opens the chat.
    public static func approve(questionId: String?, options: [String], isSingleChoice: Bool) -> Decision {
        guard let id = cleanId(questionId), isSingleChoice,
              let first = options.first, isAffirmative(first) else { return .openChat }
        // "Yes, on staging" next to "Yes, on production" is a choice, not an approval.
        let rivals = options.dropFirst().filter(isAffirmative)
        guard rivals.isEmpty || isPlanApproval(options) || isToolPermission(options) else { return .openChat }
        return .submit(questionId: id, optionIndex: approveOptionIndex)
    }

    public static let approveOptionIndex = 0

    public static func cleanId(_ raw: String?) -> String? {
        guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return id
    }

    /// Verbs that mean yes whatever follows them ("Approve", "Allow once", "Yes, deploy").
    private static let approvingWords: Set<String> = [
        "approve", "approved", "allow", "yes", "confirm", "ok", "okay",
        "да", "разрешить", "подтвердить", "одобрить"
    ]
    private static let refusingWords: Set<String> = [
        "deny", "no", "reject", "decline", "refuse", "don't", "don\u{2019}t",
        "нет", "отклонить", "запретить", "не"
    ]
    /// Verbs that mean yes only on their own: "Continue with Postgres" picks a database.
    private static let approvingPhrases: Set<String> = [
        "accept", "continue", "proceed", "go ahead", "do it", "looks good", "lgtm", "run it", "ship it"
    ]

    static func isAffirmative(_ option: String) -> Bool {
        let words = labelWords(option)
        guard let first = words.first else { return false }
        return approvingWords.contains(first) || approvingPhrases.contains(words.joined(separator: " "))
    }

    static func isRefusal(_ option: String) -> Bool {
        labelWords(option).first.map(refusingWords.contains) ?? false
    }

    private static func labelWords(_ option: String) -> [String] {
        // Claude Code options read "Label · description", and agents like to mark one as recommended.
        let label = (option.components(separatedBy: " · ").first ?? option)
            .lowercased()
            .replacingOccurrences(of: "(recommended)", with: "")
        return label.split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" }.map(String.init)
    }

    /// Both bridges word a tool permission as "Allow once", up to three wider grants such as
    /// "Allow directory access for this session", then "Deny". The first one grants this call only.
    private static func isToolPermission(_ options: [String]) -> Bool {
        guard let first = options.first, let last = options.last, options.count >= 2 else { return false }
        return labelWords(first) == ["allow", "once"] && isRefusal(last)
    }

    /// The bridge words a finished plan as two ways to approve it plus "Request changes".
    private static func isPlanApproval(_ options: [String]) -> Bool {
        options.count == 3
            && options[0].hasPrefix("Approve plan (")
            && options[1].hasPrefix("Approve plan (")
            && !isAffirmative(options[2])
    }

    // MARK: - How a response maps to an outcome

    public enum Outcome: Equatable, Sendable {
        case accepted
        /// The question is closed: somebody answered it, or the agent moved on.
        case alreadyAnswered
        /// The agent asks something else now.
        case questionChanged
        /// The question was shown by the Mac and the device now talks to the cloud, or the reverse.
        case otherRuntime
        /// The request never left the device.
        case unreachable
        /// The request may have arrived but no reply came back.
        case noReply
        case failed(String)

        public var isAccepted: Bool { self == .accepted }
    }

    public static func outcome(statusCode: Int, ok: Bool, code: String?, error: String?) -> Outcome {
        if statusCode == 200 && ok { return .accepted }
        switch code {
        case "question_not_pending": return .alreadyAnswered
        case "question_changed": return .questionChanged
        default: break
        }
        // A tunnel in front of a sleeping Mac answers for it, and it cannot know what got through.
        if [502, 503, 504, 520, 521, 522, 523, 524, 530].contains(statusCode) { return .noReply }
        let text = (error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(text.isEmpty ? "The answer was not accepted" : text)
    }

    /// Only errors raised before a connection exists prove that nothing was delivered.
    /// A timeout proves nothing either way, so it is never reported as approved or as not approved.
    public static func outcome(forTransportError error: Error) -> Outcome {
        guard let urlError = error as? URLError else { return .noReply }
        switch urlError.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff, .callIsActive, .badURL, .unsupportedURL,
             .secureConnectionFailed, .appTransportSecurityRequiresSecureConnection:
            return .unreachable
        default:
            return .noReply
        }
    }

    // MARK: - What the person reads

    public enum Action: Sendable {
        case approve, skip, answer
    }

    /// `nil` for an accepted answer, a short plain line for everything else. `onCloud` is where the
    /// answer was meant to go.
    public static func message(for outcome: Outcome, action: Action, onCloud: Bool = false) -> String? {
        let nothingDone: String
        switch action {
        case .approve: nothingDone = "nothing was approved"
        case .skip: nothingDone = "nothing was skipped"
        case .answer: nothingDone = "your answer was not sent"
        }
        switch outcome {
        case .accepted: return nil
        case .alreadyAnswered: return "This question was already answered"
        case .questionChanged: return "The agent is asking something else now, \(nothingDone)"
        case .otherRuntime: return "This question came from a different computer than the one connected now, \(nothingDone)"
        case .unreachable: return "Could not reach \(onCloud ? "the cloud" : "your Mac"), \(nothingDone)"
        case .noReply: return "\(onCloud ? "The cloud" : "Your Mac") did not reply. Check the chat before you try again"
        case .failed(let reason): return reason
        }
    }

    public static let openChatMessage = "Open the chat to answer this one, nothing was approved"

    // MARK: - Notifications

    /// The question as it was when the notification was shown. Its fields travel in `userInfo`, so a
    /// tap hours later still refers to that question and not to whatever the chat asks by then.
    public struct ShownQuestion: Equatable, Sendable {
        public let questionId: String?
        public let options: [String]
        public let isSingleChoice: Bool

        public init(questionId: String?, options: [String], isSingleChoice: Bool) {
            self.questionId = QuestionApproval.cleanId(questionId)
            self.options = options
            self.isSingleChoice = isSingleChoice
        }

        public init(userInfo: [AnyHashable: Any]) {
            self.init(
                questionId: userInfo["questionId"] as? String,
                options: (userInfo["pendingQuestionOptions"] as? [String]) ?? [],
                isSingleChoice: (userInfo["pendingQuestionSingleChoice"] as? Bool) ?? false
            )
        }

        public var userInfo: [String: Any] {
            [
                "questionId": questionId ?? "",
                "pendingQuestionOptions": options,
                "pendingQuestionSingleChoice": isSingleChoice
            ]
        }

        public var approveDecision: Decision {
            QuestionApproval.approve(questionId: questionId, options: options, isSingleChoice: isSingleChoice)
        }

        /// The id to put behind an Approve button, `nil` when the button must not exist.
        public var approveQuestionId: String? {
            if case .submit(let id, _) = approveDecision { return id }
            return nil
        }

        /// Buttons that cannot act on this question are not shown at all.
        public var notificationCategory: String {
            if approveQuestionId != nil { return QuestionApproval.approvableCategory }
            return questionId == nil ? QuestionApproval.replyOnlyCategory : QuestionApproval.choiceCategory
        }
    }

    public static let approvableCategory = "AGENT_WAITING"
    public static let choiceCategory = "AGENT_WAITING_CHOICE"
    public static let replyOnlyCategory = "AGENT_WAITING_REPLY"
}
