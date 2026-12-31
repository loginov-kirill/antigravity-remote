import Foundation

// Entry point for `make -C antigravity-hud test` (and `make test-swift` at the repo root).
//
// The runner compiles `src/DerivationCore.swift` together with these files and nothing else, so it
// starts in well under a second, needs no Xcode project, no SwiftPM manifest and no network, and
// can never touch the running HUD, Antigravity's SQLite store or anybody's home directory.
print("Antigravity Remote pure-logic suite")
print("fixtures: \(Fixtures.directory)")

OutcomeExtractionTests.run()
TranscriptParsingTests.run()
ClaudeCodeStatusTests.run()
FeedAndSyncTests.run()
AssistantTurnTests.run()
QuestionIdentityTests.run()

TestRunner.summarize()
