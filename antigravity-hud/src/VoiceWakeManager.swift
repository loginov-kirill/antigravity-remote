import Foundation
import AppKit
import ApplicationServices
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

// MARK: - CoreAudio Output Mute Guard While Recording

/// Mutes the active macOS output device while voice dictation is active and restores the exact
/// previous mute/volume state immediately when recording ends. Runs on a dedicated serial queue
/// so Frame-0 UI never stalls and mute/unmute operations always execute in strict FIFO order.
private final class SystemAudioMuteGuard {
    static let shared = SystemAudioMuteGuard()

    private enum SavedMode {
        case hardwareMute(elements: [AudioObjectPropertyElement])
        case virtualMainVolume(previous: Float32)
        case channelVolume(previous: [(AudioObjectPropertyElement, Float32)])
    }

    private struct SavedState {
        let deviceID: AudioDeviceID
        let mode: SavedMode
    }

    private let queue = DispatchQueue(label: "com.solotounicorn.antigravityhud.system-audio-mute", qos: .userInteractive)
    private var savedState: SavedState?

    private init() {}

    func muteForRecording() {
        queue.async { [self] in
            self.muteLocked()
        }
    }

    func restoreAfterRecording() {
        queue.async { [self] in
            self.restoreLocked()
        }
    }

    func restoreSynchronouslyIfNeeded() {
        queue.sync { [self] in
            self.restoreLocked()
        }
    }

    private func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private func isPropertySettable(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &addr, &settable)
        return status == noErr && settable.boolValue
    }

    private func getMute(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr else { return nil }
        return muted
    }

    @discardableResult
    private func setMute(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, muted: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var val = muted
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &val) == noErr
    }

    private func getVolume(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement) -> Float32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr else { return nil }
        return vol
    }

    @discardableResult
    private func setVolume(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement, value: Float32) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var val = value
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &val) == noErr
    }

    private func muteLocked() {
        guard savedState == nil else { return }
        guard let deviceID = defaultOutputDeviceID() else { return }

        // 1. Prefer native hardware output mute (master element 0, or stereo channels 1 & 2)
        let candidateMuteElements: [AudioObjectPropertyElement]
        if isPropertySettable(deviceID, selector: kAudioDevicePropertyMute, element: kAudioObjectPropertyElementMain) {
            candidateMuteElements = [kAudioObjectPropertyElementMain]
        } else {
            candidateMuteElements = [1, 2].filter {
                isPropertySettable(deviceID, selector: kAudioDevicePropertyMute, element: $0)
            }
        }

        if !candidateMuteElements.isEmpty {
            var mutedNow: [AudioObjectPropertyElement] = []
            for el in candidateMuteElements {
                if let current = getMute(deviceID, element: el), current == 0 {
                    if setMute(deviceID, element: el, muted: 1) {
                        mutedNow.append(el)
                    }
                }
            }
            if !mutedNow.isEmpty {
                savedState = SavedState(deviceID: deviceID, mode: .hardwareMute(elements: mutedNow))
            }
            // If all elements were already muted by the user, leave savedState = nil so we never unmute them.
            return
        }

        // 2. Fallback for Bluetooth / virtual / USB output devices without kAudioDevicePropertyMute
        if isPropertySettable(deviceID, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: kAudioObjectPropertyElementMain),
           let prevVol = getVolume(deviceID, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: kAudioObjectPropertyElementMain),
           prevVol > 0.001 {
            if setVolume(deviceID, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: kAudioObjectPropertyElementMain, value: 0.0) {
                savedState = SavedState(deviceID: deviceID, mode: .virtualMainVolume(previous: prevVol))
                return
            }
        }

        // 3. Per-channel scalar volume fallback
        let volElements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2].filter {
            isPropertySettable(deviceID, selector: kAudioDevicePropertyVolumeScalar, element: $0)
        }
        var savedChannels: [(AudioObjectPropertyElement, Float32)] = []
        for el in volElements {
            if let prevVol = getVolume(deviceID, selector: kAudioDevicePropertyVolumeScalar, element: el), prevVol > 0.001 {
                if setVolume(deviceID, selector: kAudioDevicePropertyVolumeScalar, element: el, value: 0.0) {
                    savedChannels.append((el, prevVol))
                }
            }
        }
        if !savedChannels.isEmpty {
            savedState = SavedState(deviceID: deviceID, mode: .channelVolume(previous: savedChannels))
        }
    }

    private func restoreLocked() {
        guard let state = savedState else { return }
        savedState = nil

        switch state.mode {
        case .hardwareMute(let elements):
            for el in elements {
                setMute(state.deviceID, element: el, muted: 0)
            }
        case .virtualMainVolume(let previous):
            setVolume(state.deviceID, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: kAudioObjectPropertyElementMain, value: previous)
        case .channelVolume(let previous):
            for (el, vol) in previous {
                setVolume(state.deviceID, selector: kAudioDevicePropertyVolumeScalar, element: el, value: vol)
            }
        }
    }
}

// MARK: - Voice Session State

enum VoiceAssistantPhase: Equatable {
    case idle
    case listening
    case sending
    case sent(String)
    case copiedFallback(text: String, reason: String)
    case cancelled
    case error(String)

    var isOverlayVisible: Bool {
        switch self {
        case .idle:
            return false
        case .listening, .sending, .sent, .copiedFallback, .cancelled, .error:
            return true
        }
    }

    var canStartNewSession: Bool {
        switch self {
        case .idle, .sent, .copiedFallback, .cancelled, .error:
            return true
        case .listening, .sending:
            return false
        }
    }
}

// MARK: - Dedicated `.userInteractive` Listen-Only CGEventTap Hotkey Thread
// Runs on its own high-priority CFRunLoop independent of AppKit's Main RunLoop (`@MainActor`) so:
// 1. `⌃⌘` / `⌃⌥` modifier chords are detected in ~0.15ms even under heavy UI/DB load;
// 2. `MacDirectMicRecorder.preStartFromHID()` fires `AudioOutputUnitStart` immediately at ~0.15ms;
// 3. `.listenOnly` (`kCGEventTapOptionListenOnly`) never blocks or slows down system keyboard typing.

private final class RealtimeVoiceChordMonitor: @unchecked Sendable {
    static let shared = RealtimeVoiceChordMonitor()

    private let lock = NSLock()
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    fileprivate var machPort: CFMachPort?
    private var isActiveFlag: Bool = false
    private var startGeneration: UInt64 = 0

    private var primaryChord: NSEvent.ModifierFlags? = nil
    private var quickChatEnabled: Bool = false
    private var canFastPreStartParakeet: Bool = false
    private var preferBuiltInMic: Bool = true
    private var primaryArmedInHID: Bool = false
    private var quickArmedInHID: Bool = false

    private init() {}

    var isTapActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActiveFlag
    }

    func updateRuntimeState(canPreStartParakeet: Bool, preferBuiltIn: Bool) {
        lock.lock()
        canFastPreStartParakeet = canPreStartParakeet
        preferBuiltInMic = preferBuiltIn
        if !canPreStartParakeet {
            // Keep armed state intact while user holds key across transition into .listening
        }
        lock.unlock()
    }

    func startOrUpdate(primaryChord: NSEvent.ModifierFlags?, enableQuickNewChatChord: Bool) -> Bool {
        guard primaryChord != nil || enableQuickNewChatChord else {
            stop()
            return false
        }

        lock.lock()
        self.primaryChord = primaryChord
        self.quickChatEnabled = enableQuickNewChatChord
        self.primaryArmedInHID = false
        self.quickArmedInHID = false
        let alreadyRunning = (tapThread != nil && isActiveFlag)
        let existingPort = self.machPort
        lock.unlock()

        if alreadyRunning {
            if let existingPort, !CGEvent.tapIsEnabled(tap: existingPort) {
                CGEvent.tapEnable(tap: existingPort, enable: true)
            }
            return true
        }

        stop()

        lock.lock()
        startGeneration &+= 1
        let myGen = startGeneration
        lock.unlock()

        let readySem = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                readySem.signal()
                return
            }
            let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            let callback: CGEventTapCallBack = { _, type, event, refCon in
                guard let refCon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<RealtimeVoiceChordMonitor>.fromOpaque(refCon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let port = monitor.machPort {
                        CGEvent.tapEnable(tap: port, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                monitor.handleHIDEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            }

            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ),
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                self.lock.lock()
                if self.startGeneration == myGen {
                    self.isActiveFlag = false
                }
                self.lock.unlock()
                readySem.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            self.lock.lock()
            guard self.startGeneration == myGen else {
                self.lock.unlock()
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                readySem.signal()
                return
            }
            self.machPort = tap
            self.tapRunLoop = rl
            self.isActiveFlag = true
            self.lock.unlock()

            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            readySem.signal()
            CFRunLoopRun()
        }
        thread.name = "com.solotounicorn.AntigravityHUD.VoiceHotkeyTap"
        thread.qualityOfService = .userInteractive
        lock.lock()
        tapThread = thread
        lock.unlock()
        thread.start()
        // Allow up to 500ms so WindowServer IPC under heavy system load never times out prematurely
        // and accidentally mounts duplicate AppKit NSEvent monitors alongside VoiceHotkeyTap.
        _ = readySem.wait(timeout: .now() + 0.500)
        if !isTapActive {
            stop()
            return false
        }
        return true
    }

    func ensureTapEnabled() {
        lock.lock()
        let port = machPort
        lock.unlock()
        if let port, !CGEvent.tapIsEnabled(tap: port) {
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }

    static func currentPhysicalModifiers() -> NSEvent.ModifierFlags {
        let cg = CGEventSource.flagsState(.combinedSessionState)
        return mapModifierFlags(cg).intersection([.control, .command, .option, .shift])
    }

    func stop() {
        lock.lock()
        startGeneration &+= 1
        let port = machPort
        let rl = tapRunLoop
        machPort = nil
        tapRunLoop = nil
        tapThread = nil
        isActiveFlag = false
        primaryArmedInHID = false
        quickArmedInHID = false
        lock.unlock()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    private static func mapModifierFlags(_ cgFlags: CGEventFlags) -> NSEvent.ModifierFlags {
        var out: NSEvent.ModifierFlags = []
        if cgFlags.contains(.maskControl) { out.insert(.control) }
        if cgFlags.contains(.maskCommand) { out.insert(.command) }
        if cgFlags.contains(.maskAlternate) { out.insert(.option) }
        if cgFlags.contains(.maskShift) { out.insert(.shift) }
        return out
    }

    private func handleHIDEvent(type: CGEventType, event: CGEvent) {
        let eventTime = Date()
        if type == .keyDown {
            var shouldCancelPreStart = false
            lock.lock()
            if primaryArmedInHID || quickArmedInHID {
                primaryArmedInHID = false
                quickArmedInHID = false
                shouldCancelPreStart = true
            }
            lock.unlock()

            if shouldCancelPreStart {
                MacDirectMicRecorder.shared.cancelIfPreStartedOnly()
            }
            let mainRL = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    VoiceWakeManager.shared.handleRegularKeyDuringChord()
                }
            }
            CFRunLoopWakeUp(mainRL)
            return
        }

        guard type == .flagsChanged else { return }
        let nsFlags = Self.mapModifierFlags(event.flags)
        let allMods: NSEvent.ModifierFlags = [.control, .command, .option, .shift]
        let mods = nsFlags.intersection(allMods)

        var shouldPreStart = false
        var shouldCancelPreStart = false
        var preferBuiltIn = true

        lock.lock()
        preferBuiltIn = self.preferBuiltInMic

        if let target = primaryChord {
            let extra = allMods.subtracting(target)
            if mods == target {
                if !primaryArmedInHID {
                    primaryArmedInHID = true
                    if canFastPreStartParakeet {
                        shouldPreStart = true
                    }
                }
            } else if primaryArmedInHID {
                if !mods.intersection(extra).isEmpty {
                    primaryArmedInHID = false
                    shouldCancelPreStart = true
                } else if !mods.isSuperset(of: target) {
                    primaryArmedInHID = false
                }
            }
        }

        if quickChatEnabled {
            let target: NSEvent.ModifierFlags = [.control, .option]
            let extra = allMods.subtracting(target)
            if mods == target {
                if !quickArmedInHID {
                    quickArmedInHID = true
                    if canFastPreStartParakeet {
                        shouldPreStart = true
                    }
                }
            } else if quickArmedInHID {
                if !mods.intersection(extra).isEmpty {
                    quickArmedInHID = false
                    shouldCancelPreStart = true
                } else if !mods.isSuperset(of: target) {
                    quickArmedInHID = false
                }
            }
        }
        lock.unlock()

        if shouldCancelPreStart {
            MacDirectMicRecorder.shared.cancelIfPreStartedOnly()
        } else if shouldPreStart {
            MacDirectMicRecorder.shared.preStartFromHID(preferBuiltInMic: preferBuiltIn)
        }

        let mainRL = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated {
                VoiceWakeManager.shared.handleAllModifierChordsFlagsChanged(nsFlags, eventAt: eventTime)
            }
        }
        CFRunLoopWakeUp(mainRL)
    }
}

// MARK: - Hands-Free Wake Word & Live Dictation Engine ("Orbit")

@MainActor
final class VoiceWakeManager: ObservableObject {
    static let shared = VoiceWakeManager()

    @Published private(set) var phase: VoiceAssistantPhase = .idle {
        didSet {
            if case .sending = phase, oldValue != .sending {
                sendingStartedAt = Date()
            } else if phase != .sending {
                sendingStartedAt = .distantPast
            }
            syncRealtimePreStartState()
        }
    }
    @Published private(set) var isEngineListening: Bool = false
    @Published private(set) var micPermissionGranted: Bool = false {
        didSet { syncRealtimePreStartState() }
    }
    @Published private(set) var speechPermissionGranted: Bool = false
    @Published private(set) var activeMicrophoneName: String = "Default Microphone"
    @Published private(set) var liveTranscript: String = ""
    @Published private(set) var targetProjectId: String = ""
    @Published private(set) var targetProjectName: String = "Global"
    @Published private(set) var targetPasteAppName: String = "Active App"
    @Published private(set) var isHoldToTalkSession: Bool = false
    @Published private(set) var isQuickNewChatSession: Bool = false
    @Published private(set) var recordingElapsedSeconds: Int = 0
    @Published private(set) var isParakeetSessionActive: Bool = false

    static let quickNewChatModel = "Gemini Helium Medium"
    @Published private(set) var audioLevel: CGFloat = 0.0
    @Published private(set) var silenceProgress: Double = 0.0
    @Published private(set) var statusMessage: String = "Ready"
    @Published private(set) var lastDispatchedSummary: String = ""
    @Published private(set) var lastDictatedText: String = ""

    private let audioQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.VoiceWakeAudio", qos: .userInteractive)
    private var cancellables = Set<AnyCancellable>()
    private var endpointTimer: Timer?
    private var routeRestartWorkItem: DispatchWorkItem?
    private var overlayDismissWorkItem: DispatchWorkItem?
    private var muteStartWorkItem: DispatchWorkItem?
    private var isFallbackHovered: Bool = false
    private var sendingStartedAt: Date = .distantPast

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

    // Zero-CPU Carbon global hotkey registration & modifier-chord monitors
    private var hotKeyRef: EventHotKeyRef? = nil
    private var hotKeyHandlerRef: EventHandlerRef? = nil
    private var globalFlagsMonitor: Any? = nil
    private var localFlagsMonitor: Any? = nil
    private var globalKeyDownMonitor: Any? = nil
    private var localKeyDownMonitor: Any? = nil
    private var ctrlCmdChordArmed: Bool = false
    private var ctrlCmdChordPressedAt: Date = .distantPast
    private var chordHoldStartWorkItem: DispatchWorkItem? = nil
    private var quickChatChordArmed: Bool = false
    private var quickChatChordPressedAt: Date = .distantPast
    private var quickChatHoldStartWorkItem: DispatchWorkItem? = nil
    private var activePrimaryChord: NSEvent.ModifierFlags? = nil
    private var quickChatChordEnabled: Bool = false
    private var carbonHotKeyPressedAt: Date = .distantPast

    // Parakeet Ultra CoreML in-RAM recording & Smart Paste target state
    private var recordedSessionBuffers: [AVAudioPCMBuffer] = []
    private var hasDetectedSpeechInSession: Bool = false
    private var capturedTargetApp: NSRunningApplication? = nil
    private var selectionCaptureTask: Task<VoiceSelectedTextEditor.SelectionSnapshot?, Never>? = nil
    private var cachedInputDevices: [AudioInputCandidate] = []

    private var cachedParakeetOnDisk: Bool = ParakeetUltraEngine.isAvailableOnDisk()
    private var lastParakeetDiskCheckUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

    var isUsingParakeetUltra: Bool {
        guard HUDSettings.shared.voiceEngine == "parakeet_ultra" else { return false }
        if cachedParakeetOnDisk { return true }
        let up = ProcessInfo.processInfo.systemUptime
        if up - lastParakeetDiskCheckUptime >= 10.0 {
            lastParakeetDiskCheckUptime = up
            cachedParakeetOnDisk = ParakeetUltraEngine.isAvailableOnDisk()
        }
        return cachedParakeetOnDisk
    }

    private func syncRealtimePreStartState() {
        let canPreStart = phase.canStartNewSession && micPermissionGranted && isUsingParakeetUltra
        RealtimeVoiceChordMonitor.shared.updateRuntimeState(
            canPreStartParakeet: canPreStart,
            preferBuiltIn: HUDSettings.shared.voicePreferBuiltInMic
        )
    }

    var canFinishRecordingNow: Bool {
        if phase != .listening { return false }
        if isParakeetSessionActive { return true }
        return !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var activeHotkeyDisplayLabel: String {
        switch HUDSettings.shared.voiceHotkeyPreset {
        case "ctrl_opt":   return "⌃⌥"
        case "ctrl_cmd":   return "⌃⌘"
        case "opt_space":  return "⌥ Space"
        case "opt_v":      return "⌥ V"
        case "ctrl_space": return "⌃ Space"
        default:           return "Shortcut"
        }
    }

    private init() {
        refreshPermissionFlags()
        bindSettings()
        observeSystemEvents()
        registerGlobalHotKey()
        syncRealtimePreStartState()
        if micPermissionGranted && isUsingParakeetUltra {
            MacDirectMicRecorder.shared.prepareWarmUnit(preferBuiltInMic: HUDSettings.shared.voicePreferBuiltInMic)
        }
        DispatchQueue.main.async {
            VoiceSiriPanelController.shared.prewarm()
        }
        Task.detached(priority: .utility) {
            let devs = Self.listAudioInputDevices()
            let available = ParakeetUltraEngine.isAvailableOnDisk()
            await MainActor.run {
                VoiceWakeManager.shared.cachedInputDevices = devs
                VoiceWakeManager.shared.cachedParakeetOnDisk = available
                VoiceWakeManager.shared.syncRealtimePreStartState()
            }
            if available {
                _ = await ParakeetUltraEngine.shared.warmup()
            }
        }
    }

    // MARK: - Lifecycle

    func startIfEnabled() {
        refreshPermissionFlags()
        registerGlobalHotKey()
        syncRealtimePreStartState()
        VoiceSiriPanelController.shared.prewarm()
        if micPermissionGranted && isUsingParakeetUltra {
            MacDirectMicRecorder.shared.prepareWarmUnit(preferBuiltInMic: HUDSettings.shared.voicePreferBuiltInMic)
        }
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
        muteStartWorkItem?.cancel()
        muteStartWorkItem = nil
        tearDownRecognitionTask()
        stopAudioEngine()
        SystemAudioMuteGuard.shared.restoreSynchronouslyIfNeeded()
        isEngineListening = false
        phase = .idle
        audioLevel = 0
        silenceProgress = 0
        statusMessage = standbyStatusLabel()
    }

    private func standbyStatusLabel() -> String {
        let hkLabel = activeHotkeyDisplayLabel
        let engineTag = isUsingParakeetUltra ? "Parakeet Ultra" : "Apple Speech"
        return "Ready (\(hkLabel) Hold or Tap · \(engineTag) · 0% idle mic)"
    }

    /// Summon the voice pill on demand (renders on Frame 0 in <8ms, opens mic only while speaking).
    /// When `forceNewChat` is true, centers the pill and submits the finished voice prompt to a new Antigravity chat with Gemini Helium Medium.
    func summonManually(fromExternalTrigger: Bool = false, startedByHold: Bool = false, forceNewChat: Bool = false) {
        if phase == .listening {
            if !fromExternalTrigger {
                if isParakeetSessionActive || !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sendNow()
                } else {
                    cancelSession(playSound: true)
                }
            }
            return
        }
        guard phase.canStartNewSession else { return }

        let frontApp = NSWorkspace.shared.frontmostApplication
        capturedTargetApp = frontApp
        targetPasteAppName = frontApp?.localizedName ?? "Active App"
        isHoldToTalkSession = startedByHold
        isQuickNewChatSession = forceNewChat

        // Fast zero-latency path when Microphone permission is already granted:
        // render the pill synchronously on Frame 0, and run direct AUHAL off-MainActor!
        if !fromExternalTrigger && micPermissionGranted && (isUsingParakeetUltra || speechPermissionGranted) {
            let useParakeet = isUsingParakeetUltra
            beginWakeSession(
                initialRemainder: "",
                taskId: nil,
                consumedWords: 0,
                startedByHold: startedByHold,
                deferStreamUntilEngineStarts: !useParakeet && !isEngineListening,
                forceNewChat: forceNewChat
            )
            VoiceSiriPanelController.shared.presentImmediately()

            if useParakeet {
                startDirectParakeetCapture()
            } else if !isEngineListening {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.phase == .listening else { return }
                    self.startAudioPipeline()
                    if !self.isEngineListening {
                        self.cancelSession(playSound: false)
                    } else if self.recognitionRequest == nil {
                        self.startRecognitionStream(includePreRoll: false)
                    }
                }
            }
            return
        }

        Task {
            let ok = await ensurePermissions()
            guard ok else { return }
            if fromExternalTrigger {
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            let useParakeet = isUsingParakeetUltra
            beginWakeSession(
                initialRemainder: "",
                taskId: nil,
                consumedWords: 0,
                startedByHold: startedByHold,
                deferStreamUntilEngineStarts: !useParakeet && !isEngineListening,
                forceNewChat: forceNewChat
            )
            VoiceSiriPanelController.shared.presentImmediately()
            if useParakeet {
                startDirectParakeetCapture()
            } else if !isEngineListening {
                startAudioPipeline()
                if !isEngineListening {
                    cancelSession(playSound: false)
                } else if recognitionRequest == nil {
                    startRecognitionStream(includePreRoll: false)
                }
            }
        }
    }

    private func startDirectParakeetCapture() {
        let preferBuiltIn = HUDSettings.shared.voicePreferBuiltInMic
        MacDirectMicRecorder.shared.startRecording(
            preferBuiltInMic: preferBuiltIn,
            onLevel: { [weak self] rms, isSpeech in
                guard let self, self.phase == .listening else { return }
                let now = Date()
                let inChime = now < self.chimeGateUntil
                let eff = inChime ? (rms * 0.25) : rms
                let normalized = min(1.0, max(0.0, CGFloat((eff - 0.003) / 0.055)))
                self.audioLevel = self.audioLevel * 0.55 + normalized * 0.45
                if isSpeech && !inChime {
                    self.lastVoiceFrameAt = now
                    self.hasDetectedSpeechInSession = true
                }
            },
            onError: { [weak self] errMsg in
                guard let self, self.phase == .listening else { return }
                SystemAudioMuteGuard.shared.restoreAfterRecording()
                self.phase = .error(errMsg)
                self.scheduleOverlayDismiss(after: 1.8)
            }
        )
    }

    /// Processes already-transcribed text (e.g. from POST /api/voice/new-chat) using smart project routing and opens a new Antigravity chat.
    func dispatchExternalVoiceText(_ rawText: String) async -> (ok: Bool, projectName: String, prompt: String, error: String?) {
        if HUDSettings.shared.isClaudeCodeMode {
            let corrected = VoiceVocabularyManager.shared.apply(to: rawText)
            let withoutWake = Self.matchWakeWord(in: corrected, configuredWakeWord: HUDSettings.shared.voiceWakeWord)?.remainder ?? corrected
            let prompt = withoutWake.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isStandaloneCancelPhrase(prompt) {
                return (false, "Claude Code", "", "Cancelled")
            }
            let res = ClaudeCodeMonitor.shared.openNewSession(prompt: prompt)
            if res.ok {
                VoiceChimePlayer.play(.send)
                lastDispatchedSummary = prompt.isEmpty ? "[Claude Code] Opened new chat" : "[Claude Code] \(prompt.prefix(64))"
            }
            return (res.ok, "Claude Code", prompt, res.error)
        }
        refreshCachedProjects()
        let correctedRaw = VoiceVocabularyManager.shared.apply(to: rawText)
        let activeProj = await AntigravityMonitor.shared.detectActiveDesktopProject()
        let defaultProj = (id: activeProj.projectId, name: activeProj.projectName)
        let withoutWake = Self.matchWakeWord(in: correctedRaw, configuredWakeWord: HUDSettings.shared.voiceWakeWord)?.remainder ?? correctedRaw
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
        guard phase.isOverlayVisible else {
            MacDirectMicRecorder.shared.cancelIfPreStartedOnly()
            return
        }
        chordHoldStartWorkItem?.cancel()
        chordHoldStartWorkItem = nil
        muteStartWorkItem?.cancel()
        muteStartWorkItem = nil
        MacDirectMicRecorder.shared.cancelAndClear()
        tearDownRecognitionTask()
        clearRecordedSessionBuffers()
        releaseMicIfOnDemand()
        SystemAudioMuteGuard.shared.restoreAfterRecording()
        if playSound {
            VoiceChimePlayer.play(.cancel)
        }
        if showCancelledBadge {
            silenceProgress = 0
            audioLevel = 0
            phase = .cancelled
            scheduleOverlayDismiss(after: 0.85)
        } else {
            cooldownUntil = Date().addingTimeInterval(0.35)
            resetActiveSessionToStandby()
        }
    }

    private func clearRecordedSessionBuffers() {
        for buf in recordedSessionBuffers {
            let frames = Int(buf.frameLength)
            let chCount = Int(buf.format.channelCount)
            if frames > 0, let fData = buf.floatChannelData {
                for ch in 0..<chCount {
                    memset(fData[ch], 0, frames * MemoryLayout<Float>.size)
                }
            }
        }
        recordedSessionBuffers.removeAll(keepingCapacity: false)
        hasDetectedSpeechInSession = false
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
                            "WFURL": "http://127.0.0.1:\(WatchBridgeServer.shared.port)/api/voice/summon",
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

    // MARK: - Zero-CPU Carbon Global Hotkey & Modifier Chord

    private func removeFallbackNSEventMonitors() {
        if let m = globalFlagsMonitor {
            NSEvent.removeMonitor(m)
            globalFlagsMonitor = nil
        }
        if let m = localFlagsMonitor {
            NSEvent.removeMonitor(m)
            localFlagsMonitor = nil
        }
        if let m = globalKeyDownMonitor {
            NSEvent.removeMonitor(m)
            globalKeyDownMonitor = nil
        }
        if let m = localKeyDownMonitor {
            NSEvent.removeMonitor(m)
            localKeyDownMonitor = nil
        }
    }

    private func unregisterModifierChordMonitors() {
        RealtimeVoiceChordMonitor.shared.stop()
        chordHoldStartWorkItem?.cancel()
        chordHoldStartWorkItem = nil
        quickChatHoldStartWorkItem?.cancel()
        quickChatHoldStartWorkItem = nil
        removeFallbackNSEventMonitors()
        ctrlCmdChordArmed = false
        quickChatChordArmed = false
        activePrimaryChord = nil
        quickChatChordEnabled = false
    }

    fileprivate func handleRegularKeyDuringChord() {
        chordHoldStartWorkItem?.cancel()
        chordHoldStartWorkItem = nil
        quickChatHoldStartWorkItem?.cancel()
        quickChatHoldStartWorkItem = nil
        ctrlCmdChordArmed = false
        quickChatChordArmed = false
        MacDirectMicRecorder.shared.cancelIfPreStartedOnly()
        // If a modifier combo like Ctrl+Cmd+F / Ctrl+Cmd+Space / Ctrl+Opt+N opened Hold-to-Talk <0.85s ago with zero speech, silently abort
        if phase == .listening,
           isHoldToTalkSession,
           !hasDetectedSpeechInSession,
           Date().timeIntervalSince(wakeTriggeredAt) < 0.85 {
            cancelSession(playSound: false, showCancelledBadge: false)
        }
    }

    private func registerModifierChordMonitors(primaryChord: NSEvent.ModifierFlags?, enableQuickNewChatChord: Bool) {
        guard primaryChord != nil || enableQuickNewChatChord else {
            unregisterModifierChordMonitors()
            return
        }
        activePrimaryChord = primaryChord
        quickChatChordEnabled = enableQuickNewChatChord
        ctrlCmdChordArmed = false
        quickChatChordArmed = false
        syncRealtimePreStartState()

        // Prefer dedicated `.userInteractive` listen-only CGEventTap thread (0.15ms HID response + pre-started warm AUHAL).
        // Updates in place without tearing down an already-running tap thread, and falls back to AppKit NSEvent monitors
        // only if CGEventTap permission is absent.
        if RealtimeVoiceChordMonitor.shared.startOrUpdate(
            primaryChord: primaryChord,
            enableQuickNewChatChord: enableQuickNewChatChord
        ) {
            removeFallbackNSEventMonitors()
            return
        }

        removeFallbackNSEventMonitors()

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            let ts = Date()
            Task { @MainActor in
                self?.handleAllModifierChordsFlagsChanged(flags, eventAt: ts)
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            let ts = Date()
            Task { @MainActor in
                self?.handleAllModifierChordsFlagsChanged(flags, eventAt: ts)
            }
            return event
        }
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            Task { @MainActor in
                self?.handleRegularKeyDuringChord()
            }
        }
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                self?.handleRegularKeyDuringChord()
            }
            return event
        }
    }

    fileprivate func handleAllModifierChordsFlagsChanged(_ modifierFlags: NSEvent.ModifierFlags, eventAt: Date = Date()) {
        if let primary = activePrimaryChord {
            handleModifierChordFlagsChanged(
                modifierFlags,
                eventAt: eventAt,
                targetChord: primary,
                armed: &ctrlCmdChordArmed,
                pressedAt: &ctrlCmdChordPressedAt,
                workItem: &chordHoldStartWorkItem,
                forceNewChat: false
            )
        }
        if quickChatChordEnabled {
            handleModifierChordFlagsChanged(
                modifierFlags,
                eventAt: eventAt,
                targetChord: [.control, .option],
                armed: &quickChatChordArmed,
                pressedAt: &quickChatChordPressedAt,
                workItem: &quickChatHoldStartWorkItem,
                forceNewChat: true
            )
        }
    }

    private func handleModifierChordFlagsChanged(
        _ modifierFlags: NSEvent.ModifierFlags,
        eventAt: Date,
        targetChord: NSEvent.ModifierFlags,
        armed: inout Bool,
        pressedAt: inout Date,
        workItem: inout DispatchWorkItem?,
        forceNewChat: Bool
    ) {
        let allMods: NSEvent.ModifierFlags = [.control, .command, .option, .shift]
        let mods = modifierFlags.intersection(allMods)
        let extraMods = allMods.subtracting(targetChord)

        if mods == targetChord {
            guard !armed else { return }

            // Drop stale press events delayed >1.8s if the user has already physically let go of the keys
            if Date().timeIntervalSince(eventAt) > 1.8 && !RealtimeVoiceChordMonitor.currentPhysicalModifiers().isSuperset(of: targetChord) {
                MacDirectMicRecorder.shared.cancelIfPreStartedOnly()
                return
            }

            // Self-heal if a previous `.sending` pass wedged for >=6s under extreme CPU load
            if case .sending = phase, sendingStartedAt != .distantPast, Date().timeIntervalSince(sendingStartedAt) >= 6.0 {
                resetActiveSessionToStandby()
            }

            armed = true
            pressedAt = eventAt

            // If already listening in Tap-to-Toggle mode, wait for release to finish cleanly
            // (so physically held modifiers are released before Cmd+V Smart Paste runs!)
            guard phase.canStartNewSession else { return }

            // Zero-delay Frame-0 presentation: open capsule and adopt pre-started warm AUHAL immediately at 0ms!
            // Any multi-modifier rollover (e.g. Ctrl+Opt+Cmd) or regular key combo (e.g. Ctrl+Cmd+Space)
            // cancels silently below with zero sound and zero paste.
            workItem?.cancel()
            workItem = nil
            summonManually(fromExternalTrigger: false, startedByHold: true, forceNewChat: forceNewChat)
        } else if armed {
            if !mods.intersection(extraMods).isEmpty {
                workItem?.cancel()
                workItem = nil
                armed = false
                MacDirectMicRecorder.shared.cancelIfPreStartedOnly()
                if phase == .listening,
                   isHoldToTalkSession,
                   !hasDetectedSpeechInSession,
                   Date().timeIntervalSince(wakeTriggeredAt) < 0.65 {
                    cancelSession(playSound: false, showCancelledBadge: false)
                }
            } else if !mods.isSuperset(of: targetChord) {
                let elapsed = max(0, eventAt.timeIntervalSince(pressedAt))
                workItem?.cancel()
                workItem = nil
                armed = false

                if phase == .listening {
                    if isHoldToTalkSession {
                        if elapsed >= 0.36 {
                            // Released after holding -> transcribe & submit/paste immediately
                            sendNow()
                        } else {
                            // Quick tap (<360ms) -> promote seamlessly to hands-free Tap mode (recording already running!)
                            isHoldToTalkSession = false
                        }
                    } else {
                        // Second tap while in hands-free Tap mode -> finish & submit/paste!
                        summonManually(fromExternalTrigger: false, startedByHold: false, forceNewChat: isQuickNewChatSession)
                    }
                } else if phase.canStartNewSession && elapsed < 0.45 {
                    // Quick tap -> start hands-free Tap-to-Toggle session
                    summonManually(fromExternalTrigger: false, startedByHold: false, forceNewChat: forceNewChat)
                }
            }
        }
    }

    private func registerGlobalHotKey() {
        if let existing = hotKeyRef {
            UnregisterEventHotKey(existing)
            hotKeyRef = nil
        }

        let preset = HUDSettings.shared.voiceHotkeyPreset
        if preset == "ctrl_opt" {
            registerModifierChordMonitors(primaryChord: [.control, .option], enableQuickNewChatChord: false)
            return
        }
        if preset == "ctrl_cmd" {
            registerModifierChordMonitors(primaryChord: [.control, .command], enableQuickNewChatChord: true)
            return
        }
        if preset == "none" || preset.isEmpty {
            unregisterModifierChordMonitors()
            return
        }

        // Keep dedicated Ctrl+Option Quick Antigravity Chat chord active alongside Carbon presets
        registerModifierChordMonitors(primaryChord: nil, enableQuickNewChatChord: true)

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
            var eventTypes = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            ]
            let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
                guard let event else { return noErr }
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
                let kind = GetEventKind(event)
                if status == noErr && hkID.signature == 0x56415359 { // 'VASY'
                    Task { @MainActor in
                        VoiceWakeManager.shared.handleCarbonHotKeyEvent(isPressed: kind == UInt32(kEventHotKeyPressed))
                    }
                }
                return noErr
            }
            InstallEventHandler(
                GetApplicationEventTarget(),
                callback,
                2,
                &eventTypes,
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

    private func handleCarbonHotKeyEvent(isPressed: Bool) {
        if isPressed {
            carbonHotKeyPressedAt = Date()
            if phase == .listening {
                summonManually(fromExternalTrigger: false, startedByHold: false)
            } else if phase.canStartNewSession {
                summonManually(fromExternalTrigger: false, startedByHold: true)
            }
        } else {
            let held = Date().timeIntervalSince(carbonHotKeyPressedAt)
            if phase == .listening && isHoldToTalkSession {
                if held >= 0.36 {
                    sendNow()
                } else {
                    isHoldToTalkSession = false
                }
            }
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

        if !micOK {
            statusMessage = "Allow Microphone access in System Settings"
            return false
        }

        // Local Parakeet Ultra CoreML requires ONLY Microphone permission (zero Apple Speech network dependency)
        if isUsingParakeetUltra && !HUDSettings.shared.voiceWakeEnabled {
            return true
        }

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

        Publishers.Merge3(
            settings.$voiceLocale.dropFirst().map { _ in () },
            settings.$voicePreferBuiltInMic.dropFirst().map { _ in () },
            settings.$voiceEngine.dropFirst().map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self else { return }
            self.syncRealtimePreStartState()
            if self.micPermissionGranted && self.isUsingParakeetUltra {
                MacDirectMicRecorder.shared.prepareWarmUnit(preferBuiltInMic: HUDSettings.shared.voicePreferBuiltInMic)
            }
            guard HUDSettings.shared.voiceWakeEnabled else { return }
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
                guard let self else { return }
                Task.detached(priority: .utility) {
                    let devs = Self.listAudioInputDevices()
                    await MainActor.run {
                        VoiceWakeManager.shared.cachedInputDevices = devs
                    }
                }
                guard HUDSettings.shared.voiceWakeEnabled else { return }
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
                guard let self else { return }
                RealtimeVoiceChordMonitor.shared.ensureTapEnabled()
                if self.micPermissionGranted && self.isUsingParakeetUltra {
                    MacDirectMicRecorder.shared.prepareWarmUnit(preferBuiltInMic: HUDSettings.shared.voicePreferBuiltInMic)
                }
                guard HUDSettings.shared.voiceWakeEnabled else { return }
                self.schedulePipelineRestart(delay: 1.2)
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            RealtimeVoiceChordMonitor.shared.ensureTapEnabled()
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

        if !isUsingParakeetUltra || HUDSettings.shared.voiceWakeEnabled {
            let localeId = HUDSettings.shared.voiceLocale
            speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
                ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

            guard let recognizer = speechRecognizer, recognizer.isAvailable else {
                statusMessage = "Speech recognizer unavailable"
                isEngineListening = false
                return
            }
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // Use cached CoreAudio device snapshot on hotkey press for zero HAL scan latency
        let devices = cachedInputDevices.isEmpty ? Self.listAudioInputDevices() : cachedInputDevices
        if cachedInputDevices.isEmpty {
            cachedInputDevices = devices
        }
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
                if phase == .listening {
                    hasDetectedSpeechInSession = true
                }
            }
        } else {
            consecutiveVoiceFrames = 0
            // Slowly adapt ambient noise floor during quiet non-listening frames
            if phase == .idle && !isStandbySpeechActive {
                noiseFloorRMS = min(0.018, max(0.0015, noiseFloorRMS * 0.985 + effectiveRMS * 0.015))
            }
        }

        // In Parakeet Ultra active dictation, capture clean PCM frames directly in RAM (up to ~90s max)
        if phase == .listening && isParakeetSessionActive {
            if !inChimeGate && recordedSessionBuffers.count < 1200 {
                recordedSessionBuffers.append(buffer)
            }
            return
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

    private func beginWakeSession(
        initialRemainder: String,
        taskId: UUID?,
        consumedWords: Int,
        startedByHold: Bool = false,
        deferStreamUntilEngineStarts: Bool = false,
        forceNewChat: Bool = false
    ) {
        guard phase.canStartNewSession else { return }

        let now = Date()
        wakeTriggeredAt = now
        lastVoiceFrameAt = now
        lastTranscriptUpdateAt = now
        chimeGateUntil = now.addingTimeInterval(0.18)

        wakeMatchedTaskId = taskId
        wakeConsumedWordCount = consumedWords
        committedPromptPrefix = ""
        currentSegmentText = Self.cleanLeadingSeparators(initialRemainder)
        silenceProgress = 0
        recordingElapsedSeconds = 0
        audioLevel = 0.18
        isHoldToTalkSession = startedByHold
        isQuickNewChatSession = forceNewChat

        if capturedTargetApp == nil {
            let front = NSWorkspace.shared.frontmostApplication
            capturedTargetApp = front
            targetPasteAppName = front?.localizedName ?? "Active App"
        }

        selectionCaptureTask?.cancel()
        selectionCaptureTask = nil
        if !forceNewChat && HUDSettings.shared.voiceEditSelectedTextEnabled {
            let targetPID = capturedTargetApp?.processIdentifier
            selectionCaptureTask = Task.detached(priority: .userInitiated) {
                VoiceSelectedTextEditor.captureFocusedSelection(pid: targetPID)
            }
        }

        let useParakeet = (taskId == nil) && isUsingParakeetUltra
        isParakeetSessionActive = useParakeet
        clearRecordedSessionBuffers()
        if useParakeet {
            for pre in preRollBuffers.suffix(8) {
                if let copied = Self.copyPCMBuffer(pre) {
                    recordedSessionBuffers.append(copied)
                }
            }
        }

        overlayDismissWorkItem?.cancel()
        overlayDismissWorkItem = nil
        muteStartWorkItem?.cancel()
        muteStartWorkItem = nil
        isFallbackHovered = false
        phase = .listening
        if HUDSettings.shared.voiceMuteSystemAudioWhileRecording {
            if startedByHold {
                // Brief 70ms guard so fast keyboard rollovers (e.g. Ctrl+Cmd+F / Ctrl+Cmd+Space) never blip music
                let muteItem = DispatchWorkItem { [weak self] in
                    guard let self, self.phase == .listening else { return }
                    SystemAudioMuteGuard.shared.muteForRecording()
                }
                muteStartWorkItem = muteItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.070, execute: muteItem)
            } else {
                SystemAudioMuteGuard.shared.muteForRecording()
            }
        }
        startEndpointMonitorTimer()
        if !HUDSettings.shared.voiceMuteSystemAudioWhileRecording {
            VoiceChimePlayer.play(.wake)
        }

        if taskId == nil && !useParakeet && !deferStreamUntilEngineStarts {
            startRecognitionStream(includePreRoll: false)
        }

        updateCombinedLiveTranscript()

        // Refresh project routing cache asynchronously off the initial UI frame
        if forceNewChat || HUDSettings.shared.voiceOutputMode != "smart_paste" {
            Task { @MainActor [weak self] in
                guard let self, self.phase == .listening else { return }
                self.refreshCachedProjects()
                let activeProj = await AntigravityMonitor.shared.detectActiveDesktopProject()
                guard self.phase == .listening else { return }
                self.defaultDesktopProject = (id: activeProj.projectId, name: activeProj.projectName)
                self.updateCombinedLiveTranscript()
            }
        }
    }

    private func updateCombinedLiveTranscript() {
        if isParakeetSessionActive {
            targetProjectName = HUDSettings.shared.voiceOutputMode == "smart_paste"
                ? targetPasteAppName
                : (defaultDesktopProject.name.isEmpty ? "Global" : defaultDesktopProject.name)
            return
        }

        let rawCombined = [committedPromptPrefix, currentSegmentText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let correctedLive = VoiceVocabularyManager.shared.apply(to: rawCombined)

        // Standalone short "stop" / "cancel" cancels right away without waiting
        if Self.isStandaloneCancelPhrase(correctedLive) {
            cancelSession(playSound: true, showCancelledBadge: true)
            return
        }

        if HUDSettings.shared.isClaudeCodeMode && (isQuickNewChatSession || HUDSettings.shared.voiceOutputMode != "smart_paste") {
            targetProjectId = ""
            targetProjectName = "Claude Code"
            liveTranscript = correctedLive
            return
        }

        if HUDSettings.shared.voiceOutputMode == "smart_paste" && !Self.hasExplicitNewChatTrigger(correctedLive) {
            targetProjectId = ""
            targetProjectName = targetPasteAppName
            liveTranscript = correctedLive
            return
        }

        if HUDSettings.shared.isClaudeCodeMode {
            targetProjectId = ""
            targetProjectName = "Claude Code"
            liveTranscript = correctedLive
            return
        }

        let parsed = Self.parseVoiceDirective(
            rawText: correctedLive,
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
            liveTranscript = correctedLive
        case .sendPrompt(let proj, let cleanPrompt):
            targetProjectId = proj.id
            targetProjectName = proj.name
            liveTranscript = cleanPrompt.isEmpty ? correctedLive : cleanPrompt
        }
    }

    private func startEndpointMonitorTimer() {
        endpointTimer?.invalidate()
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickEndpointMonitor()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        endpointTimer = timer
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

        // 2. Active Listening session endpointing
        guard phase == .listening else { return }

        let sinceWake = now.timeIntervalSince(wakeTriggeredAt)
        let newSec = max(0, Int(sinceWake))
        if newSec != recordingElapsedSeconds {
            recordingElapsedSeconds = newSec
        }

        let silenceThreshold = max(1.0, min(4.0, HUDSettings.shared.voiceSilenceSeconds))
        let sinceLastVoice = now.timeIntervalSince(lastVoiceFrameAt)

        if isParakeetSessionActive {
            // While holding the hotkey in Hold-to-Talk mode, wait purely for key release (just like Spokenly)
            if isHoldToTalkSession {
                silenceProgress = 0
                return
            }
            // In Tap-to-Toggle mode, only auto-finish on silence if the user explicitly enabled auto-silence finish
            if HUDSettings.shared.voiceTapAutoFinishOnSilence && hasDetectedSpeechInSession {
                let visualStart = 0.35
                if sinceLastVoice > visualStart {
                    let ratio = (sinceLastVoice - visualStart) / max(0.4, silenceThreshold - visualStart)
                    silenceProgress = min(1.0, max(0.0, ratio))
                } else {
                    silenceProgress = 0
                }
                if sinceLastVoice >= silenceThreshold {
                    Task { await finalizeAndDispatchCommand() }
                }
            } else {
                silenceProgress = 0
                // Safety guard: auto-close an abandoned silent open mic after 75s of total silence
                if !hasDetectedSpeechInSession && sinceWake >= 45.0 {
                    cancelSession(playSound: true)
                } else if sinceLastVoice >= 75.0 {
                    Task { await finalizeAndDispatchCommand() }
                }
            }
            return
        }

        let rawCombined = [committedPromptPrefix, currentSegmentText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let sinceLastTranscript = now.timeIntervalSince(lastTranscriptUpdateAt)

        if rawCombined.isEmpty {
            silenceProgress = 0
            if !isHoldToTalkSession && sinceWake >= 12.0 && sinceLastVoice >= 4.0 {
                cancelSession(playSound: true)
            }
            return
        }

        if Self.hasStopOrCancelAtEnd(rawCombined) {
            silenceProgress = 0
            if sinceLastVoice >= 0.50 && sinceLastTranscript >= 0.35 {
                cancelSession(playSound: true, showCancelledBadge: true)
            }
            return
        }

        if isHoldToTalkSession || (!HUDSettings.shared.voiceTapAutoFinishOnSilence && HUDSettings.shared.voiceOutputMode == "smart_paste") {
            silenceProgress = 0
            return
        }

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

    nonisolated private static func hasExplicitNewChatTrigger(_ text: String) -> Bool {
        let pat = #"^(?:(?:orbit|hey\s+orbit|вася|орбит)[,\s]+)?(?:please\s+)?(?:open|start|create|new\s+chat|in\s+project|open\s+project|открой\s+новый\s+чат|новый\s+чат|в\s+проекте)\b"#
        return text.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func finalizeAndDispatchCommand() async {
        guard phase == .listening else { return }

        let targetApp = capturedTargetApp
        let wasParakeet = isParakeetSessionActive
        let isQuickNewChat = isQuickNewChatSession
        let capturedBuffers = recordedSessionBuffers
        recordedSessionBuffers = []

        muteStartWorkItem?.cancel()
        muteStartWorkItem = nil
        tearDownRecognitionTask()
        // Immediately close microphone hardware stream so the macOS orange mic icon disappears at 0ms
        releaseMicIfOnDemand()
        SystemAudioMuteGuard.shared.restoreAfterRecording()
        silenceProgress = 1.0

        var rawCombined = ""
        var transcribeElapsedMs = 0
        var archivedPCM16k: [Float] = []

        if wasParakeet {
            phase = .sending
            liveTranscript = ""

            let pcm16k = await MacDirectMicRecorder.shared.stopAndCollect16kPCM()
            archivedPCM16k = pcm16k
            // Zero any legacy pre-roll buffers
            for buf in capturedBuffers {
                let frames = Int(buf.frameLength)
                let chCount = Int(buf.format.channelCount)
                if frames > 0, let fData = buf.floatChannelData {
                    for ch in 0..<chCount {
                        memset(fData[ch], 0, frames * MemoryLayout<Float>.size)
                    }
                }
            }

            do {
                let out = try await ParakeetUltraEngine.shared.transcribePCM16k(pcm16k)
                rawCombined = out.text
                transcribeElapsedMs = out.elapsedMs
            } catch {
                phase = .error("Parakeet Ultra error: \(error.localizedDescription)")
                scheduleOverlayDismiss(after: 2.2)
                return
            }
        } else {
            rawCombined = [committedPromptPrefix, currentSegmentText]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }

        // Apply Lifelog + Spokenly self-learning vocabulary replacements
        let vocabCorrected = VoiceVocabularyManager.shared.apply(to: rawCombined)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip English hesitation fillers & custom blacklisted words (0 ms deterministic)
        let fillerCleaned = HUDSettings.shared.voiceStripFillerWords
            ? VoiceTextFormatter.stripBlacklistedFillers(
                vocabCorrected,
                blacklistSpec: HUDSettings.shared.voiceBlacklistedWords
            )
            : vocabCorrected

        var correctedText = HUDSettings.shared.voiceAlwaysLowercase
            ? VoiceTextFormatter.applyLowercasePreservingURLs(fillerCleaned)
            : fillerCleaned

        guard !correctedText.isEmpty else {
            VoiceChimePlayer.play(.cancel)
            resetActiveSessionToStandby()
            return
        }

        if Self.isStandaloneCancelPhrase(correctedText) {
            VoiceChimePlayer.play(.cancel)
            phase = .cancelled
            scheduleOverlayDismiss(after: 0.75)
            return
        }

        // Long-message local LLM post-processing (smooths stutters, repeated words & broken punctuation on >=16 words / >=100 chars)
        let isLikelyEditCommand = HUDSettings.shared.voiceEditSelectedTextEnabled
            && selectionCaptureTask != nil
            && VoiceSelectedTextEditor.isEditInstruction(correctedText)
        var didLongPolish = false
        if HUDSettings.shared.voicePostProcessLongMessages && !isLikelyEditCommand {
            let wordCount = correctedText.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            if wordCount >= 16 || correctedText.count >= 100 {
                phase = .sending
                liveTranscript = "Cleaning up…"
                let polished = await VoiceTextFormatter.polishLongMessageIfNeeded(
                    correctedText,
                    blacklistSpec: HUDSettings.shared.voiceBlacklistedWords,
                    stripFillers: HUDSettings.shared.voiceStripFillerWords,
                    applyLowercase: HUDSettings.shared.voiceAlwaysLowercase
                )
                if polished.didPolish && !polished.text.isEmpty {
                    correctedText = polished.text
                    didLongPolish = true
                }
            }
        }
        lastDictatedText = correctedText

        // Persist permanent WAV audio clip + raw/corrected transcript log in Lifelog DictationHistory
        let dictationId = UUID().uuidString.uppercased()
        let appLabel = targetApp?.localizedName ?? targetPasteAppName
        let bundleLabel = targetApp?.bundleIdentifier ?? ""
        if wasParakeet {
            _ = DictationHistoryArchiver.shared.archivePCM16k(
                id: dictationId,
                samples16k: archivedPCM16k,
                source: "mac_hotkey",
                engine: "parakeet_ultra",
                elapsedMs: transcribeElapsedMs,
                targetApp: appLabel,
                targetBundleId: bundleLabel,
                rawTranscript: rawCombined,
                correctedTranscript: correctedText
            )
        } else {
            _ = DictationHistoryArchiver.shared.archiveAudioBuffers(
                id: dictationId,
                buffers: capturedBuffers,
                source: "mac_hotkey",
                engine: "apple_speech",
                elapsedMs: transcribeElapsedMs,
                targetApp: appLabel,
                targetBundleId: bundleLabel,
                rawTranscript: rawCombined,
                correctedTranscript: correctedText
            )
        }

        // Default Spokenly-like mode: Smart-Paste directly at the active cursor in any Mac app
        if !isQuickNewChat && HUDSettings.shared.voiceOutputMode == "smart_paste" && !Self.hasExplicitNewChatTrigger(correctedText) {
            // Voice Edit Selected Text mode: if text was highlighted and user spoke an edit/translate/reply command,
            // rewrite the highlighted text via local Ollama and replace it in place (or copy if read-only).
            if HUDSettings.shared.voiceEditSelectedTextEnabled,
               let selTask = selectionCaptureTask,
               VoiceSelectedTextEditor.isEditInstruction(correctedText),
               let selection = await selTask.value {
                selectionCaptureTask = nil
                phase = .sending
                liveTranscript = "Editing selection…"
                if let edited = await VoiceSelectedTextEditor.transform(
                    selectedText: selection.text,
                    instruction: correctedText,
                    applyLowercase: HUDSettings.shared.voiceAlwaysLowercase
                ) {
                    if selection.isEditable {
                        let pasteRes = await MacSmartPasteService.pasteIntoFocusedApp(
                            text: edited.text,
                            targetApp: targetApp,
                            dictationId: dictationId,
                            appendTrailingSpace: false
                        )
                        if pasteRes.copiedToClipboard && !pasteRes.pastedIntoField {
                            VoiceChimePlayer.play(.send)
                            let preview = edited.text.count > 64 ? String(edited.text.prefix(64)) + "…" : edited.text
                            lastDispatchedSummary = "[\(targetPasteAppName) · Copied Edit] \(preview)"
                            phase = .copiedFallback(text: edited.text, reason: pasteRes.summary)
                            scheduleOverlayDismiss(after: 0.6)
                        } else if pasteRes.ok {
                            VoiceChimePlayer.play(.send)
                            let preview = edited.text.count > 64 ? String(edited.text.prefix(64)) + "…" : edited.text
                            lastDispatchedSummary = "[\(targetPasteAppName) · Edit] \(preview)"
                            phase = .sent("Edited (\(edited.elapsedMs)ms)")
                            scheduleOverlayDismiss(after: pasteRes.needsAccessibilityHint ? 1.8 : 0.35)
                        } else {
                            phase = .error(pasteRes.summary)
                            scheduleOverlayDismiss(after: 2.0)
                        }
                    } else {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(edited.text, forType: .string)
                        VoiceChimePlayer.play(.send)
                        let preview = edited.text.count > 64 ? String(edited.text.prefix(64)) + "…" : edited.text
                        lastDispatchedSummary = "[\(targetPasteAppName) · Copied] \(preview)"
                        phase = .copiedFallback(text: edited.text, reason: "Read-only selection · Copied")
                        scheduleOverlayDismiss(after: 0.6)
                    }
                    return
                }
            }

            phase = .sending
            liveTranscript = correctedText
            let pasteRes = await MacSmartPasteService.pasteIntoFocusedApp(
                text: correctedText,
                targetApp: targetApp,
                dictationId: dictationId
            )
            if pasteRes.copiedToClipboard && !pasteRes.pastedIntoField {
                VoiceChimePlayer.play(.send)
                let preview = correctedText.count > 64 ? String(correctedText.prefix(64)) + "…" : correctedText
                lastDispatchedSummary = "[\(targetPasteAppName) · Copied] \(preview)"
                phase = .copiedFallback(text: correctedText, reason: pasteRes.summary)
                scheduleOverlayDismiss(after: 0.6)
            } else if pasteRes.ok {
                VoiceChimePlayer.play(.send)
                let preview = correctedText.count > 64 ? String(correctedText.prefix(64)) + "…" : correctedText
                let speedBadge = transcribeElapsedMs > 0 ? " (\(transcribeElapsedMs)ms\(didLongPolish ? " · clean" : ""))" : ""
                lastDispatchedSummary = "[\(targetPasteAppName)] \(preview)"
                phase = .sent("\(pasteRes.summary)\(speedBadge)")
                scheduleOverlayDismiss(after: pasteRes.needsAccessibilityHint ? 1.8 : 0.22)
            } else {
                phase = .error(pasteRes.summary)
                scheduleOverlayDismiss(after: 2.0)
            }
            return
        }

        if HUDSettings.shared.isClaudeCodeMode {
            await dispatchToClaudeCode(correctedText)
            return
        }

        if isQuickNewChat {
            refreshCachedProjects()
            if defaultDesktopProject.id.isEmpty {
                let activeProj = await AntigravityMonitor.shared.detectActiveDesktopProject()
                defaultDesktopProject = (id: activeProj.projectId, name: activeProj.projectName)
            }
        }

        let withoutWake = Self.matchWakeWord(in: correctedText, configuredWakeWord: HUDSettings.shared.voiceWakeWord)?.remainder ?? correctedText
        let parsed = Self.parseVoiceDirective(
            rawText: withoutWake,
            defaultProject: defaultDesktopProject,
            availableProjects: cachedProjects,
            checkTrailingStop: true
        )

        switch parsed {
        case .cancel:
            VoiceChimePlayer.play(.cancel)
            phase = .cancelled
            scheduleOverlayDismiss(after: 0.85)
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
                VoiceChimePlayer.play(.cancel)
                resetActiveSessionToStandby()
                return
            }

            phase = .sending
            targetProjectId = proj.id
            targetProjectName = proj.name
            liveTranscript = finalPrompt

            let bringFront = isQuickNewChat ? true : HUDSettings.shared.voiceBringAntigravityToFront
            let ready = await AntigravityMonitor.shared.ensureAntigravityReadyForVoice(bringToFront: bringFront)
            guard ready else {
                phase = .error("Antigravity is not running")
                scheduleOverlayDismiss(after: 2.5)
                return
            }

            let targetModel: String? = isQuickNewChat ? Self.quickNewChatModel : nil
            let res = await AntigravityMonitor.shared.createChatInProject(
                projectId: proj.id,
                text: finalPrompt,
                model: targetModel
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

    /// Claude Code mode: open a new Claude Code session with the dictated prompt filled in.
    private func dispatchToClaudeCode(_ text: String) async {
        let withoutWake = Self.matchWakeWord(in: text, configuredWakeWord: HUDSettings.shared.voiceWakeWord)?.remainder ?? text
        let prompt = withoutWake.trimmingCharacters(in: .whitespacesAndNewlines)
        phase = .sending
        targetProjectId = ""
        targetProjectName = "Claude Code"
        liveTranscript = prompt.isEmpty ? "Opening new Claude Code chat..." : prompt

        let res = ClaudeCodeMonitor.shared.openNewSession(prompt: prompt)
        if res.ok {
            VoiceChimePlayer.play(.send)
            if prompt.isEmpty {
                lastDispatchedSummary = "[Claude Code] Opened new chat"
                phase = .sent("Opened new Claude Code chat")
            } else {
                let preview = prompt.count > 64 ? String(prompt.prefix(64)) + "..." : prompt
                lastDispatchedSummary = "[Claude Code] \(preview)"
                phase = .sent("Sent to Claude Code")
            }
            scheduleOverlayDismiss(after: 1.1)
        } else {
            phase = .error(res.error ?? "Failed to open Claude Code")
            scheduleOverlayDismiss(after: 2.4)
        }
    }

    func copyFallbackText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        VoiceChimePlayer.play(.send)
        scheduleOverlayDismiss(after: 0.7)
    }

    func dismissFallbackOverlay() {
        overlayDismissWorkItem?.cancel()
        overlayDismissWorkItem = nil
        isFallbackHovered = false
        resetActiveSessionToStandby()
    }

    func setFallbackOverlayHovered(_ hovering: Bool) {
        isFallbackHovered = hovering
        if hovering {
            overlayDismissWorkItem?.cancel()
            overlayDismissWorkItem = nil
        } else if case .copiedFallback = phase {
            scheduleOverlayDismiss(after: 5.0)
        }
    }

    private func scheduleOverlayDismiss(after seconds: TimeInterval) {
        overlayDismissWorkItem?.cancel()
        cooldownUntil = Date().addingTimeInterval(min(0.4, seconds))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .listening = self.phase { return }
            if case .sending = self.phase { return }
            if case .copiedFallback = self.phase, self.isFallbackHovered { return }
            self.resetActiveSessionToStandby()
        }
        overlayDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func resetActiveSessionToStandby() {
        overlayDismissWorkItem?.cancel()
        overlayDismissWorkItem = nil
        muteStartWorkItem?.cancel()
        muteStartWorkItem = nil
        isFallbackHovered = false
        MacDirectMicRecorder.shared.cancelAndClear()
        tearDownRecognitionTask()
        clearRecordedSessionBuffers()
        releaseMicIfOnDemand()
        SystemAudioMuteGuard.shared.restoreAfterRecording()
        if !HUDSettings.shared.voiceWakeEnabled {
            endpointTimer?.invalidate()
            endpointTimer = nil
        }
        isParakeetSessionActive = false
        isHoldToTalkSession = false
        isQuickNewChatSession = false
        capturedTargetApp = nil
        selectionCaptureTask?.cancel()
        selectionCaptureTask = nil
        recordingElapsedSeconds = 0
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
