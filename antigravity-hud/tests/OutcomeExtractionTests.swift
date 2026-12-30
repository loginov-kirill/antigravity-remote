import Foundation

/// TL;DR and Action Needed extraction from agent output.
/// Guards LESSONS_LEARNED section 32 and commit e5c443d: completed chats used to show a generic
/// "Done" label, and once the callouts were parsed the first draft happily pasted source
/// filenames, absolute paths, commit hashes and `N/N tests` counters into the card.
enum OutcomeExtractionTests {
    static func run() {
        TestRunner.group("TL;DR and Action Needed extraction (section 32, commit e5c443d)")

        let summaryDoc = Fixtures.text("final_summary.md")
        let outcome = AGYDerive.extractScannableOutcome(from: summaryDoc)

        // Section 32: the quote-boxed `> **TL;DR:**` shape is what every final reply uses, so it has
        // to survive the leading `>`, the bold markers and the colon in one pass.
        TestRunner.equal(
            "explicit TL;DR callout wins, with path, branch and test noise stripped",
            outcome.summary ?? "<nil>",
            "Shipped the offline queue, 1,240 pending writes now drain in ~9s"
        )

        // Section 32: a thousands separator is a business number, not developer noise. It stays.
        TestRunner.check(
            "thousands separator survives the humanizer",
            (outcome.summary ?? "").contains("1,240")
        )

        TestRunner.equal(
            "От тебя callout becomes the action line",
            outcome.actionNeeded ?? "<nil>",
            "Open the app once on Wi-Fi so the first drain runs."
        )

        // Section 32: the scan walks the whole 32 KB tail, so a fenced block that merely talks about
        // a TL;DR must not be mistaken for the reply's own callout.
        TestRunner.check(
            "fenced code block never supplies the summary",
            !(outcome.summary ?? "").lowercased().contains("decoy")
        )

        let legacy = AGYDerive.extractScannableOutcome(from: Fixtures.text("legacy_reply.md"))
        // Section 32: historical chats predate the callout convention, so the fallback picks the
        // first substantive sentence and skips a bare heading label.
        TestRunner.equal(
            "legacy reply falls back to the first substantive line, not the heading",
            legacy.summary ?? "<nil>",
            "Migrated the bridge to the permanent named tunnel."
        )

        // Section 32: `Action: none` is the agent saying there is nothing to do. Rendering an empty
        // orange action pill for it is worse than rendering none.
        TestRunner.check("empty action values resolve to nil", legacy.actionNeeded == nil, "\(legacy.actionNeeded ?? "")")

        // Section 32: `/Users/...` is pure noise on a phone card. Only the basename carries meaning.
        // The user name below is synthetic: the suite never reads a real home directory.
        TestRunner.equal(
            "absolute path collapses to its basename",
            AGYDerive.humanizeOutcomeSummary("Fixed the counter in /Users/example/Projects/demo/Counter.swift and shipped it"),
            "Fixed the counter and shipped it"
        )

        // Section 32: commit hashes and `N/N tests ok` trailers inside parentheses are CI noise.
        TestRunner.equal(
            "commit hash and test counter are dropped from a parenthetical",
            AGYDerive.humanizeOutcomeSummary("Queue drains offline writes (commit 570e10a, 47/47 tests ok)"),
            "Queue drains offline writes"
        )

        // Section 32: a branch name tells the director nothing. The escaped dollar does matter.
        TestRunner.equal(
            "branch mention is dropped and an escaped dollar is unescaped",
            AGYDerive.humanizeOutcomeSummary("Burn rate is \\$2,293/mo in branch feat/quota-gauge"),
            "Burn rate is $2,293/mo"
        )

        // Section 32: inline code and markdown links are read aloud on the watch, so the delimiters
        // and the URL have to go while the label stays.
        TestRunner.equal(
            "inline code unwraps and a link keeps only its label",
            AGYDerive.cleanInlineMarkdownForPreview("Opened the [preview](https://example.invalid/p/1) with `make phone-status`"),
            "Opened the preview with make phone-status"
        )

        // Section 32: the preview is one line in a fixed-width card. Long replies get cut on a word
        // boundary with an ellipsis rather than mid-word.
        let long = String(repeating: "alpha beta ", count: 40)
        let clipped = AGYDerive.cleanInlineMarkdownForPreview(long, maxChars: 60)
        TestRunner.check(
            "long preview is clipped on a word boundary",
            clipped.count <= 63 && clipped.hasSuffix("...") && !clipped.contains("alph."),
            "got \(clipped.count) chars: \(clipped)"
        )

        // Section 32: "TL;DR" alone on its own line with the text underneath is a shape agents use
        // too, and it used to yield an empty summary.
        let twoLine = AGYDerive.extractScannableOutcome(from: "**TL;DR**\nThe watch complication is live again.\n")
        TestRunner.equal(
            "standalone TL;DR header takes the next line",
            twoLine.summary ?? "<nil>",
            "The watch complication is live again."
        )

        // Section 32 is cross-engine: Claude Code transcripts carry the same callouts in the last
        // assistant message, parsed by a second, simpler extractor that must agree with the first.
        let objs = Fixtures.jsonlObjects("claude_photo_session.jsonl")
        let lastAssistant = objs
            .filter { ($0["type"] as? String) == "assistant" }
            .compactMap { ($0["message"] as? [String: Any]).flatMap { AGYDerive.extractAssistantVisibleText(from: $0) } }
            .last
        let callouts = AGYDerive.extractOutcomeCallouts(from: lastAssistant)
        TestRunner.equal(
            "Claude Code assistant tail yields the same TL;DR",
            callouts.summary ?? "<nil>",
            "The phone runs build 418, two behind the Mac."
        )
        TestRunner.equal(
            "Claude Code assistant tail yields the Action line",
            callouts.action ?? "<nil>",
            "Unlock the phone so the installer can attach."
        )
    }
}
