import Foundation

/// A message the Mac may already have (`Shared/Logic/OutboxDelivery.swift`).
/// Guards the defect where such a message waited for a sleeping Mac behind "Not sent, back online".
enum OutboxDeliveryTests {
    private static func notice(_ runtime: BridgeRuntime?, _ reason: String?, connected: Bool = true) -> String {
        OutboxNotice.text(pinnedTo: runtime, reason: reason, isConnected: connected)
    }

    private static func runNoticeTests() {
        TestRunner.group("What an unsent message says")
        let doubt = SendDoubt.text(.mac, reachedNow: true)
        TestRunner.equal("nothing in doubt, back online", notice(nil, "Cannot reach Mac"), "Not sent · back online")
        TestRunner.equal("nothing in doubt, still offline", notice(nil, nil, connected: false), "Not sent · Cannot reach Mac")
        TestRunner.equal("a refusal is not hidden", notice(nil, "File is too large"), "Not sent · File is too large")
        TestRunner.equal("the doubt is shown while the cloud is connected", notice(.mac, doubt), doubt)
        TestRunner.equal("another reason comes first", notice(.mac, "Cannot reach Mac"), "Cannot reach Mac. \(doubt)")
        TestRunner.equal("no reason stored", notice(.cloud, nil), SendDoubt.text(.cloud, reachedNow: true))
        TestRunner.equal("app killed while sending", notice(.mac, OutboxNotice.interrupted), OutboxNotice.interrupted)
        TestRunner.check("nothing in doubt is called sent or not sent", !notice(.mac, "Cannot reach Mac").contains("Not sent"))

        let retry = SendAction(key: "k", onlyRuntime: .mac, isUnconfirmed: true)
        retry.record(.notDelivered, from: .mac)
        let error = String(data: retry.unconfirmedAnswer?.data ?? Data(), encoding: .utf8) ?? ""
        TestRunner.check("a retry that got nowhere says so", error.contains("Cannot reach your Mac now"))
        TestRunner.check("and keeps the doubt", SendDoubt.isExplained(in: error))
    }

    private static func runCloudTests() {
        TestRunner.group("Send to cloud")
        let mac = OutboxPin(key: "first", runtime: .mac)
        TestRunner.check("offered while the Mac is away", mac.offersCloud(isCloudAllowed: true, isConnectedToMac: false))
        TestRunner.check("not while the Mac answers", !mac.offersCloud(isCloudAllowed: true, isConnectedToMac: true))
        TestRunner.check("not without a cloud", !mac.offersCloud(isCloudAllowed: false, isConnectedToMac: false))
        TestRunner.check("not when nothing is in doubt", !OutboxPin(key: "k", runtime: nil).offersCloud(isCloudAllowed: true, isConnectedToMac: false))
        TestRunner.check("the bar does not offer it on the cloud", !mac.canRetry(on: .cloud) && mac.canRetry(on: .mac))

        let cloud = OutboxPin.forCloud()
        TestRunner.check("a new key, for the cloud only", cloud.key != mac.key && cloud.runtime == .cloud)
        TestRunner.equal("a cloud that never got it changes nothing", mac.afterFailedCloudSend(cloudPin: cloud, cloudMayHaveIt: false), mac)
        TestRunner.equal("a silent cloud keeps the new key", mac.afterFailedCloudSend(cloudPin: cloud, cloudMayHaveIt: true), cloud)

        let action = SendAction(key: cloud.key, onlyRuntime: cloud.runtime)
        TestRunner.check("the Mac is left out", !action.mayTry(.mac) && action.mayTry(.cloud))
        action.record(.notDelivered, from: .cloud)
        TestRunner.check("a failed first try leaves no doubt", !action.isUnconfirmed)
    }

    static func run() {
        runNoticeTests()
        runCloudTests()
    }
}
