import Foundation

/// Decides whether a status snapshot is newer than the one on screen. Polling and the live stream
/// answer in any order, and a restarted server starts counting `seq` from 1 again.
public struct ServerSnapshotOrder {
    public private(set) var lastSeq: Int64?
    public private(set) var lastTimestamp: Date?

    public init() {}

    public mutating func reset() { self = ServerSnapshotOrder() }

    public mutating func accept(seq: Int64?, timestamp: Date?) -> Bool {
        // If the Mac server restarted, seq resets to 1 while the timestamp jumps ahead.
        if let timestamp, let lastTimestamp, timestamp.timeIntervalSince(lastTimestamp) >= 1.0 {
            self.lastTimestamp = timestamp
            if let seq { lastSeq = seq }
            return true
        }

        if let seq, let lastSeq {
            guard seq >= lastSeq else { return false }
            self.lastSeq = seq
            if let timestamp {
                lastTimestamp = lastTimestamp.map { max($0, timestamp) } ?? timestamp
            }
            return true
        }

        if let timestamp {
            if let lastTimestamp, timestamp < lastTimestamp.addingTimeInterval(-0.05) { return false }
            lastTimestamp = timestamp
        }
        if let seq { lastSeq = seq }
        return true
    }
}
