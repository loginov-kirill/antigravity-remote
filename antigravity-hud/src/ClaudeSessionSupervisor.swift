import Foundation
import Darwin

// MARK: - Detached Claude Code Session Supervisor (Survives HUD Restarts & Crashes)

/// Spawns and re-adopts `claude` CLI sessions so a HUD restart never kills work in flight.
///
/// A session started from the iPhone used to be a plain `Process` child of `AntigravityHUD.app`:
/// quitting or reinstalling the HUD closed the child's stdin (EOF) and destroyed the stdout reader,
/// so `claude` exited mid-turn and the final reply survived only inside the JSONL transcript.
///
/// Every session now gets its own state directory under
/// `~/Library/Application Support/AntigravityHUD/claude-live-sessions/<sessionId>/`:
/// - `stdin.fifo`  a named pipe opened `O_RDWR` and dup'ed onto the child's fd 0. Because the
///   descriptor carries both a reader and a writer, the child never sees stdin EOF, not even when
///   every HUD process is gone. A fresh HUD reopens the same FIFO and keeps writing control frames.
/// - `stdout.ndjson`  a regular append-only file on the child's fd 1. The child never blocks on a
///   reader and never gets `SIGPIPE`, so it keeps streaming (and keeps writing its transcript)
///   while no HUD is running. A fresh HUD replays the file to rebuild exact session state and then
///   tails it live.
/// - `stderr.log`  the same for fd 2.
/// - `meta.json`   session identity (pid, process start time, cwd, model, effort, permission mode,
///   title hint and the not-yet-dispatched prompt queue) used to reattach or to close the session out.
/// - `answered.log`one `can_use_tool` request id per line, so a replay never re-asks a permission
///   prompt that the previous HUD already answered.
///
/// A session being ended moves its record to `.terminating/<sessionId>-<pid>.json`, outside its state
/// directory, and that file stays until the process is confirmed gone. So a new process for the same
/// session id cannot overwrite it, and a HUD that quits in between finishes the job on its next launch.
///
/// The child is spawned with `POSIX_SPAWN_SETSID`, so it leads its own session and process group and
/// is not swept up when `launchd` tears down the HUD's process group on `launchctl kickstart -k`.
final class ClaudeSessionSupervisor: @unchecked Sendable {
    static let shared = ClaudeSessionSupervisor()

    static let metaVersion: Int = 1

    /// A prompt the user queued behind a running turn that has not been handed to `claude` yet.
    struct QueuedPromptRecord: Codable {
        var id: String
        var text: String
        var attachmentPaths: [String]
        var timestamp: String
    }

    /// Everything needed to find a detached session again after the HUD process is replaced.
    struct SessionMeta: Codable {
        var version: Int
        var sessionId: String
        var pid: Int32
        var processStartedAtSec: Double
        var cwd: String
        var executablePath: String
        var modelSlug: String
        var effort: String
        var permissionMode: String
        var titleHint: String
        var startedAtEpochSec: Double
        var updatedAtEpochSec: Double
        var queuedPrompts: [QueuedPromptRecord]
    }

    /// Live file descriptors for one detached session owned by this HUD process.
    struct Handle {
        let sessionId: String
        let pid: Int32
        let processStartedAtSec: Double
        let stdinFD: Int32
        let stdoutPath: String
        let stderrPath: String
    }

    enum SupervisorError: Error, CustomStringConvertible {
        case stateDirectoryUnavailable(String)
        case fifoCreationFailed(Int32)
        case descriptorOpenFailed(String, Int32)
        case spawnFailed(Int32)

        var description: String {
            switch self {
            case .stateDirectoryUnavailable(let path):
                return "Cannot create the Claude session state directory at \(path)"
            case .fifoCreationFailed(let code):
                return "Cannot create the session stdin pipe (errno \(code))"
            case .descriptorOpenFailed(let name, let code):
                return "Cannot open the session \(name) file (errno \(code))"
            case .spawnFailed(let code):
                return "Cannot launch the Claude Code CLI (posix_spawn \(code))"
            }
        }
    }

    private let fm = FileManager.default
    private let rootURL: URL
    private let ioLock = NSLock()

    private init() {
        // A disposable root lets the harness in `tests/session_supervisor_harness.swift` exercise
        // the real spawn and reattach paths without touching the running HUD's own sessions.
        let override = (ProcessInfo.processInfo.environment["AGY_CLAUDE_SESSION_STATE_DIR"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty {
            rootURL = URL(fileURLWithPath: override, isDirectory: true)
            return
        }
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
        rootURL = base.appendingPathComponent("claude-live-sessions", isDirectory: true)
    }

    // MARK: - Paths

    func sessionDirectory(_ sessionId: String) -> URL {
        rootURL.appendingPathComponent(sessionId, isDirectory: true)
    }

    func stdoutPath(_ sessionId: String) -> String {
        sessionDirectory(sessionId).appendingPathComponent("stdout.ndjson").path
    }

    func stderrPath(_ sessionId: String) -> String {
        sessionDirectory(sessionId).appendingPathComponent("stderr.log").path
    }

    private func fifoPath(_ sessionId: String) -> String {
        sessionDirectory(sessionId).appendingPathComponent("stdin.fifo").path
    }

    private func metaPath(_ sessionId: String) -> String {
        sessionDirectory(sessionId).appendingPathComponent("meta.json").path
    }

    private func answeredPath(_ sessionId: String) -> String {
        sessionDirectory(sessionId).appendingPathComponent("answered.log").path
    }

    // MARK: - Process Identity

    /// `kill(pid, 0)` alone is not enough: pids are recycled, so the caller also compares the
    /// recorded boot-relative start time before trusting a pid from an older HUD run.
    static func isAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        // A session spawned by this HUD is its child: once it exits it stays a zombie, and `kill`
        // keeps answering for it, until somebody collects it. For any other process this is a no-op.
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func startTimeSec(pid: Int32) -> Double? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, 4, &info, &size, nil, 0)
        guard rc == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let tv = info.kp_proc.p_starttime
        return Double(tv.tv_sec) + (Double(tv.tv_usec) / 1_000_000.0)
    }

    /// The argument vector a running process was started with. `nil` when it cannot be read.
    static func commandLine(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        // Layout: argc, the resolved executable path, zero padding, then argc zero-terminated strings.
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var out: [String] = []
        while out.count < argc, index < size {
            let end = buffer[index..<size].firstIndex(of: 0) ?? size
            out.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return out.count == argc ? out : nil
    }

    enum RecordedProcess: Equatable {
        /// The pid is free, or belongs to a process that started at another time.
        case gone
        /// Same pid, same start time, same command: safe to signal.
        case running
        /// Same pid and start time, but the command does not match or cannot be read: hands off.
        case unconfirmed
    }

    /// Compares a record with what is running under its pid right now.
    static func recordedProcess(_ meta: SessionMeta) -> RecordedProcess {
        guard isAlive(pid: meta.pid), let started = startTimeSec(pid: meta.pid),
              abs(started - meta.processStartedAtSec) < 1.5 else { return .gone }
        guard let command = commandLine(pid: meta.pid), command.first == meta.executablePath,
              command.dropFirst().contains(meta.sessionId) else { return .unconfirmed }
        return .running
    }

    // MARK: - Spawning A Detached Session

    func spawn(
        sessionId: String,
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        cwd: String
    ) throws -> Handle {
        // The new record will replace the old one, so whatever the old one names is ended first.
        if let previous = loadMeta(sessionId: sessionId) { terminate(previous) }
        let dir = sessionDirectory(sessionId)
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [FileAttributeKey.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } catch {
            throw SupervisorError.stateDirectoryUnavailable(dir.path)
        }

        let fifo = fifoPath(sessionId)
        unlink(fifo)
        guard mkfifo(fifo, 0o600) == 0 else {
            throw SupervisorError.fifoCreationFailed(errno)
        }

        // `O_RDWR` is the whole trick: the descriptor is simultaneously the reader and the writer,
        // so the child's fd 0 never reports EOF once this HUD process goes away.
        let inFD = open(fifo, O_RDWR)
        guard inFD >= 0 else {
            throw SupervisorError.descriptorOpenFailed("stdin", errno)
        }
        // A spawn always starts a stream at byte 0, so any leftover output from an earlier process
        // in this directory is truncated: the reader replays from the start of the file and must
        // never mistake a previous run's frames for live ones.
        unlink(answeredPath(sessionId))
        let outFD = open(stdoutPath(sessionId), O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard outFD >= 0 else {
            close(inFD)
            throw SupervisorError.descriptorOpenFailed("stdout", errno)
        }
        let errFD = open(stderrPath(sessionId), O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard errFD >= 0 else {
            close(inFD)
            close(outFD)
            throw SupervisorError.descriptorOpenFailed("stderr", errno)
        }
        _ = fcntl(inFD, F_SETFD, FD_CLOEXEC)

        var pid: pid_t = 0
        let rc = Self.spawnDetached(
            pid: &pid,
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            stdinFD: inFD,
            stdoutFD: outFD,
            stderrFD: errFD
        )
        close(outFD)
        close(errFD)
        guard rc == 0, pid > 0 else {
            close(inFD)
            throw SupervisorError.spawnFailed(rc)
        }

        return Handle(
            sessionId: sessionId,
            pid: pid,
            processStartedAtSec: Self.startTimeSec(pid: pid) ?? Date().timeIntervalSince1970,
            stdinFD: inFD,
            stdoutPath: stdoutPath(sessionId),
            stderrPath: stderrPath(sessionId)
        )
    }

    private static func spawnDetached(
        pid: UnsafeMutablePointer<pid_t>,
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        cwd: String,
        stdinFD: Int32,
        stdoutFD: Int32,
        stderrFD: Int32
    ) -> Int32 {
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinFD, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutFD, 1)
        posix_spawn_file_actions_adddup2(&actions, stderrFD, 2)
        if !cwd.isEmpty {
            posix_spawn_file_actions_addchdir_np(&actions, cwd)
        }

        var attrs: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // `SETSID` keeps the session out of the HUD's process group, so `launchctl kickstart -k`
        // and a HUD crash cannot sweep it away. `CLOEXEC_DEFAULT` matches what `Foundation.Process`
        // does, so the child never inherits the bridge's listening sockets.
        var flags: Int16 = Int16(POSIX_SPAWN_SETSID)
        flags |= Int16(truncatingIfNeeded: POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attrs, flags)

        var argv: [UnsafeMutablePointer<CChar>?] = makeCArray([executablePath] + arguments)
        var envp: [UnsafeMutablePointer<CChar>?] = makeCArray(environment.map { "\($0.key)=\($0.value)" })
        defer {
            freeCArray(argv)
            freeCArray(envp)
        }
        return posix_spawn(pid, executablePath, &actions, &attrs, &argv, &envp)
    }

    private static func makeCArray(_ items: [String]) -> [UnsafeMutablePointer<CChar>?] {
        var out: [UnsafeMutablePointer<CChar>?] = items.map { strdup($0) }
        out.append(nil)
        return out
    }

    private static func freeCArray(_ array: [UnsafeMutablePointer<CChar>?]) {
        for pointer in array where pointer != nil {
            free(pointer)
        }
    }

    // MARK: - Reattaching An Existing Session

    /// Reopens the stdin FIFO of a session that outlived its HUD. Returns `nil` when the recorded
    /// pid is gone, was recycled by another program, or the state directory was wiped.
    func attach(meta: SessionMeta) -> Handle? {
        guard meta.pid > 0, Self.isAlive(pid: meta.pid) else { return nil }
        guard let started = Self.startTimeSec(pid: meta.pid) else { return nil }
        // An exact pid plus a start time that matches to the microsecond is the identity check:
        // comparing executable paths is not safe, because `~/.local/bin/claude` is a symlink to
        // `claude.exe` and `proc_pidpath` reports the resolved file, which would reject a healthy
        // session and close out a run that is still going.
        guard abs(started - meta.processStartedAtSec) < 1.5 else { return nil }
        guard hasPipes(sessionId: meta.sessionId) else { return nil }
        let inFD = open(fifoPath(meta.sessionId), O_RDWR)
        guard inFD >= 0 else { return nil }
        _ = fcntl(inFD, F_SETFD, FD_CLOEXEC)
        return Handle(
            sessionId: meta.sessionId,
            pid: meta.pid,
            processStartedAtSec: started,
            stdinFD: inFD,
            stdoutPath: stdoutPath(meta.sessionId),
            stderrPath: stderrPath(meta.sessionId)
        )
    }

    /// Whether the files needed to talk to a session are still on disk.
    func hasPipes(sessionId: String) -> Bool {
        fm.fileExists(atPath: fifoPath(sessionId)) && fm.fileExists(atPath: stdoutPath(sessionId))
    }

    // MARK: - Metadata

    func persist(_ meta: SessionMeta) {
        ioLock.lock()
        defer { ioLock.unlock() }
        var copy = meta
        copy.version = Self.metaVersion
        copy.updatedAtEpochSec = Date().timeIntervalSince1970
        do {
            try fm.createDirectory(at: sessionDirectory(meta.sessionId), withIntermediateDirectories: true)
            try JSONEncoder().encode(copy).write(to: URL(fileURLWithPath: metaPath(meta.sessionId)), options: .atomic)
        } catch {
            // Without its record a session cannot be found again after a HUD restart, so say so.
            NSLog("[AGY] Could not save the record of Claude session %@ (pid %d): %@",
                  meta.sessionId, meta.pid, error.localizedDescription)
        }
    }

    func loadMeta(sessionId: String) -> SessionMeta? {
        guard let data = fm.contents(atPath: metaPath(sessionId)) else { return nil }
        return try? JSONDecoder().decode(SessionMeta.self, from: data)
    }

    /// Every session this Mac has on disk, newest first, so reattach restores the most recent work first.
    func loadAllMeta() -> [SessionMeta] {
        guard let entries = try? fm.contentsOfDirectory(atPath: rootURL.path) else { return [] }
        var out: [SessionMeta] = []
        for entry in entries where !entry.hasPrefix(".") {
            if let meta = loadMeta(sessionId: entry), meta.sessionId == entry {
                out.append(meta)
            }
        }
        out.sort { $0.updatedAtEpochSec > $1.updatedAtEpochSec }
        return out
    }

    /// Removes the state directory of a process that is finished. A session id outlives its process:
    /// after an effort change or a resume the same directory belongs to the next one, and wiping it
    /// then would leave that process running with no record, so only the owner's pid may do it.
    func discard(sessionId: String, pid: Int32) {
        guard !sessionId.isEmpty else { return }
        ioLock.lock()
        defer { ioLock.unlock() }
        guard loadMeta(sessionId: sessionId)?.pid == pid else { return }
        try? fm.removeItem(at: sessionDirectory(sessionId))
    }

    /// Deletes directories with no readable `meta.json` (interrupted spawns, half-written state).
    /// A young one is left alone: the phone may be starting that session at this very moment.
    func pruneUnreadableDirectories(olderThan age: TimeInterval = 120) {
        guard let entries = try? fm.contentsOfDirectory(atPath: rootURL.path) else { return }
        for entry in entries where !entry.hasPrefix(".") {
            let dir = sessionDirectory(entry)
            let changedAt = (try? fm.attributesOfItem(atPath: dir.path))?[.modificationDate] as? Date
            guard loadMeta(sessionId: entry) == nil, let changedAt, -changedAt.timeIntervalSinceNow > age else { continue }
            try? fm.removeItem(at: dir)
        }
    }

    // MARK: - Answered Permission Prompts

    func markAnswered(sessionId: String, requestId: String) {
        guard !sessionId.isEmpty, !requestId.isEmpty else { return }
        ioLock.lock()
        defer { ioLock.unlock() }
        let path = answeredPath(sessionId)
        let line = Data("\(requestId)\n".utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    func answeredRequestIds(sessionId: String) -> Set<String> {
        guard let data = fm.contents(atPath: answeredPath(sessionId)),
              let text = String(data: data, encoding: .utf8) else { return [] }
        var out = Set<String>()
        for raw in text.split(separator: "\n") {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { out.insert(clean) }
        }
        return out
    }

    // MARK: - Writing

    /// A FIFO on macOS buffers 8 KB. One chunk always fits an empty buffer, and a nudge always fits
    /// next to a chunk nobody has read yet.
    private static let writeChunk = 4096
    private static let writeNudge = 256
    private static let writeBusyLimit = 6144
    /// How long a session may leave its stdin unread before the message counts as undelivered.
    static let writeStallLimit: TimeInterval = 90

    /// Writes one framed NDJSON line into the session's stdin FIFO in small paced chunks.
    ///
    /// Never hand a whole frame to `write(2)` here. An inline screenshot is close to a megabyte, the
    /// writer then sleeps on the full buffer while `claude` sleeps on its own read event, and neither
    /// wakes the other up. Each chunk waits until the previous one is read. A reader that missed its
    /// event gets a few more bytes, which raises a new one.
    ///
    /// Blocks the calling thread until the frame is read, so call it from a background queue only.
    /// Returns `false` when `shouldContinue` says stop or nothing is read for `stallLimit` seconds.
    @discardableResult
    func write(
        fd: Int32,
        bytes: Data,
        stallLimit: TimeInterval = writeStallLimit,
        shouldContinue: () -> Bool = { true }
    ) -> Bool {
        guard fd >= 0, !bytes.isEmpty, let ends = Self.openWriteEnds(of: fd) else { return false }
        defer {
            close(ends.writer)
            close(ends.probe)
        }
        return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            var lastUnread = 0
            var lastProgressAt = DispatchTime.now().uptimeNanoseconds
            var lastNudgeAt = lastProgressAt
            while offset < raw.count {
                guard shouldContinue() else { return false }
                let now = DispatchTime.now().uptimeNanoseconds
                let unread = Self.unreadBytes(fd: ends.probe)
                if unread < lastUnread { lastProgressAt = now }
                lastUnread = unread

                var size = Self.writeChunk
                if unread > 0 {
                    if Double(now - lastProgressAt) / 1e9 > stallLimit { return false }
                    let waited = Double(now - max(lastProgressAt, lastNudgeAt)) / 1e9
                    guard waited > 0.25, unread <= Self.writeBusyLimit else {
                        usleep(waited < 0.02 ? 300 : 10_000)
                        continue
                    }
                    size = Self.writeNudge
                    lastNudgeAt = now
                }
                let written = Darwin.write(ends.writer, base.advanced(by: offset), min(size, raw.count - offset))
                if written > 0 {
                    offset += written
                    lastUnread += written
                    if unread == 0 { lastProgressAt = now }
                    continue
                }
                if written < 0 && (errno == EINTR || errno == EAGAIN) {
                    if Double(now - lastProgressAt) / 1e9 > stallLimit { return false }
                    usleep(2000)
                    continue
                }
                return false
            }
            return true
        }
    }

    /// Two more descriptors on the same FIFO, both non-blocking. The session descriptor can do neither
    /// job: the child shares its flags, so it has to stay blocking, and `FIONREAD` on a descriptor
    /// opened `O_RDWR` always answers 0.
    private static func openWriteEnds(of fd: Int32) -> (writer: Int32, probe: Int32)? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
        let probe = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard probe >= 0 else { return nil }
        let writer = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        guard writer >= 0 else {
            close(probe)
            return nil
        }
        // The path may already belong to a newer process of the same session.
        guard isSameFile(fd, probe), isSameFile(fd, writer) else {
            close(probe)
            close(writer)
            return nil
        }
        return (writer, probe)
    }

    private static func isSameFile(_ a: Int32, _ b: Int32) -> Bool {
        var first = stat()
        var second = stat()
        guard fstat(a, &first) == 0, fstat(b, &second) == 0 else { return false }
        return first.st_ino == second.st_ino && first.st_dev == second.st_dev
    }

    private static func unreadBytes(fd: Int32) -> Int {
        var count: Int32 = 0
        // `FIONREAD` is a function-like macro, so Swift does not import it: _IOR('f', 127, int).
        return ioctl(fd, 0x4004_667F, &count) == 0 ? Int(count) : 0
    }

    // MARK: - Terminating

    static let terminationGrace: TimeInterval = 10

    private var terminatingURL: URL {
        rootURL.appendingPathComponent(".terminating", isDirectory: true)
    }

    private func terminationPath(_ meta: SessionMeta) -> URL {
        terminatingURL.appendingPathComponent("\(meta.sessionId)-\(meta.pid).json")
    }

    /// Ends a session on purpose and returns at once. `claude` catches SIGTERM and does not always
    /// exit on it, so the rest happens in the background: SIGKILL after a grace period.
    func terminate(_ meta: SessionMeta) {
        guard beginTermination(meta) else { return }
        DispatchQueue.global(qos: .utility).async { self.finishTermination(meta) }
    }

    /// Picks up sessions a previous HUD was still ending when it went away.
    func resumeTerminations() {
        for meta in pendingTerminations() { terminate(meta) }
    }

    func pendingTerminations() -> [SessionMeta] {
        let files = (try? fm.contentsOfDirectory(at: terminatingURL, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SessionMeta.self, from: $0) }
        }
    }

    /// Moves the record out of the session directory and asks the process to exit.
    /// Returns whether there is still something to wait for.
    func beginTermination(_ meta: SessionMeta) -> Bool {
        guard meta.pid > 0 else { return false }
        let state = Self.recordedProcess(meta)
        guard state != .gone else {
            forgetTermination(meta)
            return false
        }
        do {
            try fm.createDirectory(at: terminatingURL, withIntermediateDirectories: true)
            try JSONEncoder().encode(meta).write(to: terminationPath(meta), options: .atomic)
            discard(sessionId: meta.sessionId, pid: meta.pid)
        } catch {
            // The record in the session directory is then the only one, so it stays where it is.
            NSLog("[AGY] Could not file the ending of Claude session %@: %@", meta.sessionId, error.localizedDescription)
        }
        guard state == .running else {
            NSLog("[AGY] Not ending pid %d: it no longer looks like Claude session %@", meta.pid, meta.sessionId)
            return false
        }
        signalSession(meta.pid, SIGTERM)
        return true
    }

    /// Waits for the process to exit and kills it after `grace`. The identity is checked again right
    /// before SIGKILL. The record goes away only once the process has. Returns whether it has.
    @discardableResult
    func finishTermination(_ meta: SessionMeta, grace: TimeInterval = terminationGrace) -> Bool {
        if waitUntilGone(meta, for: grace) { return true }
        guard Self.recordedProcess(meta) == .running else { return waitUntilGone(meta, for: 0) }
        NSLog("[AGY] Claude session %@ (pid %d) ignored SIGTERM for %.0f s, killing it", meta.sessionId, meta.pid, grace)
        signalSession(meta.pid, SIGKILL)
        if waitUntilGone(meta, for: 5) { return true }
        NSLog("[AGY] Claude session %@ (pid %d) is still there, trying again on the next launch", meta.sessionId, meta.pid)
        return false
    }

    private func waitUntilGone(_ meta: SessionMeta, for seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Self.recordedProcess(meta) != .gone {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        forgetTermination(meta)
        return true
    }

    private func forgetTermination(_ meta: SessionMeta) {
        try? fm.removeItem(at: terminationPath(meta))
        discard(sessionId: meta.sessionId, pid: meta.pid)
    }

    /// The child leads its own process group, so the whole group goes down with it (MCP servers,
    /// subshells) instead of being left behind.
    private func signalSession(_ pid: Int32, _ signal: Int32) {
        if getpgid(pid) == pid, kill(-pid, signal) == 0 { return }
        kill(pid, signal)
    }

    // MARK: - Dead Session Reconciliation

    /// What a dead session's own stdout stream says about how it ended.
    struct FinalOutcome {
        var sawResult: Bool
        var errorText: String?
        var wasInterruptedMidTurn: Bool
        var lastLineAt: Date?
    }

    /// Scans the tail of a dead session's `stdout.ndjson` for its terminal `result` frame so the
    /// turn can be closed out honestly instead of lingering as a silent "running" chat.
    func readFinalOutcome(sessionId: String, tailBytes: Int = 1 << 20) -> FinalOutcome {
        let path = stdoutPath(sessionId)
        var outcome = FinalOutcome(sawResult: false, errorText: nil, wasInterruptedMidTurn: false, lastLineAt: nil)
        guard let handle = FileHandle(forReadingAtPath: path) else { return outcome }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size == 0 { return outcome }
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return outcome }

        if let attrs = try? fm.attributesOfItem(atPath: path) {
            outcome.lastLineAt = attrs[FileAttributeKey.modificationDate] as? Date
        }

        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
        if start > 0 && !lines.isEmpty {
            lines.removeFirst()
        }
        var sawTurnStartAfterResult = false
        for lineData in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            switch type {
            case "result":
                outcome.sawResult = true
                sawTurnStartAfterResult = false
                outcome.errorText = Self.resultErrorText(obj)
            case "stream_event", "assistant":
                sawTurnStartAfterResult = true
            default:
                break
            }
        }
        outcome.wasInterruptedMidTurn = sawTurnStartAfterResult || !outcome.sawResult
        return outcome
    }

    private static func resultErrorText(_ obj: [String: Any]) -> String? {
        let isError = (obj["is_error"] as? Bool) == true
        let subtype = (obj["subtype"] as? String) ?? ""
        guard isError || subtype.hasPrefix("error") else { return nil }
        if let resultText = obj["result"] as? String, !resultText.isEmpty {
            return String(resultText.prefix(280))
        }
        let errors = (obj["errors"] as? [String]) ?? []
        if !errors.isEmpty {
            return String(errors.joined(separator: "; ").prefix(280))
        }
        return "Claude Code reported an error (\(subtype))"
    }
}
