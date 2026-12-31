import CryptoKit
import Foundation

/// Request checks of the phone bridge that need no server: the LAN signature and the memory of
/// already answered sends. Pure, so `make test-swift` covers them.
enum BridgeRequestSignature {
    /// The phone and Watch compute the same value in
    /// `antigravity-watch/Shared/Logic/BridgeRequestSignature.swift`. Both suites check
    /// `tests/fixtures/request_signatures.json`.
    static func hex(method: String, path: String, timestamp: String, nonce: String, token: String) -> String {
        let canonicalPath = path.removingPercentEncoding ?? path
        let message = "agy-v1:\(method.uppercased()):\(canonicalPath):\(timestamp):\(nonce)"
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(token.utf8))
        )
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}

/// Remembers recent `Idempotency-Key` values, so a send that the phone repeats over another route
/// runs once and every copy gets the first result, even while the first is still running.
///
/// Successful results are kept, and so are the ones that say the message may have arrived anyway.
/// After any other failure the same key runs again, because that is what the Retry button is for. The memory does not survive a HUD restart, and the cloud bridge keeps its
/// own: a message that reached both runtimes cannot be recognized here.
struct IdempotencyLedger<Response> {
    enum Admission {
        /// First time: run it, then call `finish`.
        case run
        /// Done already.
        case replay(Response)
        /// Still running: the callback fires from `finish`.
        case joined
    }

    private struct Entry {
        let action: String
        var response: Response?
        var finishedAt: Date?
        var waiters: [(Response) -> Void] = []
    }

    let lifetime: TimeInterval
    let capacity: Int
    private var entries: [String: Entry] = [:]

    init(lifetime: TimeInterval = 600, capacity: Int = 256) {
        self.lifetime = lifetime
        self.capacity = capacity
    }

    var count: Int { entries.count }

    /// `nil` when the request carries no usable key, which is every app build before this one.
    static func scope(method: String, path: String, key: String?) -> (id: String, action: String)? {
        guard method == "POST", let key, (8...128).contains(key.utf8.count),
              key.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
        // `<action>.<part>`: the files of one message are separate requests of one action.
        let action = key.split(separator: ".", maxSplits: 1).first.map(String.init) ?? key
        return ("\(path)\n\(key)", action)
    }

    mutating func admit(
        id: String,
        action: String,
        now: Date = Date(),
        waiter: @escaping (Response) -> Void
    ) -> Admission {
        entries = entries.filter { _, entry in
            entry.finishedAt.map { now.timeIntervalSince($0) < lifetime } ?? true
        }
        if let entry = entries[id] {
            if let response = entry.response { return .replay(response) }
            entries[id]?.waiters.append(waiter)
            return .joined
        }
        entries[id] = Entry(action: action)
        return .run
    }

    /// Returns the callbacks of the repeats that arrived meanwhile.
    mutating func finish(id: String, response: Response, succeeded: Bool, now: Date = Date()) -> [(Response) -> Void] {
        guard let entry = entries[id] else { return [] }
        if succeeded {
            entries[id] = Entry(action: entry.action, response: response, finishedAt: now)
            while entries.count > capacity,
                  let oldest = entries.filter({ $0.value.finishedAt != nil })
                    .min(by: { ($0.value.finishedAt ?? now) < ($1.value.finishedAt ?? now) }) {
                entries[oldest.key] = nil
            }
        } else {
            // A failed last file also spends the files staged before it, so a retry has to stage them again.
            entries = entries.filter { key, other in
                key != id && (other.action != entry.action || other.finishedAt == nil)
            }
        }
        return entry.waiters
    }

    /// Field of a failed answer when nobody can say whether the message got through. Running such a
    /// request again for a repeat over another route could send it twice.
    static var mayHaveArrivedField: String { "mayHaveArrived" }

    /// Whether a repeat gets this answer instead of a second run.
    static func isSettled(status: Int, body: Data) -> Bool {
        if isSuccess(status: status, body: body) { return true }
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        return (object?[mayHaveArrivedField] as? Bool) == true
    }

    /// `{"ok": false}` with status 200 is a failure too.
    static func isSuccess(status: Int, body: Data) -> Bool {
        guard (200..<300).contains(status) else { return false }
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        return (object?["ok"] as? Bool) != false
    }
}
