import Foundation

/// Flags that change how the process runs, as opposed to where the daemon lives.
struct LaunchOptions: Sendable, Equatable {
    /// Run the command-line checks and exit, without creating a window.
    var selfTest = false
    /// Self-test only: start the daemon when nothing answers, and stop it afterwards.
    var spawnDaemon = false
    /// Start in the menu bar without showing the main window.
    var startHidden = false
    /// Session to show in the web app once the page is ready.
    var initialSessionId: String?
    var showHelp = false
    var showVersion = false
}

enum ConfigError: Error, Equatable, CustomStringConvertible {
    case invalidPort(String)
    case missingValue(String)

    var description: String {
        switch self {
        case .invalidPort(let value):
            return "Invalid port \"\(value)\". Use a number between 1 and 65535."
        case .missingValue(let flag):
            return "\(flag) needs a value."
        }
    }
}

/// Where the daemon lives. Mirrors apps/server/src/core/config.ts.
struct PodConfig: Sendable, Equatable {
    static let defaultPort = 7717
    /// The daemon binds loopback only, and the web app is paired for this exact origin.
    static let loopbackHost = "127.0.0.1"
    /// Value of the PodRepoRoot key in the committed Info.plist template.
    static let repoRootPlaceholder = "__POD_REPO_ROOT__"

    var port: Int
    /// Private state directory of the daemon. Only token.json is ever read from it.
    var dataDirectory: URL
    /// Checkout to start the daemon from, when one is known.
    var repoRoot: URL?
    /// Where the output of a daemon started by this app is written.
    var logDirectory: URL

    var origin: URL {
        URL(string: "http://\(PodConfig.loopbackHost):\(port)")!
    }

    var tokenFile: URL {
        dataDirectory.appendingPathComponent("token.json", isDirectory: false)
    }

    var daemonLogFile: URL {
        logDirectory.appendingPathComponent("daemon.log", isDirectory: false)
    }

    func apiURL(_ path: String) -> URL {
        URL(string: "\(origin.absoluteString)/api/\(path)")!
    }

    /// The address that pairs the web app. It carries the token, so it must never be logged.
    func pairedURL(token: Secret) -> URL {
        URL(string: "\(origin.absoluteString)/#token=\(token.value)")!
    }

    /// Command-line arguments win over the environment, which wins over the defaults.
    static func resolve(
        arguments: [String],
        environment: [String: String],
        bundledRepoRoot: String?,
        homeDirectory: URL
    ) throws -> (config: PodConfig, options: LaunchOptions) {
        var options = LaunchOptions()
        var portText = environment["POD_PORT"]
        var homeText = environment["POD_HOME"]
        var repoText = environment["POD_REPO"]
        var logText = environment["POD_DESKTOP_LOG_DIR"]

        var index = 0
        func value(for flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ConfigError.missingValue(flag) }
            return arguments[index]
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--self-test": options.selfTest = true
            case "--spawn": options.spawnDaemon = true
            case "--hidden": options.startHidden = true
            case "--help", "-h": options.showHelp = true
            case "--version": options.showVersion = true
            case "--port": portText = try value(for: argument)
            case "--home": homeText = try value(for: argument)
            case "--repo": repoText = try value(for: argument)
            case "--log-dir": logText = try value(for: argument)
            case "--session": options.initialSessionId = try value(for: argument)
            default: break // Arguments added by the system or by debuggers are ignored.
            }
            index += 1
        }

        var port = defaultPort
        if let text = nonEmpty(portText) {
            guard let parsed = Int(text), (1...65535).contains(parsed) else {
                throw ConfigError.invalidPort(text)
            }
            port = parsed
        }

        let dataDirectory = nonEmpty(homeText).map(directoryURL)
            ?? homeDirectory.appendingPathComponent(".agent-pod", isDirectory: true)

        var repoRoot = nonEmpty(repoText).map(directoryURL)
        if repoRoot == nil, let bundled = nonEmpty(bundledRepoRoot), bundled != repoRootPlaceholder {
            repoRoot = directoryURL(bundled)
        }

        let logDirectory = nonEmpty(logText).map(directoryURL)
            ?? homeDirectory.appendingPathComponent("Library/Logs/Pod", isDirectory: true)

        let config = PodConfig(port: port, dataDirectory: dataDirectory, repoRoot: repoRoot, logDirectory: logDirectory)
        return (config, options)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func directoryURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }
}
