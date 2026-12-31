// Detached Claude Code session harness.
//
// Proves, without touching the running AntigravityHUD.app, that a `claude` session spawned through
// `ClaudeSessionSupervisor` keeps running and keeps writing its transcript after its parent process
// is gone, and that a fresh process can reattach to the very same session.
//
// Build (the supervisor is the only HUD source it needs):
//   cd antigravity-hud
//   swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 \
//     src/ClaudeSessionSupervisor.swift tests/session_supervisor_harness.swift \
//     -o /tmp/agy-session-harness
//
// Run:
//   AGY_CLAUDE_SESSION_STATE_DIR=/tmp/agy-harness-state /tmp/agy-session-harness spawn "<prompt>"
//   AGY_CLAUDE_SESSION_STATE_DIR=/tmp/agy-harness-state /tmp/agy-session-harness inspect
//   AGY_CLAUDE_SESSION_STATE_DIR=/tmp/agy-harness-state /tmp/agy-session-harness reattach "<prompt>"
//   AGY_CLAUDE_SESSION_STATE_DIR=/tmp/agy-harness-state /tmp/agy-session-harness stop
//
// `spawn` starts the session, sends one prompt and exits immediately, so the harness process is
// the parent that dies. `inspect` reports the pid, liveness and the stdout byte count from a
// completely separate process. `reattach` reopens the same FIFO and sends another turn.

import Foundation
import Darwin

private func findClaudeExecutable() -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let fm = FileManager.default
    let candidates: [String] = [
        ProcessInfo.processInfo.environment["CLAUDE_PATH"] ?? "",
        "\(home)/.local/bin/claude",
        "/opt/homebrew/bin/claude",
        "/usr/local/bin/claude"
    ]
    for path in candidates where !path.isEmpty && fm.isExecutableFile(atPath: path) {
        return path
    }
    return nil
}

private func childEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env.removeValue(forKey: "CLAUDECODE")
    env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
    env.removeValue(forKey: "CLAUDE_CODE_SSE_PORT")
    return env
}

private func sessionArguments(sessionId: String, resume: Bool) -> [String] {
    var args: [String] = [
        "--output-format", "stream-json",
        "--verbose",
        "--input-format", "stream-json",
        "--include-partial-messages",
        "--permission-prompt-tool", "stdio",
        "--setting-sources", "user",
        "--permission-mode", "plan",
        "--model", "haiku"
    ]
    args += resume ? ["--resume", sessionId] : ["--session-id", sessionId]
    return args
}

private func promptFrame(_ text: String) -> Data {
    let frame: [String: Any] = [
        "type": "user",
        "message": ["role": "user", "content": text]
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: frame),
          var line = String(data: data, encoding: .utf8) else { return Data() }
    line.append("\n")
    return Data(line.utf8)
}

private func harnessSessionIdPath() -> String {
    let root = ProcessInfo.processInfo.environment["AGY_CLAUDE_SESSION_STATE_DIR"] ?? "/tmp/agy-harness-state"
    return "\(root)/.harness-session-id"
}

private func runSpawn(prompt: String) -> Int32 {
    guard let bin = findClaudeExecutable() else {
        print("harness: no claude CLI found")
        return 2
    }
    let sessionId = UUID().uuidString.lowercased()
    let supervisor = ClaudeSessionSupervisor.shared
    do {
        let handle = try supervisor.spawn(
            sessionId: sessionId,
            executablePath: bin,
            arguments: sessionArguments(sessionId: sessionId, resume: false),
            environment: childEnvironment(),
            cwd: FileManager.default.currentDirectoryPath
        )
        supervisor.persist(
            ClaudeSessionSupervisor.SessionMeta(
                version: ClaudeSessionSupervisor.metaVersion,
                sessionId: sessionId,
                pid: handle.pid,
                processStartedAtSec: handle.processStartedAtSec,
                cwd: FileManager.default.currentDirectoryPath,
                executablePath: bin,
                modelSlug: "haiku",
                effort: "",
                permissionMode: "plan",
                titleHint: "Supervisor harness session",
                startedAtEpochSec: Date().timeIntervalSince1970,
                updatedAtEpochSec: Date().timeIntervalSince1970,
                queuedPrompts: []
            )
        )
        _ = supervisor.write(fd: handle.stdinFD, bytes: promptFrame(prompt))
        try? Data(sessionId.utf8).write(to: URL(fileURLWithPath: harnessSessionIdPath()))
        print("harness: spawned session \(sessionId)")
        print("harness: claude pid \(handle.pid)")
        print("harness: stdout \(handle.stdoutPath)")
        print("harness: parent pid \(getpid()) exits now")
        return 0
    } catch {
        print("harness: spawn failed \(error)")
        return 3
    }
}

private func loadHarnessMeta() -> ClaudeSessionSupervisor.SessionMeta? {
    guard let data = FileManager.default.contents(atPath: harnessSessionIdPath()),
          let sessionId = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          !sessionId.isEmpty else { return nil }
    return ClaudeSessionSupervisor.shared.loadMeta(sessionId: sessionId)
}

private func runInspect() -> Int32 {
    guard let meta = loadHarnessMeta() else {
        print("harness: no persisted session")
        return 2
    }
    let alive = ClaudeSessionSupervisor.isAlive(pid: meta.pid)
    let stdoutPath = ClaudeSessionSupervisor.shared.stdoutPath(meta.sessionId)
    let size = (try? FileManager.default.attributesOfItem(atPath: stdoutPath))?[.size] as? NSNumber
    print("harness: session \(meta.sessionId)")
    print("harness: pid \(meta.pid) alive=\(alive)")
    print("harness: stdout bytes \(size?.intValue ?? -1)")
    let outcome = ClaudeSessionSupervisor.shared.readFinalOutcome(sessionId: meta.sessionId)
    print("harness: sawResult=\(outcome.sawResult) interruptedMidTurn=\(outcome.wasInterruptedMidTurn)")
    return alive ? 0 : 1
}

private func runReattach(prompt: String) -> Int32 {
    guard let meta = loadHarnessMeta() else {
        print("harness: no persisted session")
        return 2
    }
    guard let handle = ClaudeSessionSupervisor.shared.attach(meta: meta) else {
        print("harness: attach refused (process gone or pid recycled)")
        return 1
    }
    print("harness: reattached pid \(handle.pid) from a brand new process \(getpid())")
    if !prompt.isEmpty {
        _ = ClaudeSessionSupervisor.shared.write(fd: handle.stdinFD, bytes: promptFrame(prompt))
        print("harness: sent a second turn over the same FIFO")
    }
    close(handle.stdinFD)
    return 0
}

private func runStop() -> Int32 {
    guard let meta = loadHarnessMeta() else {
        print("harness: no persisted session")
        return 2
    }
    let supervisor = ClaudeSessionSupervisor.shared
    let gone = !supervisor.beginTermination(meta) || supervisor.finishTermination(meta)
    print("harness: pid \(meta.pid) \(gone ? "is gone and its state is discarded" : "is still there")")
    return gone ? 0 : 1
}

@main
struct SessionSupervisorHarness {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "inspect"
        let payload = args.count > 1 ? args[1] : ""
        let code: Int32
        switch command {
        case "spawn":
            code = runSpawn(prompt: payload.isEmpty ? "Reply with the single word pong." : payload)
        case "inspect":
            code = runInspect()
        case "reattach":
            code = runReattach(prompt: payload)
        case "stop":
            code = runStop()
        default:
            print("usage: session-harness spawn|inspect|reattach|stop [prompt]")
            code = 64
        }
        exit(code)
    }
}
