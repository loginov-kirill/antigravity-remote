import AppIntents
import SwiftUI
import UIKit

/// The second step of a shortcut that starts with Take Screenshot. Bound to the Action Button (or
/// Double Tap / Pencil Squeeze), it captures any browser page to mark in red, dictate via Parakeet,
/// optionally expand to the full scrollable web page, pick a project, and jump straight into the chat.
struct MarkUpScreenshotIntent: AppIntent {
    static var title: LocalizedStringResource = "Mark Up Screenshot"
    static var description = IntentDescription("Opens a screenshot to draw in red, capture the full web page, dictate changes, pick a project, and open the chat.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Screenshot", supportedTypeIdentifiers: ["public.image"], inputConnectionBehavior: .connectToPreviousIntentResult)
    var screenshot: IntentFile

    @Parameter(title: "Page URL")
    var pageURL: URL?

    @Parameter(title: "Start recording right away", default: true)
    var recordsVoice: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Mark up \(\.$screenshot)") {
            \.$pageURL
            \.$recordsVoice
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let image = await ShotRenderer.load(screenshot.data) else { throw Problem.notAPicture }
        await DoubleTapShot.present(image, pageURL: pageURL, recordsVoice: recordsVoice)
        return .result()
    }

    enum Problem: Error, CustomLocalizedStringResourceConvertible {
        case notAPicture
        var localizedStringResource: LocalizedStringResource { "Put Take Screenshot before this action" }
    }
}

/// Shows the screenshot over whatever the app has open, a sheet or another chat included.
@MainActor
enum DoubleTapShot {
    private static weak var openModel: QuickPanelModel?

    /// Opens the picture the share sheet left for the app, if there is one.
    static func presentSharedPicture() {
        guard let data = SharedBridgeStore.takeShareHandoff(),
              let handoff = ShareHandoff.decode(data), handoff.isFresh() else { return }
        iOSBridgeClient.shared.showInstantNewChat = false
        Task {
            guard let image = await ShotRenderer.load(handoff.picture) else { return }
            await present(image, handoff: handoff)
        }
    }

    static func present(
        _ image: UIImage,
        pageURL: URL? = nil,
        recordsVoice: Bool = true,
        handoff: ShareHandoff? = nil
    ) async {
        guard !iOSBridgeClient.shared.isUnpaired else { return }
        func fill(_ model: QuickPanelModel) {
            if let handoff {
                model.receive(image, from: handoff)
            } else {
                model.receive(image, pageURL: pageURL)
            }
        }
        if let openModel {
            // Pressing the shortcut again replaces the picture while keeping the dictated words.
            fill(openModel)
            if recordsVoice, !openModel.recorder.isRecording, !openModel.isTranscribing {
                await openModel.toggleDictation()
            }
            return
        }
        guard let top = await topController() else { return }
        let model = QuickPanelModel()
        fill(model)
        openModel = model

        let screen = UIHostingController(
            rootView: DoubleTapShotView(
                model: model,
                recordsVoice: recordsVoice,
                onClose: { [weak top] in
                    openModel = nil
                    top?.dismiss(animated: true)
                },
                onOpenChat: { [weak top] outcome in
                    openModel = nil
                    top?.dismiss(animated: false)
                    iOSBridgeClient.shared.routeToChat(chatId: outcome.chatId, hint: outcome.hint)
                }
            )
            .preferredColorScheme(.dark)
        )
        screen.modalPresentationStyle = .fullScreen
        top.present(screen, animated: false)
    }

    fileprivate static func clearIfCurrent(_ model: QuickPanelModel) {
        if openModel === model {
            openModel = nil
        }
    }

    /// The shortcut can start the app from cold launch, and then the window takes a moment.
    private static func topController() async -> UIViewController? {
        for _ in 0..<50 {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
               var top = (scene.keyWindow ?? scene.windows.first)?.rootViewController {
                while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
                return top
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }
}

/// Full-screen site markup & voice studio: Screen vs Full Page switch, red pen, 1-tap project chips,
/// Parakeet dictation, and immediate navigation into the created chat.
private struct DoubleTapShotView: View {
    @ObservedObject var model: QuickPanelModel
    let recordsVoice: Bool
    let onClose: () -> Void
    let onOpenChat: (QuickPanelModel.SentChatOutcome) -> Void

    @State private var isEditingURL = false
    @State private var urlDraft = ""
    @State private var captureFullPageAfterURLSave = false

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 8) {
                if let image = model.image {
                    siteModeHeader
                    ShotEditor(image: image, markup: $model.markup, tool: $model.tool, closes: true, onDiscard: close)
                        .overlay {
                            if model.isCapturingFullPage {
                                fullPageLoadingOverlay
                            }
                        }
                    if let notice = model.notice { QuickPanelNoticeText(notice: notice) }
                    controls(isWide: geo.size.width >= 700)
                } else {
                    result
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
        .background(AGYTheme.bg.ignoresSafeArea())
        .task {
            if recordsVoice, !model.recorder.isRecording {
                await model.toggleDictation()
            }
        }
        .onDisappear {
            DoubleTapShot.clearIfCurrent(model)
        }
        // The microphone must not stay on behind another app.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            Task { await model.finishDictation() }
        }
        .sheet(isPresented: $isEditingURL) {
            SiteURLPromptSheet(
                urlText: $urlDraft,
                wantsFullPage: captureFullPageAfterURLSave,
                onConfirm: { entered in
                    isEditingURL = false
                    if captureFullPageAfterURLSave {
                        Task { _ = await model.showFullPageCapture(overrideURLString: entered) }
                    } else {
                        _ = model.updatePageURL(entered)
                    }
                }
            )
            .presentationDetents([.height(250)])
        }
    }

    // MARK: - Top Screen / Full Page Switch & Detected Domain Pill

    private var siteModeHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                modeSegment(title: "Screen", symbol: "iphone", isSelected: !model.isShowingFullPage) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    model.showScreenCapture()
                }
                modeSegment(title: "Full Page", symbol: "arrow.up.and.down.text.horizontal", isSelected: model.isShowingFullPage) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    triggerFullPageSwitch()
                }
            }
            .padding(3)
            .background(AGYTheme.surface, in: Capsule())

            Spacer(minLength: 4)

            Button {
                urlDraft = model.detectedPageURL?.absoluteString ?? ""
                captureFullPageAfterURLSave = model.isShowingFullPage
                isEditingURL = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.detectedPageURL != nil ? AGYTheme.accent : AGYTheme.textMuted)
                    Text(shortURLLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.detectedPageURL != nil ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(AGYTheme.surface, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Website URL")
        }
    }

    private var shortURLLabel: String {
        guard let url = model.detectedPageURL else { return "Site URL" }
        let host = (url.host ?? url.absoluteString).replacingOccurrences(of: "www.", with: "")
        let path = url.path == "/" ? "" : url.path
        return host + path
    }

    private func modeSegment(title: String, symbol: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(isSelected ? .black : AGYTheme.textSecondary)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(isSelected ? AGYTheme.accent : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(model.isCapturingFullPage)
    }

    private var fullPageLoadingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
                .tint(AGYTheme.accent)
            Text(model.fullPageProgress ?? "Capturing full page…")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
    }

    private func triggerFullPageSwitch() {
        if model.detectedPageURL != nil {
            Task { _ = await model.showFullPageCapture() }
        } else {
            urlDraft = ""
            captureFullPageAfterURLSave = true
            isEditingURL = true
        }
    }

    // MARK: - Bottom Controls (1-Tap Project Chips + Parakeet Voice + Send & Open Chat)

    @ViewBuilder
    private func controls(isWide: Bool) -> some View {
        let note = QuickPanelNoteField(model: model, recorder: model.recorder)
        if isWide {
            QuickProjectChipsStrip(model: model)
            HStack(alignment: .bottom, spacing: 10) {
                note
                QuickPanelSendButton(model: model, title: "Send & Open", action: send)
                    .frame(width: 156)
            }
        } else {
            QuickProjectChipsStrip(model: model)
            note
            QuickPanelSendButton(model: model, title: "Send & Open Chat", action: send)
        }
    }

    private var result: some View {
        VStack(spacing: 16) {
            if let notice = model.notice {
                Image(systemName: notice.isError ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.system(size: 44))
                    .foregroundStyle(notice.isError ? .orange : .green)
                Text(notice.text)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(AGYTheme.textPrimary)
                    .multilineTextAlignment(.center)
                if notice.isError {
                    Button("Close", action: close)
                        .foregroundStyle(AGYTheme.accent)
                        .frame(minHeight: 44)
                }
            } else {
                ProgressView().controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func send() {
        Task {
            if let outcome = await model.send() {
                onOpenChat(outcome)
                return
            }
            guard model.image == nil, model.notice?.isError != true else { return }
            try? await Task.sleep(nanoseconds: 900_000_000)
            if model.image == nil { onClose() }
        }
    }

    private func close() {
        if model.recorder.isRecording { model.recorder.cancelRecording() }
        onClose()
    }
}

// MARK: - Fast 1-Tap Project Chips Strip + Full Search Picker

private struct QuickProjectChipsStrip: View {
    @ObservedObject var model: QuickPanelModel
    @ObservedObject var client = iOSBridgeClient.shared
    @State private var isPickingAll = false

    var body: some View {
        let projects = model.quickProjects
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if let dest = model.destination, dest.chatId != nil {
                    selectedExistingChatChip(dest)
                }
                ForEach(projects) { project in
                    projectChip(project)
                }
                moreChip
            }
            .padding(.vertical, 1)
        }
        .accessibilityIdentifier("quick-destination")
        .sheet(isPresented: $isPickingAll) {
            QuickDestinationPicker(client: client, selected: model.destination, projectsFirst: true) {
                model.selectDestination($0)
            }
        }
    }

    private func selectedExistingChatChip(_ dest: QuickDestination) -> some View {
        Button {
            isPickingAll = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(dest.chatTitle ?? dest.projectName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(AGYTheme.accent, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func projectChip(_ project: LaunchableProject) -> some View {
        let isSelected = model.destination?.chatId == nil && model.destination?.projectId == project.id
        let isMatched = model.matchedProject?.id == project.id
        let symbol = project.id == LaunchableProject.globalId
            ? "globe"
            : (isMatched ? "sparkles" : "folder.fill")

        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.selectProjectChip(project)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(project.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? .black : AGYTheme.textPrimary)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(isSelected ? AGYTheme.accent : AGYTheme.surface, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(
                        isSelected ? AGYTheme.accent : (isMatched ? AGYTheme.accent.opacity(0.45) : Color.white.opacity(0.09)),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var moreChip: some View {
        Button {
            isPickingAll = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                Text("All")
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(AGYTheme.textSecondary)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(AGYTheme.surfaceElevated, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search all projects and chats")
    }
}

// MARK: - Compact URL Prompt Sheet (For Full-Page Capture When Address Bar Was Hidden)

private struct SiteURLPromptSheet: View {
    @Binding var urlText: String
    let wantsFullPage: Bool
    let onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(wantsFullPage
                     ? "Enter or paste the page URL to capture the entire scrollable website."
                     : "Set the page URL so the agent knows which route you are editing.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(AGYTheme.textSecondary)

                HStack(spacing: 8) {
                    TextField("https://example.com/pricing", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isFocused)
                        .font(.system(size: 15))
                        .foregroundStyle(AGYTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(AGYTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .onSubmit { submit() }

                    Button {
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !clip.isEmpty {
                            urlText = clip
                        }
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AGYTheme.accent)
                            .frame(width: 44, height: 44)
                            .background(AGYTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Paste URL")
                }

                Button(action: submit) {
                    Text(wantsFullPage ? "Capture Full Page" : "Save URL")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(AGYTheme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(AGYTheme.bg.ignoresSafeArea())
            .navigationTitle(wantsFullPage ? "Full-Page Capture" : "Website URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { isFocused = true }
        }
        .preferredColorScheme(.dark)
    }

    private func submit() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onConfirm(trimmed)
    }
}

// MARK: - Action Button & Gesture Setup Guide (1-Tap Signed Shortcut Installer)

struct DoubleTapGuide: View {
    @ObservedObject private var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var isInstallingShortcut = false
    @State private var installFeedback: String?
    @State private var installIsError = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    step(
                        1,
                        "Add the Site Screenshot shortcut",
                        "Tap below to install the ready-made shortcut (Take Screenshot + Mark Up Screenshot), or create a 2-action shortcut in Shortcuts."
                    )

                    HStack(spacing: 10) {
                        Button {
                            installSignedShortcut()
                        } label: {
                            HStack(spacing: 7) {
                                if isInstallingShortcut {
                                    ProgressView().controlSize(.small).tint(.black)
                                } else {
                                    Image(systemName: "plus.app.fill")
                                }
                                Text(isInstallingShortcut ? "Preparing Shortcut…" : "Install Shortcut")
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .background(AGYTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(isInstallingShortcut)

                        Button("Open Shortcuts") {
                            if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
                        }
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(AGYTheme.accent)
                        .frame(minHeight: 44)
                    }

                    if let feedback = installFeedback {
                        Text(feedback)
                            .font(.system(size: 13))
                            .foregroundStyle(installIsError ? .orange : .green)
                    }

                    step(
                        2,
                        "Bind it to the Action Button",
                        "Open Settings > Action Button > Shortcut, then pick Snap Site to Agent. Holding the Action Button in Safari or Chrome captures the site, starts Parakeet voice dictation, lets you draw in red or switch to Full Page, and opens the project chat."
                    )

                    step(
                        3,
                        "On iPad or Apple Pencil Pro",
                        "Bind the same shortcut to Settings > Accessibility > Touch > AssistiveTouch > Double-Tap, or Settings > Apple Pencil > Squeeze > Shortcut."
                    )
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(AGYTheme.bg)
            .navigationTitle("Action Button & Screenshot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }

    private func installSignedShortcut() {
        isInstallingShortcut = true
        installFeedback = nil
        Task {
            let res = await client.requestSiteSnapShortcutInstallURL()
            isInstallingShortcut = false
            if let url = res.url {
                installIsError = false
                installFeedback = "Opening Shortcuts — tap Add Shortcut, then pick it in Settings > Action Button."
                openURL(url)
            } else {
                installIsError = true
                installFeedback = res.error ?? "Connect to your Mac first, or tap Open Shortcuts to add Take Screenshot + Mark Up Screenshot."
            }
        }
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(AGYTheme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AGYTheme.textPrimary)
                Text(detail)
                    .font(.system(size: 14))
                    .foregroundStyle(AGYTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
