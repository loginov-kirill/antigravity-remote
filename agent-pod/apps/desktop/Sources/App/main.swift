import AppKit

// Entry point. `--self-test` runs the command-line checks and exits before anything of AppKit
// is touched, so it never creates a window, a Dock icon or a menu bar item.

let usage = """
\(ProductName.display) for Mac

Usage: Pod [options]

  --port <number>   Port of the \(ProductName.display) daemon (default: POD_PORT, then 7717)
  --home <folder>   Data folder of the daemon (default: POD_HOME, then ~/.agent-pod)
  --repo <folder>   \(ProductName.display) checkout to start the daemon from (default: POD_REPO, then the build's own)
  --log-dir <folder>  Where the output of a daemon started by this app goes
  --hidden          Start in the menu bar without showing the window
  --session <id>    Show this session once the page is ready
  --self-test       Check the daemon connection, print one line per step, exit 0 or 1
  --spawn           With --self-test: start the daemon if none answers, and stop it afterwards
  --version         Print the version
  --help            Print this text
"""

let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

let resolved: (config: PodConfig, options: LaunchOptions)
do {
    resolved = try PodConfig.resolve(
        arguments: Array(CommandLine.arguments.dropFirst()),
        environment: ProcessInfo.processInfo.environment,
        bundledRepoRoot: Bundle.main.object(forInfoDictionaryKey: "PodRepoRoot") as? String,
        homeDirectory: FileManager.default.homeDirectoryForCurrentUser
    )
} catch {
    FileHandle.standardError.write(Data("\(ProductName.display): \(error)\n".utf8))
    exit(2)
}

if resolved.options.showHelp {
    print(usage)
    exit(0)
}

if resolved.options.showVersion {
    print("\(ProductName.display) \(appVersion)")
    exit(0)
}

if resolved.options.selfTest {
    Task { @MainActor in
        let code = await SelfTest.run(
            config: resolved.config,
            options: resolved.options,
            environment: ProcessInfo.processInfo.environment
        )
        exit(code)
    }
    dispatchMain()
}

let application = NSApplication.shared
let delegate = AppDelegate(config: resolved.config, options: resolved.options, appVersion: appVersion)
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
