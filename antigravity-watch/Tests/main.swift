import Foundation

// Entry point for `make test-apps` at the repo root.
//
// The runner compiles every `Shared/Logic/*.swift` file and `AntigravityWatch/Models.swift` together
// with these files and nothing else, so it needs no Xcode test target, no simulator and no network.
// To add a suite, put `Tests/<Name>Tests.swift` next to this file and add its line below.
print("\(ProductName.display) iPhone and Watch pure-logic suite")
print("fixtures: \(Fixtures.directory)")

PairingTests.run()
SendDeliveryTests.run()
OutboxDeliveryTests.run()
RequestSignatureTests.run()
SnapshotOrderTests.run()
StatusDecodingTests.run()
ApprovalTests.run()
ProductNameTests.run()
TabletSplitWidthTests.run()
ChatTextScaleTests.run()
ProjectLaunchPresetTests.run()
DroppedFileNameTests.run()
DroppedTextTests.run()
DashboardChatOrderTests.run()
ChromeShotTests.run()
ShotMarkupTests.run()

TestRunner.summarize()
