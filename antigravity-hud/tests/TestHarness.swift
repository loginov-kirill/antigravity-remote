import Foundation

/// Minimal assertion harness for the pure-logic suite.
///
/// Deliberately not XCTest: the runner is compiled by `swiftc` exactly the way the Makefile builds
/// the app, so it needs no Xcode project, no SwiftPM manifest, no test bundle host and no network.
/// It prints one line per case and exits non-zero on the first failing suite.
enum TestRunner {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failures: [String] = []
    nonisolated(unsafe) private static var currentGroup = ""

    static func group(_ name: String) {
        currentGroup = name
        print("\n\(name)")
    }

    static func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
            print("  ok   \(name)")
        } else {
            let d = detail()
            failures.append("\(currentGroup) > \(name)\(d.isEmpty ? "" : ": \(d)")")
            print("  FAIL \(name)\(d.isEmpty ? "" : " -> \(d)")")
        }
    }

    static func equal<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
        check(name, actual == expected, "expected \(expected), got \(actual)")
    }

    static func summarize() -> Never {
        let total = passed + failures.count
        print("\n----------------------------------------")
        if failures.isEmpty {
            print("\(total) cases, \(passed) passed, 0 failed")
            exit(0)
        }
        print("\(total) cases, \(passed) passed, \(failures.count) failed")
        for f in failures {
            print("  - \(f)")
        }
        exit(1)
    }
}

/// Fixtures live next to the test sources. The Makefile passes the directory in so the runner
/// never guesses, and never touches anything outside the repository.
enum Fixtures {
    static let directory: String = {
        if let env = ProcessInfo.processInfo.environment["AGY_TEST_FIXTURES"], !env.isEmpty {
            return env
        }
        return FileManager.default.currentDirectoryPath + "/tests/fixtures"
    }()

    static func text(_ name: String) -> String {
        let path = "\(directory)/\(name)"
        guard let data = FileManager.default.contents(atPath: path),
              let s = String(data: data, encoding: .utf8) else {
            print("  FAIL missing fixture \(path)")
            exit(2)
        }
        return s
    }

    /// Non-empty lines of a `.jsonl` fixture.
    static func jsonlLines(_ name: String) -> [String] {
        text(name).components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    static func jsonlObjects(_ name: String) -> [[String: Any]] {
        jsonlLines(name).compactMap {
            guard let d = $0.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
    }
}
