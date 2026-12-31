import SwiftUI

struct WatchDeepLinkChatRoute: Hashable {
    let chatId: String
}

struct WatchAutomationsRoute: Hashable {}

struct ContentView: View {
    @ObservedObject var client = BridgeClient.shared
    @State private var showSettings = false
    @State private var navPath = NavigationPath()

    private let tightRowInsets = EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 6)

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                if client.isConnected && client.isUsingCloudFallback {
                    HStack(spacing: 5) {
                        Image(systemName: "icloud.bolt.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.cyan)
                        Text("Cloud Fallback (Mac Asleep)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }
                    .listRowInsets(tightRowInsets)
                }

                // Active / waiting / completed chats
                if !client.activeChats.isEmpty {
                    Section {
                        ForEach(client.activeChats) { chat in
                            NavigationLink(value: chat) {
                                ChatRowView(chat: chat, compact: false)
                            }
                            .listRowInsets(tightRowInsets)
                        }
                    } header: {
                        Text("Active (\(client.activeChats.count))")
                            .font(.system(size: 10, weight: .semibold))
                    }
                } else if !client.isConnected {
                    Button {
                        showSettings = true
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 6, height: 6)
                                Text(client.lastError ?? "Cannot reach Mac")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            // Never-paired is its own problem and needs its own instruction.
                            if client.isUnpaired {
                                Text("Open \(ProductName.display) on iPhone and connect a Mac")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowInsets(tightRowInsets)
                }

                // Pinned chats synced from Antigravity Desktop
                if !client.pinnedChats.isEmpty {
                    Section {
                        ForEach(client.pinnedChats) { chat in
                            NavigationLink(value: chat) {
                                ChatRowView(chat: chat, compact: chat.isIdle)
                            }
                            .listRowInsets(tightRowInsets)
                        }
                    } header: {
                        Text("Pinned (\(client.pinnedChats.count))")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }

                // Projects list (compact 1-line rows so 5-6 fit on screen, with Automations grouped)
                let regularProjects = client.projects.filter { !$0.isAutomation }
                let autoProjects = client.projects.filter { $0.isAutomation }
                if !client.projects.isEmpty {
                    Section {
                        ForEach(regularProjects) { project in
                            NavigationLink(value: project) {
                                HStack(spacing: 5) {
                                    Image(systemName: project.activeCount > 0 ? "folder.fill.badge.gearshape" : "folder.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(project.activeCount > 0 ? .cyan : .secondary)
                                    Text(project.name)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if project.activeCount > 0 {
                                        Text("\(project.activeCount)")
                                            .font(.system(size: 10, weight: .bold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.cyan.opacity(0.25))
                                            .foregroundStyle(.cyan)
                                            .clipShape(Capsule())
                                    } else {
                                        Text("\(project.displayTotalCount)")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .listRowInsets(tightRowInsets)
                        }

                        if !autoProjects.isEmpty {
                            let autoActive = autoProjects.reduce(0) { $0 + $1.activeCount }
                            NavigationLink(value: WatchAutomationsRoute()) {
                                HStack(spacing: 5) {
                                    Image(systemName: "clock.arrow.2.circlepath")
                                        .font(.system(size: 11))
                                        .foregroundStyle(autoActive > 0 ? .cyan : .secondary)
                                    Text("Automations")
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if autoActive > 0 {
                                        Text("\(autoActive)")
                                            .font(.system(size: 10, weight: .bold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.cyan.opacity(0.25))
                                            .foregroundStyle(.cyan)
                                            .clipShape(Capsule())
                                    } else {
                                        Text("\(autoProjects.count)")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .listRowInsets(tightRowInsets)
                        }
                    } header: {
                        Text("Projects (\(regularProjects.count))")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }

                // Recent idle chats
                if !client.recentChats.isEmpty {
                    Section {
                        ForEach(client.recentChats) { chat in
                            NavigationLink(value: chat) {
                                ChatRowView(chat: chat, compact: true)
                            }
                            .listRowInsets(tightRowInsets)
                        }
                    } header: {
                        Text("Recent")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
            }
            .listStyle(.carousel)
            .navigationTitle("Agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(client.isConnected ? Color.green : Color.red)
                                .frame(width: 6, height: 6)
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 11))
                        }
                    }
                }
            }
            .navigationDestination(for: WatchChatItem.self) { chat in
                ChatDetailView(chat: chat)
                    .id(chat.id)
            }
            .navigationDestination(for: WatchProjectGroup.self) { project in
                WatchProjectChatsView(project: project)
            }
            .navigationDestination(for: WatchAutomationsRoute.self) { _ in
                WatchAutomationsListView()
            }
            .navigationDestination(for: WatchDeepLinkChatRoute.self) { route in
                let resolved = client.resolveChat(byId: route.chatId) ?? client.fallbackChatStub(for: route.chatId)
                ChatDetailView(chat: resolved)
                    .id(route.chatId)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .onChange(of: client.pendingDeepLinkChatId) { _, targetId in
                guard let targetId, !targetId.isEmpty else { return }
                openDeepLinkedChat(chatId: targetId)
            }
            .onChange(of: client.deepLinkNavigationRevision) { _, _ in
                if let targetId = client.pendingDeepLinkChatId, !targetId.isEmpty {
                    openDeepLinkedChat(chatId: targetId)
                }
            }
            .onAppear {
                if let targetId = client.pendingDeepLinkChatId, !targetId.isEmpty {
                    openDeepLinkedChat(chatId: targetId)
                }
            }
        }
    }

    private func openDeepLinkedChat(chatId: String) {
        let cleanId = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }
        client.pendingDeepLinkChatId = nil
        showSettings = false

        var path = NavigationPath()
        path.append(WatchDeepLinkChatRoute(chatId: cleanId))
        navPath = path
        DispatchQueue.main.async {
            if self.navPath.isEmpty {
                var retryPath = NavigationPath()
                retryPath.append(WatchDeepLinkChatRoute(chatId: cleanId))
                self.navPath = retryPath
            }
        }
        Task {
            await client.refreshStatus()
        }
    }
}

struct WatchAutomationsListView: View {
    @ObservedObject var client = BridgeClient.shared
    private let tightRowInsets = EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 8)

    private var autoProjects: [WatchProjectGroup] {
        client.projects.filter { $0.isAutomation }
    }

    var body: some View {
        List {
            ForEach(autoProjects) { project in
                NavigationLink(value: project) {
                    HStack(spacing: 5) {
                        Image(systemName: project.activeCount > 0 ? "folder.fill.badge.gearshape" : "folder.badge.gearshape")
                            .font(.system(size: 11))
                            .foregroundStyle(project.activeCount > 0 ? .cyan : .secondary)
                        Text(project.name)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if project.activeCount > 0 {
                            Text("\(project.activeCount)")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.cyan.opacity(0.25))
                                .foregroundStyle(.cyan)
                                .clipShape(Capsule())
                        } else {
                            Text("\(project.displayTotalCount)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowInsets(tightRowInsets)
            }
        }
        .navigationTitle("Automations")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct WatchProjectChatsView: View {
    let project: WatchProjectGroup
    @ObservedObject var client = BridgeClient.shared
    @State private var showNewChat = false

    private let tightRowInsets = EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 6)

    private var liveProject: WatchProjectGroup {
        client.projects.first(where: { $0.id == project.id || $0.name == project.name }) ?? project
    }

    var body: some View {
        List {
            Section {
                Button {
                    showNewChat = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.bubble.fill")
                            .foregroundStyle(.cyan)
                        Text("New Chat")
                            .font(.footnote)
                            .fontWeight(.semibold)
                            .foregroundStyle(.cyan)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .listRowInsets(tightRowInsets)
            }

            Section(liveProject.displayTotalCount > liveProject.chats.count
                    ? "Recent (\(liveProject.chats.count) of \(liveProject.displayTotalCount))"
                    : "Chats (\(liveProject.displayTotalCount))") {
                ForEach(liveProject.chats) { chat in
                    NavigationLink(value: chat) {
                        ChatRowView(chat: chat, compact: chat.isIdle)
                    }
                    .listRowInsets(tightRowInsets)
                }
            }
        }
        .navigationTitle(liveProject.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showNewChat) {
            WatchNewChatView(project: liveProject)
        }
    }
}

struct WatchNewChatView: View {
    let project: WatchProjectGroup

    @ObservedObject var client = BridgeClient.shared
    @StateObject private var recorder = VoiceRecorder()
    @AppStorage("watchLaunchEngineV1") private var selectedEngineRaw: String = AgentEngine.antigravity.rawValue
    @State private var draftText = ""
    @State private var isCreating = false
    @State private var feedbackBanner: String?
    @State private var feedbackIsError = false
    @State private var createdChat: WatchChatItem?

    private var selectedEngine: AgentEngine {
        AgentEngine(rawValue: selectedEngineRaw) ?? .antigravity
    }

    private var formattedTimer: String {
        let mins = recorder.elapsedSeconds / 60
        let secs = recorder.elapsedSeconds % 60
        return String(format: "%d:%02d", mins, secs)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // Project badge + 1-tap Engine switcher (AGY / Claude)
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.caption2)
                        .foregroundStyle(.cyan)
                    Text(project.name)
                        .font(.footnote)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        selectedEngineRaw = selectedEngine.opposite.rawValue
                    } label: {
                        let engineAccent = Color(
                            red: selectedEngine.badgeRGB.r,
                            green: selectedEngine.badgeRGB.g,
                            blue: selectedEngine.badgeRGB.b
                        )
                        Text(selectedEngine.shortLabel)
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(engineAccent.opacity(0.28))
                            .foregroundStyle(engineAccent)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.gray.opacity(0.18))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // 1-TAP VOICE NEW CHAT BUTTON
                if recorder.isRecording {
                    VStack(spacing: 6) {
                        Button {
                            Task { await finishAndCreateVoiceChat() }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "stop.circle.fill")
                                Text("Create \(formattedTimer)")
                                    .font(.footnote)
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)

                        Button("Cancel") {
                            recorder.cancelRecording()
                        }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                    }
                } else {
                    Button {
                        Task {
                            feedbackBanner = nil
                            let started = await recorder.startRecording()
                            if !started, let err = recorder.errorMessage {
                                feedbackIsError = true
                                feedbackBanner = err
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isCreating {
                                ProgressView()
                                    .frame(width: 16, height: 16)
                            } else {
                                Image(systemName: "mic.fill")
                            }
                            Text(isCreating ? "Creating chat..." : "Speak")
                                .font(.footnote)
                                .fontWeight(.bold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .disabled(isCreating)
                }

                if let banner = feedbackBanner {
                    Text(banner)
                        .font(.caption2)
                        .foregroundStyle(feedbackIsError ? .red : .green)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Text / system dictation fallback
                TextField("Or type a task...", text: $draftText)
                    .font(.caption2)
                    .disabled(isCreating || recorder.isRecording)
                    .onSubmit {
                        let txt = draftText
                        draftText = ""
                        Task { await createTextChat(txt) }
                    }

                if !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !recorder.isRecording {
                    Button {
                        let txt = draftText
                        draftText = ""
                        Task { await createTextChat(txt) }
                    } label: {
                        Label("Start Chat", systemImage: "arrow.up.circle.fill")
                            .font(.caption2)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(isCreating)
                }
            }
            .padding(.horizontal, 2)
        }
        .navigationTitle("New Chat")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $createdChat) { chat in
            ChatDetailView(chat: chat)
        }
        .onDisappear {
            if recorder.isRecording {
                recorder.cancelRecording()
            }
        }
    }

    private func finishAndCreateVoiceChat() async {
        guard let audioData = recorder.stopAndReadData(), !audioData.isEmpty else {
            feedbackIsError = true
            feedbackBanner = "Recording is empty"
            return
        }

        isCreating = true
        feedbackBanner = nil

        let res = await client.createChatWithVoice(
            projectId: project.projectId,
            audioData: audioData,
            engine: selectedEngine
        )

        isCreating = false
        if res.ok {
            feedbackIsError = false
            let promptText = res.text ?? "New Chat"
            feedbackBanner = "✓ \"\(promptText)\""
            openCreatedChatIfAvailable(chatId: res.chatId, title: promptText)
        } else {
            feedbackIsError = true
            feedbackBanner = res.error ?? "Failed to create chat"
        }
    }

    private func createTextChat(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isCreating = true
        feedbackBanner = nil

        let res = await client.createChat(
            projectId: project.projectId,
            text: trimmed,
            engine: selectedEngine
        )

        isCreating = false
        if res.ok {
            feedbackIsError = false
            feedbackBanner = "✓ Chat created"
            openCreatedChatIfAvailable(chatId: res.chatId, title: trimmed)
        } else {
            feedbackIsError = true
            feedbackBanner = res.error ?? "Failed to create chat"
        }
    }

    private func openCreatedChatIfAvailable(chatId: String?, title: String) {
        guard let chatId, !chatId.isEmpty else { return }
        let matched = client.activeChats.first(where: { $0.id == chatId })
            ?? client.projects.flatMap(\.chats).first(where: { $0.id == chatId })
        let target = matched ?? WatchChatItem(
            id: chatId,
            title: title,
            projectName: project.name,
            projectId: project.projectId,
            stepCount: 1,
            activeSubagents: 0,
            currentAction: "Starting...",
            actionIcon: "bolt.fill",
            phase: "running",
            startedAt: "",
            lastModifiedAt: "",
            pendingQuestionText: nil
        )
        Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            createdChat = target
        }
    }
}

struct ChatRowView: View {
    let chat: WatchChatItem
    var compact: Bool = false

    var phaseColor: Color {
        switch chat.phase {
        case "waitingForUser": return .orange
        case "running":        return .cyan
        case "completed":      return .green
        case "backgroundTask": return .purple
        default:               return .gray
        }
    }

    var phaseSymbol: String {
        switch chat.phase {
        case "waitingForUser": return "exclamationmark.bubble.fill"
        case "running":        return "bolt.fill"
        case "completed":      return "checkmark.circle.fill"
        case "backgroundTask": return "clock.arrow.2.circlepath"
        default:               return "bubble.left"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack(spacing: 4) {
                if let tag = chat.resolvedColorTag {
                    Circle()
                        .fill(Color(red: tag.rgb.r, green: tag.rgb.g, blue: tag.rgb.b))
                        .frame(width: 7, height: 7)
                }
                Image(systemName: phaseSymbol)
                    .font(.system(size: 9))
                    .foregroundStyle(phaseColor)
                Text(chat.projectName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(phaseColor)
                    .lineLimit(1)
                WatchEngineBadge(engine: chat.resolvedEngine)
                if chat.activeSubagents > 0 {
                    Text("+\(chat.activeSubagents)")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 3)
                        .background(Color.cyan.opacity(0.25))
                        .clipShape(Capsule())
                }
            }

            Text(chat.title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(compact ? 1 : 2)

            if !compact {
                if !chat.done, let act = chat.displayActionNeeded, (chat.isCompleted || chat.isIdle) {
                    Text("⚡ \(act)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if let sum = chat.displaySummary, (chat.isCompleted || chat.isIdle) {
                    Text(sum)
                        .font(.system(size: 10))
                        .foregroundStyle(chat.isCompleted ? Color.green.opacity(0.92) : .secondary)
                        .lineLimit(chat.isCompleted ? 2 : 1)
                } else {
                    Text(chat.phaseLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 1)
        .id("\(chat.id)|\(chat.phase)|\(chat.title)|\(chat.currentAction)|\(chat.summaryText ?? "")|\(chat.actionNeededText ?? "")|\(chat.colorTag ?? "")")
    }
}

/// Compact engine capsule ("AGY" / "Claude") shown on watch chat rows and headers.
struct WatchEngineBadge: View {
    let engine: AgentEngine

    private var accent: Color {
        let c = engine.badgeRGB
        return Color(red: c.r, green: c.g, blue: c.b)
    }

    var body: some View {
        Text(engine.shortLabel)
            .font(.system(size: 8.5, weight: .bold))
            .padding(.horizontal, 3.5)
            .padding(.vertical, 0.5)
            .background(accent.opacity(0.24))
            .foregroundStyle(accent)
            .clipShape(Capsule())
    }
}
