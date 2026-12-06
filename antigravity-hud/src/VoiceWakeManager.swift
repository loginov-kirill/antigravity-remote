import Foundation
import AppKit
import Carbon.HIToolbox
import AVFoundation
import CoreAudio
import AudioToolbox
import Speech
import Combine
import IOKit

// MARK: - Siri-Style Harmonic Chime Synthesizer (Zero External Audio Files)

enum VoiceChimeKind {
    case wake
    case send
    case cancel
}

private enum VoiceChimePlayer {
    private static var cachedSounds: [VoiceChimeKind: NSSound] = [:]

    @MainActor
    static func play(_ kind: VoiceChimeKind) {
        let settings = HUDSettings.shared
        guard settings.voicePlayChime, !settings.isMuted else { return }

        if let existing = cachedSounds[kind] {
            existing.stop()
            existing.currentTime = 0
            existing.play()
            return
        }

        let wavData: Data
        switch kind {
        case .wake:
            // Warm Siri-like ascending fifth (C5 -> G5)
            wavData = makeTwoToneWAV(freq1: 523.25, dur1: 0.075, freq2: 783.99, dur2: 0.115, gain: 0.20)
        case .send:
            // Crisp confirmation ascending fourth (E5 -> A5)
            wavData = makeTwoToneWAV(freq1: 659.25, dur1: 0.065, freq2: 880.00, dur2: 0.105, gain: 0.18)
        case .cancel:
            // Gentle descending dismiss (D5 -> A4)
            wavData = makeTwoToneWAV(freq1: 587.33, dur1: 0.065, freq2: 440.00, dur2: 0.095, gain: 0.15)
        }

        if let sound = NSSound(data: wavData) {
            cachedSounds[kind] = sound
            sound.play()
        }
    }

    private static func makeTwoToneWAV(freq1: Double, dur1: Double, freq2: Double, dur2: Double, gain: Double) -> Data {
        let sampleRate = 44_100
        let gap = 0.012
        let totalSeconds = dur1 + gap + dur2
        let totalSamples = max(1, Int(totalSeconds * Double(sampleRate)))
        var pcm = [Int16](repeating: 0, count: totalSamples)

        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            var sample = 0.0
            if t < dur1 {
                let env = sin(.pi * min(1.0, t / 0.012) * 0.5) * exp(-t * 14.0)
                sample = (sin(2.0 * .pi * freq1 * t) + 0.25 * sin(4.0 * .pi * freq1 * t)) * env * gain
            } else if t >= dur1 + gap {
                let t2 = t - (dur1 + gap)
                let env = sin(.pi * min(1.0, t2 / 0.012) * 0.5) * exp(-t2 * 12.0)
                sample = (sin(2.0 * .pi * freq2 * t2) + 0.22 * sin(4.0 * .pi * freq2 * t2)) * env * gain
            }
            let clamped = max(-1.0, min(1.0, sample))
            pcm[i] = Int16(clamped * Double(Int16.max))
        }

        let dataSize = UInt32(totalSamples * 2)
        let fileSize = 36 + dataSize
        var wav = Data(capacity: Int(44 + dataSize))

        func appendASCII(_ s: String) { wav.append(contentsOf: s.utf8) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }

        appendASCII("RIFF")
        appendU32(fileSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // Mono
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        appendASCII("data")
        appendU32(dataSize)

        pcm.withUnsafeBufferPointer { buf in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: UInt8.self),
                count: Int(dataSize)
            ))
        }
        return wav
    }
}

// MARK: - Voice Session State

enum VoiceAssistantPhase: Equatable {
    case idle
    case listening
    case sending
    case sent(String)
    case cancelled
    case error(String)

    var isOverlayVisible: Bool {
        switch self {
        case .idle:
            return false
        case .listening, .sending, .sent, .cancelled, .error:
            return true
        }
    }
}

// MARK: - Hands-Free Wake Word & Live Dictation Engine ("Orbit")

@MainActor
final class VoiceWakeManager: ObservableObject {
    static let shared = VoiceWakeManager()

    @Published private(set) var phase: VoiceAssistantPhase = .idle
    @Published private(set) var isEngineListening: Bool = false
    @Published private(set) var micPermissionGranted: Bool = false
    @Published private(set) var speechPermissionGranted: Bool = false
    @Published private(set) var activeMicrophoneName: String = "Default Microphone"
    @Published private(set) var liveTranscript: String = ""
    @Published private(set) var targetProjectId: String = ""
    @Published private(set) var targetProjectName: String = "Global"
    @Published private(set) var audioLevel: CGFloat = 0.0
    @Published private(set) var silenceProgress: Double = 0.0
    @Published private(set) var statusMessage: String = "Ready"
    @Published private(set) var lastDispatchedSummary: String = ""

    private let audioQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.VoiceWakeAudio", qos: .userInteractive)
    private var cancellables = Set<AnyCancellable>()
    private var endpointTimer: Timer?
    private var routeRestartWorkItem: DispatchWorkItem?

    // Audio & Recognition state (managed across audioQueue & MainActor)
    private var audioEngine: AVAudioEngine?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeTaskId: UUID = UUID()

    // Pre-roll circular buffer (~1.0s of PCM frames so first syllable of wake word is never clipped)
    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private let maxPreRollFrames: AVAudioFrameCount = 48_000

    // VAD & Session Tracking
    private var noiseFloorRMS: Float = 0.0035
    private var consecutiveVoiceFrames: Int = 0
    private var isStandbySpeechActive: Bool = false
    private var standbyTaskStartedAt: Date = .distantPast
    private var lastVoiceFrameAt: Date = .distantPast
    private var lastTranscriptUpdateAt: Date = .distantPast
    private var wakeTriggeredAt: Date = .distantPast
    private var chimeGateUntil: Date = .distantPast
    private var cooldownUntil: Date = .distantPast

    // Multi-segment dictation state once woken
    private var wakeMatchedTaskId: UUID? = nil
    private var wakeConsumedWordCount: Int = 0
    private var committedPromptPrefix: String = ""
    private var currentSegmentText: String = ""
    private var defaultDesktopProject: (id: String, name: String) = ("", "Global")
    private var cachedProjects: [(id: String, name: String)] = []

    // Zero-CPU Carbon global hotkey registration
    private var hotKeyRef: EventHotKeyRef? = nil
    private var hotKeyHandlerRef: EventHandlerRef? = nil

    private init() {
        refreshPermissionFlags()
        bindSettings()
        observeSystemEvents()
        registerGlobalHotKey()
    }

    // MARK: - Lifecycle

    func startIfEnabled() {
        refreshPermissionFlags()
        registerGlobalHotKey()
        if HUDSettings.shared.voiceWakeEnabled {
            Task { await requestPermissionsAndStart() }
        } else {
            statusMessage = standbyStatusLabel()
        }
    }

    func stop() {
        endpointTimer?.invalidate()
        endpointTimer = nil
        routeRestartWorkItem?.cancel()
        routeRestartWorkItem = nil
        tearDownRecognitionTask()
        stopAudioEngine()
        isEngineListening = false
        phase = .idle
        audioLevel = 0
        silenceProgress = 0
        statusMessage = standbyStatusLabel()
    }

    private func standbyStatusLabel() -> String {
        let preset = HUDSettings.shared.voiceHotkeyPreset
        let hkLabel: String
        switch preset {
        case "opt_space": hkLabel = "⌥ Space"
        case "opt_v":     hkLabel = "⌥ V"
        case "ctrl_space": hkLabel = "⌃ Space"
        default:          hkLabel = "Siri Shortcut"
        }
        return "On-Demand Ready (\(hkLabel) or Siri Shortcut · 0% idle mic)"
    }

    /// Summon the Siri-style voice overlay on demand (opens microphone ONLY during speech, closes immediately after).
    func summonManually(fromExternalTrigger: Bool = false) {
        if phase == .listening {
            let trimmed = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !fromExternalTrigger {
                sendNow()
            } else if !fromExternalTrigger {
                cancelSession(playSound: true)
            }
            return
        }

        Task {
            let ok = await ensurePermissions()
            guard ok else { return }
            if fromExternalTrigger {
                // Allow Apple Siri ~0.45s to dismiss its own bubble and release CoreAudio ducking cleanly
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            if !isEngineListening {
                startAudioPipeline()
            }
            guard isEngineListening else { return }
            beginWakeSession(initialRemainder: "", taskId: nil, consumedWords: 0)
        }
    }

    /// Processes already-transcribed text (e.g. from POST /api/voice/new-chat) using smart project routing and opens a new Antigravity chat.
    func dispatchExternalVoiceText(_ rawText: String) async -> (ok: Bool, projectName: String, prompt: String, error: String?) {
        refreshCachedProjects()
        let activeProj = await AntigravityMonitor.shared.detectActiveDesktopProject()
        let defaultProj = (id: activeProj.projectId, name: activeProj.projectName)
        let withoutWake = Self.matchWakeWord(in: rawText, configuredWakeWord: HUDSettings.shared.voiceWakeWord)?.remainder ?? rawText
        let parsed = Self.parseVoiceDirective(rawText: withoutWake, defaultProject: defaultProj, availableProjects: cachedProjects)

        switch parsed {
        case .cancel:
            return (false, defaultProj.name, "", "Cancelled")
        case .openEmptyChat(let proj):
            let res = await AntigravityMonitor.shared.openEmptyNewConversation(projectId: proj.id)
            if res.ok {
                VoiceChimePlayer.play(.send)
                lastDispatchedSummary = "[\(proj.name)] Opened new chat"
            }
            return (res.ok, proj.name, "", res.error)
        case .sendPrompt(let proj, let prompt):
            let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return (false, proj.name, "", "Empty voice prompt")
            }
            let bringFront = HUDSettings.shared.voiceBringAntigravityToFront
            let ready = await AntigravityMonitor.shared.ensureAntigravityReadyForVoice(bringToFront: bringFront)
            guard ready else {
                return (false, proj.name, trimmed, "Antigravity is not running")
            }
            let res = await AntigravityMonitor.shared.createChatInProject(projectId: proj.id, text: trimmed)
            if res.ok {
                if bringFront {
                    AntigravityMonitor.shared.bringAntigravityAppToFront()
                }
                VoiceChimePlayer.play(.send)
                let preview = trimmed.count > 64 ? String(trimmed.prefix(64)) + "…" : trimmed
                lastDispatchedSummary = "[\(proj.name)] \(preview)"
            }
            return (res.ok, proj.name, trimmed, res.error)
        }
    }

    func sendNow() {
        guard phase == .listening else { return }
        Task { await finalizeAndDispatchCommand() }
    }

    func cancelSession(playSound: Bool = true, showCancelledBadge: Bool = false) {
        guard phase.isOverlayVisible else { return }
        tearDownRecognitionTask()
        releaseMicIfOnDemand()
        if playSound {
            VoiceChimePlayer.play(.cancel)
        }
        if showCancelledBadge {
            silenceProgress = 0
            audioLevel = 0
            phase = .cancelled
            scheduleOverlayDismiss(after: 0.85)
        } else {
            cooldownUntil = Date().addingTimeInterval(0.7)
            resetActiveSessionToStandby()
        }
    }

    func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSpeechPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }

    func openVocalShortcutsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?VocalShortcuts") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Generates, signs, and opens a native macOS Shortcut ("Orbit") that triggers `antigravity-hud://orbit`.
    /// Works with "Siri, Orbit" (0% CPU, zero orange mic icon in background) or Accessibility Vocal Shortcuts.
    func installVoiceShortcut() async -> (ok: Bool, message: String) {
        let wakeWord = HUDSettings.shared.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeStem = (wakeWord.isEmpty ? "Orbit" : wakeWord)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")

        return await Task.detached(priority: .userInitiated) { () -> (ok: Bool, message: String) in
            let fm = FileManager.default
            let appSupport = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/AntigravityHUD", isDirectory: true)
            try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)

            let unsignedURL = appSupport.appendingPathComponent("\(safeStem)_unsigned.shortcut")
            let signedURL = appSupport.appendingPathComponent("\(safeStem).shortcut")
            try? fm.removeItem(at: unsignedURL)
            try? fm.removeItem(at: signedURL)

            let workflow: [String: Any] = [
                "WFWorkflowClientVersion": "2605.0.5",
                "WFWorkflowMinimumClientVersion": 900,
                "WFWorkflowMinimumClientVersionString": "900",
                "WFWorkflowIcon": [
                    "WFWorkflowIconStartColor": 946986751,
                    "WFWorkflowIconGlyphNumber": 61440
                ],
                "WFWorkflowImportQuestions": [],
                "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
                "WFWorkflowOutputContentItemClasses": [],
                "WFWorkflowTypes": [],
                "WFWorkflowActions": [
                    [
                        "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                        "WFWorkflowActionParameters": [
                            "UUID": "22222222-2222-4222-8222-222222222201",
                            "WFURL": "http://127.0.0.1:17389/api/voice/summon",
                            "WFHTTPMethod": "GET"
                        ]
                    ]
                ]
            ]

            guard let plistData = try? PropertyListSerialization.data(fromPropertyList: workflow, format: .binary, options: 0),
                  (try? plistData.write(to: unsignedURL)) != nil else {
                return (false, "Failed to write Shortcut template")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            proc.arguments = ["sign", "--mode", "anyone", "--input", unsignedURL.path, "--output", signedURL.path]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()

            do {
                try proc.run()
                proc.waitUntilExit()
                try? fm.removeItem(at: unsignedURL)
                guard proc.terminationStatus == 0, fm.fileExists(atPath: signedURL.path) else {
                    return (false, "macOS shortcuts sign returned status \(proc.terminationStatus)")
                }
                _ = await MainActor.run {
                    NSWorkspace.shared.open(signedURL)
                }
                return (true, "Opened \"\(safeStem).shortcut\" — click Add Shortcut, then say \"Siri, \(safeStem)\"")
            } catch {
                try? fm.removeItem(at: unsignedURL)
                return (false, "Failed to sign Shortcut: \(error.localizedDescription)")
            }
        }.value
    }

    // MARK: - Zero-CPU Carbon Global Hotkey

    private func registerGlobalHotKey() {
        if let existing = hotKeyRef {
            UnregisterEventHotKey(existing)
            hotKeyRef = nil
        }

        let preset = HUDSettings.shared.voiceHotkeyPreset
        let keyCode: UInt32
        let modifiers: UInt32
        switch preset {
        case "opt_space":
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(optionKey)
        case "opt_v":
            keyCode = UInt32(kVK_ANSI_V)
            modifiers = UInt32(optionKey)
        case "ctrl_space":
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(controlKey)
        default:
            return
        }

        if hotKeyHandlerRef == nil {
            var eventType = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if status == noErr && hkID.signature == 0x56415359 { // 'VASY'
                    Task { @MainActor in
                        VoiceWakeManager.shared.summonManually(fromExternalTrigger: false)
                    }
                }
                return noErr
            }
            InstallEventHandler(
                GetApplicationEventTarget(),
                callback,
                1,
                &eventType,
                nil,
                &hotKeyHandlerRef
            )
        }

        let hotKeyID = EventHotKeyID(signature: 0x56415359, id: 1)
        var newRef: EventHotKeyRef? = nil
        if RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &newRef) == noErr {
            hotKeyRef = newRef
        }
    }

    // MARK: - Permissions

    func refreshPermissionFlags() {
        micPermissionGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechPermissionGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    private func ensurePermissions() async -> Bool {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micOK: Bool
        switch micStatus {
        case .authorized:
            micOK = true
        case .notDetermined:
            micOK = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            micOK = false
        }
        micPermissionGranted = micOK

        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let speechOK: Bool
        switch speechStatus {
        case .authorized:
            speechOK = true
        case .notDetermined:
            speechOK = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status == .authorized)
                }
            }
        default:
            speechOK = false
        }
        speechPermissionGranted = speechOK

        if !micOK {
            statusMessage = "Allow Microphone access in System Settings"
            return false
        }
        if !speechOK {
            statusMessage = "Allow Speech Recognition in System Settings"
            return false
        }
        return true
    }

    func requestPermissionsAndStart() async {
        let ok = await ensurePermissions()
        guard ok else {
            stopAudioEngine()
            isEngineListening = false
            return
        }
        startAudioPipeline()
    }

    // MARK: - Settings & System Observers

    private func bindSettings() {
        let settings = HUDSettings.shared

        settings.$voiceWakeEnabled
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    Task { await self.requestPermissionsAndStart() }
                } else {
                    self.stop()
                }
            }
            .store(in: &cancellables)

        settings.$voiceHotkeyPreset
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.registerGlobalHotKey()
                if !HUDSettings.shared.voiceWakeEnabled && !self.isEngineListening {
                    self.statusMessage = self.standbyStatusLabel()
                }
            }
            .store(in: &cancellables)

        Publishers.Merge(
            settings.$voiceLocale.dropFirst().map { _ in () },
            settings.$voicePreferBuiltInMic.dropFirst().map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self, HUDSettings.shared.voiceWakeEnabled else { return }
            self.schedulePipelineRestart(delay: 0.25)
        }
        .store(in: &cancellables)
    }

    private func observeSystemEvents() {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, HUDSettings.shared.voiceWakeEnabled else { return }
                self.schedulePipelineRestart(delay: 0.65)
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.phase == .listening {
                    self.cancelSession(playSound: false)
                }
                self.tearDownRecognitionTask()
                self.stopAudioEngine()
                self.isEngineListening = false
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, HUDSettings.shared.voiceWakeEnabled else { return }
                self.schedulePipelineRestart(delay: 1.2)
            }
        }
    }

    private func schedulePipelineRestart(delay: TimeInterval) {
        routeRestartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, HUDSettings.shared.voiceWakeEnabled else { return }
                await self.requestPermissionsAndStart()
            }
        }
        routeRestartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - CoreAudio Hardware Input Selection

    private struct AudioInputCandidate {
        let id: AudioDeviceID
        let name: String
        let isBuiltIn: Bool
        let isContinuityOrPhone: Bool
    }

    nonisolated private static func isMacClamshellClosed() -> Bool {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        if let prop = IORegistryEntryCreateCFProperty(entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
            return prop
        }
        return false
    }

    nonisolated private static func listAudioInputDevices() -> [AudioInputCandidate] {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }

        var result: [AudioInputCandidate] = []
        for dev in ids {
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, nil, &streamSize) == noErr, streamSize > 0 else {
                continue
            }

            var aliveAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isAlive: UInt32 = 1
            var aliveSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(dev, &aliveAddr, 0, nil, &aliveSize, &isAlive)
            guard isAlive != 0 else { continue }

            var transAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(dev, &transAddr, 0, nil, &tSize, &transport)

            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var unmanagedName: Unmanaged<CFString>? = nil
            var nSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let status = withUnsafeMutablePointer(to: &unmanagedName) { ptr in
                AudioObjectGetPropertyData(dev, &nameAddr, 0, nil, &nSize, ptr)
            }
            let name = (status == noErr ? (unmanagedName?.takeRetainedValue() as String?) : nil) ?? "Microphone \(dev)"
            let lower = name.lowercased()
            // Avoid Continuity Camera ('ccwd' = 0x63637764) / iPhone mics so we never trigger Continuity chimes
            let isContinuity = transport == 0x63637764 || lower.contains("iphone") || lower.contains("continuity")

            result.append(AudioInputCandidate(
                id: dev,
                name: name,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
                isContinuityOrPhone: isContinuity
            ))
        }
        return result
    }

    // MARK: - Audio Engine & VAD Pipeline

    private func startAudioPipeline() {
        tearDownRecognitionTask()
        stopAudioEngine()

        let localeId = HUDSettings.shared.voiceLocale
        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            statusMessage = "Speech recognizer unavailable"
            isEngineListening = false
            return
        }

        refreshCachedProjects()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // Bind optimal input device (built-in Mac mic when lid is open & preferred, avoiding Continuity iPhone mic)
        let devices = Self.listAudioInputDevices()
        let lidClosed = Self.isMacClamshellClosed()
        let preferBuiltIn = HUDSettings.shared.voicePreferBuiltInMic

        var chosenDevice: AudioInputCandidate? = nil
        if preferBuiltIn && !lidClosed, let builtIn = devices.first(where: { $0.isBuiltIn }) {
            chosenDevice = builtIn
        } else if let nonPhoneExternal = devices.first(where: { !$0.isBuiltIn && !$0.isContinuityOrPhone }) {
            chosenDevice = nonPhoneExternal
        } else if !lidClosed, let builtIn = devices.first(where: { $0.isBuiltIn }) {
            chosenDevice = builtIn
        }

        if let chosen = chosenDevice, let audioUnit = inputNode.audioUnit {
            var devId = chosen.id
            let setErr = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devId,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if setErr == noErr {
                activeMicrophoneName = chosen.name
            } else {
                activeMicrophoneName = devices.first(where: { !$0.isContinuityOrPhone })?.name ?? "System Microphone"
            }
        } else {
            activeMicrophoneName = devices.first(where: { !$0.isContinuityOrPhone })?.name ?? "System Microphone"
        }

        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            statusMessage = "No active audio input channel"
            isEngineListening = false
            return
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let rms = Self.computeRMS(buffer: buffer)
            guard let copied = Self.copyPCMBuffer(buffer) else { return }
            self.audioQueue.async { [weak self] in
                Task { @MainActor in
                    self?.handleAudioFrame(buffer: copied, rms: rms)
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            self.isEngineListening = true
            if HUDSettings.shared.voiceWakeEnabled {
                self.statusMessage = "Always-On \"\(HUDSettings.shared.voiceWakeWord)\" · \(activeMicrophoneName)"
            } else {
                self.statusMessage = "Listening · \(activeMicrophoneName)"
            }
            startEndpointMonitorTimer()
        } catch {
            inputNode.removeTap(onBus: 0)
            self.audioEngine = nil
            self.isEngineListening = false
            self.statusMessage = "Mic error: \(error.localizedDescription)"
        }
    }

    private func stopAudioEngine() {
        endpointTimer?.invalidate()
        endpointTimer = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        isEngineListening = false
        preRollBuffers.removeAll()
        isStandbySpeechActive = false
        consecutiveVoiceFrames = 0
        if !HUDSettings.shared.voiceWakeEnabled {
            statusMessage = standbyStatusLabel()
        }
    }

    private func releaseMicIfOnDemand() {
        if !HUDSettings.shared.voiceWakeEnabled {
            stopAudioEngine()
        }
    }

    nonisolated private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData else { return 0 }
        let samples = channelData[0]
        var sumSquares: Float = 0
        let strideStep = frameLength > 1024 ? 4 : 1
        var count = 0
        var idx = 0
        while idx < frameLength {
            let s = samples[idx]
            sumSquares += s * s
            count += 1
            idx += strideStep
        }
        guard count > 0 else { return 0 }
        return sqrt(sumSquares / Float(count))
    }

    nonisolated private static func copyPCMBuffer(_ src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let dst = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: src.frameLength) else {
            return nil
        }
        dst.frameLength = src.frameLength
        let channels = Int(src.format.channelCount)
        let frames = Int(src.frameLength)
        if let srcFloat = src.floatChannelData, let dstFloat = dst.floatChannelData {
            for ch in 0..<channels {
                memcpy(dstFloat[ch], srcFloat[ch], frames * MemoryLayout<Float>.size)
            }
            return dst
        }
        if let srcInt16 = src.int16ChannelData, let dstInt16 = dst.int16ChannelData {
            for ch in 0..<channels {
                memcpy(dstInt16[ch], srcInt16[ch], frames * MemoryLayout<Int16>.size)
            }
            return dst
        }
        return nil
    }

    private func appendPreRoll(_ buffer: AVAudioPCMBuffer) {
        preRollBuffers.append(buffer)
        var totalFrames: AVAudioFrameCount = preRollBuffers.reduce(0) { $0 + $1.frameLength }
        while totalFrames > maxPreRollFrames, preRollBuffers.count > 1 {
            let removed = preRollBuffers.removeFirst()
            totalFrames -= removed.frameLength
        }
    }

    private func handleAudioFrame(buffer: AVAudioPCMBuffer, rms: Float) {
        let now = Date()
        appendPreRoll(buffer)

        // Ignore speaker bleed during the brief 180ms wake chime
        let inChimeGate = now < chimeGateUntil
        let effectiveRMS = inChimeGate ? (rms * 0.25) : rms

        // Update UI waveform level ONLY while Siri overlay is visible (zero idle SwiftUI churn)
        if phase.isOverlayVisible {
            let normalized = min(1.0, max(0.0, CGFloat((effectiveRMS - 0.004) / 0.065)))
            audioLevel = audioLevel * 0.62 + normalized * 0.38
        }

        // Do not process wake words while dispatching to Antigravity or in brief post-cancel cooldown
        if case .sending = phase { return }
        if now < cooldownUntil { return }

        let speechThreshold = max(0.0068, noiseFloorRMS * 2.75)
        let strongBurstThreshold = max(0.015, noiseFloorRMS * 4.4)
        let isSpeechFrame = effectiveRMS >= speechThreshold

        if isSpeechFrame {
            consecutiveVoiceFrames += 1
            if consecutiveVoiceFrames >= 2 || effectiveRMS >= strongBurstThreshold {
                lastVoiceFrameAt = now
            }
        } else {
            consecutiveVoiceFrames = 0
            // Slowly adapt ambient noise floor during quiet non-listening frames
            if phase == .idle && !isStandbySpeechActive {
                noiseFloorRMS = min(0.018, max(0.0015, noiseFloorRMS * 0.985 + effectiveRMS * 0.015))
            }
        }

        // Append live audio into any open SFSpeechAudioBufferRecognitionRequest
        if let req = recognitionRequest {
            req.append(buffer)
        }

        // In idle standby: spin up a speech recognition task ONLY when human voice energy begins
        if phase == .idle {
            if (consecutiveVoiceFrames >= 2 || effectiveRMS >= strongBurstThreshold) && recognitionRequest == nil {
                startRecognitionStream(includePreRoll: true)
                isStandbySpeechActive = true
                standbyTaskStartedAt = now
            }
        } else if phase == .listening {
            // Ensure recognition stream stays open across pauses while waiting for user's prompt
            if recognitionRequest == nil {
                startRecognitionStream(includePreRoll: true)
            }
        }
    }

    // MARK: - Speech Recognition Stream Management

    private func refreshCachedProjects() {
        let groups = AntigravityMonitor.shared.fetchProjectsWithChats(maxPerProject: 1, totalLimit: 60)
        cachedProjects = groups
            .filter { !$0.projectId.isEmpty && $0.projectId != "outside-of-project" && !$0.isAutomation }
            .map { (id: $0.projectId, name: $0.name) }
    }

    private func buildContextualStrings() -> [String] {
        let wake = HUDSettings.shared.voiceWakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        var phrases: [String] = [
            "Orbit", "Hey Orbit", "Antigravity", "new chat", "in project", "open project",
            "SwiftUI", "TypeScript", "Python", "SQLite", "GitHub", "API", "MCP"
        ]
        if !wake.isEmpty && !phrases.contains(wake) {
            phrases.insert(wake, at: 0)
        }
        for proj in cachedProjects.prefix(25) {
            phrases.append(proj.name)
            let spaced = proj.name
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            if spaced != proj.name {
                phrases.append(spaced)
            }
        }
        return phrases
    }

    private func startRecognitionStream(includePreRoll: Bool) {
        tearDownRecognitionTask()

        guard let recognizer = speechRecognizer, recognizer.isAvailable else { return }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = true
        req.contextualStrings = buildContextualStrings()

        if includePreRoll {
            // Feed ~0.75s of pre-roll buffers so the initial consonant of the wake word is captured cleanly
            let suffixBuffers = preRollBuffers.suffix(18)
            for buf in suffixBuffers {
                req.append(buf)
            }
        }

        let taskId = UUID()
        activeTaskId = taskId
        recognitionRequest = req
        standbyTaskStartedAt = Date()

        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.activeTaskId == taskId else { return }
                self.handleRecognitionCallback(taskId: taskId, result: result, error: error)
            }
        }
    }

    private func tearDownRecognitionTask() {
        activeTaskId = UUID()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func handleRecognitionCallback(taskId: UUID, result: SFSpeechRecognitionResult?, error: Error?) {
        let now = Date()

        if let result {
            let fullText = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)

            if phase == .idle {
                // Check if the spoken utterance contains the configured wake word
                if let match = Self.matchWakeWord(in: fullText, configuredWakeWord: HUDSettings.shared.voiceWakeWord) {
                    beginWakeSession(
                        initialRemainder: match.remainder,
                        taskId: taskId,
                        consumedWords: match.consumedWordCount
                    )
                    if result.isFinal {
                        handleRecognitionSegmentEnded(taskId: taskId)
                    }
                    return
                }
            } else if phase == .listening {
                let extracted: String
                if wakeMatchedTaskId == taskId {
                    if let match = Self.matchWakeWord(in: fullText, configuredWakeWord: HUDSettings.shared.voiceWakeWord) {
                        extracted = match.remainder
                    } else {
                        extracted = Self.dropLeadingWords(fullText, count: wakeConsumedWordCount)
                    }
                } else {
                    extracted = fullText
                }

                let cleanedSegment = Self.cleanLeadingSeparators(extracted)
                if cleanedSegment != currentSegmentText {
                    currentSegmentText = cleanedSegment
                    lastTranscriptUpdateAt = now
                    updateCombinedLiveTranscript()
                }
            }

            if result.isFinal {
                handleRecognitionSegmentEnded(taskId: taskId)
                return
            }
        }

        if error != nil {
            handleRecognitionSegmentEnded(taskId: taskId)
        }
    }

    private func handleRecognitionSegmentEnded(taskId: UUID) {
        guard activeTaskId == taskId else { return }
        tearDownRecognitionTask()
        isStandbySpeechActive = false

        if phase == .listening {
            // Preserve spoken text from this finalized segment and seamlessly open the next segment while still listening
            if !currentSegmentText.isEmpty {
                if committedPromptPrefix.isEmpty {
                    committedPromptPrefix = currentSegmentText
                } else {
                    committedPromptPrefix += " " + currentSegmentText
                }
                currentSegmentText = ""
            }
            wakeMatchedTaskId = nil
            wakeConsumedWordCount = 0
            startRecognitionStream(includePreRoll: false)
        }
    }

    // MARK: - Wake Session, Endpointing & Dispatch

    private func beginWakeSession(initialRemainder: String, taskId: UUID?, consumedWords: Int) {
        guard phase == .idle else { return }

        let now = Date()
        wakeTriggeredAt = now
        lastVoiceFrameAt = now
        lastTranscriptUpdateAt = now
        chimeGateUntil = now.addingTimeInterval(0.24)

        wakeMatchedTaskId = taskId
        wakeConsumedWordCount = consumedWords
        committedPromptPrefix = ""
        currentSegmentText = Self.cleanLeadingSeparators(initialRemainder)
        silenceProgress = 0
        audioLevel = 0.25

        refreshCachedProjects()
        phase = .listening
        VoiceChimePlayer.play(.wake)

        if taskId == nil {
            // Manual summon: open a fresh recognition stream right away
            startRecognitionStream(includePreRoll: false)
        }

        updateCombinedLiveTranscript()

        // Detect the currently open project in Antigravity Desktop asynchronously (~5ms local HTTP check)
        Task { @MainActor [weak self] in
            let activeProj = await AntigravityMonitor.shared.detectActiveDesktopProject()
            guard let self, self.phase == .listening else { return }
            self.defaultDesktopProject = (id: activeProj.projectId, name: activeProj.projectName)
            self.updateCombinedLiveTranscript()
        }
    }

    private func updateCombinedLiveTranscript() {
        let rawCombined = [committedPromptPrefix, currentSegmentText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        // Standalone short "stop" / "cancel" cancels right away without waiting
        if Self.isStandaloneCancelPhrase(rawCombined) {
            cancelSession(playSound: true, showCancelledBadge: true)
            return
        }

        let parsed = Self.parseVoiceDirective(
            rawText: rawCombined,
            defaultProject: defaultDesktopProject,
            availableProjects: cachedProjects,
            checkTrailingStop: false
        )

        switch parsed {
        case .cancel:
            cancelSession(playSound: true, showCancelledBadge: true)
            return
        case .openEmptyChat(let proj):
            targetProjectId = proj.id
            targetProjectName = proj.name
            liveTranscript = rawCombined
        case .sendPrompt(let proj, let cleanPrompt):
            targetProjectId = proj.id
            targetProjectName = proj.name
            liveTranscript = cleanPrompt.isEmpty ? rawCombined : cleanPrompt
        }
    }

    private func startEndpointMonitorTimer() {
        endpointTimer?.invalidate()
        endpointTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickEndpointMonitor()
            }
        }
    }

    private func tickEndpointMonitor() {
        let now = Date()

        // 1. Standby cleanup: close unused recognition tasks after quiet pauses or recycle before 50s Apple limit
        if phase == .idle {
            if recognitionRequest != nil {
                let quietDuration = now.timeIntervalSince(lastVoiceFrameAt)
                let taskAge = now.timeIntervalSince(standbyTaskStartedAt)
                if quietDuration >= 1.15 {
                    tearDownRecognitionTask()
                    isStandbySpeechActive = false
                } else if taskAge >= 15.0 {
                    // Recycle standby task cleanly so we never hit SFSpeechRecognizer's 60s ceiling
                    startRecognitionStream(includePreRoll: true)
                }
            }
            return
        }

        // 2. Active Siri Listening session endpointing
        guard phase == .listening else { return }

        let rawCombined = [committedPromptPrefix, currentSegmentText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let silenceThreshold = max(1.0, min(4.0, HUDSettings.shared.voiceSilenceSeconds))
        let sinceLastVoice = now.timeIntervalSince(lastVoiceFrameAt)
        let sinceLastTranscript = now.timeIntervalSince(lastTranscriptUpdateAt)
        let sinceWake = now.timeIntervalSince(wakeTriggeredAt)

        if rawCombined.isEmpty {
            // User spoke the wake word and hasn't spoken the prompt yet: wait up to 8.5s like Siri
            silenceProgress = 0
            if sinceWake >= 8.5 && sinceLastVoice >= 2.5 {
                cancelSession(playSound: true)
            }
            return
        }

        // If user ended their sentence with "stop" / "cancel" / "don't send" and paused briefly (~0.5s), abort without sending!
        if Self.hasStopOrCancelAtEnd(rawCombined) {
            silenceProgress = 0
            if sinceLastVoice >= 0.50 && sinceLastTranscript >= 0.35 {
                cancelSession(playSound: true, showCancelledBadge: true)
            }
            return
        }

        // User has spoken command words: track silence progress smoothly and auto-send on pause
        let visualStart = 0.35
        if sinceLastVoice > visualStart {
            let ratio = (sinceLastVoice - visualStart) / max(0.4, silenceThreshold - visualStart)
            silenceProgress = min(1.0, max(0.0, ratio))
        } else {
            silenceProgress = 0
        }

        if sinceLastVoice >= silenceThreshold && sinceLastTranscript >= 0.55 {
            Task { await finalizeAndDispatchCommand() }
        }
    }

    private func finalizeAndDispatchCommand() async {
        guard phase == .listening else { return }

        let rawCombined = [committedPromptPrefix, currentSegmentText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        tearDownRecognitionTask()
        // Immediately close microphone hardware stream if not in Always-On mode so the macOS orange mic icon disappears right away
        releaseMicIfOnDemand()
        silenceProgress = 1.0

        let parsed = Self.parseVoiceDirective(
            rawText: rawCombined,
            defaultProject: defaultDesktopProject,
            availableProjects: cachedProjects,
            checkTrailingStop: true
        )

        switch parsed {
        case .cancel:
            cancelSession(playSound: true, showCancelledBadge: true)
            return

        case .openEmptyChat(let proj):
            phase = .sending
            targetProjectId = proj.id
            targetProjectName = proj.name
            liveTranscript = "Opening new chat in \(proj.name)…"

            let res = await AntigravityMonitor.shared.openEmptyNewConversation(projectId: proj.id)
            if res.ok {
                VoiceChimePlayer.play(.send)
                lastDispatchedSummary = "[\(proj.name)] Opened new chat"
                phase = .sent("Opened new chat in \(proj.name)")
                scheduleOverlayDismiss(after: 1.15)
            } else {
                phase = .error(res.error ?? "Failed to open Antigravity")
                scheduleOverlayDismiss(after: 2.4)
            }

        case .sendPrompt(let proj, let promptText):
            let finalPrompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !finalPrompt.isEmpty else {
                cancelSession(playSound: true)
                return
            }

            phase = .sending
            targetProjectId = proj.id
            targetProjectName = proj.name
            liveTranscript = finalPrompt

            let bringFront = HUDSettings.shared.voiceBringAntigravityToFront
            let ready = await AntigravityMonitor.shared.ensureAntigravityReadyForVoice(bringToFront: bringFront)
            guard ready else {
                phase = .error("Antigravity is not running")
                scheduleOverlayDismiss(after: 2.5)
                return
            }

            let res = await AntigravityMonitor.shared.createChatInProject(
                projectId: proj.id,
                text: finalPrompt
            )
            if res.ok {
                if bringFront {
                    AntigravityMonitor.shared.bringAntigravityAppToFront()
                }
                VoiceChimePlayer.play(.send)
                let preview = finalPrompt.count > 64 ? String(finalPrompt.prefix(64)) + "…" : finalPrompt
                lastDispatchedSummary = "[\(proj.name)] \(preview)"
                phase = .sent("Sent to \(proj.name)")
                scheduleOverlayDismiss(after: 1.2)
            } else {
                phase = .error(res.error ?? "Failed to create chat")
                scheduleOverlayDismiss(after: 2.6)
            }
        }
    }

    private func scheduleOverlayDismiss(after seconds: TimeInterval) {
        cooldownUntil = Date().addingTimeInterval(seconds + 0.35)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            if case .listening = self.phase { return }
            if case .sending = self.phase { return }
            self.resetActiveSessionToStandby()
        }
    }

    private func resetActiveSessionToStandby() {
        tearDownRecognitionTask()
        releaseMicIfOnDemand()
        wakeMatchedTaskId = nil
        wakeConsumedWordCount = 0
        committedPromptPrefix = ""
        currentSegmentText = ""
        liveTranscript = ""
        silenceProgress = 0
        audioLevel = 0
        phase = .idle
    }

    // MARK: - Wake Word & Voice Intent NLP (Phonetic Project Matching)

    struct WakeMatchResult {
        let remainder: String
        let consumedWordCount: Int
    }

    nonisolated private static let politeLeadIns: Set<String> = [
        "hey", "hi", "hello", "ok", "okay", "yo", "please"
    ]

    nonisolated private static let defaultOrbitForms: Set<String> = [
        "orbit", "orbits", "orb", "orby"
    ]

    nonisolated static func matchWakeWord(in transcript: String, configuredWakeWord: String) -> WakeMatchResult? {
        let words = splitWordsWithRanges(transcript)
        guard !words.isEmpty else { return nil }

        let normWake = normalizeWord(configuredWakeWord)
        let isDefaultOrbit = normWake.isEmpty || normWake == "orbit" || defaultOrbitForms.contains(normWake)
        let wakeTokens = configuredWakeWord
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
            .map { normalizeWord(String($0)) }
            .filter { !$0.isEmpty }

        let maxScan = min(words.count, 16)
        for idx in 0..<maxScan {
            let w = words[idx].normalized
            let isExactPrimary = isDefaultOrbit && defaultOrbitForms.contains(w)
            let validAnchor = (idx <= 3) || isExactPrimary || (idx > 0 && politeLeadIns.contains(words[idx - 1].normalized))
            guard validAnchor else { continue }

            if isDefaultOrbit && defaultOrbitForms.contains(w) {
                let rem = sliceAfter(transcript: transcript, upperBound: words[idx].range.upperBound)
                return WakeMatchResult(remainder: rem, consumedWordCount: idx + 1)
            }

            // Custom wake phrase matching (1 or multi-word + phonetic match)
            if !wakeTokens.isEmpty && idx + wakeTokens.count <= words.count {
                var allMatch = true
                for k in 0..<wakeTokens.count {
                    let candidate = words[idx + k].normalized
                    let target = wakeTokens[k]
                    if candidate != target && phoneticKey(candidate) != phoneticKey(target) {
                        allMatch = false
                        break
                    }
                }
                if allMatch {
                    let endBound = words[idx + wakeTokens.count - 1].range.upperBound
                    let rem = sliceAfter(transcript: transcript, upperBound: endBound)
                    return WakeMatchResult(remainder: rem, consumedWordCount: idx + wakeTokens.count)
                }
            }
        }
        return nil
    }

    private struct WordToken {
        let normalized: String
        let range: Range<String.Index>
    }

    nonisolated private static func splitWordsWithRanges(_ text: String) -> [WordToken] {
        var result: [WordToken] = []
        var tokenStart: String.Index? = nil
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                if tokenStart == nil { tokenStart = idx }
            } else if let start = tokenStart {
                let raw = String(text[start..<idx])
                let norm = normalizeWord(raw)
                if !norm.isEmpty {
                    result.append(WordToken(normalized: norm, range: start..<idx))
                }
                tokenStart = nil
            }
            idx = text.index(after: idx)
        }
        if let start = tokenStart {
            let raw = String(text[start..<text.endIndex])
            let norm = normalizeWord(raw)
            if !norm.isEmpty {
                result.append(WordToken(normalized: norm, range: start..<text.endIndex))
            }
        }
        return result
    }

    nonisolated private static func sliceAfter(transcript: String, upperBound: String.Index) -> String {
        guard upperBound < transcript.endIndex else { return "" }
        return cleanLeadingSeparators(String(transcript[upperBound...]))
    }

    nonisolated static func dropLeadingWords(_ text: String, count: Int) -> String {
        guard count > 0 else { return text }
        let words = splitWordsWithRanges(text)
        guard !words.isEmpty else { return "" }
        if count >= words.count { return "" }
        return sliceAfter(transcript: text, upperBound: words[count - 1].range.upperBound)
    }

    nonisolated static func cleanLeadingSeparators(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet(charactersIn: ",.:;!?- \t\n")
        while let first = s.unicodeScalars.first, trimChars.contains(first) {
            s.unicodeScalars.removeFirst()
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func normalizeWord(_ raw: String) -> String {
        raw.lowercased()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
    }

    // MARK: - Voice Directive & Project Routing Parser

    enum ParsedVoiceDirective {
        case cancel
        case openEmptyChat(project: (id: String, name: String))
        case sendPrompt(project: (id: String, name: String), text: String)
    }

    nonisolated private static let cancelPhrases: Set<String> = [
        "cancel", "stop", "abort", "never mind", "nevermind", "dont send", "don't send",
        "orbit stop", "stop orbit", "orbit cancel", "cancel request", "cancel message"
    ]

    nonisolated private static let trailingSingleStopWords: Set<String> = [
        "stop", "cancel", "abort"
    ]

    nonisolated private static let trailingMultiStopPhrases: Set<String> = [
        "orbit stop", "stop orbit", "orbit cancel", "cancel orbit",
        "dont send", "don't send", "never mind", "cancel request", "cancel message"
    ]

    nonisolated static func isStandaloneCancelPhrase(_ rawText: String) -> Bool {
        let words = splitWordsWithRanges(cleanLeadingSeparators(rawText)).map(\.normalized)
        guard !words.isEmpty, words.count <= 3 else { return false }
        let joined = words.joined(separator: " ")
        return cancelPhrases.contains(joined)
    }

    nonisolated static func hasStopOrCancelAtEnd(_ rawText: String) -> Bool {
        let words = splitWordsWithRanges(cleanLeadingSeparators(rawText)).map(\.normalized)
        guard !words.isEmpty else { return false }
        let joined = words.joined(separator: " ")
        if cancelPhrases.contains(joined) { return true }
        if let last1 = words.last, trailingSingleStopWords.contains(last1) { return true }
        if words.count >= 2 {
            let last2 = words.suffix(2).joined(separator: " ")
            if trailingMultiStopPhrases.contains(last2) { return true }
        }
        if words.count >= 3 {
            let last3 = words.suffix(3).joined(separator: " ")
            if trailingMultiStopPhrases.contains(last3) { return true }
        }
        return false
    }

    nonisolated static func parseVoiceDirective(
        rawText: String,
        defaultProject: (id: String, name: String),
        availableProjects: [(id: String, name: String)],
        checkTrailingStop: Bool = true
    ) -> ParsedVoiceDirective {
        let cleaned = cleanLeadingSeparators(rawText)
        guard !cleaned.isEmpty else {
            return .sendPrompt(project: defaultProject, text: "")
        }

        if isStandaloneCancelPhrase(cleaned) || (checkTrailingStop && hasStopOrCancelAtEnd(cleaned)) {
            return .cancel
        }

        var strippedOpenChat = false
        var working = cleanLeadingSeparators(rawText)
        var resolvedProject = defaultProject

        // 1. Strip optional leading meta-phrase ("open a new chat", "start a new chat in antigravity", etc.)
        working = stripLeadingOpenChatPhrase(working, didStripOpenChat: &strippedOpenChat)

        // 2. Check for explicit project routing ("in project <name>", "open project <name>", "without project")
        if let routed = extractLeadingProjectRoute(from: working, availableProjects: availableProjects) {
            resolvedProject = routed.project
            working = routed.remainder
            var secondOpen = false
            working = stripLeadingOpenChatPhrase(working, didStripOpenChat: &secondOpen)
            strippedOpenChat = strippedOpenChat || secondOpen
        }

        // 3. Strip optional leading verb ("and write", "send message", etc.) when preceded by open-chat / project routing
        working = stripLeadingDictationConnector(working, afterMetaPrefix: strippedOpenChat || resolvedProject.id != defaultProject.id)

        let finalBody = capitalizeFirstLetter(cleanLeadingSeparators(working))
        if finalBody.isEmpty && strippedOpenChat {
            return .openEmptyChat(project: resolvedProject)
        }
        return .sendPrompt(project: resolvedProject, text: finalBody)
    }

    nonisolated private static func stripLeadingOpenChatPhrase(_ text: String, didStripOpenChat: inout Bool) -> String {
        let patterns = [
            #"^(?:please\s+)?(?:open|start|create)\s+(?:a\s+)?new\s+chat(?:\s+in\s+antigravity)?(?:\s+and\b)?"#,
            #"^(?:please\s+)?new\s+chat(?:\s+in\s+antigravity)?(?:\s+and\b)?"#
        ]
        for pat in patterns {
            if let range = text.range(of: pat, options: [.regularExpression, .caseInsensitive]) {
                didStripOpenChat = true
                return cleanLeadingSeparators(String(text[range.upperBound...]))
            }
        }
        return text
    }

    nonisolated private static func stripLeadingDictationConnector(_ text: String, afterMetaPrefix: Bool) -> String {
        let strictPatterns = [
            #"^(?:and\s+)?(?:write|send|type|say)\s+(?:message\s+|there\s+)?"#
        ]
        guard afterMetaPrefix else {
            let explicitOnly = #"^(?:write|send)\s+(?:in|to)\s+(?:antigravity|new\s+chat)\s*"#
            if let r = text.range(of: explicitOnly, options: [.regularExpression, .caseInsensitive]) {
                return cleanLeadingSeparators(String(text[r.upperBound...]))
            }
            return text
        }
        for pat in strictPatterns {
            if let r = text.range(of: pat, options: [.regularExpression, .caseInsensitive]) {
                return cleanLeadingSeparators(String(text[r.upperBound...]))
            }
        }
        return text
    }

    nonisolated private static func extractLeadingProjectRoute(
        from text: String,
        availableProjects: [(id: String, name: String)]
    ) -> (project: (id: String, name: String), remainder: String)? {
        // 1. Explicit Global ("in global", "without project")
        let globalPattern = #"^(?:in\s+global|without\s+project)(?:\s+and\b)?"#
        if let r = text.range(of: globalPattern, options: [.regularExpression, .caseInsensitive]) {
            return (project: ("", "Global"), remainder: cleanLeadingSeparators(String(text[r.upperBound...])))
        }

        guard !availableProjects.isEmpty else { return nil }

        // 2. Explicit project trigger ("in project ...", "open project ...", "switch to project ...")
        let prefixPattern = #"^(?:in\s+project|open\s+project|select\s+project|switch\s+to\s+project|project)\s+"#
        guard let prefixRange = text.range(of: prefixPattern, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }

        let afterPrefix = cleanLeadingSeparators(String(text[prefixRange.upperBound...]))
        let tokens = splitWordsWithRanges(afterPrefix)
        guard !tokens.isEmpty else { return nil }

        // Try matching 3, 2, or 1 spoken words against known project names (longest high-confidence match wins)
        var bestMatch: (proj: (id: String, name: String), wordCount: Int, score: Double)? = nil

        for span in stride(from: min(3, tokens.count), through: 1, by: -1) {
            let candidatePhrase = tokens[0..<span].map(\.normalized).joined(separator: " ")
            let candidatePhonetic = phoneticKey(candidatePhrase)
            guard !candidatePhonetic.isEmpty else { continue }

            for proj in availableProjects {
                let score = projectSimilarity(spokenPhonetic: candidatePhonetic, projectName: proj.name)
                if score >= 0.74 {
                    let adjusted = score + Double(span) * 0.02
                    if bestMatch == nil || adjusted > bestMatch!.score {
                        bestMatch = (proj, span, adjusted)
                    }
                }
            }
        }

        guard let winner = bestMatch else { return nil }
        var rem = sliceAfter(transcript: afterPrefix, upperBound: tokens[winner.wordCount - 1].range.upperBound)
        if let conj = rem.range(of: #"^and\s+"#, options: [.regularExpression, .caseInsensitive]) {
            rem = cleanLeadingSeparators(String(rem[conj.upperBound...]))
        }
        return (project: winner.proj, remainder: rem)
    }

    nonisolated private static func projectSimilarity(spokenPhonetic: String, projectName: String) -> Double {
        let fullKey = phoneticKey(projectName)
        guard !fullKey.isEmpty else { return 0 }
        if spokenPhonetic == fullKey { return 1.0 }

        // Also compare individual hyphen/underscore segments (e.g. "gateway" -> "api-gateway")
        let parts = projectName
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " || $0 == "." })
            .map { phoneticKey(String($0)) }
            .filter { $0.count >= 4 }

        if spokenPhonetic.count >= 4 {
            if fullKey.hasPrefix(spokenPhonetic) || fullKey.hasSuffix(spokenPhonetic) {
                return 0.88
            }
            if parts.contains(spokenPhonetic) {
                return 0.90
            }
        }

        let dist = levenshtein(Array(spokenPhonetic), Array(fullKey))
        let maxLen = max(spokenPhonetic.count, fullKey.count)
        return maxLen > 0 ? (1.0 - Double(dist) / Double(maxLen)) : 0
    }

    /// Converts spoken words into a unified phonetic skeleton so homophones match project slugs reliably.
    nonisolated static func phoneticKey(_ input: String) -> String {
        let lower = input.lowercased()
        var raw = ""
        raw.reserveCapacity(lower.count)
        for ch in lower where ch.isASCII && (ch.isLetter || ch.isNumber) {
            raw.append(ch)
        }

        let normalized = raw
            .replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "qu", with: "kv")
            .replacingOccurrences(of: "x", with: "ks")
            .replacingOccurrences(of: "y", with: "i")
            .replacingOccurrences(of: "c", with: "k")

        // Collapse consecutive identical letters ("gateway" -> "gatewai")
        var collapsed = ""
        var prev: Character? = nil
        for ch in normalized {
            if ch != prev {
                collapsed.append(ch)
                prev = ch
            }
        }
        return collapsed
    }

    nonisolated private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for (i, ca) in a.enumerated() {
            curr[0] = i + 1
            for (j, cb) in b.enumerated() {
                let cost = (ca == cb) ? 0 : 1
                curr[j + 1] = min(curr[j] + 1, prev[j + 1] + 1, prev[j] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    nonisolated private static func capitalizeFirstLetter(_ s: String) -> String {
        guard let first = s.first else { return s }
        if first == "/" { return s } // Keep slash commands lowercase
        return String(first).uppercased() + s.dropFirst()
    }
}
