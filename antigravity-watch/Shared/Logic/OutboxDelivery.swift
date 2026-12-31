import Foundation

/// Where an unsent message may already be, and the key it was sent with.
///
/// A message in doubt stays with one runtime, because only that runtime can recognise the key. The
/// person may still decide to send it to the cloud, which is a new action with a new key.
public struct OutboxPin: Equatable, Sendable {
    public var key: String
    /// `nil` when nothing is in doubt and any route may be tried.
    public var runtime: BridgeRuntime?

    public init(key: String, runtime: BridgeRuntime?) {
        self.key = key
        self.runtime = runtime
    }

    public static func forCloud(key: String = UUID().uuidString) -> OutboxPin {
        OutboxPin(key: key, runtime: .cloud)
    }

    /// What to keep after a failed "Send to cloud". A cloud that never got the message, or refused it,
    /// leaves the first doubt as it was, so a later Retry repeats the first action and not a third one.
    public func afterFailedCloudSend(cloudPin: OutboxPin, cloudMayHaveIt: Bool) -> OutboxPin {
        cloudMayHaveIt ? cloudPin : self
    }

    /// Only a message the Mac may have needs the offer, and only while the Mac is not the one answering.
    public func offersCloud(isCloudAllowed: Bool, isConnectedToMac: Bool) -> Bool {
        runtime == .mac && isCloudAllowed && !isConnectedToMac
    }

    /// Whether the runtime that answers now is one this message may go to.
    public func canRetry(on connected: BridgeRuntime) -> Bool {
        runtime == nil || runtime == connected
    }
}

/// The line under a message that did not get through.
public enum OutboxNotice {
    /// The pin is saved before the request starts, so after a crash nobody knows whether it left.
    public static let interrupted = "The app closed while sending. This message may or may not have gone out, check the chat first."

    public static let cloudWarning = "Your Mac may already have this message. If it does, it will run twice: once on the Mac and once in the cloud."

    public static func text(pinnedTo runtime: BridgeRuntime?, reason: String?, isConnected: Bool) -> String {
        var reason = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let runtime else {
            if isConnected, reason.isEmpty || reason.hasPrefix("Cannot reach") { return "Not sent · back online" }
            return "Not sent · \(reason.isEmpty ? "Cannot reach Mac" : reason)"
        }
        if reason == interrupted || SendDoubt.isExplained(in: reason) { return reason }
        while reason.hasSuffix(".") { reason.removeLast() }
        let doubt = SendDoubt.text(runtime, reachedNow: true)
        return reason.isEmpty ? doubt : "\(reason). \(doubt)"
    }
}
