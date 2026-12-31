import SwiftUI
import UIKit

/// Projects in a panel that slides in from the right edge of the iPad. A tap on a project starts a
/// new chat there with the model picked for that project. A Chrome screenshot taken here goes to that
/// new chat or to one that exists already.
struct TabletProjectLauncher: View {
    @Binding var isOpen: Bool
    let projects: [LaunchableProject]
    let defaultEngine: AgentEngine
    let defaultModel: (AgentEngine) -> String
    let client: iOSBridgeClient
    let openChatId: String?
    let onLaunch: (LaunchableProject, ProjectLaunchPreset, [PendingAttachment]) -> Void
    let onAttach: (WatchChatItem, PendingAttachment) -> Void

    @AppStorage(ProjectLaunchPresets.storageKey) private var storedPresets = ""
    @State private var dragOffset: CGFloat = 0
    @StateObject private var shotModel = ChromeShotModel()
    @State private var query = ""

    private static let panelWidth: CGFloat = 380
    private static let animation = Animation.easeInOut(duration: 0.24)

    var body: some View {
        ZStack(alignment: .trailing) {
            if isOpen {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { setOpen(false) }
                    .accessibilityHidden(true)
                    .transition(.opacity)

                panel
                    .frame(width: Self.panelWidth)
                    .offset(x: dragOffset)
                    .simultaneousGesture(closeDrag)
                    .transition(.move(edge: .trailing))
            } else {
                edgeStrip
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .animation(Self.animation, value: isOpen)
        .onChange(of: isOpen) { _, open in
            // The panel always opens fresh. An old picture would show a page that has changed since.
            if !open { resetShot() }
        }
    }

    private func resetShot() {
        shotModel.clear()
        query = ""
    }

    // MARK: Opening and closing

    private func setOpen(_ open: Bool) {
        dragOffset = 0
        isOpen = open
    }

    /// Catches a swipe that starts at the right edge. Narrow enough to stay clear of the chat text.
    private var edgeStrip: some View {
        Color.clear
            .frame(width: 14)
            .contentShape(Rectangle())
            .ignoresSafeArea()
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        guard value.translation.width < -24,
                              abs(value.translation.width) > abs(value.translation.height) else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        setOpen(true)
                    }
            )
            .accessibilityHidden(true)
    }

    private var closeDrag: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                // A mostly vertical drag scrolls the list.
                guard dragOffset > 0 || abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                dragOffset = max(0, value.translation.width)
            }
            .onEnded { value in
                if dragOffset > 0, value.predictedEndTranslation.width > Self.panelWidth * 0.4 {
                    setOpen(false)
                } else {
                    withAnimation(Self.animation) { dragOffset = 0 }
                }
            }
    }

    // MARK: Panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(hasShot ? "Screenshot" : "New chat")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(AGYTheme.textPrimary)
                    Text(hasShot ? "Pick a chat, or a project for a new one." : "Tap a project to start. Each one keeps its own model.")
                        .font(.system(size: 12))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button {
                    setOpen(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AGYTheme.textSecondary)
                        .frame(width: 32, height: 32)
                        .background(AGYTheme.surfaceElevated, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close projects")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ChromeShotCard(model: shotModel, client: client)
                    if hasShot {
                        destinations
                    } else {
                        ForEach(projects) { project in
                            row(project)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(AGYTheme.bg.ignoresSafeArea())
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(AGYTheme.border)
                .frame(width: 1)
                .ignoresSafeArea()
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { setOpen(false) }
    }

    // MARK: Screenshot destinations

    private var hasShot: Bool { !shotModel.windows.isEmpty }

    @ViewBuilder
    private var destinations: some View {
        let chats = ShotDestinations.chats(
            openChatId: openChatId,
            active: client.activeChats,
            recent: client.recentChats,
            groups: client.projects,
            query: query
        )
        let matchingProjects = ShotDestinations.projects(projects, query: query)

        searchField
        if !chats.isEmpty {
            sectionTitle("Add to a chat")
            ForEach(chats) { chatRow($0) }
        }
        if !matchingProjects.isEmpty {
            sectionTitle("New chat in a project")
            ForEach(matchingProjects) { row($0) }
        }
        if chats.isEmpty && matchingProjects.isEmpty {
            Text("Nothing found")
                .font(.system(size: 13))
                .foregroundStyle(AGYTheme.textSecondary)
                .padding(.horizontal, 4)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(AGYTheme.textSecondary)
            TextField("Search chats and projects", text: $query)
                .font(.system(size: 15))
                .foregroundStyle(AGYTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(AGYTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(AGYTheme.textSecondary)
            .padding(.horizontal, 4)
            .padding(.top, 8)
            .accessibilityAddTraits(.isHeader)
    }

    private func chatRow(_ chat: WatchChatItem) -> some View {
        Button {
            guard let attachment = shotModel.shot?.attachment else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            setOpen(false)
            onAttach(chat, attachment)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1)
                Text(chat.id == openChatId ? "\(chat.projectName), open now" : chat.projectName)
                    .font(.system(size: 12))
                    .foregroundStyle(AGYTheme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(AGYTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AGYTheme.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(shotModel.shot == nil)
        .opacity(shotModel.shot == nil ? 0.5 : 1)
        .accessibilityHint("Adds the screenshot to this chat")
    }

    // MARK: Projects

    private func row(_ project: LaunchableProject) -> some View {
        let picked = ProjectLaunchPresets(json: storedPresets)[project.id]
        let preset = picked ?? ProjectLaunchPreset(engine: defaultEngine)
        let model = preset.model.isEmpty ? defaultModel(preset.engine) : preset.model
        let modelName = AGYModelChoice.displayName(for: model, engine: preset.engine)

        return HStack(spacing: 6) {
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                let attachments = shotModel.shot.map { [$0.attachment] } ?? []
                setOpen(false)
                onLaunch(project, preset, attachments)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: project.isGlobal ? "globe" : "folder")
                        .font(.system(size: 15))
                        .foregroundStyle(project.liveCount > 0 ? AGYTheme.accent : AGYTheme.textSecondary)
                        .frame(width: 20)
                    Text(project.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineLimit(1)
                    if project.liveCount > 0 {
                        Text("\(project.liveCount)")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AGYTheme.accent.opacity(0.22), in: Capsule())
                            .foregroundStyle(AGYTheme.accent)
                            .accessibilityLabel("\(project.liveCount) running")
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Otherwise the chat would start without the picture that is still on its way.
            .disabled(hasShot && shotModel.shot == nil)
            .accessibilityHint("Starts a new chat with \(modelName)")

            ProjectModelMenu(
                projectName: project.name,
                picked: picked,
                engine: preset.engine,
                modelName: modelName,
                onPick: { pick($0, for: project.id) }
            )
            .equatable()
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .background(AGYTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AGYTheme.border, lineWidth: 1))
    }

    private func pick(_ preset: ProjectLaunchPreset?, for projectId: String) {
        var presets = ProjectLaunchPresets(json: storedPresets)
        presets[projectId] = preset
        storedPresets = presets.json
    }
}

/// The model pill of one project. Compared by what it shows, because a redraw closes an open submenu
/// and the status poll redraws the panel all the time.
private struct ProjectModelMenu: View, Equatable {
    let projectName: String
    /// nil when the project follows the default.
    let picked: ProjectLaunchPreset?
    let engine: AgentEngine
    let modelName: String
    let onPick: (ProjectLaunchPreset?) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.projectName == rhs.projectName && lhs.picked == rhs.picked
            && lhs.engine == rhs.engine && lhs.modelName == rhs.modelName
    }

    var body: some View {
        Menu {
            ForEach([AgentEngine.claudeCode, .antigravity]) { engine in
                Section(engine.label) {
                    ForEach(AGYModelChoice.catalog(for: engine)) { choice in
                        entry(choice, engine: engine)
                    }
                }
            }
            Section {
                pickButton("Default model", nil)
            }
        } label: {
            pill
        }
        .fixedSize()
        .accessibilityLabel("Model for \(projectName): \(modelName)")
    }

    private var pill: some View {
        HStack(spacing: 4) {
            Image(systemName: engine == .claudeCode ? "terminal.fill" : "sparkles")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(engine.accentColor)
            Text(modelName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(picked == nil ? AGYTheme.textSecondary : AGYTheme.textPrimary)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(AGYTheme.textMuted)
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(AGYTheme.surfaceElevated, in: Capsule())
        .overlay(Capsule().stroke(picked == nil ? AGYTheme.border : engine.accentColor.opacity(0.4), lineWidth: 1))
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func entry(_ choice: AGYModelChoice, engine: AgentEngine) -> some View {
        if choice.efforts.isEmpty {
            pickButton(choice.shortName, ProjectLaunchPreset(engine: engine, model: choice.id))
        } else {
            Menu(choice.shortName) {
                ForEach(choice.efforts, id: \.self) { effort in
                    pickButton(
                        shortEffortLabel(effort),
                        ProjectLaunchPreset(engine: engine, model: choice.selection(effort: effort, engine: engine))
                    )
                }
            }
        }
    }

    private func pickButton(_ title: String, _ preset: ProjectLaunchPreset?) -> some View {
        Button {
            onPick(preset)
        } label: {
            if picked == preset {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}
