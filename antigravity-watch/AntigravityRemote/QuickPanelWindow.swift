import PhotosUI
import SwiftUI
import UIKit

/// The floating panel: a small window made for Slide Over, so it opens over any app on iPad. Take a
/// screenshot, mark it in red, say what to change, and send it to a chat.
struct QuickPanelWindow: View {
    static let sceneId = "quick-panel"

    @StateObject private var model = QuickPanelModel()
    @Environment(\.openWindow) private var openWindow
    @AppStorage("quickPanelHintSeenV1") private var isHintSeen = false
    @State private var isGuideShown = false
    @State private var photo: PhotosPickerItem?

    var body: some View {
        VStack(spacing: 12) {
            // The system draws the window buttons over the top left corner, so this row stays clear of them.
            Text("Screenshot to chat")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AGYTheme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 32)
                .overlay(alignment: .trailing) { mainWindowButton }
            if let image = model.image {
                if model.chrome.windows.count > 1 {
                    ChromeWindowStrip(model: model.chrome) { window in Task { await model.switchChrome(to: window) } }
                }
                ShotEditor(image: image, markup: $model.markup, tool: $model.tool, onDiscard: model.discardShot)
                    .overlay { if model.isLoading { ProgressView().controlSize(.large) } }
            } else {
                sources
            }
            if let notice = model.notice { QuickPanelNoticeText(notice: notice) }
            QuickPanelNoteField(model: model, recorder: model.recorder)
            QuickPanelDestinationButton(model: model)
            QuickPanelSendButton(model: model, action: send)
        }
        .padding(14)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AGYTheme.bg.ignoresSafeArea())
        .background(SideWindowMarker(kind: Self.sceneId))
        .modifier(MainWindowLinks())
        .sheet(isPresented: $isGuideShown) { DoubleTapGuide() }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task { await model.usePhoto { try? await item.loadTransferable(type: Data.self) } }
        }
        .focusedSceneValue(\.isChatWindow, true)
        .focusedSceneValue(\.chatSendAction, KeyboardAction(id: Self.sceneId, isEnabled: model.canSend, run: send))
    }

    private func send() { Task { await model.send() } }

    /// iPadOS can start the app in this window alone, and then this is the only way to the chats.
    private var mainWindowButton: some View {
        Button { MainWindow.show(openWindow) } label: {
            Image(systemName: "list.bullet")
                .font(.system(size: 15))
                .foregroundStyle(AGYTheme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("All chats")
    }

    // MARK: Before the screenshot

    private var sources: some View {
        ScrollView {
            VStack(spacing: 8) {
                if !isHintSeen { hint }
                if ScreenGrab.isAvailable {
                    Button { Task { await model.grabScreen() } } label: {
                        sourceLabel("camera.viewfinder", "Capture this iPad", "Choose the app, for example Chrome")
                    }
                }
                PhotosPicker(selection: $photo, matching: .screenshots) {
                    sourceLabel("photo.on.rectangle", "Choose a screenshot", "From Photos, newest first")
                }
                Button { Task { await model.captureChrome() } } label: {
                    sourceLabel("macwindow", "Chrome on your Mac", "The front window, others after that")
                }
                Button { isGuideShown = true } label: {
                    sourceLabel("hand.tap", "Double tap in any app", "Set up a screenshot that opens here by itself")
                }
            }
            .buttonStyle(.plain)
            .disabled(model.isLoading)
        }
        .overlay { if model.isLoading { ProgressView().controlSize(.large) } }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keep this panel over other apps")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AGYTheme.textPrimary)
            Text("Hold the window buttons at the top and tap Enter Slide Over. Swipe the panel off the right edge to hide it, and swipe in from that edge to bring it back.")
                .font(.system(size: 13))
                .foregroundStyle(AGYTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Got it") { isHintSeen = true }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AGYTheme.accent)
                .frame(minHeight: 32)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AGYTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func sourceLabel(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(AGYTheme.accent)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AGYTheme.textPrimary)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(AGYTheme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .background(AGYTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }

    // MARK: Opening

    /// Brings the panel back when it exists already, there is never a reason for two.
    @MainActor
    static func open(_ openWindow: OpenWindowAction) {
        if let session = UIApplication.shared.openSessions.first(where: { SideWindowMarker.kind(of: $0) == sceneId }) {
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session))
        } else {
            openWindow(id: sceneId)
        }
    }
}

struct QuickPanelNoticeText: View {
    let notice: QuickPanelModel.Notice

    var body: some View {
        Text(notice.text)
            .font(.system(size: 13))
            .foregroundStyle(notice.isError ? .orange : .green)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct QuickPanelDestinationButton: View {
    @ObservedObject var model: QuickPanelModel
    var projectsFirst = false
    @State private var isPicking = false

    var body: some View {
        Button {
            isPicking = true
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.destination?.title ?? "Choose a chat or project")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .lineLimit(1)
                    if let destination = model.destination, destination.chatId != nil {
                        Text(destination.projectName)
                            .font(.system(size: 12))
                            .foregroundStyle(AGYTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AGYTheme.textMuted)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .background(AGYTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("quick-destination")
        .sheet(isPresented: $isPicking) {
            QuickDestinationPicker(client: .shared, selected: model.destination, projectsFirst: projectsFirst) { model.selectDestination($0) }
        }
    }
}

struct QuickPanelSendButton: View {
    @ObservedObject var model: QuickPanelModel
    var title = "Send"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if model.isSending { ProgressView().tint(.black) } else { Text(title) }
            }
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(AGYTheme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!model.canSend)
        .opacity(model.canSend || model.isSending ? 1 : 0.4)
    }
}

/// The note, typed or dictated.
struct QuickPanelNoteField: View {
    @ObservedObject var model: QuickPanelModel
    @ObservedObject var recorder: iOSVoiceRecorder

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if recorder.isRecording {
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 9, height: 9)
                    Text(String(format: "%d:%02d", recorder.elapsedSeconds / 60, recorder.elapsedSeconds % 60))
                        .font(.system(size: 15).monospacedDigit())
                        .foregroundStyle(AGYTheme.textPrimary)
                    Spacer(minLength: 0)
                    Button("Cancel") { recorder.cancelRecording() }
                        .font(.system(size: 14))
                        .foregroundStyle(AGYTheme.textSecondary)
                }
                .frame(minHeight: 44)
            } else {
                TextField("What should change?", text: $model.note, axis: .vertical)
                    .font(.system(size: 16))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .lineLimit(1...5)
                    .padding(.vertical, 11)
            }
            micButton
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .background(AGYTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onDisappear { if recorder.isRecording { recorder.cancelRecording() } }
    }

    private var micButton: some View {
        Button {
            Task { await model.toggleDictation() }
        } label: {
            Group {
                if model.isTranscribing {
                    ProgressView()
                } else {
                    Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(recorder.isRecording ? .red : AGYTheme.accent)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isTranscribing || model.isSending)
        .accessibilityLabel(recorder.isRecording ? "Stop dictation" : "Dictate")
    }
}

/// Existing chats and projects, with a search over both.
struct QuickDestinationPicker: View {
    @ObservedObject var client: iOSBridgeClient
    let selected: QuickDestination?
    var projectsFirst = false
    let onPick: (QuickDestination) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(ProjectLaunchPresets.storageKey) private var storedPresets = ""
    @State private var query = ""

    var body: some View {
        let chats = ShotDestinations.chats(
            openChatId: selected?.chatId,
            active: client.activeChats,
            recent: client.recentChats,
            groups: client.projects,
            query: query
        )
        let projects = ShotDestinations.projects(LaunchableProject.list(from: client.projects), query: query)

        NavigationStack {
            List {
                // A search for a project also finds every chat in it, so the project itself goes on top.
                if projectsFirst || !query.isEmpty {
                    projectSection(projects)
                    chatSection(chats)
                } else {
                    chatSection(chats)
                    projectSection(projects)
                }
            }
            .scrollContentBackground(.hidden)
            .background(AGYTheme.bg)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Chats and projects")
            .overlay { if chats.isEmpty && projects.isEmpty { ContentUnavailableView.search(text: query) } }
            .navigationTitle("Send to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func chatSection(_ chats: [WatchChatItem]) -> some View {
        if !chats.isEmpty {
            Section("Add to a chat") {
                ForEach(chats) { chat in
                    pickRow(chat.title, chat.projectName, isOn: selected?.chatId == chat.id) { QuickDestination(chat: chat) }
                }
            }
        }
    }

    @ViewBuilder
    private func projectSection(_ projects: [LaunchableProject]) -> some View {
        if !projects.isEmpty {
            Section("New chat in a project") {
                ForEach(projects) { projectRow($0) }
            }
        }
    }

    private func pickRow(_ title: String, _ detail: String?, isOn: Bool, _ value: @escaping () -> QuickDestination) -> some View {
        Button {
            onPick(value())
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 15)).foregroundStyle(AGYTheme.textPrimary).lineLimit(1)
                    if let detail {
                        Text(detail).font(.system(size: 12)).foregroundStyle(AGYTheme.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if isOn { Image(systemName: "checkmark").foregroundStyle(AGYTheme.accent) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(AGYTheme.surface)
    }

    private func projectRow(_ project: LaunchableProject) -> some View {
        let picked = ProjectLaunchPresets(json: storedPresets)[project.id]
        let preset = picked ?? ProjectLaunchPreset(engine: client.selectedLaunchEngine)
        let model = preset.model.isEmpty ? client.currentModel(for: preset.engine) : preset.model
        return HStack(spacing: 6) {
            pickRow(project.name, nil, isOn: selected?.chatId == nil && selected?.projectId == project.id) {
                QuickDestination(project: project)
            }
            ProjectModelMenu(
                projectName: project.name,
                picked: picked,
                engine: preset.engine,
                modelName: AGYModelChoice.displayName(for: model, engine: preset.engine),
                onPick: { choice in
                    var presets = ProjectLaunchPresets(json: storedPresets)
                    presets[project.id] = choice
                    storedPresets = presets.json
                }
            )
            .equatable()
        }
        .listRowBackground(AGYTheme.surface)
    }
}
