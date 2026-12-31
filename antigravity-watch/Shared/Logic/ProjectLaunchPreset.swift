import Foundation

/// The engine and model a new chat starts with. An empty `model` means the engine's current default.
struct ProjectLaunchPreset: Codable, Equatable, Hashable {
    var engine: AgentEngine
    var model: String = ""
}

/// One row of the project launcher.
struct LaunchableProject: Identifiable, Equatable {
    static let globalId = "outside-of-project"

    let id: String
    let name: String
    let liveCount: Int

    var isGlobal: Bool { id == Self.globalId }

    /// Global first, then the projects in the order of the Projects tab. Automation projects are left
    /// out: their chats are started by a schedule, not by hand.
    static func list(from groups: [WatchProjectGroup]) -> [LaunchableProject] {
        var global = LaunchableProject(id: globalId, name: "Global", liveCount: 0)
        var rows: [LaunchableProject] = []
        var seen: Set<String> = [globalId]
        for group in groups {
            let live = group.chats.filter(\.isLiveActive).count
            if group.name == "Global" || group.projectId == globalId {
                global = LaunchableProject(id: globalId, name: "Global", liveCount: live)
                continue
            }
            let id = group.projectId.isEmpty ? group.name : group.projectId
            guard !group.isAutomation, !id.isEmpty, seen.insert(id).inserted else { continue }
            rows.append(LaunchableProject(id: id, name: group.name, liveCount: live))
        }
        return [global] + rows
    }
}

/// The model picked for each project, kept as one JSON string in the app settings.
struct ProjectLaunchPresets: Equatable {
    static let storageKey = "projectLaunchPresetsV1"

    private var byProject: [String: ProjectLaunchPreset]

    /// Anything unreadable counts as "nothing picked yet".
    init(json: String) {
        byProject = (try? JSONDecoder().decode([String: ProjectLaunchPreset].self, from: Data(json.utf8))) ?? [:]
    }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(byProject) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// nil when the project follows the default engine and model.
    subscript(projectId: String) -> ProjectLaunchPreset? {
        get { byProject[projectId] }
        set { byProject[projectId] = newValue }
    }
}

/// Models of the chats that were started with their own one. Every message names a model, so without
/// this the second message would move such a chat to the default.
struct ChatModelMemory: Codable, Equatable {
    static let storageKey = "chatModelsV1"
    static let limit = 200

    private struct Entry: Codable, Equatable {
        let chatId: String
        let model: String
    }

    /// Oldest first, so the limit drops the chats that were picked longest ago.
    private var entries: [Entry] = []

    subscript(chatId: String) -> String? {
        get { entries.first { $0.chatId == chatId }?.model }
        set {
            entries.removeAll { $0.chatId == chatId }
            guard let newValue, !newValue.isEmpty, !chatId.isEmpty else { return }
            entries.append(Entry(chatId: chatId, model: newValue))
            entries.removeFirst(max(0, entries.count - Self.limit))
        }
    }
}
