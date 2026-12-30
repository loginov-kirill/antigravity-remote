import Foundation

/// One assistant bubble of a Claude Code chat, with the running commentary kept apart from the
/// reply.
///
/// Claude narrates between tool calls ("reading the log", "found it, fixing"). Those lines are
/// `text` blocks exactly like the final reply, so gluing every block of a turn together showed the
/// phone a wall of half-finished thoughts in the same type as the answer. The transcript does tell
/// them apart: a line written on the way to a tool call carries `stop_reason: "tool_use"`, the
/// reply carries `end_turn`.
struct AGYAssistantTurn: Equatable {
    struct Note: Equatable {
        var text: String
        var timestamp: String
    }

    var notes: [Note] = []
    var answer = ""

    init(notes: [Note] = [], answer: String = "") {
        self.notes = notes
        self.answer = answer
    }

    init(segment: String, timestamp: String, isNote: Bool) {
        if isNote {
            notes = [Note(text: segment, timestamp: timestamp)]
        } else {
            answer = segment
        }
    }

    /// Rebuilds the turn from a bridge message, with or without the split fields.
    init(bridgeMessage: [String: Any]) {
        let rows = bridgeMessage["notes"] as? [[String: Any]] ?? []
        notes = rows.map {
            Note(text: ($0["text"] as? String) ?? "", timestamp: ($0["timestamp"] as? String) ?? "")
        }
        answer = (bridgeMessage[notes.isEmpty ? "text" : "answer"] as? String) ?? ""
    }

    /// Everything in reading order. Clients that predate the split keep rendering this.
    var fullText: String {
        (notes.map(\.text) + [answer]).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Takes in the segment that follows. Returns `false` when it belongs in a new bubble: work
    /// that resumes after a reply must not slide in above the reply it came after.
    mutating func absorb(_ later: AGYAssistantTurn) -> Bool {
        guard answer.isEmpty || later.notes.isEmpty else { return false }
        for note in later.notes where notes.last?.text != note.text {
            notes.append(note)
        }
        if answer.isEmpty {
            answer = later.answer
        } else if !later.answer.isEmpty, later.answer != answer {
            answer += "\n\n" + later.answer
        }
        return true
    }

    /// The reply alone, for previews. Falls back to the whole text while there is no reply yet.
    static func replyText(ofBridgeMessage message: [String: Any]) -> String {
        let answer = (message["answer"] as? String) ?? ""
        return answer.isEmpty ? ((message["text"] as? String) ?? "") : answer
    }

    /// Bridge fields for a turn that has notes. `text` stays whole next to them, so an older phone
    /// or watch build keeps working against a newer Mac.
    func bridgeFields() -> [String: Any] {
        guard !notes.isEmpty else { return [:] }
        return [
            "answer": answer,
            "notes": notes.map { ["text": $0.text, "timestamp": $0.timestamp] }
        ]
    }

    /// `true` when a committed assistant record is commentary on the way to a tool call.
    static func isWorkingNote(message: [String: Any]) -> Bool {
        if (message["stop_reason"] as? String) == "tool_use" { return true }
        let blocks = message["content"] as? [[String: Any]] ?? []
        return blocks.contains { (($0["type"] as? String) ?? "").hasSuffix("tool_use") }
    }

    /// A block that is still streaming has no stop reason yet. Commentary is a sentence or two of
    /// plain prose, so anything longer or structured is shown as the reply straight away.
    static func streamingLooksLikeNote(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 320 || t.contains("\n\n") { return false }
        return !["#", ">", "- ", "* ", "|", "```", "**"].contains { t.hasPrefix($0) }
    }
}
