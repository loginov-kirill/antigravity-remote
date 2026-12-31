import CryptoKit
import Foundation

/// Delivering one user action exactly once over several routes.
///
/// The Mac answers on the local network, on Tailscale and through the tunnel, and all three reach the
/// same HUD, which remembers `Idempotency-Key` for ten minutes and answers a repeat with the first
/// result. The cloud is a different runtime with its own memory, so nothing can deduplicate a message
/// the Mac received and the cloud got again. The client avoids that case instead: once a request may
/// have arrived somewhere, the action stays with that runtime.
public enum BridgeRuntime: String, Codable, Sendable {
    case mac
    case cloud
}

public enum SendOutcome: Sendable {
    case answered(Data, HTTPURLResponse)
    /// The server cannot have seen the whole request, so any other route is safe.
    case notDelivered
    /// The request left this device in full and no answer came back.
    case unconfirmed
}

/// What to say when a message may have arrived somewhere.
public enum SendDoubt {
    private static let core = "may already have this message"

    /// `reachedNow` is false when the doubt is left over from an earlier try and this one got nowhere.
    public static func text(_ runtime: BridgeRuntime, reachedNow: Bool) -> String {
        let place = runtime == .mac ? "Your Mac" : "The cloud"
        if reachedNow { return "\(place) \(core). Check the chat before sending it again." }
        let target = runtime == .mac ? "your Mac" : "the cloud"
        return "Cannot reach \(target) now. It \(core) from an earlier try, check the chat first."
    }

    static func isExplained(in text: String) -> Bool { text.contains(core) }
}

/// One tap on Send, however many requests it takes. Used by one task at a time.
public final class SendAction: @unchecked Sendable {
    public static let headerField = "Idempotency-Key"

    public let key: String
    /// The only runtime this action may still go to, because it may have arrived there already.
    public private(set) var onlyRuntime: BridgeRuntime?
    /// The runtime that gave the final answer.
    public private(set) var answeredBy: BridgeRuntime?
    public private(set) var isUnconfirmed: Bool
    /// False while the doubt comes only from an earlier try.
    private var reachedNow = false
    fileprivate var fingerprint: String?

    /// `key` is `<action>` or `<action>.<part>`. The servers forget all parts of an action when one
    /// of them fails, so a retry stages its files again.
    public init(key: String = UUID().uuidString, onlyRuntime: BridgeRuntime? = nil, isUnconfirmed: Bool = false) {
        self.key = key
        self.onlyRuntime = onlyRuntime
        self.isUnconfirmed = isUnconfirmed
    }

    public func mayTry(_ runtime: BridgeRuntime) -> Bool {
        onlyRuntime == nil || onlyRuntime == runtime
    }

    public func record(_ outcome: SendOutcome, from runtime: BridgeRuntime) {
        switch outcome {
        case .answered:
            answeredBy = runtime
            isUnconfirmed = false
        case .unconfirmed:
            onlyRuntime = runtime
            isUnconfirmed = true
            reachedNow = true
        case .notDelivered:
            break
        }
    }

    /// Shaped like a server error, so every caller shows it without a special case.
    public var unconfirmedAnswer: (data: Data, http: HTTPURLResponse)? {
        guard isUnconfirmed, let onlyRuntime else { return nil }
        let body = ["ok": false, "error": SendDoubt.text(onlyRuntime, reachedNow: reachedNow)] as [String: Any]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: "http://localhost/"),
              let http = HTTPURLResponse(url: url, statusCode: 504, httpVersion: nil, headerFields: nil) else { return nil }
        return (data, http)
    }
}

public enum SendRoute {
    /// Requests that start a turn or add to one. Repeating any other request changes nothing.
    public static func isSend(_ pathAndQuery: String) -> Bool {
        let pieces = pathAndQuery.split(separator: "?", maxSplits: 1)
        if pieces.count == 2, pieces[1].split(separator: "&").contains("transcribeOnly=1") { return false }
        let path = (pieces.first ?? "").split(separator: "/").map(String.init)
        if path == ["api", "walk-talk", "turn"] || path == ["api", "chat", "new"] { return true }
        guard path.count == 4, path[0] == "api", path[1] == "chat" else { return false }
        return ["send", "voice", "upload", "handoff", "retry"].contains(path[3])
    }
}

/// Keeps the key of an action that ended without an answer, so pressing Send again on the same
/// content repeats that action instead of starting a second one.
public final class SendActionMemory: @unchecked Sendable {
    public static let lifetime: TimeInterval = 180

    private struct Entry {
        let key: String
        let runtime: BridgeRuntime?
        let at: Date
    }

    private let lock = NSLock()
    private var open: [String: Entry] = [:]

    public init() {}

    public func action(pathAndQuery: String, body: Data?, now: Date = Date()) -> SendAction? {
        guard SendRoute.isSend(pathAndQuery) else { return nil }
        let fingerprint = Self.fingerprint(pathAndQuery: pathAndQuery, body: body ?? Data())
        lock.lock()
        defer { lock.unlock() }
        open = open.filter { now.timeIntervalSince($0.value.at) < Self.lifetime }
        let action = open[fingerprint].map {
            SendAction(key: $0.key, onlyRuntime: $0.runtime, isUnconfirmed: true)
        } ?? SendAction()
        action.fingerprint = fingerprint
        return action
    }

    public func settle(_ action: SendAction, now: Date = Date()) {
        guard let fingerprint = action.fingerprint else { return }
        lock.lock()
        defer { lock.unlock() }
        open[fingerprint] = action.isUnconfirmed
            ? Entry(key: action.key, runtime: action.onlyRuntime, at: now)
            : nil
    }

    /// Key order in a JSON body is not stable, and a file is identified well enough by its size and ends.
    static func fingerprint(pathAndQuery: String, body: Data) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(pathAndQuery)\n\(body.count)\n".utf8))
        if body.count < 262_144,
           let object = try? JSONSerialization.jsonObject(with: body),
           let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            hash.update(data: sorted)
        } else {
            hash.update(data: body.prefix(65_536))
            hash.update(data: body.suffix(65_536))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// How long to wait on one route.
public struct SendBudget: Equatable, Sendable {
    /// Silence allowed once the request is on its way.
    public let answer: TimeInterval
    /// Give up earlier when no byte of the body has left by then: that route is dead, and leaving it
    /// is safe.
    public let connect: TimeInterval?

    public static func forSend(
        timeout: TimeInterval,
        isLAN: Bool,
        isUpload: Bool,
        hasNextMacRoute: Bool,
        hasNextRoute: Bool
    ) -> SendBudget {
        // The last route to the Mac gets the whole timeout: after a full send nothing else may be tried.
        let answer = hasNextMacRoute ? min(timeout, isUpload ? (isLAN ? 25 : timeout) : 8) : timeout
        guard hasNextRoute else { return SendBudget(answer: answer, connect: nil) }
        let connect: TimeInterval? = isLAN ? (isUpload ? 6 : 2.5) : (isUpload ? nil : 7.5)
        return SendBudget(answer: answer, connect: connect)
    }
}

/// One route for one request.
public struct SendHop: Sendable {
    public var request: URLRequest
    public let runtime: BridgeRuntime
    public let session: URLSession
    public let connectDeadline: TimeInterval?

    public init(request: URLRequest, runtime: BridgeRuntime, session: URLSession, connectDeadline: TimeInterval? = nil) {
        self.request = request
        self.runtime = runtime
        self.session = session
        self.connectDeadline = connectDeadline
    }
}

public struct SendReport: Sendable {
    /// Index into the hops, or `nil` when none of them answered.
    public var answeredHop: Int?
    public var answer: (data: Data, http: HTTPURLResponse)?
    public var failedHops: [Int] = []
}

public enum SendDelivery {
    public typealias Attempt = @Sendable (SendHop) async -> SendOutcome

    /// Tries the hops in order. With an `action`, every request carries its key, and the runtime rule
    /// of `SendAction` applies. Without one, the request is safe to repeat anywhere.
    public static func run(
        _ hops: [SendHop],
        action: SendAction?,
        attempt: Attempt = SendTransport.attempt
    ) async -> SendReport {
        var report = SendReport()
        for (index, hop) in hops.enumerated() {
            if let action, !action.mayTry(hop.runtime) { continue }
            var keyed = hop
            if let action {
                keyed.request.setValue(action.key, forHTTPHeaderField: SendAction.headerField)
            }
            let outcome = await attempt(keyed)
            action?.record(outcome, from: hop.runtime)
            if case .answered(let data, let http) = outcome {
                report.answeredHop = index
                report.answer = (data, http)
                return report
            }
            report.failedHops.append(index)
        }
        return report
    }
}

public enum SendTransport {
    /// 502, 503 and 530 come from the tunnel edge when nothing listens behind it. 504 means the edge
    /// passed the request on and gave up waiting.
    static func outcome(data: Data, http: HTTPURLResponse) -> SendOutcome {
        switch http.statusCode {
        case 502, 503, 530: return .notDelivered
        case 504: return .unconfirmed
        default: return .answered(data, http)
        }
    }

    @Sendable
    public static func attempt(_ hop: SendHop) async -> SendOutcome {
        let probe = SendProbe()
        let work = Task { try await hop.session.data(for: hop.request, delegate: probe) }
        let watchdog = hop.connectDeadline.map { deadline in
            Task {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                if !Task.isCancelled, !probe.hasStarted { work.cancel() }
            }
        }
        defer { watchdog?.cancel() }
        do {
            let (data, response) = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            guard let http = response as? HTTPURLResponse else { return .unconfirmed }
            return outcome(data: data, http: http)
        } catch {
            return probe.sentEverything ? .unconfirmed : .notDelivered
        }
    }
}

/// Tells a dead route from a silent server. The error code cannot: both end in a timeout.
private final class SendProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var finished = false

    var hasStarted: Bool { lock.withLock { started } }
    var sentEverything: Bool { lock.withLock { finished } }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        lock.withLock {
            started = true
            if totalBytesExpectedToSend > 0, totalBytesSent >= totalBytesExpectedToSend { finished = true }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard metrics.transactionMetrics.contains(where: { $0.requestEndDate != nil }) else { return }
        lock.withLock { finished = true }
    }
}
