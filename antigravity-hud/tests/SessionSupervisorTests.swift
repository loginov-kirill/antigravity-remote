import Darwin
import Foundation

/// How a supervised session ends. Uses small `/bin/sh` scripts started by the suite itself in a
/// throwaway state directory, never a real `claude`.
enum SessionSupervisorTests {
    private static let polite = "echo ready; while :; do sleep 0.05; done"
    /// Like `claude` in the wild: SIGTERM is caught and nothing happens.
    private static let stubborn = "trap '' TERM; echo ready; while :; do sleep 0.05; done"

    static func run() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-supervisor-\(getpid())")
        setenv("AGY_CLAUDE_SESSION_STATE_DIR", root.path, 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let supervisor = ClaudeSessionSupervisor.shared

        func start(_ sessionId: String, _ script: String) -> ClaudeSessionSupervisor.SessionMeta? {
            guard let handle = try? supervisor.spawn(
                sessionId: sessionId, executablePath: "/bin/sh", arguments: ["-c", script, sessionId],
                environment: ["PATH": "/bin:/usr/bin"], cwd: "/"
            ) else { return nil }
            close(handle.stdinFD)
            let meta = ClaudeSessionSupervisor.SessionMeta(
                version: 1, sessionId: sessionId, pid: handle.pid,
                processStartedAtSec: handle.processStartedAtSec, cwd: "/", executablePath: "/bin/sh",
                modelSlug: "", effort: "", permissionMode: "", titleHint: "",
                startedAtEpochSec: 0, updatedAtEpochSec: 0, queuedPrompts: []
            )
            supervisor.persist(meta)
            // Wait for the script itself, so SIGTERM cannot arrive before the trap is set.
            for _ in 0..<250 where (try? Data(contentsOf: URL(fileURLWithPath: handle.stdoutPath)))?.isEmpty != false {
                usleep(20_000)
            }
            return meta
        }
        func cleanUp(_ meta: ClaudeSessionSupervisor.SessionMeta) {
            kill(-meta.pid, SIGKILL)
            for _ in 0..<100 where ClaudeSessionSupervisor.isAlive(pid: meta.pid) { usleep(20_000) }
        }

        TestRunner.group("Session supervisor: ending a session")
        if let meta = start("polite", polite) {
            TestRunner.equal("a fresh session matches its record", ClaudeSessionSupervisor.recordedProcess(meta), .running)
            TestRunner.check("SIGTERM is sent", supervisor.beginTermination(meta))
            TestRunner.check("it exits by itself", supervisor.finishTermination(meta, grace: 3))
            TestRunner.equal("its record is gone", supervisor.pendingTerminations().count, 0)
        } else { TestRunner.check("the polite process starts", false) }

        if let meta = start("stubborn", stubborn) {
            _ = supervisor.beginTermination(meta)
            usleep(300_000)
            TestRunner.equal("SIGTERM alone does not end it", ClaudeSessionSupervisor.recordedProcess(meta), .running)
            TestRunner.equal("its record is kept while it lives", supervisor.pendingTerminations().map(\.pid), [meta.pid])
            TestRunner.check("a reattach no longer sees it", supervisor.loadMeta(sessionId: "stubborn") == nil)
            TestRunner.check("it is killed after the grace period", supervisor.finishTermination(meta, grace: 0.3))
            TestRunner.equal("then its record is gone", supervisor.pendingTerminations().count, 0)
        } else { TestRunner.check("the stubborn process starts", false) }

        TestRunner.group("Session supervisor: never the wrong process")
        if let meta = start("reused", polite) {
            var older = meta
            older.processStartedAtSec -= 60
            TestRunner.equal("another start time means the pid was reused", ClaudeSessionSupervisor.recordedProcess(older), .gone)
            TestRunner.check("so there is nothing to end", !supervisor.beginTermination(older))
            var stranger = meta
            stranger.sessionId = "somebody-else"
            TestRunner.equal("another command is not confirmed", ClaudeSessionSupervisor.recordedProcess(stranger), .unconfirmed)
            TestRunner.check("and is not signalled", !supervisor.beginTermination(stranger))
            TestRunner.check("nor killed", !supervisor.finishTermination(stranger, grace: 0.1))
            TestRunner.equal("the process is untouched", ClaudeSessionSupervisor.recordedProcess(meta), .running)
            TestRunner.equal("an unconfirmed record is kept", supervisor.pendingTerminations().map(\.sessionId), ["somebody-else"])
            cleanUp(meta)
            TestRunner.check("an exited child counts as gone", !ClaudeSessionSupervisor.isAlive(pid: meta.pid))
            supervisor.resumeTerminations()
            TestRunner.equal("the next launch clears it once the pid is free", supervisor.pendingTerminations().count, 0)
        } else { TestRunner.check("the process starts", false) }

        TestRunner.group("Session supervisor: one session id, two processes")
        if let first = start("shared", stubborn), let second = start("shared", polite) {
            TestRunner.equal("a new process does not overwrite the old record", supervisor.pendingTerminations().map(\.pid), [first.pid])
            supervisor.discard(sessionId: "shared", pid: first.pid)
            TestRunner.equal("the old process cannot wipe the new record", supervisor.loadMeta(sessionId: "shared")?.pid, second.pid)
            TestRunner.check("the old one ends", supervisor.finishTermination(first, grace: 0.1))
            TestRunner.equal("and the new record is still there", supervisor.loadMeta(sessionId: "shared")?.pid, second.pid)
            _ = supervisor.beginTermination(second)
            TestRunner.check("the new one ends too", supervisor.finishTermination(second, grace: 3))
        } else { TestRunner.check("both processes start", false) }

        TestRunner.group("Session supervisor: screenshot-sized messages")
        func open(_ sessionId: String, _ script: String) -> ClaudeSessionSupervisor.Handle? {
            try? supervisor.spawn(
                sessionId: sessionId, executablePath: "/bin/sh", arguments: ["-c", script, sessionId],
                environment: ["PATH": "/bin:/usr/bin"], cwd: "/"
            )
        }
        let frame = Data(repeating: 0x61, count: 900_000) + Data([0x0A])
        if let handle = open("reads", "head -n 1 | wc -c; sleep 5") {
            TestRunner.check("a whole screenshot is delivered", supervisor.write(fd: handle.stdinFD, bytes: frame, stallLimit: 5))
            var size = ""
            for _ in 0..<150 where size.isEmpty {
                usleep(20_000)
                size = ((try? String(contentsOfFile: handle.stdoutPath, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            TestRunner.equal("and not a byte is lost", size, "900001")
            close(handle.stdinFD)
            kill(-handle.pid, SIGKILL)
        } else { TestRunner.check("the reading process starts", false) }

        if let handle = open("deaf", "sleep 30") {
            let began = Date()
            TestRunner.check("a session that never reads is given up on", !supervisor.write(fd: handle.stdinFD, bytes: frame, stallLimit: 0.6))
            TestRunner.check("and soon", Date().timeIntervalSince(began) < 3)
            TestRunner.check("a closed session stops the write", !supervisor.write(fd: handle.stdinFD, bytes: frame) { false })
            close(handle.stdinFD)
            kill(-handle.pid, SIGKILL)
        } else { TestRunner.check("the deaf process starts", false) }

        let halfSpawned = supervisor.sessionDirectory("half-spawned")
        try? FileManager.default.createDirectory(at: halfSpawned, withIntermediateDirectories: true)
        supervisor.pruneUnreadableDirectories()
        TestRunner.check("a session being started is not pruned", FileManager.default.fileExists(atPath: halfSpawned.path))
        supervisor.pruneUnreadableDirectories(olderThan: -1)
        TestRunner.check("an old leftover is", !FileManager.default.fileExists(atPath: halfSpawned.path))
    }
}
