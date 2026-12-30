import Foundation

/// `transcript.jsonl` header decoding and step classification.
/// Guards LESSONS_LEARNED section 4: a fixed-length byte prefix decoded with the failable
/// `String(bytes:encoding:.utf8)` silently dropped 18-30% of Russian user messages, `created_at`
/// hid behind long `error` strings, and counting every `PLANNER_RESPONSE` as a visible reply
/// inflated the agent message count roughly 14x.
enum TranscriptParsingTests {
    static func run() {
        TestRunner.group("transcript.jsonl parsing (section 4)")

        // Section 4, root cause 1: build a line whose 1536-byte cut lands inside a 2-byte Cyrillic
        // codepoint. The old failable decoder returned nil here and the whole line vanished.
        let padded = cyrillicLineSplitInsideACodepoint()
        let bytes = Array(padded.utf8)
        TestRunner.check(
            "fixture really splits a multi-byte codepoint at the cut",
            bytes.count > AGYDerive.transcriptHeaderScanBytes
                && bytes[AGYDerive.transcriptHeaderScanBytes] & 0b1100_0000 == 0b1000_0000,
            "byte at the cut is \(bytes[AGYDerive.transcriptHeaderScanBytes])"
        )
        let header = AGYDerive.decodeTranscriptHeader(bytes)
        TestRunner.check("header decode never returns empty on a split codepoint", !header.isEmpty)
        TestRunner.equal(
            "a Cyrillic user message split mid-codepoint is still counted",
            AGYDerive.classifyTranscriptStep(header: header, hasAskQuestionBlock: { false }),
            .userMessage
        )

        // Section 4, root cause 1: `created_at` appears as far in as byte 768 on an error line, so a
        // 340-byte scan lost the timestamp and the event fell out of every daily bucket.
        let errorLine = Fixtures.jsonlLines("antigravity_transcript.jsonl")[4]
        let errorHeader = AGYDerive.decodeTranscriptHeader(Array(errorLine.utf8))
        TestRunner.check(
            "created_at past byte 340 is inside the scanned header",
            errorHeader.contains("\"created_at\""),
            "header is \(errorHeader.count) chars"
        )
        TestRunner.check(
            "the long error field sits past byte 340",
            (errorLine.range(of: "\"created_at\"").map { errorLine.distance(from: errorLine.startIndex, to: $0.lowerBound) } ?? 0) > 340
        )

        // Section 4, root cause 2: around 93% of planner rows are silent tool-calling turns.
        let lines = Fixtures.jsonlLines("antigravity_transcript.jsonl")
        var kinds: [AGYDerive.TranscriptStepKind] = []
        for line in lines {
            let lineBytes = Array(line.utf8)
            let h = AGYDerive.decodeTranscriptHeader(lineBytes)
            let hasAsk = line.contains("\"name\":\"ask_question\"")
            if let kind = AGYDerive.classifyTranscriptStep(header: h, hasAskQuestionBlock: { hasAsk }) {
                kinds.append(kind)
            }
        }

        let userMessages = kinds.filter { $0 == .userMessage }.count
        let agentTurns = kinds.filter { if case .plannerResponse = $0 { return true } else { return false } }.count
        let visibleReplies = kinds.filter { $0 == .plannerResponse(isVisibleReply: true) }.count
        let toolSteps = kinds.filter { $0 == .toolStep }.count

        TestRunner.equal("user messages counted once each", userMessages, 1)
        TestRunner.equal("every planner row still counts as an agent turn", agentTurns, 3)
        TestRunner.equal("only visible planner replies count as agent messages", visibleReplies, 2)
        TestRunner.equal("tool rows counted separately", toolSteps, 2)
        TestRunner.check(
            "agent messages never exceed agent turns",
            visibleReplies < agentTurns,
            "\(visibleReplies) visible of \(agentTurns) turns"
        )

        // Section 4: a planner turn with empty `content` and a `run_command` call is work, not a reply.
        let silentPlanner = AGYDerive.decodeTranscriptHeader(Array(lines[1].utf8))
        TestRunner.equal(
            "empty-content planner turn with a tool call is not a visible reply",
            AGYDerive.classifyTranscriptStep(header: silentPlanner, hasAskQuestionBlock: { false }),
            .plannerResponse(isVisibleReply: false)
        )

        // Section 4: `ask_question` is the one empty-content turn the person does see, because it
        // renders as a prompt with options.
        let askPlanner = AGYDerive.decodeTranscriptHeader(Array(lines[3].utf8))
        TestRunner.equal(
            "ask_question turn counts as a visible reply even with empty content",
            AGYDerive.classifyTranscriptStep(header: askPlanner, hasAskQuestionBlock: { true }),
            .plannerResponse(isVisibleReply: true)
        )

        // Section 4: Antigravity replays checkpoints as `USER_INPUT` rows with `source: SYSTEM`.
        // Counting those as the person typing doubled the "you" number on restored chats.
        let systemInput = AGYDerive.decodeTranscriptHeader(Array(lines[6].utf8))
        TestRunner.equal(
            "SYSTEM-sourced user input is ignored",
            AGYDerive.classifyTranscriptStep(header: systemInput, hasAskQuestionBlock: { false }),
            .ignored
        )

        // Section 4: an unknown row type must be skipped outright, not guessed at.
        let checkpoint = AGYDerive.decodeTranscriptHeader(Array(lines[7].utf8))
        TestRunner.check(
            "a CHECKPOINT row is not a transcript step",
            AGYDerive.classifyTranscriptStep(header: checkpoint, hasAskQuestionBlock: { false }) == nil
        )

        // Section 4: `content` holding only whitespace or an escaped newline is still an empty reply.
        TestRunner.equal(
            "whitespace-only content is not a visible reply",
            AGYDerive.classifyTranscriptStep(
                header: "{\"type\":\"PLANNER_RESPONSE\",\"content\":\"  \\n \"}",
                hasAskQuestionBlock: { false }
            ),
            .plannerResponse(isVisibleReply: false)
        )

        // Section 4: a planner turn that produced an image is visible even with empty prose.
        TestRunner.equal(
            "media-only planner turn is a visible reply",
            AGYDerive.classifyTranscriptStep(
                header: "{\"type\":\"PLANNER_RESPONSE\",\"content\":\"\",\"media\":[{\"path\":\"chart.png\"}]}",
                hasAskQuestionBlock: { false }
            ),
            .plannerResponse(isVisibleReply: true)
        )
    }

    /// A realistic Cyrillic `USER_INPUT` line padded so that byte `transcriptHeaderScanBytes` falls
    /// on a UTF-8 continuation byte.
    private static func cyrillicLineSplitInsideACodepoint() -> String {
        var line = "{\"type\":\"USER_INPUT\",\"source\":\"USER\",\"created_at\":\"2026-12-29T10:00:00Z\",\"content\":\""
        // Pad with single-byte characters until the next character starts one byte before the cut,
        // then write a 2-byte Cyrillic letter straddling it.
        while line.utf8.count < AGYDerive.transcriptHeaderScanBytes - 1 {
            line += "a"
        }
        return line + "ж Почини счётчик сообщений на телефоне\"}"
    }
}
