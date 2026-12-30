import Foundation

/// Feed composition, silent finished turns, LWW sync and background task activity.
/// Guards commit b5c6392 (an honest placeholder for a silent finished turn), LESSONS_LEARNED
/// section 52 (dual-engine Recent starvation and server-side `?engine=` filtering), sections 19 and
/// 25 (LWW color and done reconciliation) and section 13 (subagent and async task detection).
enum FeedAndSyncTests {
    static func run() {
        TestRunner.group("Silent finished turns (commit b5c6392)")

        let steps = Fixtures.jsonlObjects("antigravity_transcript.jsonl")
        // The fixture's last planner row carries real prose, so a chat that already rendered that
        // reply must not get a second, apologetic message bolted onto it.
        TestRunner.check(
            "a turn that answered gets no placeholder",
            AGYDerive.silentTurnPlaceholder(
                steps: steps,
                isRunningNow: false,
                hasPendingQuestions: false,
                lastMessageRole: "assistant",
                latestThinking: "",
                latestTools: []
            ) == nil
        )

        // Commit b5c6392: the failure shape is a tool-heavy turn that burned planner steps with an
        // empty `content` field and then stopped. The phone used to show only the person's bubbles.
        let silentSteps: [[String: Any]] = [
            ["type": "USER_INPUT", "content": "ship the watch widget"],
            ["type": "PLANNER_RESPONSE", "content": ""],
            ["type": "GENERIC", "tool_name": "run_command"],
            ["type": "GENERIC", "tool_name": "edit_file"],
            ["type": "PLANNER_RESPONSE", "content": "   "],
            ["type": "CHECKPOINT", "label": "turn end"]
        ]
        let placeholder = AGYDerive.silentTurnPlaceholder(
            steps: silentSteps,
            isRunningNow: false,
            hasPendingQuestions: false,
            lastMessageRole: "user",
            latestThinking: "Rebuilding the complication timeline before answering",
            latestTools: ["run_command", "edit_file"]
        )
        TestRunner.check("a silent finished turn produces a placeholder", placeholder != nil)
        TestRunner.check(
            "the placeholder counts the planner steps and tool runs since the last prompt",
            (placeholder ?? "").contains("2 planning steps") && (placeholder ?? "").contains("2 tool runs"),
            placeholder ?? "<nil>"
        )
        TestRunner.check(
            "the placeholder carries the thinking tail and the last tool names",
            (placeholder ?? "").contains("Rebuilding the complication timeline")
                && (placeholder ?? "").contains("edit_file")
        )
        // A trailing CHECKPOINT is bookkeeping, but a trailing ERROR_MESSAGE already explains itself
        // through the error card, so a second placeholder would be noise.
        TestRunner.check(
            "an errored turn is left to its error card",
            AGYDerive.silentTurnPlaceholder(
                steps: silentSteps + [["type": "ERROR_MESSAGE", "content": "model overloaded"]],
                isRunningNow: false,
                hasPendingQuestions: false,
                lastMessageRole: "user",
                latestThinking: "",
                latestTools: []
            ) == nil
        )
        TestRunner.check(
            "a turn that is still running gets no placeholder",
            AGYDerive.silentTurnPlaceholder(
                steps: silentSteps,
                isRunningNow: true,
                hasPendingQuestions: false,
                lastMessageRole: "user",
                latestThinking: "",
                latestTools: []
            ) == nil
        )
        TestRunner.check(
            "an open ask_question prompt gets no placeholder",
            AGYDerive.silentTurnPlaceholder(
                steps: silentSteps,
                isRunningNow: false,
                hasPendingQuestions: true,
                lastMessageRole: "user",
                latestThinking: "",
                latestTools: []
            ) == nil
        )

        TestRunner.group("Dual-engine Recent feed (section 52)")

        // Section 52, symptom 2: tapping the AGY pill has to scope the server query. An unknown or
        // absent value means both engines, never an empty feed.
        TestRunner.equal("engine=agy scopes to Antigravity", AGYDerive.parseEngineFilter("agy"), .antigravity)
        TestRunner.equal("engine=antigravity scopes to Antigravity", AGYDerive.parseEngineFilter("Antigravity"), .antigravity)
        TestRunner.equal("engine=claude scopes to Claude Code", AGYDerive.parseEngineFilter(" claude "), .claudeCode)
        TestRunner.equal("engine=claude_code scopes to Claude Code", AGYDerive.parseEngineFilter("claude_code"), .claudeCode)
        TestRunner.check("a missing engine means both", AGYDerive.parseEngineFilter(nil) == nil)
        TestRunner.check("an unknown engine means both, not none", AGYDerive.parseEngineFilter("gemini") == nil)

        // Section 52, root cause 1: 18-20 Claude Code runs in a row pushed every Antigravity chat out
        // of the fixed 20-row initial slice, so Recent looked empty on the phone.
        let starved = Array(repeating: true, count: 20) + Array(repeating: false, count: 20)
        let take = AGYDerive.adaptiveDualEngineTakeCount(
            isClaudeCodeFlags: starved, limit: 24, minPerEngine: 12, scanCap: 60
        )
        TestRunner.check(
            "the prefix extends until both engines are represented",
            take >= 32 && starved[..<take].filter { !$0 }.count >= 12,
            "took \(take) rows"
        )
        TestRunner.check(
            "the extended prefix stays contiguous, so pagination has no offset gap",
            take <= starved.count
        )
        TestRunner.equal(
            "without minPerEngine the slice is exactly the limit",
            AGYDerive.adaptiveDualEngineTakeCount(
                isClaudeCodeFlags: starved, limit: 24, minPerEngine: 0, scanCap: 60
            ),
            24
        )
        TestRunner.equal(
            "a single-engine day never scans past the cap chasing a missing engine",
            AGYDerive.adaptiveDualEngineTakeCount(
                isClaudeCodeFlags: Array(repeating: true, count: 50), limit: 24, minPerEngine: 12, scanCap: 30
            ),
            24
        )
        TestRunner.equal(
            "a short feed returns everything it has",
            AGYDerive.adaptiveDualEngineTakeCount(
                isClaudeCodeFlags: [true, false, true], limit: 24, minPerEngine: 12, scanCap: 60
            ),
            3
        )

        TestRunner.group("LWW color and done reconciliation (sections 19 and 25)")

        // Section 19: the phone replays a queued color op with the timestamp of the moment it was
        // tapped. A strictly newer write on the Mac wins, and the stale op is dropped.
        TestRunner.equal(
            "a stale queued op loses to a newer local write",
            AGYDerive.reconcileLWW(existingTsMs: 1_000_500, incomingTsMs: 1_000_000, nowMs: 2_000_000),
            .rejectStale
        )
        TestRunner.equal(
            "a newer queued op wins and carries its own timestamp",
            AGYDerive.reconcileLWW(existingTsMs: 1_000_000, incomingTsMs: 1_000_500, nowMs: 2_000_000),
            .accept(timestampMs: 1_000_500)
        )
        // Section 19: a local edit happening right now has no incoming timestamp and always wins,
        // which is what lets a Desktop tag land while the phone is offline.
        TestRunner.equal(
            "a local edit with no timestamp always wins",
            AGYDerive.reconcileLWW(existingTsMs: 9_000_000, incomingTsMs: nil, nowMs: 2_000_000),
            .accept(timestampMs: 9_000_000)
        )
        TestRunner.equal(
            "clock jitter inside 1 ms is not treated as stale",
            AGYDerive.reconcileLWW(existingTsMs: 1_000_000.9, incomingTsMs: 1_000_000, nowMs: 2_000_000),
            .accept(timestampMs: 1_000_000.9)
        )
        // Section 19: there is deliberately no expiry. An op queued days ago while the HUD was shut
        // down must still land rather than being discarded as "too old".
        TestRunner.equal(
            "an ancient op against an untouched chat still lands",
            AGYDerive.reconcileLWW(existingTsMs: 0, incomingTsMs: 1, nowMs: 9_999_999_999),
            .accept(timestampMs: 1)
        )
        // Section 25: the same reconciliation backs the Done pill, where a zero timestamp from an
        // older client must not rewind the stored one.
        TestRunner.equal(
            "a zero timestamp falls back to now instead of rewinding",
            AGYDerive.reconcileLWW(existingTsMs: 500, incomingTsMs: 0, nowMs: 1_234_567),
            .accept(timestampMs: 1_234_567)
        )

        TestRunner.group("Subagent and async task activity (section 13)")

        // Section 13, root cause 1: when the planner ends a turn to await a background command, a
        // timer or a subagent, Antigravity reports IDLE while not_fully_idle stays 1. Gating that
        // behind "Show background daemons" made live chats disappear from every surface.
        let awaitingCommand = AGYDerive.activeChatVisibility(
            status: "CASCADE_RUN_STATUS_IDLE",
            modAgeSeconds: 30,
            notFullyIdle: true,
            hasActiveSubagents: false,
            nonDaemonTaskCount: 1,
            daemonTaskCount: 0,
            allBackgroundTaskIdsCount: 1,
            includeBackgroundDaemons: false
        )
        TestRunner.check(
            "a chat waiting on an async command stays visible with daemons hidden",
            awaitingCommand.visible && awaitingCommand.hasActiveNonDaemonTask && !awaitingCommand.isDirectRunning
        )
        // Section 13: a true indefinite daemon is the one thing the setting is for.
        let daemonOnly = AGYDerive.activeChatVisibility(
            status: "CASCADE_RUN_STATUS_IDLE",
            modAgeSeconds: 30,
            notFullyIdle: true,
            hasActiveSubagents: false,
            nonDaemonTaskCount: 0,
            daemonTaskCount: 2,
            allBackgroundTaskIdsCount: 2,
            includeBackgroundDaemons: false
        )
        TestRunner.check("a daemon-only chat stays hidden by default", !daemonOnly.visible)
        TestRunner.check(
            "the same chat appears once background daemons are shown",
            AGYDerive.activeChatVisibility(
                status: "CASCADE_RUN_STATUS_IDLE", modAgeSeconds: 30, notFullyIdle: true,
                hasActiveSubagents: false, nonDaemonTaskCount: 0, daemonTaskCount: 2,
                allBackgroundTaskIdsCount: 2, includeBackgroundDaemons: true
            ).hasActiveDaemonTask
        )
        // Section 13, root cause 2 and 3: a running subagent keeps the parent alive, and a crashed
        // old row must never stick as running.
        TestRunner.check(
            "a running subagent keeps its parent chat visible",
            AGYDerive.activeChatVisibility(
                status: "CASCADE_RUN_STATUS_IDLE", modAgeSeconds: 30, notFullyIdle: false,
                hasActiveSubagents: true, nonDaemonTaskCount: 0, daemonTaskCount: 0,
                allBackgroundTaskIdsCount: 0, includeBackgroundDaemons: false
            ).visible
        )
        TestRunner.check(
            "a RUNNING row untouched for 13 hours is treated as crashed",
            !AGYDerive.activeChatVisibility(
                status: "CASCADE_RUN_STATUS_RUNNING", modAgeSeconds: 13 * 3600, notFullyIdle: false,
                hasActiveSubagents: false, nonDaemonTaskCount: 0, daemonTaskCount: 0,
                allBackgroundTaskIdsCount: 0, includeBackgroundDaemons: false
            ).visible
        )
        // Section 13: a chat whose transcript names no task at all but still reports not_fully_idle
        // is mid-turn on something the tail scanner did not reach. It is trusted for 3 hours only.
        TestRunner.check(
            "an unnamed recent task is trusted briefly",
            AGYDerive.activeChatVisibility(
                status: "CASCADE_RUN_STATUS_IDLE", modAgeSeconds: 600, notFullyIdle: true,
                hasActiveSubagents: false, nonDaemonTaskCount: 0, daemonTaskCount: 0,
                allBackgroundTaskIdsCount: 0, includeBackgroundDaemons: false
            ).visible
        )
        TestRunner.check(
            "the same unnamed task is dropped after 3 hours",
            !AGYDerive.activeChatVisibility(
                status: "CASCADE_RUN_STATUS_IDLE", modAgeSeconds: 4 * 3600, notFullyIdle: true,
                hasActiveSubagents: false, nonDaemonTaskCount: 0, daemonTaskCount: 0,
                allBackgroundTaskIdsCount: 0, includeBackgroundDaemons: false
            ).visible
        )

        // Section 13: the task list itself is filtered by `manage_task(kill)` reports and by a
        // per-kind staleness bound before it ever reaches the phase decision.
        let probes = [
            AGYDerive.LaunchedTaskProbe(isDaemon: false, ageSeconds: 42, maxExpectedAge: 900),
            AGYDerive.LaunchedTaskProbe(isDaemon: false, ageSeconds: 4_000, maxExpectedAge: 900),
            AGYDerive.LaunchedTaskProbe(isDaemon: true, ageSeconds: 3_600, maxExpectedAge: 86_400),
            AGYDerive.LaunchedTaskProbe(isDaemon: false, ageSeconds: 10, maxExpectedAge: 900)
        ]
        let split = AGYDerive.partitionActiveTasks(tasks: probes, finished: [false, false, false, true])
        TestRunner.equal("only the live non-daemon task survives", split.nonDaemon, [0])
        TestRunner.equal("the live daemon is kept apart", split.daemon, [2])
    }
}
