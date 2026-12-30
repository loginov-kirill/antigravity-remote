import Foundation

/// Polls GET /api/state every few seconds and reports what changed.
@MainActor
final class SessionMonitor {
    struct Update {
        var summary: AttentionSummary
        var changes: TrackerUpdate
        var settings: PodSettings
    }

    /// A snapshot arrived.
    var onUpdate: ((Update) -> Void)?
    /// The daemon stopped or started answering.
    var onReachabilityChange: ((Bool) -> Void)?
    /// The token on disk is not the one this monitor was started with.
    var onTokenChange: ((Secret) -> Void)?
    /// Runs before every poll, whatever its outcome.
    var onTick: (() -> Void)?

    private(set) var isReachable = false

    private let client: DaemonClient
    private let tokenFile: URL
    private let interval: Duration
    private var token: Secret?
    private var tracker = SessionTracker()
    private var loop: Task<Void, Never>?
    private var failures = 0
    private var isAsleep = false

    init(client: DaemonClient, tokenFile: URL, interval: Duration = .seconds(3)) {
        self.client = client
        self.tokenFile = tokenFile
        self.interval = interval
    }

    /// Starts polling with this token. The memory of what has been seen survives a restart,
    /// so sessions that were already known are not reported again.
    func start(token: Secret) {
        self.token = token
        failures = 0
        restartLoop()
    }

    func stop() {
        loop?.cancel()
        loop = nil
        token = nil
        setReachable(false)
    }

    /// The machine is going to sleep: stop asking.
    func pause() {
        isAsleep = true
        loop?.cancel()
        loop = nil
    }

    /// The machine woke up: ask again, after a moment for things to settle.
    func resume() {
        guard isAsleep else { return }
        isAsleep = false
        if token != nil { restartLoop(delay: .seconds(2)) }
    }

    private func restartLoop(delay: Duration = .zero) {
        loop?.cancel()
        guard !isAsleep else { return }
        loop = Task { [weak self, interval] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func poll() async {
        onTick?()
        guard let token else { return }
        do {
            let snapshot = try await client.state(token: token)
            guard !Task.isCancelled, self.token == token else { return }
            failures = 0
            setReachable(true)
            let changes = tracker.ingest(snapshot)
            onUpdate?(Update(summary: SessionTracker.summarize(snapshot), changes: changes, settings: snapshot.settings))
        } catch DaemonError.unauthorized {
            guard !Task.isCancelled else { return }
            // The token was rotated. Pick up the new one from the data directory.
            if let fresh = try? TokenStore.read(from: tokenFile), fresh != token {
                self.token = fresh
                onTokenChange?(fresh)
            } else {
                noteFailure()
            }
        } catch {
            guard !Task.isCancelled else { return }
            noteFailure()
        }
    }

    /// One slow answer is not an outage. Two in a row are.
    private func noteFailure() {
        failures += 1
        if failures >= 2 { setReachable(false) }
    }

    private func setReachable(_ reachable: Bool) {
        guard reachable != isReachable else { return }
        isReachable = reachable
        onReachabilityChange?(reachable)
    }
}
