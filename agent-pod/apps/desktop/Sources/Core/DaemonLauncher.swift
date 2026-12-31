import Darwin
import Foundation

/// Everything needed to start the daemon, worked out before anything is spawned.
struct DaemonLaunchPlan: Sendable, Equatable {
    var shell: String
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: URL
    var logFile: URL
}

enum DaemonLaunchError: Error, Equatable {
    /// Neither POD_REPO nor the PodRepoRoot key of the bundle says where the checkout is.
    case repoNotConfigured
    case repoMissing(path: String)
    /// The checkout exists but lacks a file the start command needs.
    case repoIncomplete(path: String, missing: String)
    case spawnFailed(String)
}

enum DaemonLauncher {
    static let serverEntry = "apps/server/src/main.ts"
    static let runner = "node_modules/.bin/tsx"

    /// Run by the login shell, so `node` is found on the user's normal PATH. The values travel in
    /// the environment instead of the command text, which keeps quoting out of the picture, and
    /// `env` sets the port and data directory after the shell profile has run.
    static let command =
        #"cd "$POD_DESKTOP_REPO" && exec env POD_PORT="$POD_DESKTOP_PORT" POD_HOME="$POD_DESKTOP_HOME" "#
        + "node \(runner) \(serverEntry)"

    static func plan(config: PodConfig, environment: [String: String]) throws -> DaemonLaunchPlan {
        guard let repo = config.repoRoot else { throw DaemonLaunchError.repoNotConfigured }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: repo.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DaemonLaunchError.repoMissing(path: repo.path)
        }
        for required in [serverEntry, runner] {
            guard FileManager.default.fileExists(atPath: repo.appendingPathComponent(required).path) else {
                throw DaemonLaunchError.repoIncomplete(path: repo.path, missing: required)
            }
        }
        var childEnvironment = environment
        childEnvironment["POD_DESKTOP_REPO"] = repo.path
        childEnvironment["POD_DESKTOP_PORT"] = String(config.port)
        childEnvironment["POD_DESKTOP_HOME"] = config.dataDirectory.path
        return DaemonLaunchPlan(
            shell: loginShell(environment: environment),
            arguments: ["-lc", command],
            environment: childEnvironment,
            workingDirectory: repo,
            logFile: config.daemonLogFile
        )
    }

    /// The user's shell: SHELL, then the account's shell, then zsh.
    static func loginShell(environment: [String: String]) -> String {
        if let shell = environment["SHELL"], isUsableShell(shell) { return shell }
        if let entry = getpwuid(getuid()), let raw = entry.pointee.pw_shell {
            let shell = String(cString: raw)
            if isUsableShell(shell) { return shell }
        }
        return "/bin/zsh"
    }

    private static func isUsableShell(_ path: String) -> Bool {
        path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path)
    }

    /// Starts the daemon in its own process group with its output appended to the log file.
    static func spawn(_ plan: DaemonLaunchPlan) throws -> DaemonChild {
        let files = FileManager.default
        let logDirectory = plan.logFile.deletingLastPathComponent()
        do {
            try files.createDirectory(at: logDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw DaemonLaunchError.spawnFailed("The log folder could not be created.")
        }
        // Keep the output of the previous run: it usually explains why a restart was needed.
        let previous = logDirectory.appendingPathComponent("daemon.previous.log", isDirectory: false)
        if files.fileExists(atPath: plan.logFile.path) {
            try? files.removeItem(at: previous)
            try? files.moveItem(at: plan.logFile, to: previous)
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw DaemonLaunchError.spawnFailed("The process could not be prepared.")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, plan.logFile.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)
        // The name without `_np` only exists in the macOS 26 SDK, which older Xcodes do not have.
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            posix_spawn_file_actions_addchdir(&actions, plan.workingDirectory.path)
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, plan.workingDirectory.path)
        }
        #else
        posix_spawn_file_actions_addchdir_np(&actions, plan.workingDirectory.path)
        #endif

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw DaemonLaunchError.spawnFailed("The process could not be prepared.")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // Own process group: the shell, node and everything node starts can be stopped together.
        posix_spawnattr_setpgroup(&attributes, 0)
        // This app ignores SIGTERM and SIGINT to handle them on the main queue. The child must not
        // inherit that, or it could not be asked to stop.
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        let argv: [UnsafeMutablePointer<CChar>?] = ([plan.shell] + plan.arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = plan.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, plan.shell, &actions, &attributes, argv, envp)
        guard result == 0 else {
            throw DaemonLaunchError.spawnFailed(String(cString: strerror(result)))
        }
        return DaemonChild(pid: pid)
    }
}

/// A daemon this app started. Only such a daemon is ever stopped by this app.
final class DaemonChild: @unchecked Sendable {
    /// Also the id of the process group, because the child leads its own group.
    let pid: pid_t
    private let lock = NSLock()
    /// Raw wait status once the process has been reaped.
    private var status: Int32?
    /// Set once the group has been signalled for the last time. Nothing is sent after that,
    /// so a process id that the system hands out again later is never touched.
    private var finished = false

    init(pid: pid_t) {
        self.pid = pid
    }

    var isRunning: Bool { pollExit() == nil }

    /// Reaps the process when it has exited and returns its wait status, or nil while it runs.
    @discardableResult
    func pollExit() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard reapLocked() else { return nil }
        if !finished {
            // The leader is gone on its own. Ask whatever it left behind to stop as well.
            finished = true
            _ = kill(-pid, SIGTERM)
        }
        return status
    }

    /// Stops the whole process group: SIGTERM first, SIGKILL once the grace period is over.
    /// Blocks for up to `grace` seconds plus a moment, so call it off the main thread when possible.
    func terminate(grace: TimeInterval) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()

        _ = kill(-pid, SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            if reap(), !groupIsAlive() { return }
            usleep(50_000)
        }
        _ = kill(-pid, SIGKILL)
        let hardDeadline = Date().addingTimeInterval(2)
        while !reap(), Date() < hardDeadline {
            usleep(20_000)
        }
    }

    static func describe(status: Int32) -> String {
        let signal = status & 0x7f
        return signal == 0 ? "exit code \((status >> 8) & 0xff)" : "signal \(signal)"
    }

    private func reap() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reapLocked()
    }

    private func reapLocked() -> Bool {
        if status != nil { return true }
        var raw: Int32 = 0
        let result = waitpid(pid, &raw, WNOHANG)
        if result == pid {
            status = raw
            return true
        }
        if result == -1, errno == ECHILD {
            status = 0
            return true
        }
        return false
    }

    private func groupIsAlive() -> Bool {
        kill(-pid, 0) == 0 || errno == EPERM
    }
}

/// Reads the end of the daemon log for the error view.
enum LogTail {
    static func read(_ file: URL, maxBytes: UInt64 = 8192, maxLines: Int = 10) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > maxBytes ? size - maxBytes : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return shape(String(decoding: data, as: UTF8.self), maxLines: maxLines)
    }

    /// Drops terminal colour codes and blank lines, keeps the last lines, and removes anything
    /// that looks like a token.
    static func shape(_ text: String, maxLines: Int) -> String {
        let plain = text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let lines = plain
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(maxLines)
            .map { line in line.count > 220 ? String(line.prefix(217)) + "..." : line }
        return Redactor.redact(lines.joined(separator: "\n"))
    }
}
