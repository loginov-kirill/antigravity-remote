import AppKit
import SwiftUI
import Combine
import QuartzCore

private final class MinimalVoiceFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class VoiceSiriPanelController {
    static let shared = VoiceSiriPanelController()

    private let panel: MinimalVoiceFloatingPanel
    private var hostingView: FirstMouseHostingView<VoiceSiriOverlayView>!
    private var cancellables = Set<AnyCancellable>()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private init() {
        self.panel = MinimalVoiceFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 156, height: 40),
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
            .sink { [weak self] phase in
                Task { @MainActor in
                    self?.handlePhaseChange(phase)
                }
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

    /// Forces initial off-screen SwiftUI hosting layout at app startup so the very first shortcut press renders in <2ms.
    func prewarm() {
        hostingView?.layoutSubtreeIfNeeded()
    }

    /// Synchronously presents the minimal bottom capsule on Frame 0 before CoreAudio spins up.
    func presentImmediately() {
        installKeyMonitorsIfNeeded()
        recalculateFrame()
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        CATransaction.flush()
    }

    private func handlePhaseChange(_ phase: VoiceAssistantPhase) {
        if phase.isOverlayVisible {
            installKeyMonitorsIfNeeded()
            recalculateFrame()
            panel.alphaValue = 1.0
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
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

        let isCenteredChat = VoiceWakeManager.shared.isQuickNewChatSession
        let maxW: CGFloat = isCenteredChat ? 420 : 360
        let maxH: CGFloat = isCenteredChat ? 84 : 72
        let width = max(isCenteredChat ? 188 : 92, min(maxW, ceil(fitting.width)))
        let height = max(isCenteredChat ? 44 : 36, min(maxH, ceil(fitting.height)))
        let originX = round(visible.midX - width / 2.0)
        // Center on screen for Ctrl+Option quick Antigravity voice chat; otherwise float 30pt above the Dock
        let originY = isCenteredChat
            ? round(visible.midY - height / 2.0 + 24.0)
            : round(visible.minY + 30.0)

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

        // Escape (53) -> Cancel or dismiss fallback card immediately
        if event.keyCode == 53 {
            if case .copiedFallback = voice.phase {
                voice.dismissFallbackOverlay()
            } else {
                voice.cancelSession(playSound: true, showCancelledBadge: false)
            }
            return true
        }
        // Return (36) or Keypad Enter (76) -> Finish & paste immediately
        if (event.keyCode == 36 || event.keyCode == 76),
           voice.canFinishRecordingNow {
            voice.sendNow()
            return true
        }
        return false
    }
}

// MARK: - Ultra-Minimalist Bottom Dictation Capsule (`#0D0E11` + `1px` Hairline, Zero Clutter)

struct VoiceSiriOverlayView: View {
    @ObservedObject var voice: VoiceWakeManager
    var onLayoutChanged: () -> Void

    private static let barWeights: [CGFloat] = [0.42, 0.72, 0.95, 1.0, 0.88, 0.64, 0.38]

    // SystemBlocks / HQ minimal palette tokens
    private let surfaceColor = Color(red: 0.051, green: 0.055, blue: 0.067).opacity(0.95) // #0D0E11
    private let hairlineColor = Color.white.opacity(0.11)
    private let inkPrimary = Color(red: 0.953, green: 0.957, blue: 0.965)   // #F3F4F6
    private let inkMuted = Color(red: 0.631, green: 0.655, blue: 0.702)     // #A1A7B3
    private let accentBlue = Color(red: 0.231, green: 0.510, blue: 0.965)   // #3B82F6
    private let accentCyan = Color(red: 0.133, green: 0.827, blue: 0.933)   // #22D3EE
    private let emeraldGreen = Color(red: 0.063, green: 0.725, blue: 0.506) // #10B981
    private let amberOrange = Color(red: 0.961, green: 0.620, blue: 0.043)  // #F59E0B

    private var isCenteredNewChat: Bool { voice.isQuickNewChatSession }

    var body: some View {
        if voice.phase.isOverlayVisible {
            minimalCapsule
        } else {
            EmptyView()
        }
    }

    private var minimalCapsule: some View {
        HStack(spacing: isCenteredNewChat ? 11 : 9) {
            statusIndicator

            if isCenteredNewChat {
                Text("New Chat · Helium")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(inkPrimary)
                    .lineLimit(1)
            }

            switch voice.phase {
            case .listening:
                Button {
                    if voice.canFinishRecordingNow {
                        voice.sendNow()
                    }
                } label: {
                    HStack(spacing: 9) {
                        minimalWaveformBars(active: true)
                        Text(String(format: "%d:%02d", voice.recordingElapsedSeconds / 60, voice.recordingElapsedSeconds % 60))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(inkMuted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click or press Enter to paste")

                Button {
                    voice.cancelSession(playSound: true, showCancelledBadge: false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.38))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Cancel (Esc)")

            case .sending:
                minimalWaveformBars(active: false)

            case .sent:
                EmptyView()

            case .copiedFallback:
                Text("Copied")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(inkPrimary)
                    .lineLimit(1)

            case .cancelled:
                EmptyView()

            case .error(let err):
                Text(err)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(inkPrimary)
                    .lineLimit(1)

            case .idle:
                EmptyView()
            }
        }
        .padding(.horizontal, isCenteredNewChat ? 16 : 12)
        .padding(.vertical, isCenteredNewChat ? 10 : 7)
        .frame(minHeight: isCenteredNewChat ? 38 : 30)
        .background(
            Capsule(style: .continuous)
                .fill(surfaceColor)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(hairlineColor, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.36), radius: 8, x: 0, y: 3)
        .padding(5)
        .environment(\.colorScheme, .dark)
        .onChange(of: voice.phase) { _, _ in
            DispatchQueue.main.async { onLayoutChanged() }
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch voice.phase {
        case .listening:
            Circle()
                .fill(isCenteredNewChat ? accentCyan : accentBlue)
                .frame(width: isCenteredNewChat ? 7 : 6, height: isCenteredNewChat ? 7 : 6)
        case .sending:
            OrbitalSpinner(color: inkPrimary.opacity(0.85), size: 11)
        case .sent:
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(emeraldGreen)
        case .copiedFallback:
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(amberOrange)
        case .cancelled:
            Circle()
                .fill(inkMuted)
                .frame(width: 6, height: 6)
        case .error:
            Circle()
                .fill(amberOrange)
                .frame(width: 6, height: 6)
        case .idle:
            EmptyView()
        }
    }

    private func minimalWaveformBars(active: Bool) -> some View {
        let level = active ? min(1.0, max(0.0, CGFloat(voice.audioLevel))) : 0.12
        return HStack(spacing: 2.2) {
            ForEach(0..<Self.barWeights.count, id: \.self) { idx in
                let w = Self.barWeights[idx]
                let h = max(3.5, min(14.5, 3.5 + level * 12.5 * w))
                Capsule(style: .continuous)
                    .fill(active ? inkPrimary.opacity(0.88) : inkMuted.opacity(0.40))
                    .frame(width: 2, height: h)
                    .animation(.easeOut(duration: 0.07), value: level)
            }
        }
        .frame(height: 15)
    }
}
