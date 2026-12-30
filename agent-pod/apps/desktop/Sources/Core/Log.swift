import Foundation
import os

/// One place for log lines: the unified log (subsystem dev.pod.desktop) and standard output.
/// Every message passes through the redactor, so a token can never be written by accident.
enum Log {
    static let subsystem = "dev.pod.desktop"
    private static let logger = Logger(subsystem: subsystem, category: "app")

    static func info(_ message: String) {
        let safe = Redactor.redact(message)
        logger.notice("\(safe, privacy: .public)")
        emit(safe)
    }

    static func error(_ message: String) {
        let safe = Redactor.redact(message)
        logger.error("\(safe, privacy: .public)")
        emit("error: \(safe)")
    }

    private static func emit(_ line: String) {
        print("[pod] \(line)")
        fflush(stdout)
    }
}
