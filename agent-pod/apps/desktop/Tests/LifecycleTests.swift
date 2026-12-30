import Darwin
import Foundation

// Tests for starting, sharing and stopping a daemon. They use a stand-in daemon written to a
// scratch folder, a free port and a scratch data folder, so the real daemon, its port and its
// data directory are never touched.

/// Saved as node_modules/.bin/tsx of a pretend checkout, so the real start command runs it.
private let standInDaemon = """
// A stand-in for the Pod daemon, used only by the desktop app tests.
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');

const port = Number(process.env.POD_PORT);
const home = process.env.POD_HOME;
const mode = process.env.POD_FAKE_MODE || 'pod';

if (mode === 'crash') {
  console.error('stand-in daemon: refusing to start');
  process.exit(3);
}
if (mode === 'silent') {
  console.log('stand-in daemon: staying silent');
  setInterval(() => {}, 1000);
  return;
}

const token = 'ab'.repeat(32);
fs.mkdirSync(home, { recursive: true });
fs.writeFileSync(path.join(home, 'token.json'), JSON.stringify({ token, rotatedAt: Date.now() }), { mode: 0o600 });

const send = (res, status, body) => {
  res.writeHead(status, { 'content-type': 'application/json' });
  res.end(JSON.stringify(body));
};

http
  .createServer((req, res) => {
    if (req.url === '/api/ping') {
      const pod = { ok: true, name: 'agent-pod', podVersion: 'stand-in', protocolVersion: 1, requiresAuth: true, hostName: 'test' };
      return send(res, 200, mode === 'foreign' ? { hello: 'world' } : pod);
    }
    if (req.headers.authorization !== 'Bearer ' + token) {
      return send(res, 401, { error: { code: 'unauthorized', message: 'Pairing token required' } });
    }
    if (req.url === '/api/state') {
      return send(res, 200, {
        sessions: [
          { id: 's1', projectId: 'p1', title: 'Fix login', phase: 'waiting', pendingRequestCount: 1 },
          { id: 's2', projectId: 'p1', title: 'Write docs', phase: 'running', pendingRequestCount: 0 },
        ],
        projects: [{ id: 'p1', name: 'website' }],
        requests: [{ kind: 'permission', id: 'r1', sessionId: 's1', toolName: 'Bash', summary: 'Run npm test' }],
        settings: { desktopNotifications: true },
      });
    }
    if (req.url === '/api/pairing') {
      return send(res, 200, {
        links: [
          { kind: 'local', url: 'http://127.0.0.1:' + port + '/#token=' + token },
          { kind: 'tailscale', url: 'http://pod-test.example.ts.net:' + port + '/#token=' + token },
        ],
        qrDataUrl: null,
        tokenPreview: 'abab...abab',
        rotatedAt: 0,
      });
    }
    return send(res, 404, { error: { code: 'not_found', message: 'Not found' } });
  })
  .listen(port, '127.0.0.1', () => console.log('stand-in daemon listening in ' + process.cwd()));

process.on('SIGTERM', () => process.exit(0));
"""

@MainActor
private func waitUntil(timeout: TimeInterval, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
}

/// Asks the system for a port nobody listens on.
private func freePort() -> Int {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return 47_811 }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr(PodConfig.loopbackHost)
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
            bind(descriptor, generic, length) == 0 && getsockname(descriptor, generic, &length) == 0
        }
    }
    return bound ? Int(UInt16(bigEndian: address.sin_port)) : 47_811
}

private func nodeIsAvailable(shell: String, environment: [String: String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-lc", "command -v node"]
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return false
    }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

private func makePretendCheckout(_ scratch: Scratch) throws -> URL {
    // The space in the name checks that no path is ever pasted into a shell command unquoted.
    let repo = try scratch.folder("pretend checkout")
    let source = repo.appendingPathComponent("apps/server/src", isDirectory: true)
    let bin = repo.appendingPathComponent("node_modules/.bin", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try Data("// Stand-in entry file. The stand-in runner ignores it.\n".utf8).write(to: source.appendingPathComponent("main.ts"))
    try Data(standInDaemon.utf8).write(to: bin.appendingPathComponent("tsx"))
    return repo
}

@MainActor
private final class Counter {
    var count = 0
    var wasOnMainThread = false
}

/// The plumbing behind quitting on `kill <pid>`: work handed to the main run loop from other
/// threads, and signals turned into calls on the main thread.
@MainActor
private func testMainRunLoop() async {
    Check.section("main run loop and signals")
    let handedOver = Counter()
    DispatchQueue.global().async {
        MainRunLoop.perform {
            handedOver.count += 1
            handedOver.wasOnMainThread = pthread_main_np() != 0
        }
    }
    Check.that(await waitUntil(timeout: 3) { handedOver.count == 1 }, "work handed over from a background thread runs")
    Check.that(handedOver.wasOnMainThread, "and it runs on the main thread")

    let signals = Counter()
    let source = SignalWatcher.watch(SIGUSR1) {
        signals.count += 1
        signals.wasOnMainThread = pthread_main_np() != 0
    }
    // Sent more than once: a signal that arrives before the watcher is fully set up is dropped.
    let delivered = await waitUntil(timeout: 3) {
        kill(getpid(), SIGUSR1)
        return signals.count > 0
    }
    Check.that(delivered, "a watched signal reaches its handler and does not end the process")
    Check.that(signals.wasOnMainThread, "the signal handler runs on the main thread")
    source.cancel()
}

@MainActor
func runLifecycleTests(scratch: Scratch) async throws {
    await testMainRunLoop()
    try await testSpawnMechanics(scratch: scratch)

    Check.section("daemon lifecycle (stand-in daemon)")
    let environment = ProcessInfo.processInfo.environment
    guard nodeIsAvailable(shell: DaemonLauncher.loginShell(environment: environment), environment: environment) else {
        print("  skipped: node was not found through the login shell")
        return
    }

    let repo = try makePretendCheckout(scratch)
    let port = freePort()
    let config = PodConfig(
        port: port,
        dataDirectory: scratch.root.appendingPathComponent("data", isDirectory: true),
        repoRoot: repo,
        logDirectory: scratch.root.appendingPathComponent("logs", isDirectory: true)
    )
    let client = DaemonClient(config: config)
    var stragglers: [DaemonChild] = []
    defer { for child in stragglers { child.terminate(grace: 1) } }

    Check.equal(await client.ping(timeout: 1), .unreachable, "nothing answers before the start")

    // The self-test never starts a daemon unless asked to, and gives up quickly.
    let before = Date()
    Check.equal(await SelfTest.run(config: config, options: LaunchOptions(selfTest: true), environment: environment), 1, "self-test fails without a daemon")
    Check.that(Date().timeIntervalSince(before) < 4, "and fails quickly")
    Check.equal(await client.ping(timeout: 1), .unreachable, "and starts nothing")

    // Start.
    let supervisor = DaemonSupervisor(config: config, client: client, environment: environment)
    var launches = 0
    let ping = try await supervisor.ensureRunning { launches += 1 }
    Check.equal(ping.podVersion, "stand-in", "the started daemon answers")
    Check.equal(launches, 1, "one daemon was started")
    Check.that(supervisor.ownsDaemon, "the supervisor owns the daemon it started")
    let firstPid = supervisor.child?.pid ?? 0
    if let child = supervisor.child { stragglers.append(child) }

    // Talk to it.
    let token = try TokenStore.read(from: config.tokenFile)
    let state = try await client.state(token: token)
    Check.equal(state.sessions.map(\.id), ["s1", "s2"], "state is fetched with the token from the data folder")
    Check.equal(SessionTracker.summarize(state).waiting.first?.detail, "Run npm test", "the waiting row shows the request")
    let pairing = try await client.pairing(token: token)
    Check.equal(pairing.bestRemoteLink?.hasPrefix("http://pod-test.example.ts.net:"), true, "the phone link is the remote one")
    do {
        _ = try await client.state(token: Secret(String(repeating: "0", count: 64)))
        Check.that(false, "a wrong token must be refused")
    } catch {
        Check.equal(error as? DaemonError, .unauthorized, "a wrong token is reported as unauthorized")
    }

    let log = LogTail.read(config.daemonLogFile)
    Check.that(log.contains("stand-in daemon listening in"), "the daemon output goes to the log file")
    Check.that(log.contains("pretend checkout"), "the working directory is the checkout")

    // Never a second daemon.
    _ = try await supervisor.ensureRunning { launches += 1 }
    Check.equal(launches, 1, "asking again starts nothing")
    Check.equal(supervisor.child?.pid, firstPid, "and keeps the same process")

    let visitor = DaemonSupervisor(config: config, client: client, environment: environment)
    _ = try await visitor.ensureRunning { launches += 1 }
    Check.equal(launches, 1, "a second app attaches to the running daemon")
    Check.that(!visitor.ownsDaemon, "and does not own it")
    await visitor.stop()
    visitor.stopBlocking(grace: 1)
    if case .pod = await client.ping() {} else { Check.that(false, "a daemon started by someone else is left running") }

    Check.equal(await SelfTest.run(config: config, options: LaunchOptions(selfTest: true), environment: environment), 0, "self-test passes against a running daemon")

    // Stop.
    await supervisor.stop()
    Check.equal(await client.ping(timeout: 1), .unreachable, "the owner stops its daemon")
    Check.that(kill(-firstPid, 0) != 0, "nothing of its process group is left")
    Check.that(!supervisor.ownsDaemon && supervisor.child == nil, "ownership ends with the stop")

    // A daemon that dies on its own is noticed once.
    _ = try await supervisor.ensureRunning { launches += 1 }
    Check.equal(launches, 2, "it can be started again")
    let secondPid = supervisor.child?.pid ?? 0
    if let child = supervisor.child { stragglers.append(child) }
    Check.that(supervisor.takeUnexpectedExit() == nil, "a running daemon is not reported as gone")
    kill(-secondPid, SIGKILL)
    var reported: StartupFailure?
    _ = await waitUntil(timeout: 3) {
        reported = supervisor.takeUnexpectedExit()
        return reported != nil
    }
    if case .exitedEarly(let reason, _)? = reported {
        Check.equal(reason, "signal 9", "the exit is described")
    } else {
        Check.that(false, "the unexpected exit was not reported")
    }
    Check.that(supervisor.takeUnexpectedExit() == nil && supervisor.child == nil, "and only reported once")

    // The self-test can also run the whole cycle on its own.
    Check.equal(
        await SelfTest.run(config: config, options: LaunchOptions(selfTest: true, spawnDaemon: true), environment: environment), 0,
        "self-test with --spawn starts a daemon, checks it and stops it"
    )
    Check.equal(await client.ping(timeout: 1), .unreachable, "and leaves nothing running")

    // Quitting stops an owned daemon on the spot, without help from any other task.
    let quitting = DaemonSupervisor(config: config, client: client, environment: environment)
    _ = try await quitting.ensureRunning()
    let quittingPid = quitting.child?.pid ?? 0
    if let child = quitting.child { stragglers.append(child) }
    Check.that(quitting.ownsDaemon && quittingPid != 0, "a daemon is owned again")
    let stopStarted = Date()
    quitting.stopBlocking(grace: 5)
    Check.that(kill(-quittingPid, 0) != 0, "the blocking stop returns only once the whole process group is gone")
    Check.that(Date().timeIntervalSince(stopStarted) < 4, "and it does not wait out the grace period for a daemon that obeys")
    Check.that(quitting.child == nil, "ownership ends with the blocking stop")
    Check.equal(await client.ping(timeout: 1), .unreachable, "nothing answers afterwards")

    // A daemon that exits during startup fails fast, with its output.
    var crashEnvironment = environment
    crashEnvironment["POD_FAKE_MODE"] = "crash"
    let crashing = DaemonSupervisor(config: config, client: client, environment: crashEnvironment)
    do {
        _ = try await crashing.ensureRunning()
        Check.that(false, "a crashing daemon must fail the start")
    } catch StartupFailure.exitedEarly(let reason, let output) {
        Check.equal(reason, "exit code 3", "the exit code is reported")
        Check.that(output.contains("refusing to start"), "with the last output of the daemon")
    }
    Check.that(crashing.child == nil, "a daemon that exited is not owned")

    // A daemon that never answers times out, and a retry replaces it instead of adding one.
    var silentEnvironment = environment
    silentEnvironment["POD_FAKE_MODE"] = "silent"
    let silent = DaemonSupervisor(config: config, client: client, environment: silentEnvironment)
    silent.startTimeout = 3
    do {
        _ = try await silent.ensureRunning()
        Check.that(false, "a silent daemon must time out")
    } catch StartupFailure.timedOut(let seconds, _) {
        Check.equal(seconds, 3, "the timeout is reported")
    }
    let stalePid = silent.child?.pid ?? 0
    if let child = silent.child { stragglers.append(child) }
    Check.that(stalePid != 0 && kill(-stalePid, 0) == 0, "the silent daemon is still running after the timeout")
    do {
        _ = try await silent.ensureRunning()
        Check.that(false, "the retry must time out as well")
    } catch StartupFailure.timedOut {
        Check.that(await waitUntil(timeout: 3) { kill(-stalePid, 0) != 0 }, "the retry stopped the first silent daemon before starting another")
    }
    if let child = silent.child { stragglers.append(child) }
    await silent.stop()

    // Something that is not Pod on the port: nothing is started.
    var foreignEnvironment = environment
    foreignEnvironment["POD_FAKE_MODE"] = "foreign"
    let foreign = try DaemonLauncher.spawn(DaemonLauncher.plan(config: config, environment: foreignEnvironment))
    stragglers.append(foreign)
    Check.that(await waitUntil(timeout: 20) { await client.ping(timeout: 1) == .foreign }, "the other program answers")
    let blocked = DaemonSupervisor(config: config, client: client, environment: environment)
    do {
        _ = try await blocked.ensureRunning { launches += 1 }
        Check.that(false, "a port taken by another program must fail the start")
    } catch StartupFailure.portInUse(let taken) {
        Check.equal(taken, port, "the taken port is reported")
    }
    Check.equal(launches, 2, "and no daemon is started next to it")
    foreign.terminate(grace: 3)
    Check.equal(await client.ping(timeout: 1), .unreachable, "everything is stopped at the end")
}

@MainActor
private func testSpawnMechanics(scratch: Scratch) async throws {
    Check.section("process handling")
    let folder = try scratch.folder("spawn folder")
    let logFile = folder.appendingPathComponent("logs/daemon.log")
    func plan(_ script: String) -> DaemonLaunchPlan {
        DaemonLaunchPlan(
            shell: "/bin/sh",
            arguments: ["-c", script],
            environment: ["PATH": "/usr/bin:/bin", "POD_TEST_VALUE": "42"],
            workingDirectory: folder,
            logFile: logFile
        )
    }

    let child = try DaemonLauncher.spawn(plan("echo \"in $(pwd)\"; echo \"value $POD_TEST_VALUE\"; echo problem >&2; sleep 30 & sleep 30"))
    defer { child.terminate(grace: 1) }
    Check.that(await waitUntil(timeout: 3) { LogTail.read(logFile).contains("problem") }, "output and errors reach the log file")
    let output = LogTail.read(logFile)
    Check.that(output.contains("value 42"), "the environment is passed on")
    Check.that(output.contains("spawn folder"), "the working directory is set")
    Check.that(child.isRunning, "the process is running")
    Check.equal(getpgid(child.pid), child.pid, "it leads its own process group")
    Check.that(getpgid(child.pid) != getpgrp(), "which is not the group of this process")
    let mode = (try? FileManager.default.attributesOfItem(atPath: logFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    Check.equal(mode & 0o077, 0, "the log file is private")

    let began = Date()
    child.terminate(grace: 3)
    Check.that(!child.isRunning, "terminate stops the process")
    Check.that(kill(-child.pid, 0) != 0, "and everything else in its group")
    Check.that(Date().timeIntervalSince(began) < 2.5, "without waiting for the whole grace period")
    child.terminate(grace: 3)
    Check.that(child.pollExit() != nil, "terminating twice is harmless")

    let stubborn = try DaemonLauncher.spawn(plan("trap '' TERM; echo ready; while true; do sleep 1; done"))
    defer { stubborn.terminate(grace: 1) }
    Check.that(await waitUntil(timeout: 3) { LogTail.read(logFile).contains("ready") }, "the second process started")
    stubborn.terminate(grace: 0.5)
    Check.that(!stubborn.isRunning, "a process that ignores the polite request is killed")
    Check.that(await waitUntil(timeout: 3) { kill(-stubborn.pid, 0) != 0 }, "together with its group")

    let quick = try DaemonLauncher.spawn(plan("echo bye; exit 3"))
    var status: Int32?
    _ = await waitUntil(timeout: 3) {
        status = quick.pollExit()
        return status != nil
    }
    Check.equal(status.map(DaemonChild.describe(status:)), "exit code 3", "an exit on its own is noticed")
    Check.equal(LogTail.read(logFile), "bye", "each start begins a new log")
    let previous = LogTail.read(folder.appendingPathComponent("logs/daemon.previous.log"))
    Check.that(previous.contains("ready"), "and the log of the run before is kept")

    var broken = plan("true")
    broken.shell = folder.appendingPathComponent("no-such-shell").path
    do {
        _ = try DaemonLauncher.spawn(broken)
        Check.that(false, "a missing shell must fail")
    } catch {
        if case .spawnFailed? = error as? DaemonLaunchError {} else { Check.that(false, "a missing shell is a spawn failure") }
    }
}
