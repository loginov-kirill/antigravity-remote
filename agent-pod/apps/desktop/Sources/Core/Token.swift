import Foundation

/// Wraps the pairing token so it cannot end up in a log line or a debugger dump by accident.
struct Secret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let value: String

    init(_ value: String) {
        self.value = value
    }

    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: []) }
}

enum TokenError: Error, Equatable {
    case missing
    case unreadable
    case malformed
}

/// Reads the pairing token the daemon keeps in its data directory. Nothing is ever written.
enum TokenStore {
    private struct TokenFile: Decodable {
        let token: String
    }

    static func read(from file: URL) throws -> Secret {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw TokenError.missing
        } catch {
            throw TokenError.unreadable
        }
        guard let parsed = try? JSONDecoder().decode(TokenFile.self, from: data), isWellFormed(parsed.token) else {
            throw TokenError.malformed
        }
        return Secret(parsed.token)
    }

    /// Same rule as the daemon: 32 random bytes, lowercase hex.
    static func isWellFormed(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }
}

/// Removes anything that looks like a pairing token from text that is about to be shown or logged.
enum Redactor {
    static func redact(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        var run = ""
        func flush() {
            output += run.count >= 32 ? "<redacted>" : run
            run = ""
        }
        for character in text {
            if character.isASCII, character.isHexDigit {
                run.append(character)
            } else {
                flush()
                output.append(character)
            }
        }
        flush()
        return output
    }
}
