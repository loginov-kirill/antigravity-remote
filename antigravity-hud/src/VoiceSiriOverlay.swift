import AppKit
import SwiftUI
import Combine

private final class SiriFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class VoiceSiriPanelController {
    static let shared = VoiceSiriPanelController()

    private let panel: SiriFloatingPanel
    private var hostingView: FirstMouseHostingView<VoiceSiriOverlayView>!
    private var cancellables = Set<AnyCancellable>()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private init() {
        self.panel = SiriFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 84),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        let rootView = VoiceSiriOverlayView(
            voice: VoiceWakeManager.shared,
            onLayoutChanged: { [weak self] in
                self?.recalculateFrame()
            }
        )
        let hv = FirstMouseHostingView(rootView: rootView)
        hv.sizingOptions = [.intrinsicContentSize]
        self.hostingView = hv
        panel.contentView = hv

        VoiceWakeManager.shared.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                self?.handlePhaseChange(phase)
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.panel.isVisible == true {
                    self?.recalculateFrame()
                }
            }
        }
    }

    private func handlePhaseChange(_ phase: VoiceAssistantPhase) {
        if phase.isOverlayVisible {
            installKeyMonitorsIfNeeded()
            recalculateFrame()
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        } else {
            removeKeyMonitors()
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
    }

    func recalculateFrame() {
        guard let hostingView,
              let screen = NSScreen.main ?? NSScreen.screens.first else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let visible = screen.visibleFrame

        let width = max(360, min(520, ceil(fitting.width)))
        let height = max(64, min(220, ceil(fitting.height)))
        let originX = round(visible.midX - width / 2.0)
        let originY = round(visible.maxY - height - 14.0)

        let target = NSRect(x: originX, y: originY, width: width, height: height)
        if panel.frame != target {
            panel.setFrame(target, display: true, animate: false)
        }
    }

    private func installKeyMonitorsIfNeeded() {
        if globalKeyMonitor == nil {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                Task { @MainActor in
                    _ = self?.handleKeyEvent(event)
                }
            }
        }
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if self?.handleKeyEvent(event) == true {
                    return nil
                }
                return event
            }
        }
    }

    private func removeKeyMonitors() {
        if let gm = globalKeyMonitor {
            NSEvent.removeMonitor(gm)
            globalKeyMonitor = nil
        }
        if let lm = localKeyMonitor {
            NSEvent.removeMonitor(lm)
            localKeyMonitor = nil
        }
    }

    @discardableResult
    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        let voice = VoiceWakeManager.shared
        guard voice.phase.isOverlayVisible else { return false }

        // Escape (53) -> Cancel Siri session
        if event.keyCode == 53 {
            voice.cancelSession(playSound: true)
            return true
        }
        // Return (36) or Keypad Enter (76) -> Send immediately if transcript is non-empty
        if (event.keyCode == 36 || event.keyCode == 76),
           voice.phase == .listening,
           !voice.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            voice.sendNow()
            return true
        }
        return false
    }
}

// MARK: - Siri-Style Floating Voice Overlay View

struct VoiceSiriOverlayView: View {
    @ObservedObject var voice: VoiceWakeManager
    @ObservedObject var settings = HUDSettings.shared
    var onLayoutChanged: () -> Void

    @State private var glowRotation: Double = 0

    var body: some View {
        if voice.phase.isOverlayVisible {
            activeOverlayCard
        } else {
            EmptyView()
        }
    }

    private var activeOverlayCard: some View {
        HStack(alignment: .center, spacing: 12) {
            siriOrbView

            VStack(alignment: .leading, spacing: 4) {
                headerRow
                transcriptBody
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingControls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 440)
        .background(
            ZStack {
                VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
                LinearGradient(
                    colors: [
                        Color(red: 0.07, green: 0.08, blue: 0.14).opacity(0.84),
                        Color(red: 0.04, green: 0.05, blue: 0.10).opacity(0.90)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    AngularGradient(
                        gradient: Gradient(colors: borderColors),
                        center: .center,
                        angle: .degrees(glowRotation)
                    ),
                    lineWidth: 1.4
                )
        )
        .shadow(color: primaryAccentColor.opacity(0.28 + Double(voice.audioLevel) * 0.28), radius: 18, x: 0, y: 6)
        .shadow(color: .black.opacity(0.45), radius: 12, x: 0, y: 5)
        .padding(10)
        .environment(\.colorScheme, .dark)
        .onAppear {
            glowRotation = 0
            withAnimation(.linear(duration: 4.2).repeatForever(autoreverses: false)) {
                glowRotation = 360
            }
        }
        .onChange(of: voice.liveTranscript) { _, _ in
            DispatchQueue.main.async { onLayoutChanged() }
        }
        .onChange(of: voice.phase) { _, _ in
            DispatchQueue.main.async { onLayoutChanged() }
        }
    }

    // MARK: - Subviews

    private var siriOrbView: some View {
        let boost = CGFloat(voice.audioLevel)
        return ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            primaryAccentColor.opacity(0.55 + Double(boost) * 0.35),
                            Color(red: 0.62, green: 0.30, blue: 1.0).opacity(0.32),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 2,
                        endRadius: 22 + boost * 8
                    )
                )
                .frame(width: 42, height: 42)
                .scaleEffect(1.0 + boost * 0.24)
                .animation(.easeOut(duration: 0.09), value: boost)

            Circle()
                .fill(
                    AngularGradient(
                        gradient: Gradient(colors: [
                            Color(red: 0.24, green: 0.78, blue: 1.0),
                            Color(red: 0.56, green: 0.38, blue: 1.0),
                            Color(red: 0.96, green: 0.36, blue: 0.78),
                            Color(red: 0.22, green: 0.88, blue: 0.74),
                            Color(red: 0.24, green: 0.78, blue: 1.0)
                        ]),
                        center: .center,
                        angle: .degrees(glowRotation)
                    )
                )
                .frame(width: 30, height: 30)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.42), lineWidth: 0.8)
                )

            orbCenterSymbol(boost: boost)
        }
        .frame(width: 40, height: 40)
    }

    @ViewBuilder
    private func orbCenterSymbol(boost: CGFloat) -> some View {
        switch voice.phase {
        case .sending:
            OrbitalSpinner(color: .white, size: 14)
        case .sent:
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
        case .cancelled:
            Image(systemName: "stop.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
        case .error:
            Image(systemName: "exclamationmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
        case .idle, .listening:
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    let factor: CGFloat = (i == 1 || i == 2) ? 1.0 : 0.62
                    let barHeight = max(4.0, min(15.0, 4.5 + boost * 13.0 * factor))
                    Capsule()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 2.2, height: barHeight)
                        .animation(.easeOut(duration: 0.08), value: boost)
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text(statusTitle)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(statusTitleColor)

            HStack(spacing: 3.5) {
                Image(systemName: voice.targetProjectId.isEmpty ? "globe" : "folder.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(voice.targetProjectName.isEmpty ? "Global" : voice.targetProjectName)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color(red: 0.62, green: 0.82, blue: 1.0))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.18))
            .clipShape(Capsule())

            Spacer(minLength: 2)
        }
    }

    @ViewBuilder
    private var transcriptBody: some View {
        switch voice.phase {
        case .listening:
            if voice.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Speak your prompt to open a new Antigravity chat…")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(2)
            } else {
                Text(voice.liveTranscript)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .sending:
            Text(voice.liveTranscript)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .lineLimit(3)
        case .sent(let msg):
            Text(msg)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.30, green: 0.90, blue: 0.58))
                .lineLimit(2)
        case .cancelled:
            Text("Stopped — message was not sent")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.75))
                .lineLimit(2)
        case .error(let err):
            Text(err)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.orange)
                .lineLimit(2)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        if voice.phase == .listening {
            HStack(spacing: 6) {
                let hasText = !voice.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                Button {
                    voice.sendNow()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.14), lineWidth: 2.2)
                            .frame(width: 26, height: 26)

                        if voice.silenceProgress > 0.02 && hasText {
                            Circle()
                                .trim(from: 0, to: CGFloat(voice.silenceProgress))
                                .stroke(
                                    Color(red: 0.34, green: 0.82, blue: 1.0),
                                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                                )
                                .rotationEffect(.degrees(-90))
                                .frame(width: 26, height: 26)
                        }

                        Image(systemName: "arrow.up")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(hasText ? .white : .white.opacity(0.32))
                    }
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(
                            hasText
                                ? Color(red: 0.28, green: 0.62, blue: 1.0).opacity(0.45)
                                : Color.white.opacity(0.05)
                        )
                    )
                }
                .buttonStyle(.plain)
                .disabled(!hasText)
                .help("Send now (Enter)")

                Button {
                    voice.cancelSession(playSound: true)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .help("Cancel (Esc)")
            }
        }
    }

    private var statusTitle: String {
        let wakeName = settings.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = wakeName.isEmpty ? "Orbit" : wakeName
        switch voice.phase {
        case .idle:
            return label
        case .listening:
            return "\(label) · Listening…"
        case .sending:
            return "Opening New Chat…"
        case .sent:
            return "Sent ✓"
        case .cancelled:
            return "Stopped"
        case .error:
            return "Voice Error"
        }
    }

    private var statusTitleColor: Color {
        switch voice.phase {
        case .sent:
            return Color(red: 0.30, green: 0.90, blue: 0.58)
        case .cancelled:
            return Color.orange.opacity(0.95)
        case .error:
            return Color.orange
        default:
            return Color.white.opacity(0.90)
        }
    }

    private var primaryAccentColor: Color {
        switch voice.phase {
        case .sent:
            return Color(red: 0.25, green: 0.85, blue: 0.56)
        case .cancelled:
            return Color.orange
        case .error:
            return Color.orange
        default:
            return Color(red: 0.38, green: 0.68, blue: 1.0)
        }
    }

    private var borderColors: [Color] {
        switch voice.phase {
        case .sent:
            return [
                Color(red: 0.25, green: 0.88, blue: 0.56).opacity(0.75),
                Color(red: 0.22, green: 0.72, blue: 0.96).opacity(0.55),
                Color(red: 0.25, green: 0.88, blue: 0.56).opacity(0.75)
            ]
        case .cancelled, .error:
            return [
                Color.orange.opacity(0.75),
                Color.red.opacity(0.55),
                Color.orange.opacity(0.75)
            ]
        default:
            return [
                Color(red: 0.28, green: 0.78, blue: 1.0).opacity(0.78),
                Color(red: 0.62, green: 0.38, blue: 1.0).opacity(0.72),
                Color(red: 0.96, green: 0.38, blue: 0.78).opacity(0.68),
                Color(red: 0.22, green: 0.88, blue: 0.76).opacity(0.72),
                Color(red: 0.28, green: 0.78, blue: 1.0).opacity(0.78)
            ]
        }
    }
}
