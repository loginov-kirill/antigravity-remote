import Foundation

enum StartupFailure: Error, Equatable {
    /// Something that is not Pod answers on the port.
    case portInUse(Int)
    case launch(DaemonLaunchError)
    case exitedEarly(reason: String, log: String)
    case timedOut(seconds: Int, log: String)
    case token(TokenError)
    case pageLoad(String)
}

/// Makes sure exactly one daemon answers on the configured port, starting one only when none does,
/// and remembers whether this app is the one that started it.
@MainActor
final class DaemonSupervisor {
    let config: PodConfig
    let client: DaemonClient
    private let environment: [String: String]
    /// The daemon this app started, while it is still believed to be running.
    private(set) var child: DaemonChild?
    /// How long a freshly started daemon may take to answer its first ping.
    var startTimeout: TimeInterval = 45

    init(config: PodConfig, client: DaemonClient, environment: [String: String]) {
        self.config = config
        self.client = client
        self.environment = environment
    }

    /// True while a daemon started by this app is running.
    var ownsDaemon: Bool { child?.isRunning == true }

    /// Returns once a Pod daemon answers. `onLaunch` runs when a daemon had to be started.
    func ensureRunning(onLaunch: (() -> Void)? = nil) async throws -> PingResponse {
        for attempt in 0..<2 {
            switch await client.ping() {
            case .pod(let ping):
                if let child, !child.isRunning { self.child = nil }
                return ping
            case .foreign:
                throw StartupFailure.portInUse(config.port)
            case .unreachable:
                // One more try, so a daemon that was busy for a moment is not mistaken for a missing one.
                if attempt == 0 { try await Task.sleep(for: .milliseconds(250)) }
            }
        }

        // A daemon from an earlier attempt that never answered is stopped before another one starts.
        await stop(grace: 3)

        let plan: DaemonLaunchPlan
        let started: DaemonChild
        do {
            plan = try DaemonLauncher.plan(config: config, environment: environment)
            started = try DaemonLauncher.spawn(plan)
        } catch let error as DaemonLaunchError {
            throw StartupFailure.launch(error)
        }
        child = started
        onLaunch?()

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(startTimeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            if case .pod(let ping) = await client.ping(timeout: 1) {
                // If our process is gone, the answer comes from a daemon somebody else started.
                if !started.isRunning { child = nil }
                return ping
            }
            if let status = started.pollExit() {
                child = nil
                throw StartupFailure.exitedEarly(reason: DaemonChild.describe(status: status), log: LogTail.read(plan.logFile))
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw StartupFailure.timedOut(seconds: Int(startTimeout), log: LogTail.read(plan.logFile))
    }

    /// Reports, once, that the daemon this app started has exited on its own.
    func takeUnexpectedExit() -> StartupFailure? {
        guard let child, let status = child.pollExit() else { return nil }
        self.child = nil
        return .exitedEarly(reason: DaemonChild.describe(status: status), log: LogTail.read(config.daemonLogFile))
    }

    /// Stops the daemon this app started, if any, without blocking the main thread.
    func stop(grace: TimeInterval = 5) async {
        guard let child else { return }
        self.child = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                child.terminate(grace: grace)
                continuation.resume()
            }
        }
    }

    /// Stops the daemon this app started and waits for it, for up to `grace` seconds and a moment.
    /// For quitting, when there is nothing left to keep responsive.
    func stopBlocking(grace: TimeInterval) {
        guard let child else { return }
        self.child = nil
        child.terminate(grace: grace)
    }
}

/// Plain words for every way startup can fail, shared by the error view and the self-test.
struct FailureText: Equatable {
    var title: String
    var message: String
    /// Last lines of the daemon output, when there are any.
    var log: String = ""

    static func describe(_ failure: StartupFailure, config: PodConfig) -> FailureText {
        switch failure {
        case .portInUse(let port):
            return FailureText(
                title: "Port \(port) is taken",
                message: "Another program answers on port \(port), and it is not \(ProductName.display). Quit that program, or run \(ProductName.display) on a different port with POD_PORT."
            )
        case .launch(.repoNotConfigured):
            return FailureText(
                title: "\(ProductName.display) is not running",
                message: "The \(ProductName.display) daemon is not running, and this app does not know where the \(ProductName.display) repository is. Build the app with \"make app\" inside the repository, or set POD_REPO."
            )
        case .launch(.repoMissing(let path)):
            return FailureText(
                title: "\(ProductName.display) repository not found",
                message: "There is no folder at \(path). Build the app again with \"make app\" from the current checkout, or set POD_REPO."
            )
        case .launch(.repoIncomplete(let path, let missing)):
            return FailureText(
                title: "\(ProductName.display) is not installed yet",
                message: "\(missing) is missing in \(path). Run \"npm install\" there and try again."
            )
        case .launch(.spawnFailed(let reason)):
            return FailureText(title: "\(ProductName.display) could not start", message: "The daemon could not be started: \(reason)")
        case .exitedEarly(let reason, let log):
            return FailureText(
                title: "\(ProductName.display) stopped",
                message: "The \(ProductName.display) daemon stopped (\(reason)). Its last output is below.",
                log: log
            )
        case .timedOut(let seconds, let log):
            return FailureText(
                title: "\(ProductName.display) is taking too long",
                message: "The \(ProductName.display) daemon did not answer within \(seconds) seconds.",
                log: log
            )
        case .token(.missing):
            return FailureText(
                title: "Pairing token not found",
                message: "token.json is missing in \(config.dataDirectory.path). The daemon creates it when it starts with that data folder."
            )
        case .token(.unreadable):
            return FailureText(
                title: "Pairing token not readable",
                message: "token.json in \(config.dataDirectory.path) could not be read. Check the permissions of that folder."
            )
        case .token(.malformed):
            return FailureText(
                title: "Pairing token not valid",
                message: "token.json in \(config.dataDirectory.path) does not hold a valid token. Restart the daemon to create a new one."
            )
        case .pageLoad(let reason):
            return FailureText(title: "\(ProductName.display) could not be shown", message: Redactor.redact(reason))
        }
    }
}
