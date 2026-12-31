import Foundation

/// Runs one quick, tool-less Claude call per request of the live page editor in Safari.
/// It has no tools, no settings and no project folder, so a hostile page can at worst get odd CSS.
enum PageEditAgent {
    /// Fast enough to wait for with a pencil in hand: about 3.5 seconds per edit when this was written.
    /// `defaults write com.solotounicorn.AntigravityHUD pageEditModelV1 <model>` picks another one.
    private static let defaultModel = "claude-sonnet-5-6"
    /// Below the 25 seconds the iPad waits.
    private static let timeout: TimeInterval = 22

    enum Outcome {
        case done(PageEditResult)
        case failed(String)
    }

    static func run(body: [String: Any]) async -> Outcome {
        guard let prompt = PageEditCore.prompt(from: body) else { return .failed("Say what to change first") }
        guard let executable = ClaudeCodeRuntime.findClaudeExecutable() else {
            return .failed("Claude Code is not installed on this Mac")
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(executable: executable, prompt: prompt, marks: PageEditCore.markSelectors(from: body)))
            }
        }
    }

    private static func runBlocking(executable: String, prompt: String, marks: [Int: String]) -> Outcome {
        let picked = UserDefaults.standard.string(forKey: "pageEditModelV1") ?? ""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [
            "-p",
            "--model", picked.isEmpty ? defaultModel : picked,
            "--effort", "low",
            "--tools", "",
            "--strict-mcp-config",
            "--setting-sources", "",
            "--no-session-persistence",
            "--system-prompt", PageEditCore.systemPrompt,
            "--output-format", "json"
        ]
        process.environment = ClaudeCodeRuntime.buildChildEnvironment()
        process.currentDirectoryURL = FileManager.default.temporaryDirectory

        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failed("Could not start Claude Code")
        }

        let timedOut = Flag()
        let watchdog = DispatchWorkItem {
            guard process.isRunning else { return }
            timedOut.raise()
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // From another thread: a prompt larger than the pipe buffer would block both sides otherwise.
        DispatchQueue.global(qos: .userInitiated).async {
            try? input.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
            try? input.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        if timedOut.isRaised { return .failed("The edit took too long, try a smaller one") }
        guard let result = PageEditCore.result(fromCLIOutput: data, marks: marks) else {
            return .failed("No usable answer, try to say it differently")
        }
        return .done(result)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isRaised: Bool { lock.withLock { value } }
        func raise() { lock.withLock { value = true } }
    }
}
