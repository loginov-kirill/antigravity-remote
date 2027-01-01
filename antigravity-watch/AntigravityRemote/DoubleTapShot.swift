import AppIntents
import SwiftUI
import UIKit

/// The second step of a shortcut that starts with Take Screenshot. Put on a double tap it turns any
/// app on the iPad into something to draw on and talk about.
struct MarkUpScreenshotIntent: AppIntent {
    static var title: LocalizedStringResource = "Mark Up Screenshot"
    static var description = IntentDescription("Opens a screenshot to draw on, records what you say, and sends both to a chat or a project.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Screenshot", supportedTypeIdentifiers: ["public.image"], inputConnectionBehavior: .connectToPreviousIntentResult)
    var screenshot: IntentFile

    @Parameter(title: "Start recording right away", default: true)
    var recordsVoice: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Mark up \(\.$screenshot)") { \.$recordsVoice }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let image = await ShotRenderer.load(screenshot.data) else { throw Problem.notAPicture }
        await DoubleTapShot.present(image, recordsVoice: recordsVoice)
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

    static func present(_ image: UIImage, recordsVoice: Bool) async {
        guard !iOSBridgeClient.shared.isUnpaired else { return }
        if let openModel {
            // A second double tap replaces the picture and keeps the words.
            openModel.receive(image)
            if recordsVoice, !openModel.recorder.isRecording, !openModel.isTranscribing { await openModel.toggleDictation() }
            return
        }
        guard let top = await topController() else { return }
        let model = QuickPanelModel()
        model.receive(image)
        openModel = model
        let screen = UIHostingController(rootView: DoubleTapShotView(model: model, recordsVoice: recordsVoice) { [weak top] in
            openModel = nil
            top?.dismiss(animated: true)
        }.preferredColorScheme(.dark))
        screen.modalPresentationStyle = .fullScreen
        top.present(screen, animated: false)
    }

    /// The shortcut can start the app from nothing, and then the window takes a moment.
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

/// The whole screen is the picture, everything else is one row under it.
private struct DoubleTapShotView: View {
    @ObservedObject var model: QuickPanelModel
    let recordsVoice: Bool
    let onClose: () -> Void

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 10) {
                if let image = model.image {
                    ShotEditor(image: image, markup: $model.markup, tool: $model.tool, closes: true, onDiscard: close)
                    if let notice = model.notice { QuickPanelNoticeText(notice: notice) }
                    controls(isWide: geo.size.width >= 700)
                } else {
                    result
                }
            }
            .padding(12)
        }
        .background(AGYTheme.bg.ignoresSafeArea())
        .task { if recordsVoice, !model.recorder.isRecording { await model.toggleDictation() } }
        // The microphone must not stay on behind another app.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            Task { await model.finishDictation() }
        }
    }

    @ViewBuilder
    private func controls(isWide: Bool) -> some View {
        let note = QuickPanelNoteField(model: model, recorder: model.recorder)
        let destination = QuickPanelDestinationButton(model: model, projectsFirst: true)
        let send = QuickPanelSendButton(model: model, action: send)
        if isWide {
            HStack(alignment: .bottom, spacing: 10) {
                note
                destination.frame(width: 240)
                send.frame(width: 120)
            }
        } else {
            note
            destination
            send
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
            await model.send()
            guard model.image == nil, model.notice?.isError != true else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            // Another double tap may have brought the next picture by now.
            if model.image == nil { onClose() }
        }
    }

    private func close() {
        if model.recorder.isRecording { model.recorder.cancelRecording() }
        onClose()
    }
}

/// Apple lets only the person put a shortcut on a gesture, so the app can just show the way.
struct DoubleTapGuide: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    step(1, "Make the shortcut", "In Shortcuts add Take Screenshot, then Mark Up Screenshot from Agentwhistle.")
                    Button("Open Shortcuts") {
                        if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AGYTheme.accent)
                    .frame(minHeight: 44)
                    step(2, "Put it on a double tap", "Settings, Accessibility, Touch, AssistiveTouch. Turn it on, tap Double-Tap and choose your shortcut. A round button stays over every app.")
                    step(3, "With Apple Pencil Pro", "Settings, Apple Pencil, Squeeze, Shortcut. Then a squeeze does the same.")
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(AGYTheme.bg)
            .navigationTitle("Double tap in any app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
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
