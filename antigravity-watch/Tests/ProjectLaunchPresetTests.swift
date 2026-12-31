import Foundation

/// The iPad project launcher (`Shared/Logic/ProjectLaunchPreset.swift`).
enum ProjectLaunchPresetTests {
    private static func group(_ name: String, id: String, automation: Bool = false) -> WatchProjectGroup {
        WatchProjectGroup(id: id, name: name, projectId: id, isAutomation: automation, activeCount: 0, totalCount: 0, chats: [])
    }

    static func run() {
        TestRunner.group("Project launcher")

        let rows = LaunchableProject.list(from: [
            group("storefront", id: "p1"),
            group("nightly", id: "p2", automation: true),
            group("Global", id: "outside-of-project"),
            group("storefront copy", id: "p1"),
            group("docs", id: "")
        ])
        TestRunner.equal("Global first, no automations, no repeats, name stands in for a missing id",
                         rows.map(\.id), ["outside-of-project", "p1", "docs"])
        TestRunner.equal("Global is there before any project arrives",
                         LaunchableProject.list(from: []).map(\.name), ["Global"])

        var presets = ProjectLaunchPresets(json: "")
        TestRunner.check("nothing picked", presets["p1"] == nil)
        let opus = ProjectLaunchPreset(engine: .claudeCode, model: "opus[1m] high")
        presets["p1"] = opus
        presets["docs"] = ProjectLaunchPreset(engine: .antigravity, model: "Gemini Neon High")
        var reloaded = ProjectLaunchPresets(json: presets.json)
        TestRunner.equal("a pick survives a restart", reloaded["p1"], opus)
        reloaded["p1"] = nil
        TestRunner.check("back to the default touches only that project",
                         reloaded["p1"] == nil && reloaded["docs"]?.engine == .antigravity)
        TestRunner.check("broken storage reads as nothing picked", ProjectLaunchPresets(json: "{oops")["p1"] == nil)

        var memory = ChatModelMemory()
        memory["cc:1"] = "sonnet high"
        memory["cc:1"] = "haiku"
        TestRunner.equal("a chat keeps its latest pick", memory["cc:1"], "haiku")
        TestRunner.check("other chats follow the default", memory["cc:2"] == nil)
        let stored = try? JSONEncoder().encode(memory)
        TestRunner.equal("it survives a restart", stored.flatMap { try? JSONDecoder().decode(ChatModelMemory.self, from: $0) }, memory)
        for n in 0..<ChatModelMemory.limit { memory["new:\(n)"] = "opus" }
        TestRunner.check("the oldest chat goes first when the memory is full",
                         memory["cc:1"] == nil && memory["new:0"] == "opus")
    }
}
