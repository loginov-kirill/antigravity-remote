import Foundation

/// One Chrome window on the Mac, from `GET /api/chrome/windows`.
struct ChromeWindow: Decodable, Identifiable, Equatable {
    let id: Int
    let title: String
    /// Driven by an agent, not the Chrome the user browses in.
    let isAgent: Bool
    /// Small JPEG, base64. Empty when the Mac could not draw the window.
    let thumbnail: String
}

/// Reads the answers of the Mac's screenshot routes.
enum ChromeShotAnswer {
    static let outdatedMac = "Update and restart \(ProductName.display) Notch on your Mac to take screenshots"

    private struct Windows: Decodable { let windows: [ChromeWindow] }
    private struct Problem: Decodable { let error: String? }

    static func windows(status: Int, body: Data) -> Result<[ChromeWindow], ChromeShotProblem> {
        if let problem = problem(status: status, body: body) { return .failure(problem) }
        guard let answer = try? JSONDecoder().decode(Windows.self, from: body) else {
            return .failure(ChromeShotProblem(message: "Could not read the answer from your Mac"))
        }
        if answer.windows.isEmpty {
            return .failure(ChromeShotProblem(message: "No open Chrome windows on your Mac"))
        }
        return .success(answer.windows)
    }

    /// nil when the request went through.
    static func problem(status: Int, body: Data) -> ChromeShotProblem? {
        if status == 200 { return nil }
        // A notch app from before this feature does not know the route.
        if status == 404 { return ChromeShotProblem(message: outdatedMac) }
        let text = (try? JSONDecoder().decode(Problem.self, from: body))?.error ?? ""
        return ChromeShotProblem(message: text.isEmpty ? "Your Mac answered with an error (\(status))" : text)
    }
}

struct ChromeShotProblem: Error, Equatable {
    let message: String
}

/// Where a screenshot can go: chats that exist already, and projects for a new one.
enum ShotDestinations {
    static let shortLimit = 6
    static let searchLimit = 30

    /// The open chat first, then running ones, then recent ones. Finished and scheduled chats only
    /// show up in a search.
    static func chats(
        openChatId: String?,
        active: [WatchChatItem],
        recent: [WatchChatItem],
        groups: [WatchProjectGroup],
        query: String
    ) -> [WatchChatItem] {
        let words = terms(query)
        let scheduled = Set(groups.filter(\.isAutomation).flatMap { $0.chats.map(\.id) })
        let all = active + recent + groups.flatMap(\.chats)
        var seen: Set<String> = []
        var rows: [WatchChatItem] = []
        for chat in all.filter({ $0.id == openChatId }) + all where seen.insert(chat.id).inserted {
            if words.isEmpty {
                guard chat.id == openChatId || (!chat.done && !scheduled.contains(chat.id)) else { continue }
            } else {
                guard matches(chat.title + " " + chat.projectName, words) else { continue }
            }
            rows.append(chat)
        }
        return Array(rows.prefix(words.isEmpty ? shortLimit : searchLimit))
    }

    static func projects(_ projects: [LaunchableProject], query: String) -> [LaunchableProject] {
        let words = terms(query)
        return words.isEmpty ? projects : projects.filter { matches($0.name, words) }
    }

    private static func terms(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func matches(_ text: String, _ words: [String]) -> Bool {
        words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// Where the floating panel sends. Remembered, because notes about one site go to one chat.
struct QuickDestination: Codable, Equatable {
    static let storageKey = "quickPanelDestinationV1"

    /// nil means a new chat in the project.
    var chatId: String?
    var chatTitle: String?
    let projectId: String
    let projectName: String

    init(chat: WatchChatItem) {
        chatId = chat.id
        chatTitle = chat.title
        projectId = chat.projectId
        projectName = chat.projectName
    }

    init(project: LaunchableProject) {
        projectId = project.id
        projectName = project.name
    }

    init(_ target: ShareHandoff.QuickTarget) {
        chatId = target.chatId
        chatTitle = target.chatTitle
        projectId = target.projectId
        projectName = target.projectName
    }

    var title: String { chatTitle ?? "New chat in \(projectName)" }

    var json: String {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func from(json: String) -> QuickDestination? {
        try? JSONDecoder().decode(QuickDestination.self, from: Data(json.utf8))
    }
}
