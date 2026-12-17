import Foundation
import SwiftUI
import AppIntents

// MARK: - Project Entity for Compact Overlay Picker

@available(iOS 17.0, *)
struct AntigravityProjectEntity: AppEntity, Identifiable, Hashable {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Project"
    static var defaultQuery = AntigravityProjectQuery()

    let id: String
    let name: String
    let isGlobal: Bool
    let activeCount: Int
    let totalChats: Int

    static let global = AntigravityProjectEntity(
        id: "outside-of-project",
        name: "Global",
        isGlobal: true,
        activeCount: 0,
        totalChats: 0
    )

    var displayRepresentation: DisplayRepresentation {
        let subtitle: LocalizedStringResource
        if isGlobal {
            subtitle = "Outside of project"
        } else if activeCount > 0 {
            subtitle = "\(activeCount) active · \(totalChats) chats"
        } else if totalChats > 0 {
            subtitle = "\(totalChats) chats"
        } else {
            subtitle = "Workspace"
        }

        let symbolName = isGlobal ? "globe" : (activeCount > 0 ? "sparkles" : "folder.fill")
        return DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle,
            image: .init(systemName: symbolName)
        )
    }
}

@available(iOS 17.0, *)
struct AntigravityProjectQuery: EntityStringQuery {
    private func loadAllProjects() async -> [AntigravityProjectEntity] {
        let client = await iOSBridgeClient.shared
        let cachedCount = await MainActor.run { client.projects.count }
        if cachedCount == 0 {
            await client.refreshStatus()
        } else {
            Task { await client.refreshStatus() }
        }

        return await MainActor.run {
            var list: [AntigravityProjectEntity] = [.global]
            var seen = Set(["outside-of-project", "Global", ""])
            for project in client.projects {
                let pid = project.projectId.isEmpty ? project.name : project.projectId
                if seen.contains(pid) || project.name == "Global" { continue }
                seen.insert(pid)
                list.append(
                    AntigravityProjectEntity(
                        id: pid,
                        name: project.name,
                        isGlobal: false,
                        activeCount: project.activeCount,
                        totalChats: project.displayTotalCount
                    )
                )
            }
            return list
        }
    }

    func entities(for identifiers: [String]) async throws -> [AntigravityProjectEntity] {
        let all = await loadAllProjects()
        let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return identifiers.map { id in
            if let found = byId[id] {
                return found
            }
            if id == "outside-of-project" || id.isEmpty {
                return .global
            }
            return AntigravityProjectEntity(
                id: id,
                name: id,
                isGlobal: false,
                activeCount: 0,
                totalChats: 0
            )
        }
    }

    func entities(matching string: String) async throws -> [AntigravityProjectEntity] {
        let all = await loadAllProjects()
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [AntigravityProjectEntity] {
        await loadAllProjects()
    }
}

// MARK: - Open New Chat (Full App)

@available(iOS 17.0, *)
struct OpenNewChatIntent: AppIntent {
    static var title: LocalizedStringResource = "New Chat"
    static var description = IntentDescription("Opens Antigravity directly to the New Chat screen.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        iOSBridgeClient.shared.openNewChatInstantly()
        return .result()
    }
}

// MARK: - Open Specific Chat (Used by Snippet Action Button)

@available(iOS 17.0, *)
struct OpenSpecificChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Antigravity Chat"
    static var description = IntentDescription("Opens a specific chat in Antigravity.")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    @Parameter(title: "Chat ID")
    var chatId: String

    init() {
        self.chatId = ""
    }

    init(chatId: String) {
        self.chatId = chatId
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if !chatId.isEmpty {
            iOSBridgeClient.shared.routeToChat(chatId: chatId)
        }
        return .result()
    }
}

// MARK: - Agents Status

@available(iOS 17.0, *)
struct CheckAgentsStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Antigravity Agents Status"
    static var description = IntentDescription("Checks active agents on your Mac and reports their status.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let client = await iOSBridgeClient.shared
        await client.refreshStatus()

        let summary: String = await MainActor.run {
            guard client.isConnected else {
                return "Could not connect to Mac."
            }
            let waiting = client.activeChats.filter(\.isWaiting)
            let running = client.activeChats.filter(\.isWorking)

            if !waiting.isEmpty {
                let first = waiting[0]
                return "Waiting for input: \(waiting.count). \(first.projectName): \(first.title)."
            }
            if !running.isEmpty {
                let first = running[0]
                return "Active agents: \(running.count). \(first.projectName): \(first.currentAction.isEmpty ? first.title : first.currentAction)."
            }
            return "All Antigravity agents are idle."
        }
        return .result(dialog: IntentDialog(stringLiteral: summary))
    }
}

// MARK: - Compact Overlay New Task (Action Button Friendly)

@available(iOS 17.0, *)
struct NewAntigravityTaskIntent: AppIntent {
    static var title: LocalizedStringResource = "New Antigravity Task"
    static var description = IntentDescription("Opens a compact dark project picker overlay without leaving your current app.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ShowsSnippetView {
        let client = await iOSBridgeClient.shared
        let cachedCount = await MainActor.run { client.projects.count }
        if cachedCount == 0 {
            await client.refreshStatus()
        } else {
            Task { await client.refreshStatus() }
        }

        let (projects, hostName): ([AntigravityProjectEntity], String) = await MainActor.run {
            var list: [AntigravityProjectEntity] = [.global]
            var seen = Set(["outside-of-project", "Global", ""])
            let sorted = client.projects.sorted { lhs, rhs in
                if lhs.activeCount != rhs.activeCount {
                    return lhs.activeCount > rhs.activeCount
                }
                return lhs.displayTotalCount > rhs.displayTotalCount
            }
            for project in sorted {
                let pid = project.projectId.isEmpty ? project.name : project.projectId
                if seen.contains(pid) || project.name == "Global" { continue }
                seen.insert(pid)
                list.append(
                    AntigravityProjectEntity(
                        id: pid,
                        name: project.name,
                        isGlobal: false,
                        activeCount: project.activeCount,
                        totalChats: project.displayTotalCount
                    )
                )
                if list.count >= 6 { break }
            }
            return (list, client.hostName)
        }

        return .result(
            view: QuickProjectPickerSnippetView(
                projects: projects,
                hostName: hostName
            )
        )
    }
}

@available(iOS 17.0, *)
struct SendTaskToProjectIntent: AppIntent {
    static var title: LocalizedStringResource = "Send Task to Project"
    static var description = IntentDescription("Prompts for a task and sends it to the selected Antigravity project.")
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @Parameter(title: "Project ID")
    var projectId: String

    @Parameter(title: "Project Name")
    var projectName: String

    @Parameter(title: "Is Global")
    var isGlobal: Bool

    @Parameter(
        title: "Task",
        requestValueDialog: IntentDialog("What should Antigravity do?")
    )
    var prompt: String?

    init() {
        self.projectId = "outside-of-project"
        self.projectName = "Global"
        self.isGlobal = true
        self.prompt = nil
    }

    init(projectId: String, projectName: String, isGlobal: Bool) {
        self.projectId = projectId
        self.projectName = projectName
        self.isGlobal = isGlobal
        self.prompt = nil
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let resolvedProjectName = projectName.isEmpty ? "Global" : projectName
        let resolvedProjectId = projectId.isEmpty ? "outside-of-project" : projectId

        let rawPrompt: String
        if let existing = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            rawPrompt = existing
        } else {
            rawPrompt = try await $prompt.requestValue(
                IntentDialog("Task for \(resolvedProjectName)")
            )
        }

        let trimmedPrompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let client = await iOSBridgeClient.shared

        guard !trimmedPrompt.isEmpty else {
            let host = await MainActor.run { client.hostName }
            return .result(
                dialog: IntentDialog("Task cannot be empty."),
                view: QuickTaskResultSnippetView(
                    isSuccess: false,
                    projectName: resolvedProjectName,
                    isGlobalProject: isGlobal,
                    prompt: "",
                    hostName: host,
                    modelName: nil,
                    chatId: nil,
                    errorMessage: "Please enter a task prompt."
                )
            )
        }

        let res = await client.createChat(projectId: resolvedProjectId, text: trimmedPrompt)
        let (hostName, modelName) = await MainActor.run {
            (client.hostName, client.currentModel)
        }

        if res.ok {
            return .result(
                dialog: IntentDialog("Sent to \(resolvedProjectName)"),
                view: QuickTaskResultSnippetView(
                    isSuccess: true,
                    projectName: resolvedProjectName,
                    isGlobalProject: isGlobal,
                    prompt: trimmedPrompt,
                    hostName: hostName,
                    modelName: modelName.isEmpty ? nil : modelName,
                    chatId: res.chatId,
                    errorMessage: nil
                )
            )
        } else {
            let errText = res.error ?? "Could not reach Mac"
            return .result(
                dialog: IntentDialog("Error: \(errText)"),
                view: QuickTaskResultSnippetView(
                    isSuccess: false,
                    projectName: resolvedProjectName,
                    isGlobalProject: isGlobal,
                    prompt: trimmedPrompt,
                    hostName: hostName,
                    modelName: nil,
                    chatId: nil,
                    errorMessage: errText
                )
            )
        }
    }
}

// MARK: - Compact Project Picker Snippet View

@available(iOS 17.0, *)
private struct QuickProjectPickerSnippetView: View {
    let projects: [AntigravityProjectEntity]
    let hostName: String

    private let bgColor = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let chipSurface = Color(red: 0.115, green: 0.125, blue: 0.150)
    private let accentColor = Color(red: 0.28, green: 0.68, blue: 1.0)
    private let activeColor = Color(red: 0.22, green: 0.84, blue: 0.56)

    private let columns = [
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Minimal compact header
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accentColor)

                Text("New Task")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)

                Spacer()

                Text("Choose project")
                    .font(.caption2)
                    .foregroundStyle(Color.white.opacity(0.45))
            }

            // Ultra-compact 2-column project chips (up to 6 items / 3 rows)
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(projects) { project in
                    Button(
                        intent: SendTaskToProjectIntent(
                            projectId: project.id,
                            projectName: project.name,
                            isGlobal: project.isGlobal
                        )
                    ) {
                        HStack(spacing: 5) {
                            Image(systemName: project.isGlobal ? "globe" : "folder.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(project.isGlobal ? accentColor : Color.white.opacity(0.65))

                            Text(project.name)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 2)

                            if project.activeCount > 0 {
                                Circle()
                                    .fill(activeColor)
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            project.isGlobal
                                ? accentColor.opacity(0.14)
                                : chipSurface
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(
                                    project.isGlobal
                                        ? accentColor.opacity(0.35)
                                        : Color.white.opacity(0.08),
                                    lineWidth: 0.8
                                )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            LinearGradient(
                colors: [
                    bgColor,
                    Color(red: 0.082, green: 0.090, blue: 0.112)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Stop Active Agent

@available(iOS 17.0, *)
struct StopActiveAgentIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Antigravity Agent"
    static var description = IntentDescription("Stops the current generation of an active agent on your Mac.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let client = await iOSBridgeClient.shared
        await client.refreshStatus()

        let target: WatchChatItem? = await MainActor.run {
            client.activeChats.first(where: \.isWorking)
        }
        guard let chat = target else {
            return .result(dialog: IntentDialog("No agents are currently running."))
        }
        let res = await client.stopChat(chatId: chat.id, projectId: chat.projectId)
        if res.ok {
            return .result(dialog: IntentDialog("Stopped agent in \(chat.projectName)."))
        } else {
            return .result(dialog: IntentDialog("Failed to stop: \(res.error ?? "error")"))
        }
    }
}

// MARK: - Compact Result Snippet View

@available(iOS 17.0, *)
private struct QuickTaskResultSnippetView: View {
    let isSuccess: Bool
    let projectName: String
    let isGlobalProject: Bool
    let prompt: String
    let hostName: String
    let modelName: String?
    let chatId: String?
    let errorMessage: String?

    private let bgColor = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let surfaceColor = Color(red: 0.105, green: 0.114, blue: 0.137)
    private let accentColor = Color(red: 0.28, green: 0.68, blue: 1.0)
    private let successColor = Color(red: 0.22, green: 0.84, blue: 0.56)
    private let errorColor = Color(red: 1.0, green: 0.39, blue: 0.39)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header: status + project badge
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill((isSuccess ? successColor : errorColor).opacity(0.18))
                        .frame(width: 28, height: 28)
                    Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isSuccess ? successColor : errorColor)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(isSuccess ? "Task Started" : "Failed to Send")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(isSuccess ? "Running on \(hostName)" : (errorMessage ?? "Connection error"))
                        .font(.caption2)
                        .foregroundStyle(Color.white.opacity(0.58))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    Image(systemName: isGlobalProject ? "globe" : "folder.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text(projectName)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(accentColor.opacity(0.14))
                .overlay(
                    Capsule().stroke(accentColor.opacity(0.32), lineWidth: 0.8)
                )
                .clipShape(Capsule())
            }

            // Prompt preview
            if !prompt.isEmpty {
                Text(prompt)
                    .font(.footnote)
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(surfaceColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // Footer: model badge + optional quick jump button
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accentColor)
                    Text(modelName ?? "Antigravity")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .lineLimit(1)
                }

                Spacer()

                if isSuccess, let chatId, !chatId.isEmpty {
                    Button(intent: OpenSpecificChatIntent(chatId: chatId)) {
                        HStack(spacing: 4) {
                            Text("Open Chat")
                                .font(.caption2.weight(.semibold))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(accentColor)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(
            LinearGradient(
                colors: [
                    bgColor,
                    Color(red: 0.082, green: 0.090, blue: 0.112)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Start Walk-and-Talk Dispatcher (AirPods Live Multi-Idea Channel)

@available(iOS 17.0, *)
struct StartWalkAndTalkIntent: AppIntent {
    static var title: LocalizedStringResource = "Start Walk & Talk Dispatcher"
    static var description = IntentDescription("Opens the live AirPods Walk-and-Talk voice channel to dictate multiple ideas and hear background worker updates.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        WalkAndTalkSessionManager.shared.openCockpitAndStartIfNeeded(autoStart: true)
        return .result()
    }
}

@available(iOS 17.0, *)
struct SmartActionButtonIntent: AppIntent {
    static var title: LocalizedStringResource = "Smart Action Button Router"
    static var description = IntentDescription("Context-aware iPhone Action Button router: opens an agent waiting for your input, resumes an active Walk & Talk session, or opens the instant New Chat composer.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        iOSBridgeClient.shared.triggerSmartActionRouter()
        return .result()
    }
}

// MARK: - App Shortcuts Registration

@available(iOS 17.0, *)
struct AntigravityShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SmartActionButtonIntent(),
            phrases: [
                "Smart action in \(.applicationName)",
                "Action router in \(.applicationName)"
            ],
            shortTitle: "Smart Action",
            systemImageName: "bolt.circle.fill"
        )
        AppShortcut(
            intent: StartWalkAndTalkIntent(),
            phrases: [
                "Walk and talk in \(.applicationName)",
                "Start walk and talk in \(.applicationName)",
                "Voice dispatcher in \(.applicationName)"
            ],
            shortTitle: "Walk & Talk",
            systemImageName: "airpodspro"
        )
        AppShortcut(
            intent: OpenNewChatIntent(),
            phrases: [
                "New chat in \(.applicationName)",
                "Open new chat in \(.applicationName)",
                "Create chat in \(.applicationName)"
            ],
            shortTitle: "New Chat",
            systemImageName: "square.and.pencil"
        )
        AppShortcut(
            intent: CheckAgentsStatusIntent(),
            phrases: [
                "Agent status in \(.applicationName)",
                "Check agents in \(.applicationName)"
            ],
            shortTitle: "Agent Status",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: NewAntigravityTaskIntent(),
            phrases: [
                "New task in \(.applicationName)",
                "Start task in \(.applicationName)"
            ],
            shortTitle: "New Task",
            systemImageName: "plus.bubble.fill"
        )
        AppShortcut(
            intent: StopActiveAgentIntent(),
            phrases: [
                "Stop agent in \(.applicationName)"
            ],
            shortTitle: "Stop Agent",
            systemImageName: "stop.circle.fill"
        )
    }
}
