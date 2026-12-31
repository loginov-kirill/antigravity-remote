import Foundation

/// Claude Code status derivation, effort flags and transcript shape handling.
/// Guards LESSONS_LEARNED section 47 (`NSNumber(false)` false waiting, effort parsing and
/// recycling), section 52 (background and photo-line parsing) and commit d271dca (ranking on the
/// newest turn rather than the file mtime).
enum ClaudeCodeStatusTests {
    static func run() {
        TestRunner.group("Claude Code status derivation (sections 47 and 52, commit d271dca)")

        for type in ["stream_event", "assistant"] {
            TestRunner.equal("\(type) from the main agent means a turn is running",
                             AGYDerive.claudeFrameMeansTurnRunning(type: type, isSubagent: false), true)
            TestRunner.equal("\(type) from a subagent says nothing about the turn",
                             AGYDerive.claudeFrameMeansTurnRunning(type: type, isSubagent: true), false)
        }
        for type in ["result", "system", "user", "control_request", "rate_limit_event"] {
            TestRunner.equal("\(type) does not start a turn",
                             AGYDerive.claudeFrameMeansTurnRunning(type: type, isSubagent: false), false)
        }

        // Section 47, root cause 3: this is the exact shape that kept three finished Claude Desktop
        // chats orange forever. `JSONSerialization` turns a JSON `false` into `NSNumber(false)`,
        // which is neither nil nor NSNull, so a presence check read it as "still waiting".
        let recordJSON = "{\"sessionId\":\"local_1\",\"interruptedAwaitingPerson\":false}"
        let decoded = (try? JSONSerialization.jsonObject(with: Data(recordJSON.utf8))) as? [String: Any]
        TestRunner.check(
            "a JSON false is not nil and is not NSNull",
            decoded?["interruptedAwaitingPerson"] != nil && !(decoded?["interruptedAwaitingPerson"] is NSNull)
        )
        TestRunner.equal(
            "interruptedAwaitingPerson: false decodes to false",
            AGYDerive.decodeJSONBool(decoded?["interruptedAwaitingPerson"]),
            false
        )
        TestRunner.equal(
            "interruptedAwaitingPerson: true decodes to true",
            AGYDerive.decodeJSONBool(((try? JSONSerialization.jsonObject(
                with: Data("{\"v\":true}".utf8)
            )) as? [String: Any])?["v"]),
            true
        )
        TestRunner.equal("a missing key decodes to false", AGYDerive.decodeJSONBool(nil), false)
        TestRunner.equal("NSNull decodes to false", AGYDerive.decodeJSONBool(NSNull()), false)
        TestRunner.equal("the string \"false\" decodes to false", AGYDerive.decodeJSONBool("false"), false)
        TestRunner.equal("the string \"0\" decodes to false", AGYDerive.decodeJSONBool("0"), false)
        TestRunner.equal("a non-empty reason string decodes to true", AGYDerive.decodeJSONBool("awaiting approval"), true)
        TestRunner.equal("an empty payload dictionary decodes to false", AGYDerive.decodeJSONBool([String: Any]()), false)
        TestRunner.equal("a populated payload dictionary decodes to true", AGYDerive.decodeJSONBool(["reason": "tool"]), true)

        // Section 47: a Desktop interrupt flag is only "waiting" until somebody answers it. Each of
        // these four exits is a way the HUD learns the question is no longer open.
        TestRunner.equal(
            "a fresh unanswered interrupt reads as waiting",
            AGYDerive.interruptWaitingApplies(
                interrupted: true, focusedAfterEdge: false, seenLocally: false,
                supersededByNewerTurn: false, lastActivityAgeSeconds: 60, waitingMaxAge: 3600
            ),
            true
        )
        TestRunner.equal(
            "focusing the chat after the turn edge clears waiting",
            AGYDerive.interruptWaitingApplies(
                interrupted: true, focusedAfterEdge: true, seenLocally: false,
                supersededByNewerTurn: false, lastActivityAgeSeconds: 60, waitingMaxAge: 3600
            ),
            false
        )
        TestRunner.equal(
            "a phone-side read clears waiting",
            AGYDerive.interruptWaitingApplies(
                interrupted: true, focusedAfterEdge: false, seenLocally: true,
                supersededByNewerTurn: false, lastActivityAgeSeconds: 60, waitingMaxAge: 3600
            ),
            false
        )
        TestRunner.equal(
            "a newer turn supersedes the interrupt",
            AGYDerive.interruptWaitingApplies(
                interrupted: true, focusedAfterEdge: false, seenLocally: false,
                supersededByNewerTurn: true, lastActivityAgeSeconds: 60, waitingMaxAge: 3600
            ),
            false
        )
        TestRunner.equal(
            "a stale interrupt ages out instead of sticking",
            AGYDerive.interruptWaitingApplies(
                interrupted: true, focusedAfterEdge: false, seenLocally: false,
                supersededByNewerTurn: false, lastActivityAgeSeconds: 7200, waitingMaxAge: 3600
            ),
            false
        )

        // Section 47: the live process reports free-form status strings, and every flavour of
        // "needs a human" has to land on waiting rather than running.
        TestRunner.check(
            "live statuses that mean a human is needed read as waiting",
            ["waiting_input", "needs input", "permission_request", "awaiting approval", "blocked", "ask"]
                .allSatisfy { AGYDerive.claudeLiveStatusIsWaiting($0) }
        )
        TestRunner.check(
            "busy and idle are not waiting",
            !AGYDerive.claudeLiveStatusIsWaiting("busy")
                && !AGYDerive.claudeLiveStatusIsWaiting("idle")
                && !AGYDerive.claudeLiveStatusIsWaiting("")
        )

        // Section 47, root cause 2: the phone sends "<modelId> <effort>", the HUD label reads
        // "Opus 1M (High)" and the desktop picker reads "Opus 1M . High". All three are the same pick.
        TestRunner.equal("space-separated effort parses", AGYDerive.splitEffortSuffix("opus[1m] max").effort ?? "<nil>", "max")
        TestRunner.equal("space-separated effort keeps the slug", AGYDerive.splitEffortSuffix("opus[1m] max").base, "opus[1m]")
        TestRunner.equal("parenthesised effort parses", AGYDerive.splitEffortSuffix("Opus 1M (High)").effort ?? "<nil>", "high")
        TestRunner.equal("middot effort parses", AGYDerive.splitEffortSuffix("Opus 1M · XHigh").effort ?? "<nil>", "xhigh")
        TestRunner.equal(
            "\"Default (recommended) (High)\" keeps its card name",
            AGYDerive.splitEffortSuffix("Default (recommended) (High)").base,
            "Default (recommended)"
        )
        TestRunner.check(
            "a model name with no effort token stays whole",
            AGYDerive.splitEffortSuffix("claude-fable-5-1[1m]") == ("claude-fable-5-1[1m]", nil)
        )
        TestRunner.equal("\"med\" canonicalizes to medium", AGYDerive.canonicalEffort("Med"), "medium")
        TestRunner.equal("an unknown effort falls back to high", AGYDerive.canonicalEffort("turbo"), "high")

        // Section 47, root cause 2: `claude` has no `set_effort` control request, so a warm process
        // is recycled on a real change only. Recycling on a cosmetic one would kill live sessions.
        TestRunner.equal(
            "med to medium is not a real effort change",
            AGYDerive.effortChangeRequiresRestart(current: "med", target: "medium"),
            false
        )
        TestRunner.equal(
            "high to max requires a restart",
            AGYDerive.effortChangeRequiresRestart(current: "high", target: "max"),
            true
        )
        TestRunner.equal(
            "an empty current effort is treated as high, not as a change",
            AGYDerive.effortChangeRequiresRestart(current: "", target: "high"),
            false
        )
        TestRunner.equal("\"auto\" is the canonical default permission mode", AGYDerive.canonicalPermissionMode(nil), "auto")
        TestRunner.equal("\"full\" maps onto bypassPermissions", AGYDerive.canonicalPermissionMode("full"), "bypassPermissions")

        // Commit d271dca: quitting the HUD tears down every live `claude` child, each of which
        // appends an untimestamped trailing marker. That rewrote the mtime without adding a turn and
        // floated months-old chats to the top of the phone feed.
        let objs = Fixtures.jsonlObjects("claude_photo_session.jsonl")
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let newestRecord = objs.compactMap { ($0["timestamp"] as? String).flatMap(iso.date(from:)) }.max()
        let teardownMtime = Date(timeIntervalSince1970: 1_798_000_000)
        TestRunner.check(
            "the trailing teardown marker carries no timestamp",
            objs.last?["type"] as? String == "last-prompt" && objs.last?["timestamp"] == nil
        )
        TestRunner.equal(
            "ranking uses the newest real turn, not the rewritten mtime",
            AGYDerive.transcriptRankingTimestamp(newestRecordAt: newestRecord, fileModifiedAt: teardownMtime),
            newestRecord ?? .distantPast
        )
        TestRunner.equal(
            "a clock-skewed future record is clamped to the mtime",
            AGYDerive.transcriptRankingTimestamp(
                newestRecordAt: teardownMtime.addingTimeInterval(86_400),
                fileModifiedAt: teardownMtime
            ),
            teardownMtime
        )
        TestRunner.equal(
            "a transcript with no timestamped record falls back to the mtime",
            AGYDerive.transcriptRankingTimestamp(newestRecordAt: nil, fileModifiedAt: teardownMtime),
            teardownMtime
        )

        // Section 52, root cause 2: a photo-first session used to render as "Claude Code session" or
        // as the raw "[Image: original ...]" coordinate-mapping line the CLI injects.
        let photoUser = objs.first { ($0["type"] as? String) == "user" }
        let cleanText = photoUser.flatMap { AGYDerive.extractCleanUserText(from: $0["message"] as Any) } ?? ""
        TestRunner.check(
            "the synthetic [Image: original ...] block is dropped",
            !cleanText.contains("[Image: original"),
            cleanText
        )
        TestRunner.check(
            "the typed question survives next to an image attachment",
            cleanText.hasPrefix("Which build is on the phone?") && cleanText.contains("[1 image attached]"),
            cleanText
        )
        TestRunner.equal(
            "a photo-first chat gets a real title instead of the placeholder",
            AGYDerive.deriveShortTitle(from: cleanText),
            "Which build is on the phone?"
        )
        TestRunner.check(
            "CLI control blocks never pose as user text",
            ["<command-name>/compact", "<system-reminder>be brief", "<bash-stdout>ok", "[Image: original 10x10]"]
                .allSatisfy { AGYDerive.isSyntheticUserString($0) }
        )

        // Section 52, root cause 3: scheduled and SDK-launched runs belong in Automations, while a
        // background shell reporting back mid-conversation must never retag a live human chat.
        let sched = Fixtures.jsonlObjects("claude_scheduled_session.jsonl")
        let schedOpen = sched[0]
        let schedText = AGYDerive.extractCleanUserText(from: schedOpen["message"] as Any) ?? ""
        TestRunner.check(
            "a scheduled run is recognised as agent-launched",
            AGYDerive.looksAgentLaunched(record: schedOpen, text: schedText)
        )
        TestRunner.check(
            "the <scheduled-task> wrapper is stripped from the prompt body",
            schedText.hasPrefix("You run the morning bug hunt"),
            schedText
        )
        let humanOpen = sched[1]
        TestRunner.equal(
            "origin.kind human is never agent-launched, even over the SDK",
            AGYDerive.looksAgentLaunched(
                record: humanOpen,
                text: AGYDerive.extractCleanUserText(from: humanOpen["message"] as Any) ?? ""
            ),
            false
        )
        let notification = sched[2]
        TestRunner.check(
            "a task-notification turn carries no user text at all",
            AGYDerive.extractCleanUserText(from: notification["message"] as Any) == nil
        )
    }
}
