import Foundation

/// Working commentary versus the reply in a Claude Code chat.
/// Guards the phone screen of 2026-12-30: eight lines written between tool calls were glued into
/// one bubble and read as the final answer of a turn that was still running.
enum AssistantTurnTests {
    private static func note(_ text: String, _ ts: String = "t") -> AGYAssistantTurn {
        AGYAssistantTurn(segment: text, timestamp: ts, isNote: true)
    }

    private static func reply(_ text: String) -> AGYAssistantTurn {
        AGYAssistantTurn(segment: text, timestamp: "t", isNote: false)
    }

    private static func fold(_ segments: [AGYAssistantTurn]) -> [AGYAssistantTurn] {
        var out: [AGYAssistantTurn] = []
        for s in segments {
            if var last = out.last, last.absorb(s) {
                out[out.count - 1] = last
            } else {
                out.append(s)
            }
        }
        return out
    }

    static func run() {
        TestRunner.group("assistant turn: notes versus reply")

        let text: [[String: Any]] = [["type": "text", "text": "Reading the log."]]
        TestRunner.check(
            "text on the way to a tool call is a note",
            AGYAssistantTurn.isWorkingNote(message: ["stop_reason": "tool_use", "content": text])
        )
        TestRunner.check(
            "a record that carries the tool call itself is a note",
            AGYAssistantTurn.isWorkingNote(message: ["content": text + [["type": "tool_use", "name": "Bash"]]])
        )
        for reason in ["end_turn", "stop_sequence", "max_tokens"] {
            TestRunner.check(
                "\(reason) is a reply",
                !AGYAssistantTurn.isWorkingNote(message: ["stop_reason": reason, "content": text])
            )
        }

        let turn = fold([note("a", "1"), note("b", "2"), reply("done")])
        TestRunner.equal("one turn stays one bubble", turn.count, 1)
        TestRunner.equal("notes keep their order", turn[0].notes.map(\.text), ["a", "b"])
        TestRunner.equal("the reply stands alone", turn[0].answer, "done")
        TestRunner.equal("older clients still get the whole text", turn[0].fullText, "a\n\nb\n\ndone")

        TestRunner.equal("a running turn has no reply", fold([note("a"), note("b")])[0].answer, "")
        TestRunner.equal("a repeated note is not doubled", fold([note("a"), note("a")])[0].notes.count, 1)

        let resumed = fold([note("a"), reply("first"), note("b"), reply("second")])
        TestRunner.equal("work resumed after a reply opens a new bubble", resumed.map(\.answer), ["first", "second"])

        TestRunner.check("a turn without notes adds no fields", reply("hi").bridgeFields().isEmpty)
        var message: [String: Any] = ["role": "assistant", "text": turn[0].fullText]
        message.merge(turn[0].bridgeFields()) { _, new in new }
        TestRunner.equal("bridge fields round-trip", AGYAssistantTurn(bridgeMessage: message), turn[0])
        TestRunner.equal("previews take the reply", AGYAssistantTurn.replyText(ofBridgeMessage: message), "done")
        TestRunner.equal(
            "a message from an older bridge is all reply",
            AGYAssistantTurn(bridgeMessage: ["text": "whole"]).answer,
            "whole"
        )

        TestRunner.check("a short streaming line is a note", AGYAssistantTurn.streamingLooksLikeNote("Checking the server log."))
        TestRunner.check("a boxed reply streams as the reply", !AGYAssistantTurn.streamingLooksLikeNote("> **TL;DR:** fixed"))
        TestRunner.check(
            "long prose streams as the reply",
            !AGYAssistantTurn.streamingLooksLikeNote(String(repeating: "word ", count: 80))
        )
    }
}
