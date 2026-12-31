import Foundation

// MARK: - Listening To Pod

/// Follows Pod's chats over its event socket: one snapshot when the connection opens, then only what
/// changes. The socket is the one Pod's own page uses, so any daemon version works. All reading and
/// parsing happens off the main thread. While Pod is down this costs one refused connection every
/// 30 seconds, and nothing at all on a Mac that never had Pod.
final class PodLive: @unchecked Sendable {
    /// `defaults write com.solotounicorn.AntigravityHUD forwardClaudeChatsToPodV1 -bool false`
    /// brings back the HUD's own runtime for every Claude chat, without a new build or a restart.
    static let enabledDefaultsKey = "forwardClaudeChatsToPodV1"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    static let shared = PodLive()

    let endpoint: PodEndpoint
    private let lock = NSLock()
    private var mirror = PodMirror()
    private var isConnected = false
    private var loop: Task<Void, Never>?

    private static let helloTimeout: TimeInterval = 10
    private static let pingInterval: TimeInterval = 20

    init(endpoint: PodEndpoint = .live) {
        self.endpoint = endpoint
    }

    /// `onChange` runs on a background thread when a phase, a request or the connection changed.
    func start(onChange: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard loop == nil else { return }
            loop = Task.detached(priority: .utility) { [weak self] in
                var failures = 0
                while !Task.isCancelled {
                    guard let self else { return }
                    let token = Self.isEnabled ? self.endpoint.readToken() : nil
                    if let token, await self.listen(token: token, onChange: onChange) {
                        failures = 0
                    } else {
                        failures += 1
                    }
                    try? await Task.sleep(nanoseconds: UInt64(PodTransport.retryDelay(afterFailures: failures) * 1e9))
                }
            }
        }
    }

    func stop() {
        lock.withLock {
            loop?.cancel()
            loop = nil
            isConnected = false
        }
    }

    /// Pod's chats right now, or `nil` when it cannot be asked.
    var current: PodMirror? {
        guard Self.isEnabled else { return nil }
        return lock.withLock { isConnected ? mirror : nil }
    }

    /// The same, possibly from before Pod went away. Good for what does not change, such as whose chat it is.
    var lastKnown: PodMirror {
        lock.withLock { mirror }
    }

    /// For a reply: when the socket is not up (just launched, Pod restarting) Pod is asked directly.
    func reach(claudeSessionId: String) async -> (reach: PodReach, mirror: PodMirror) {
        guard Self.isEnabled, FileManager.default.fileExists(atPath: endpoint.tokenFile.path) else {
            return (.notUsed, PodMirror())
        }
        var known = current
        if known == nil,
           let data = try? await PodClient(timeout: 4, endpoint: endpoint).get("/api/state"),
           let snapshot = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            var fresh = PodMirror()
            if fresh.load(snapshot: snapshot) { known = fresh }
        }
        guard let known else { return (.unreachable, PodMirror()) }
        return (.reachable(known.session(claudeSessionId: claudeSessionId)?.phase), known)
    }

    /// One connection, from the handshake to its end. False when it never got as far as a snapshot.
    private func listen(token: String, onChange: @escaping @Sendable () -> Void) async -> Bool {
        guard let url = URL(string: endpoint.origin.replacingOccurrences(of: "http", with: "ws", options: .anchored) + "/ws/events"),
              let hello = try? JSONSerialization.data(withJSONObject: ["type": "auth", "token": token, "protocolVersion": 1] as [String: Any]),
              let auth = String(data: hello, encoding: .utf8) else { return false }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        // These would end a quiet connection. The pings below notice a dead one.
        config.timeoutIntervalForRequest = 7 * 24 * 3600
        config.timeoutIntervalForResource = 7 * 24 * 3600
        let session = URLSession(configuration: config, delegate: RedirectRefuser(), delegateQueue: nil)
        let socket = session.webSocketTask(with: url)
        // The snapshot is close to the default limit of 1 MB, and a frame above the limit ends the connection.
        socket.maximumMessageSize = 64 * 1024 * 1024
        let pulse = PodPulse()
        let watchdog = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(Self.helloTimeout * 1e9))
            while !Task.isCancelled {
                guard Self.isEnabled, pulse.takeSign() else {
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
                socket.sendPing { error in if error == nil { pulse.sign() } }
                try? await Task.sleep(nanoseconds: UInt64(Self.pingInterval * 1e9))
            }
        }
        defer {
            watchdog.cancel()
            socket.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }

        var gotSnapshot = false
        do {
            socket.resume()
            try await socket.send(.string(auth))
            while !Task.isCancelled {
                let data: Data
                switch try await socket.receive() {
                case .string(let text): data = Data(text.utf8)
                case .data(let raw): data = raw
                @unknown default: continue
                }
                // Read on a copy: nobody else writes to it, and the main thread never waits for a snapshot
                // of most of a megabyte to be parsed.
                var next = lastKnown
                guard let applied = next.apply(frame: data) else { continue }
                gotSnapshot = gotSnapshot || applied.isHello
                lock.withLock {
                    mirror = next
                    isConnected = gotSnapshot
                }
                if gotSnapshot { pulse.sign() }
                if applied.change == .status { onChange() }
            }
        } catch {
            // Refused, closed by Pod (restart, rotated token) or cut by the watchdog. The loop comes back.
        }
        let wasConnected = lock.withLock {
            defer { isConnected = false }
            return isConnected
        }
        if wasConnected { onChange() }
        return gotSnapshot
    }
}

/// Whether anything was heard since the last look.
private final class PodPulse: @unchecked Sendable {
    private let lock = NSLock()
    private var heard = false

    func sign() { lock.withLock { heard = true } }

    func takeSign() -> Bool {
        lock.withLock {
            defer { heard = false }
            return heard
        }
    }
}

// MARK: - Writing To A Chat Through Pod

/// Sends replies, answers and stops for one Claude chat to whoever owns it. Every call returns `nil`
/// when that is the HUD's own runtime, so the caller goes on as it did before Pod.
struct PodForwarder: Sendable {
    let live: PodLive
    /// Whether a `claude` process of the HUD is attached to the session.
    let hudIsLive: @Sendable (_ claudeSessionId: String) -> Bool
    /// Whether any `claude` process has the session open.
    let isOpenSomewhere: @Sendable (_ claudeSessionId: String) -> Bool

    /// Starting Claude Code and storing a photo both happen before Pod answers.
    var sendTimeout: TimeInterval = 25
    var answerTimeout: TimeInterval = 8
    /// Pod itself gives an interrupted turn 8 seconds.
    var stopTimeout: TimeInterval = 12

    func send(claudeSessionId: String, text: String, force: Bool, attachmentPaths: [String]) async -> PodForwardOutcome? {
        await forward(claudeSessionId) { session, _ in
            let files = attachmentPaths.map { path in
                (path: path, size: ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0)
            }
            let split = PodTransport.splitAttachments(files)
            var attachments: [[String: Any]] = []
            var byPath = split.byPath
            for path in split.inline {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty {
                    attachments.append(PodTransport.attachment(path: path, data: data))
                } else {
                    byPath.append(path)
                }
            }
            let body = PodTransport.messageBody(
                text: PodTransport.text(text, namingFiles: byPath),
                force: force,
                attachments: attachments
            )
            try await call("POST", "/api/sessions/\(session.id)/messages", body: body, timeout: sendTimeout)
            return .done
        }
    }

    /// `questionId` is the one the person saw. Pod checks the request once more when the answer lands,
    /// so of two taps only the first one counts.
    func answer(claudeSessionId: String, answers: [PodAnswer], action: String, questionId: String?) async -> PodForwardOutcome? {
        await forward(claudeSessionId) { session, mirror in
            let open = mirror.openRequests(of: session)
            let wanted = AGYDerive.normalizedQuestionId(questionId)
            guard let request = wanted == nil ? open.first : open.first(where: { $0.questionId == wanted }) else {
                if let refusal = AGYDerive.refusalForAnswer(requestedId: wanted, pendingId: open.first?.questionId) {
                    return .refused(refusal)
                }
                return .nothingWaiting
            }
            guard let response = PodRequestResponse.make(for: request, answers: answers, action: action) else {
                return .failed("No answer selected")
            }
            do {
                try await call(
                    "POST", "/api/sessions/\(session.id)/requests/\(request.id)", body: response.body, timeout: answerTimeout
                )
            } catch PodClient.Failure.http(404, _) {
                return .refused(.notPending)
            }
            return .done
        }
    }

    func stop(claudeSessionId: String) async -> PodForwardOutcome? {
        await forward(claudeSessionId) { session, _ in
            try await call("POST", "/api/sessions/\(session.id)/interrupt", body: nil, timeout: stopTimeout)
            return .done
        }
    }

    func cancelQueued(claudeSessionId: String, text: String) async -> PodForwardOutcome? {
        await forward(claudeSessionId) { session, _ in
            guard let message = session.queued(matching: text) else { return .failed("Queued message already dispatched") }
            try await call("DELETE", "/api/sessions/\(session.id)/queue/\(message.id)", body: nil, timeout: answerTimeout)
            return .done
        }
    }

    func sendQueuedNow(claudeSessionId: String, text: String) async -> PodForwardOutcome? {
        await forward(claudeSessionId) { session, _ in
            guard let message = session.queued(matching: text) else { return .failed("Queued message not found") }
            try await call("POST", "/api/sessions/\(session.id)/queue/\(message.id)/send-now", body: nil, timeout: sendTimeout)
            return .done
        }
    }

    // MARK: Routing

    private func call(_ method: String, _ path: String, body: [String: Any]?, timeout: TimeInterval) async throws {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        _ = try await PodClient(timeout: timeout, endpoint: live.endpoint).send(method: method, path: path, body: data)
    }

    private func forward(
        _ claudeSessionId: String,
        _ operation: (PodSession, PodMirror) async throws -> PodForwardOutcome
    ) async -> PodForwardOutcome? {
        var (reach, mirror) = await live.reach(claudeSessionId: claudeSessionId)
        while true {
            let route = PodOwnership.route(
                reach: reach,
                hudIsLive: hudIsLive(claudeSessionId),
                otherProcessIsLive: isOpenSomewhere(claudeSessionId)
            )
            guard route == .pod, let session = mirror.session(claudeSessionId: claudeSessionId) else {
                return route == .refuse ? .busyElsewhere : nil
            }
            do {
                return try await operation(session, mirror)
            } catch PodClient.Failure.http(let status, let message) where status != 401 && status != 403 {
                let reason = message ?? "The cockpit refused this (HTTP \(status))"
                guard status >= 500 else { return .failed(reason) }
                return PodForwardOutcome(
                    ok: false,
                    error: "\(reason). Check the chat before sending it again.",
                    mayHaveArrived: true
                )
            } catch PodClient.Failure.unconfirmed {
                return .unconfirmed
            } catch {
                // No connection, no token or a refused one: Pod did nothing with it. Decide once more
                // without Pod, which can no longer come out as `.pod`.
                reach = .unreachable
                mirror = PodMirror()
            }
        }
    }
}
