import Foundation

// Entry point for `make -C antigravity-hud test` (and `make test-swift` at the repo root).
//
// The runner compiles the sources listed as `TEST_UNDER_TEST` in the Makefile together with these
// files and nothing else, so it needs no Xcode project, no SwiftPM manifest and no network, and can
// never touch the running HUD, Antigravity's SQLite store or anybody's home directory.
print("\(ProductName.notchApp) pure-logic suite")
print("fixtures: \(Fixtures.directory)")

OutcomeExtractionTests.run()
TranscriptParsingTests.run()
ClaudeCodeStatusTests.run()
FeedAndSyncTests.run()
AssistantTurnTests.run()
InjectedScriptTests.run()
BridgeRequestTests.run()
PodLinkTests.run()
PodSessionTests.run()
SessionSupervisorTests.run()
QuestionIdentityTests.run()
ProductNameTests.run()
ChromeWindowListTests.run()
PageEditTests.run()

TestRunner.summarize()
