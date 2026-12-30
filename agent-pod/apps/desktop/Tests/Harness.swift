import Foundation

/// A very small test harness, so the tests build with swiftc alone.
@MainActor
enum Check {
    static var checks = 0
    static var failures = 0

    static func section(_ name: String) {
        print("- \(name)")
    }

    static func that(_ condition: Bool, _ message: String, line: UInt = #line) {
        checks += 1
        guard !condition else { return }
        failures += 1
        print("  FAIL (line \(line)): \(message)")
    }

    static func equal<Value: Equatable>(_ actual: Value, _ expected: Value, _ message: String, line: UInt = #line) {
        that(actual == expected, "\(message): got \(actual), expected \(expected)", line: line)
    }

    static func throwsError<Value, Failure: Error & Equatable>(
        _ expected: Failure,
        _ message: String,
        line: UInt = #line,
        _ body: () throws -> Value
    ) {
        do {
            _ = try body()
            that(false, "\(message): nothing was thrown", line: line)
        } catch let error as Failure {
            equal(error, expected, message, line: line)
        } catch {
            that(false, "\(message): unexpected error \(error)", line: line)
        }
    }
}

/// A scratch folder under the system temp directory, removed when the tests end.
/// The tests never touch the real data directory of the daemon.
struct Scratch {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pod-desktop-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
