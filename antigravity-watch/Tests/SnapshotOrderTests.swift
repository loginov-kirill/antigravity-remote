import Foundation

/// Which status snapshot wins (`Shared/Logic/ServerSnapshotOrder.swift`).
enum SnapshotOrderTests {
    static func run() {
        TestRunner.group("Server snapshot order")
        let t0 = Date(timeIntervalSince1970: 1_798_632_400)
        var order = ServerSnapshotOrder()
        func accept(_ seq: Int64?, _ seconds: TimeInterval?) -> Bool {
            order.accept(seq: seq, timestamp: seconds.map { t0.addingTimeInterval($0) })
        }
        TestRunner.check("the first one", accept(10, 0))
        TestRunner.check("a newer one", accept(11, 0.4))
        TestRunner.check("not an older one that arrives late", !accept(10, 0.2))
        TestRunner.check("the same one again", accept(11, 0.4))
        TestRunner.check("a restarted server that counts from 1", accept(1, 5))
        TestRunner.check("not a leftover from before the restart", !accept(0, 0.4))
        TestRunner.equal("a clock step back keeps the latest time", accept(2, 3) ? order.lastTimestamp : nil, t0.addingTimeInterval(5))

        order.reset()
        TestRunner.check("anything after switching runtimes", accept(1, -500))

        order.reset()
        TestRunner.check("without seq the time decides", accept(nil, 0) && accept(nil, 0.5) && !accept(nil, 0.3))
        TestRunner.check("without both there is nothing to compare", accept(nil, nil))
    }
}
