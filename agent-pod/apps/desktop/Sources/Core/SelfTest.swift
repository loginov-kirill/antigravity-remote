import Foundation

/// The `--self-test` mode: checks the daemon connection from the command line without creating
/// a window. Prints one line per step and never prints the token.
@MainActor
enum SelfTest {
    /// Returns the process exit code: 0 when every step passed, 1 otherwise.
    static func run(config: PodConfig, options: LaunchOptions, environment: [String: String]) async -> Int32 {
        report("config", "ok (port \(config.port), repository \(config.repoRoot == nil ? "not set" : "set"))")

        let client = DaemonClient(config: config)
        let supervisor = DaemonSupervisor(config: config, client: client, environment: environment)
        var passed = await connect(client: client, supervisor: supervisor, config: config, options: options)
        if passed {
            passed = await checkToken(client: client, config: config)
        }

        if supervisor.child != nil {
            await supervisor.stop()
            if case .unreachable = await client.ping(timeout: 1) {
                report("daemon", "stopped")
            } else {
                report("daemon", "FAILED (still answering after it was told to stop)")
                passed = false
            }
        }

        report("result", passed ? "ok" : "FAILED")
        return passed ? 0 : 1
    }

    private static func connect(client: DaemonClient, supervisor: DaemonSupervisor, config: PodConfig, options: LaunchOptions) async -> Bool {
        switch await client.ping(timeout: 2) {
        case .pod(let ping):
            report("ping", "ok (\(describe(ping)))")
            return true
        case .foreign:
            report("ping", "FAILED (port \(config.port) answers, but it is not \(ProductName.display))")
            return false
        case .unreachable:
            guard options.spawnDaemon else {
                report("ping", "FAILED (no answer on port \(config.port))")
                return false
            }
            report("ping", "no answer on port \(config.port), starting the daemon")
            do {
                let ping = try await supervisor.ensureRunning()
                report("daemon", supervisor.ownsDaemon ? "started" : "already started by someone else")
                report("ping", "ok (\(describe(ping)))")
                return true
            } catch let failure as StartupFailure {
                let text = FailureText.describe(failure, config: config)
                report("daemon", "FAILED (\(text.title): \(text.message))")
                if !text.log.isEmpty { print(text.log) }
                return false
            } catch {
                report("daemon", "FAILED (cancelled)")
                return false
            }
        }
    }

    private static func checkToken(client: DaemonClient, config: PodConfig) async -> Bool {
        let token: Secret
        do {
            token = try TokenStore.read(from: config.tokenFile)
        } catch {
            let failure = StartupFailure.token((error as? TokenError) ?? .unreadable)
            report("token", "FAILED (\(FailureText.describe(failure, config: config).title))")
            return false
        }
        let mode = (try? FileManager.default.attributesOfItem(atPath: config.tokenFile.path)[.posixPermissions] as? NSNumber)?.intValue
        let modeText = mode.map { String($0 & 0o777, radix: 8) } ?? "unknown"
        report("token", "ok (\(token.value.count) hex characters, file mode \(modeText))")

        do {
            let snapshot = try await client.state(token: token)
            let waiting = snapshot.sessions.filter { $0.phase == .waiting }.count
            report("state", "ok (\(snapshot.sessions.count) sessions, \(snapshot.projects.count) projects, \(waiting) waiting)")
        } catch {
            report("state", "FAILED (\(describe(error)))")
            return false
        }

        // Informational: the phone pairing endpoint does not decide the result.
        do {
            let pairing = try await client.pairing(token: token)
            report("pairing", pairing.bestRemoteLink == nil ? "ok (remote access is off)" : "ok (a link for a phone is available)")
        } catch {
            report("pairing", "skipped (\(describe(error)))")
        }
        return true
    }

    private static func describe(_ ping: PingResponse) -> String {
        "\(ping.name) \(ping.podVersion ?? "unknown version"), protocol \(ping.protocolVersion.map(String.init) ?? "unknown")"
    }

    private static func describe(_ error: Error) -> String {
        switch error as? DaemonError {
        case .unauthorized: return "the daemon refused the token"
        case .http(let status): return "HTTP \(status)"
        case .unreachable: return "no answer"
        case .badResponse: return "unexpected answer"
        case nil: return "unexpected error"
        }
    }

    private static func report(_ step: String, _ text: String) {
        print("\(step): \(text)")
        fflush(stdout)
    }
}
