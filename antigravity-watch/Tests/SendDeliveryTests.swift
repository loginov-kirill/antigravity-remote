import Foundation

/// One tap on Send is delivered once (`Shared/Logic/SendDelivery.swift`).
/// Guards the defect where a send that the Mac answered too slowly was posted again to the cloud.
enum SendDeliveryTests {
    private enum Reply { case status(Int), dead, silent }

    /// Plays back one reply per request and remembers what was asked.
    private final class Network: @unchecked Sendable {
        var replies: [Reply]
        var hosts: [String] = []
        var keys: [String?] = []
        init(_ replies: [Reply]) { self.replies = replies }

        func attempt(_ hop: SendHop) -> SendOutcome {
            hosts.append(hop.request.url?.host ?? "")
            keys.append(hop.request.value(forHTTPHeaderField: SendAction.headerField))
            switch replies.removeFirst() {
            case .dead: return .notDelivered
            case .silent: return .unconfirmed
            case .status(let code):
                let http = HTTPURLResponse(url: hop.request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return SendTransport.outcome(data: Data(), http: http)
            }
        }
    }

    private static func hop(_ host: String, _ runtime: BridgeRuntime) -> SendHop {
        SendHop(request: URLRequest(url: URL(string: "http://\(host)/api/chat/new")!), runtime: runtime, session: .shared)
    }

    private static let routes = [hop("lan", .mac), hop("tunnel", .mac), hop("cloud", .cloud)]

    /// Runs the async loop to its end. The stand-in network never suspends for real.
    private static func deliver(_ action: SendAction?, _ replies: [Reply]) -> (report: SendReport, network: Network) {
        final class Box: @unchecked Sendable { var report = SendReport() }
        let network = Network(replies)
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.report = await SendDelivery.run(routes, action: action) { network.attempt($0) }
            done.signal()
        }
        done.wait()
        return (box.report, network)
    }

    private static func runRouteTests() {
        TestRunner.group("Routes of one send")
        var action = SendAction()
        var result = deliver(action, [.silent, .status(200)])
        TestRunner.equal("a silent local network is followed by the tunnel", result.network.hosts, ["lan", "tunnel"])
        TestRunner.equal("with the same key", result.network.keys, [action.key, action.key])
        TestRunner.check("and the answer settles it", !action.isUnconfirmed && result.report.answeredHop == 1)

        action = SendAction()
        result = deliver(action, [.silent, .dead])
        TestRunner.equal("a message the Mac may have never goes to the cloud", result.network.hosts, ["lan", "tunnel"])
        TestRunner.equal("the person is told", action.unconfirmedAnswer?.http.statusCode, 504)
        TestRunner.check("in words", String(data: action.unconfirmedAnswer?.data ?? Data(), encoding: .utf8)?.contains("Your Mac may already have this message") == true)

        action = SendAction()
        result = deliver(action, [.dead, .status(504)])
        TestRunner.equal("a tunnel that gave up waiting counts as delivered", result.network.hosts, ["lan", "tunnel"])

        action = SendAction()
        result = deliver(action, [.dead, .status(530), .status(200)])
        TestRunner.equal("a sleeping Mac still hands over to the cloud", result.network.hosts, ["lan", "tunnel", "cloud"])
        TestRunner.equal("which answered", action.answeredBy, .cloud)

        action = SendAction()
        result = deliver(action, [.status(500)])
        TestRunner.equal("an error from the Mac is an answer", result.network.hosts, ["lan"])

        result = deliver(nil, [.silent, .silent, .status(200)])
        TestRunner.equal("a request that is safe to repeat goes everywhere", result.network.hosts, ["lan", "tunnel", "cloud"])
        TestRunner.equal("without a key", result.network.keys, [nil, nil, nil])
    }

    private static func runRetryTests() {
        TestRunner.group("Pressing Send again")
        let pinned = SendAction(key: "outbox-1", onlyRuntime: .mac, isUnconfirmed: true)
        let retry = deliver(pinned, [.dead, .dead])
        TestRunner.equal("a stored message stays with the Mac", retry.network.hosts, ["lan", "tunnel"])
        TestRunner.check("and is still in doubt", pinned.unconfirmedAnswer != nil)

        let memory = SendActionMemory()
        let start = Date(timeIntervalSince1970: 1_798_632_400)
        let body = Data(#"{"text":"hi","projectId":"p"}"#.utf8)
        let reordered = Data(#"{"projectId":"p","text":"hi"}"#.utf8)
        func action(_ data: Data, after seconds: TimeInterval) -> SendAction {
            memory.action(pathAndQuery: "/api/chat/new", body: data, now: start.addingTimeInterval(seconds))!
        }
        let first = action(body, after: 0)
        first.record(.unconfirmed, from: .mac)
        memory.settle(first, now: start)
        let again = action(reordered, after: 60)
        TestRunner.equal("the same text after no answer repeats the action", again.key, first.key)
        TestRunner.check("on the same runtime", !again.mayTry(.cloud))
        TestRunner.check("another text is another action", action(Data(#"{"text":"yes"}"#.utf8), after: 60).key != first.key)
        TestRunner.check("so is the same text later on", action(body, after: 181).key != first.key)

        let settled = action(body, after: 200)
        settled.record(.unconfirmed, from: .mac)
        settled.record(.answered(Data(), HTTPURLResponse()), from: .mac)
        memory.settle(settled, now: start.addingTimeInterval(200))
        TestRunner.check("and the same text after an answer", action(body, after: 201).key != settled.key)
    }

    private static func runRuleTests() {
        TestRunner.group("Which requests are sends")
        for path in ["/api/chat/cc:1/send", "/api/chat/new", "/api/chat/new/voice?lang=en-US", "/api/chat/new/upload?reset=1",
                     "/api/chat/1/voice?lang=en-US", "/api/chat/1/upload?autoSend=1", "/api/chat/1/handoff", "/api/chat/1/retry", "/api/walk-talk/turn"] {
            TestRunner.check(path, SendRoute.isSend(path))
        }
        for path in ["/api/status?lite=1", "/api/model/select", "/api/chat/1/read", "/api/chat/1/stop", "/api/chat/1/voice?lang=en-US&transcribeOnly=1"] {
            TestRunner.check("not \(path)", !SendRoute.isSend(path))
        }

        TestRunner.group("How long to wait")
        let first = SendBudget.forSend(timeout: 15, isLAN: true, isUpload: false, hasNextMacRoute: true, hasNextRoute: true)
        TestRunner.equal("a dead local address is left after 2.5 s", first.connect, 2.5)
        let last = SendBudget.forSend(timeout: 15, isLAN: true, isUpload: false, hasNextMacRoute: false, hasNextRoute: true)
        TestRunner.equal("the last route to the Mac may take its time", last.answer, 15)
        let voice = SendBudget.forSend(timeout: 40, isLAN: true, isUpload: true, hasNextMacRoute: true, hasNextRoute: true)
        TestRunner.equal("a voice note is not cut off after seconds (section 54)", voice.answer, 25)
    }

    static func run() {
        runRouteTests()
        runRetryTests()
        runRuleTests()
    }
}
