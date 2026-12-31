import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox
import IOKit
import SwiftUI

// MARK: - Subtle Harmonic Earcon Synthesizer for macOS Walk-and-Talk

private enum MacWalkTalkEarconKind {
    case listenOpen
    case turnCaptured
    case workerDone
    case workerWaiting
    case muted
}

private enum MacWalkTalkEarconPlayer {
    private static var cachedSounds: [MacWalkTalkEarconKind: NSSound] = [:]

    @MainActor
    static func play(_ kind: MacWalkTalkEarconKind) {
        guard !HUDSettings.shared.isMuted else { return }
        if let existing = cachedSounds[kind] {
            existing.stop()
            existing.currentTime = 0
            existing.play()
            return
        }
        let wav: Data
        switch kind {
        case .listenOpen:
            wav = makeTwoToneWAV(freq1: 523.25, dur1: 0.055, freq2: 783.99, dur2: 0.085, gain: 0.14)
        case .turnCaptured:
            wav = makeTwoToneWAV(freq1: 659.25, dur1: 0.048, freq2: 880.00, dur2: 0.075, gain: 0.13)
        case .workerDone:
            wav = makeTwoToneWAV(freq1: 587.33, dur1: 0.060, freq2: 880.00, dur2: 0.105, gain: 0.15)
        case .workerWaiting:
            wav = makeTwoToneWAV(freq1: 739.99, dur1: 0.070, freq2: 587.33, dur2: 0.095, gain: 0.16)
        case .muted:
            wav = makeTwoToneWAV(freq1: 493.88, dur1: 0.055, freq2: 369.99, dur2: 0.080, gain: 0.12)
        }
        if let sound = NSSound(data: wav) {
            cachedSounds[kind] = sound
            sound.play()
        }
    }

    private static func makeTwoToneWAV(freq1: Double, dur1: Double, freq2: Double, dur2: Double, gain: Double) -> Data {
        let sampleRate = 24_000
        let gap = 0.014
        let totalSeconds = dur1 + gap + dur2
        let totalSamples = max(1, Int(totalSeconds * Double(sampleRate)))
        var pcm = [Int16](repeating: 0, count: totalSamples)

        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            var sample = 0.0
            if t < dur1 {
                let env = sin(.pi * min(1.0, t / 0.010) * 0.5) * exp(-t * 15.0)
                sample = (sin(2.0 * .pi * freq1 * t) + 0.20 * sin(4.0 * .pi * freq1 * t)) * env * gain
            } else if t >= dur1 + gap {
                let t2 = t - (dur1 + gap)
                let env = sin(.pi * min(1.0, t2 / 0.010) * 0.5) * exp(-t2 * 13.0)
                sample = (sin(2.0 * .pi * freq2 * t2) + 0.18 * sin(4.0 * .pi * freq2 * t2)) * env * gain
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
        appendU16(1)
        appendU16(1)
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        appendASCII("data")
        appendU32(dataSize)

        pcm.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                wav.append(UnsafeBufferPointer(
                    start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self),
                    count: Int(dataSize)
                ))
            }
        }
        return wav
    }
}

// MARK: - CoreAudio Hardware Device Helper

struct MacAudioInputOption: Identifiable, Equatable {
    let id: String // "auto" or "\(AudioDeviceID)"
    let deviceID: AudioDeviceID?
    let name: String
    let isBuiltIn: Bool
}

// MARK: - Native macOS Walk-and-Talk Live Audio Session Controller

@MainActor
final class MacWalkAndTalkSessionController: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = MacWalkAndTalkSessionController()

    enum Phase: Equatable {
        case inactive
        case warmingUp
        case listeningStandby
        case recordingSpeech
        case dispatching
        case speaking
        case muted

        var statusLabel: String {
            switch self {
            case .inactive: return "Offline"
            case .warmingUp: return "Warming up local models..."
            case .listeningStandby: return "Listening on Mac"
            case .recordingSpeech: return "Hearing you..."
            case .dispatching: return "Dispatching ideas..."
            case .speaking: return "Dispatcher speaking..."
            case .muted: return "Mic muted (ear-briefs active)"
            }
        }
    }

    enum MicTriggerMode: String, CaseIterable, Identifiable {
        case autoVAD = "handsFree"
        case pushToTalk = "pushToTalk"

        var id: String { rawValue }
        var label: String {
            switch self {
            case .autoVAD: return "Hands-Free"
            case .pushToTalk: return "Click / Space"
            }
        }
    }

    @Published private(set) var isLiveOnMac: Bool = false
    @Published private(set) var phase: Phase = .inactive
    @Published private(set) var micLevel: CGFloat = 0.0
    @Published private(set) var silenceProgress: Double = 0.0
    @Published private(set) var recordingElapsedSeconds: Double = 0.0
    @Published private(set) var activeInputName: String = "Mac Microphone"
    @Published private(set) var activeOutputName: String = "Mac Audio"
    @Published private(set) var availableInputs: [MacAudioInputOption] = []
    @Published private(set) var isMicMuted: Bool = false
    @Published private(set) var errorBanner: String?

    @Published var selectedInputId: String {
        didSet {
            UserDefaults.standard.set(selectedInputId, forKey: "macWalkTalkSelectedInputV1")
            if isLiveOnMac {
                restartCaptureEngine()
            }
        }
    }

    @Published var triggerMode: MicTriggerMode {
        didSet {
            UserDefaults.standard.set(triggerMode.rawValue, forKey: "macWalkTalkTriggerModeV1")
            if isLiveOnMac && phase == .listeningStandby && triggerMode == .pushToTalk {
                silenceProgress = 0
            }
        }
    }

    @Published var pauseWindowSeconds: Double {
        didSet {
            UserDefaults.standard.set(pauseWindowSeconds, forKey: "macWalkTalkPauseSecondsV1")
        }
    }

    @Published var preferredLanguage: String {
        didSet {
            UserDefaults.standard.set(preferredLanguage, forKey: "macWalkTalkLanguageV1")
            WalkAndTalkEngine.shared.setSessionLanguage(preferredLanguage)
        }
    }

    // Audio Capture & VAD State
    private var audioEngine: AVAudioEngine?
    private var targetFormat: AVAudioFormat?
    private var activeOutputFile: AVAudioFile?
    private var activeRecordingURL: URL?
    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private let maxPreRollFrames: AVAudioFrameCount = 16_000 // 1.0s @ 16kHz

    private var noiseFloorRMS: Float = 0.0055
    private var consecutiveSpeechFrames: Int = 0
    private var recordingStartedAt: Date = .distantPast
    private var lastVoiceDetectedAt: Date = .distantPast
    private var playbackCooldownUntil: Date = .distantPast

    // Playback State
    private var audioPlayer: AVAudioPlayer?
    private let fallbackSynthesizer = AVSpeechSynthesizer()
    private var playbackContinuation: CheckedContinuation<Void, Never>?
    private var pendingPlaybackQueue: [WalkTalkEarEvent] = []
    private var isProcessingPlaybackQueue = false
    private var playedEventIds: Set<String> = []

    override private init() {
        self.selectedInputId = UserDefaults.standard.string(forKey: "macWalkTalkSelectedInputV1") ?? "auto"
        let savedMode = UserDefaults.standard.string(forKey: "macWalkTalkTriggerModeV1") ?? MicTriggerMode.autoVAD.rawValue
        self.triggerMode = MicTriggerMode(rawValue: savedMode) ?? .autoVAD
        let savedPause = UserDefaults.standard.double(forKey: "macWalkTalkPauseSecondsV1")
        self.pauseWindowSeconds = savedPause >= 1.2 ? savedPause : 2.2
        self.preferredLanguage = UserDefaults.standard.string(forKey: "macWalkTalkLanguageV1") ?? "auto"
        super.init()
        fallbackSynthesizer.delegate = self
        refreshAudioDevices()
    }

    // MARK: - Public Lifecycle

    func startMacSession() async {
        guard !isLiveOnMac && phase != .warmingUp else { return }
        errorBanner = nil
        phase = .warmingUp

        let granted = await requestMicrophonePermission()
        guard granted else {
            phase = .inactive
            errorBanner = "Allow Microphone access for \(ProductName.notchApp) in System Settings -> Privacy & Security -> Microphone."
            return
        }

        // Avoid competing with Orbit wake-word listener while Walk-and-Talk is live on Mac
        if VoiceWakeManager.shared.phase != .idle {
            VoiceWakeManager.shared.cancelSession(playSound: false)
        }

        refreshAudioDevices()
        isLiveOnMac = true
        isMicMuted = false
        startCaptureEngine()
        MacWalkTalkEarconPlayer.play(.listenOpen)

        WalkAndTalkEngine.shared.setSessionLanguage(preferredLanguage)
        _ = await WalkAndTalkEngine.shared.startSession(
            preferredLanguage: preferredLanguage,
            announceGreeting: true
        )
        await WalkAndTalkEngine.shared.refreshLocalModelsTelemetry()

        if phase == .warmingUp {
            phase = isMicMuted ? .muted : .listeningStandby
        }
        processPlaybackQueueIfNeeded()
    }

    func stopMacSession() {
        cancelActiveRecordingFile()
        stopCaptureEngine()
        stopAllPlayback()
        pendingPlaybackQueue.removeAll()

        let wasLive = isLiveOnMac
        isLiveOnMac = false
        isMicMuted = false
        phase = .inactive
        micLevel = 0
        silenceProgress = 0
        recordingElapsedSeconds = 0

        if wasLive {
            _ = WalkAndTalkEngine.shared.stopSession(keepIfMacLocalLive: false)
        }
    }

    func handlePrimaryOrbAction() {
        if !isLiveOnMac {
            Task { await startMacSession() }
            return
        }

        switch phase {
        case .speaking:
            interruptSpeechAndListen()
        case .recordingSpeech:
            finalizeAndDispatchCurrentRecording()
        case .muted:
            toggleMute()
        case .listeningStandby:
            beginManualRecording()
        case .warmingUp, .dispatching, .inactive:
            break
        }
    }

    func toggleMute() {
        guard isLiveOnMac else { return }
        isMicMuted.toggle()
        if isMicMuted {
            cancelActiveRecordingFile()
            phase = (audioPlayer?.isPlaying == true || fallbackSynthesizer.isSpeaking) ? .speaking : .muted
            MacWalkTalkEarconPlayer.play(.muted)
        } else {
            playbackCooldownUntil = Date().addingTimeInterval(0.25)
            if phase == .muted {
                phase = .listeningStandby
            }
            MacWalkTalkEarconPlayer.play(.listenOpen)
        }
    }

    func sendTypedTurn(_ rawText: String) async {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !isLiveOnMac {
            await startMacSession()
        }
        phase = .dispatching
        errorBanner = nil
        let res = await WalkAndTalkEngine.shared.processTextTurn(text: trimmed, languageHint: preferredLanguage)
        if (res["ok"] as? Bool) != true, let err = res["error"] as? String {
            errorBanner = err
        }
        restorePostTurnPhase()
        processPlaybackQueueIfNeeded()
    }

    func requestSpokenStatusSummary() {
        let prompt = (preferredLanguage == "ru") ? "Какой статус задач?" : "What's the status?"
        Task { await sendTypedTurn(prompt) }
    }

    func enqueueMacEarEvent(_ event: WalkTalkEarEvent) {
        guard isLiveOnMac, !event.spokenText.isEmpty, event.kind != .userTurn else { return }
        guard !playedEventIds.contains(event.id),
              !pendingPlaybackQueue.contains(where: { $0.id == event.id }) else { return }
        pendingPlaybackQueue.append(event)
        processPlaybackQueueIfNeeded()
    }

    func replayEvent(_ event: WalkTalkEarEvent) {
        guard !event.spokenText.isEmpty else { return }
        if !isLiveOnMac {
            // Allow one-off replay even if live mic is off
            Task { await playSingleEarEvent(event, managePhase: false) }
            return
        }
        playedEventIds.remove(event.id)
        pendingPlaybackQueue.insert(event, at: 0)
        processPlaybackQueueIfNeeded()
    }

    // MARK: - CoreAudio Device Discovery & Selection

    func refreshAudioDevices() {
        let candidates = Self.discoverNonContinuityInputs()
        var opts: [MacAudioInputOption] = [
            MacAudioInputOption(
                id: "auto",
                deviceID: nil,
                name: "Auto (Keep AirPods Stereo)",
                isBuiltIn: true
            )
        ]
        opts.append(contentsOf: candidates)
        self.availableInputs = opts
        self.activeOutputName = Self.readDefaultOutputDeviceName() ?? "Mac Speakers"

        if !opts.contains(where: { $0.id == selectedInputId }) {
            selectedInputId = "auto"
        }
    }

    private func resolveTargetInputDevice() -> MacAudioInputOption? {
        let candidates = Self.discoverNonContinuityInputs()
        if selectedInputId != "auto",
           let explicit = candidates.first(where: { $0.id == selectedInputId }) {
            return explicit
        }
        let lidClosed = Self.isMacClamshellClosed()
        if !lidClosed, let builtIn = candidates.first(where: { $0.isBuiltIn }) {
            return builtIn
        }
        if let external = candidates.first(where: { !$0.isBuiltIn }) {
            return external
        }
        return candidates.first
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

    nonisolated private static func readDefaultOutputDeviceName() -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devId: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devId) == noErr,
              devId != 0 else {
            return nil
        }
        return readDeviceName(devId)
    }

    nonisolated private static func readDeviceName(_ dev: AudioDeviceID) -> String? {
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
        guard status == noErr else { return nil }
        return unmanagedName?.takeRetainedValue() as String?
    }

    nonisolated private static func discoverNonContinuityInputs() -> [MacAudioInputOption] {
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

        var result: [MacAudioInputOption] = []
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

            let name = readDeviceName(dev) ?? "Microphone \(dev)"
            let lower = name.lowercased()
            let isContinuity = transport == 0x63637764 || lower.contains("iphone") || lower.contains("continuity")
            if isContinuity { continue }

            result.append(
                MacAudioInputOption(
                    id: "\(dev)",
                    deviceID: dev,
                    name: name,
                    isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn
                )
            )
        }
        return result
    }

    // MARK: - Live AVAudioEngine + 1.0s Pre-Roll VAD Capture

    private func restartCaptureEngine() {
        cancelActiveRecordingFile()
        stopCaptureEngine()
        if isLiveOnMac {
            startCaptureEngine()
        }
    }

    private func startCaptureEngine() {
        stopCaptureEngine()
        refreshAudioDevices()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if let chosen = resolveTargetInputDevice(),
           let devIdVal = chosen.deviceID,
           let audioUnit = inputNode.audioUnit {
            var devId = devIdVal
            let err = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devId,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            activeInputName = (err == noErr) ? chosen.name : "Default Microphone"
        } else {
            activeInputName = "Default Microphone"
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            errorBanner = "No active audio input channel available on Mac."
            return
        }

        guard let desiredFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let localConverter = AVAudioConverter(from: hwFormat, to: desiredFormat) else {
            errorBanner = "Failed to configure 16kHz audio converter."
            return
        }

        self.targetFormat = desiredFormat
        self.preRollBuffers.removeAll()
        self.consecutiveSpeechFrames = 0

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let converted = Self.convertTo16kMono(
                buffer: buffer,
                converter: localConverter,
                outFormat: desiredFormat
            ) else { return }
            let rms = Self.computeRMS(buffer: converted)
            Task { @MainActor [weak self] in
                self?.processCaptured16kBuffer(converted, rms: rms)
            }
        }

        do {
            engine.prepare()
            try engine.start()
            self.audioEngine = engine
        } catch {
            errorBanner = "Microphone start error: \(error.localizedDescription)"
        }
    }

    private func stopCaptureEngine() {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        preRollBuffers.removeAll()
    }

    nonisolated private static func convertTo16kMono(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        outFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(max(1, Int(Double(buffer.frameLength) * ratio) + 32))
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
            return nil
        }

        var consumed = false
        var convError: NSError?
        let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, outBuffer.frameLength > 0 else { return nil }
        return outBuffer
    }

    nonisolated private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            let s = channel[i]
            sum += s * s
        }
        return sqrt(sum / Float(count))
    }

    private func processCaptured16kBuffer(_ buffer: AVAudioPCMBuffer, rms: Float) {
        guard isLiveOnMac else { return }

        let now = Date()
        if isMicMuted || phase == .speaking || phase == .dispatching || phase == .warmingUp || now < playbackCooldownUntil {
            micLevel = micLevel * 0.7
            return
        }

        let normalized = min(1.0, max(0.0, CGFloat((rms - 0.0035) / 0.08)))
        micLevel = micLevel * 0.55 + normalized * 0.45

        let speechThreshold = max(0.015, min(0.052, noiseFloorRMS * 2.7))
        let isVoiceFrame = rms >= speechThreshold

        if phase == .listeningStandby {
            appendPreRollBuffer(buffer)

            if !isVoiceFrame {
                noiseFloorRMS = noiseFloorRMS * 0.96 + rms * 0.04
                consecutiveSpeechFrames = max(0, consecutiveSpeechFrames - 1)
            } else if triggerMode == .autoVAD {
                consecutiveSpeechFrames += 1
                if consecutiveSpeechFrames >= 3 {
                    beginActiveUtteranceFile(flushingPreRoll: true)
                }
            }
        } else if phase == .recordingSpeech {
            if let file = activeOutputFile {
                try? file.write(from: buffer)
            }

            let elapsed = now.timeIntervalSince(recordingStartedAt)
            recordingElapsedSeconds = elapsed

            if isVoiceFrame {
                lastVoiceDetectedAt = now
                silenceProgress = 0
            } else {
                let quietDuration = now.timeIntervalSince(lastVoiceDetectedAt)
                let effectiveLimit = (triggerMode == .pushToTalk) ? max(pauseWindowSeconds, 3.4) : pauseWindowSeconds
                silenceProgress = min(1.0, max(0.0, quietDuration / effectiveLimit))

                if (elapsed >= 0.70 && quietDuration >= effectiveLimit) || elapsed >= 95.0 {
                    finalizeAndDispatchCurrentRecording()
                }
            }
        }
    }

    private func appendPreRollBuffer(_ buffer: AVAudioPCMBuffer) {
        preRollBuffers.append(buffer)
        var total: AVAudioFrameCount = preRollBuffers.reduce(0) { $0 + $1.frameLength }
        while total > maxPreRollFrames && preRollBuffers.count > 1 {
            let removed = preRollBuffers.removeFirst()
            total -= removed.frameLength
        }
    }

    private func beginManualRecording() {
        guard isLiveOnMac else { return }
        if isMicMuted { isMicMuted = false }
        beginActiveUtteranceFile(flushingPreRoll: true)
    }

    private func beginActiveUtteranceFile(flushingPreRoll: Bool) {
        guard activeOutputFile == nil, let fmt = targetFormat else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy_mac_walktalk_\(UUID().uuidString).wav")

        do {
            let outFile = try AVAudioFile(
                forWriting: url,
                settings: fmt.settings,
                commonFormat: fmt.commonFormat,
                interleaved: fmt.isInterleaved
            )
            if flushingPreRoll {
                for pre in preRollBuffers {
                    try? outFile.write(from: pre)
                }
                preRollBuffers.removeAll()
            }
            activeOutputFile = outFile
            activeRecordingURL = url
            let now = Date()
            recordingStartedAt = now
            lastVoiceDetectedAt = now
            recordingElapsedSeconds = 0
            silenceProgress = 0
            consecutiveSpeechFrames = 0
            phase = .recordingSpeech
        } catch {
            errorBanner = "Audio capture file error: \(error.localizedDescription)"
        }
    }

    private func cancelActiveRecordingFile() {
        activeOutputFile = nil
        if let url = activeRecordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        activeRecordingURL = nil
        silenceProgress = 0
        recordingElapsedSeconds = 0
        consecutiveSpeechFrames = 0
    }

    private func finalizeAndDispatchCurrentRecording() {
        guard phase == .recordingSpeech else { return }
        let duration = Date().timeIntervalSince(recordingStartedAt)
        let url = activeRecordingURL
        activeOutputFile = nil
        activeRecordingURL = nil
        silenceProgress = 0
        recordingElapsedSeconds = 0
        consecutiveSpeechFrames = 0
        micLevel = 0

        guard let url,
              FileManager.default.fileExists(atPath: url.path),
              duration >= 0.45 else {
            if let url { try? FileManager.default.removeItem(at: url) }
            restorePostTurnPhase()
            return
        }

        phase = .dispatching
        errorBanner = nil
        MacWalkTalkEarconPlayer.play(.turnCaptured)

        Task { @MainActor [weak self] in
            guard let self else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            defer { try? FileManager.default.removeItem(at: url) }

            let res = await WalkAndTalkEngine.shared.processVoiceTurn(
                audioURL: url,
                languageHint: self.preferredLanguage
            )
            if (res["ok"] as? Bool) != true {
                let errText = (res["error"] as? String) ?? ""
                if !errText.lowercased().contains("no speech") {
                    self.errorBanner = errText.isEmpty ? "Speech not recognized" : errText
                }
            }
            self.restorePostTurnPhase()
            self.processPlaybackQueueIfNeeded()
        }
    }

    private func restorePostTurnPhase() {
        guard isLiveOnMac else {
            phase = .inactive
            return
        }
        if audioPlayer?.isPlaying == true || fallbackSynthesizer.isSpeaking {
            phase = .speaking
        } else {
            phase = isMicMuted ? .muted : .listeningStandby
        }
    }

    // MARK: - Echo-Free Mac Neural TTS Playback Queue

    private func processPlaybackQueueIfNeeded() {
        guard isLiveOnMac, !isProcessingPlaybackQueue else { return }
        guard phase != .recordingSpeech && phase != .dispatching else { return }
        guard !pendingPlaybackQueue.isEmpty else { return }

        isProcessingPlaybackQueue = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isProcessingPlaybackQueue = false
                self.playbackCooldownUntil = Date().addingTimeInterval(0.45)
                self.restorePostTurnPhase()
            }

            while !self.pendingPlaybackQueue.isEmpty && self.isLiveOnMac {
                if self.phase == .recordingSpeech || self.phase == .dispatching {
                    break
                }
                let nextEvent = self.pendingPlaybackQueue.removeFirst()
                self.playedEventIds.insert(nextEvent.id)
                await self.playSingleEarEvent(nextEvent, managePhase: true)
            }
        }
    }

    private func playSingleEarEvent(_ event: WalkTalkEarEvent, managePhase: Bool) async {
        guard !event.spokenText.isEmpty else { return }
        if managePhase {
            phase = .speaking
        }

        switch event.kind {
        case .workerCompleted:
            MacWalkTalkEarconPlayer.play(.workerDone)
            try? await Task.sleep(nanoseconds: 190_000_000)
        case .workerWaiting, .workerError:
            MacWalkTalkEarconPlayer.play(.workerWaiting)
            try? await Task.sleep(nanoseconds: 210_000_000)
        default:
            break
        }

        if let data = event.audioData, !data.isEmpty {
            let played = await playAudioDataAsync(data)
            if played { return }
        }

        // Local macOS speech synthesizer fallback
        let utterance = AVSpeechUtterance(string: event.spokenText)
        let localeCode = event.language.lowercased().hasPrefix("ru") ? "ru-RU" : "en-US"
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == localeCode }
        utterance.voice = voices.sorted { $0.quality.rawValue > $1.quality.rawValue }.first
            ?? AVSpeechSynthesisVoice(language: localeCode)
        utterance.rate = 0.52
        fallbackSynthesizer.speak(utterance)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.playbackContinuation = cont
        }
    }

    private func playAudioDataAsync(_ data: Data) async -> Bool {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.volume = 1.0
            player.prepareToPlay()
            guard player.play() else { return false }
            self.audioPlayer = player
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.playbackContinuation = cont
            }
            return true
        } catch {
            return false
        }
    }

    private func interruptSpeechAndListen() {
        stopAllPlayback()
        pendingPlaybackQueue.removeAll()
        playbackCooldownUntil = Date().addingTimeInterval(0.20)
        if isMicMuted { isMicMuted = false }
        phase = .listeningStandby
        beginManualRecording()
    }

    private func stopAllPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        if fallbackSynthesizer.isSpeaking {
            fallbackSynthesizer.stopSpeaking(at: .immediate)
        }
        if let cont = playbackContinuation {
            playbackContinuation = nil
            cont.resume()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.audioPlayer === player {
                self.audioPlayer = nil
                if let cont = self.playbackContinuation {
                    self.playbackContinuation = nil
                    cont.resume()
                }
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            if let cont = self?.playbackContinuation {
                self?.playbackContinuation = nil
                cont.resume()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            if let cont = self?.playbackContinuation {
                self?.playbackContinuation = nil
                cont.resume()
            }
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        @unknown default:
            return false
        }
    }
}

// MARK: - Isolated Compact HUD Drawer Header Button

struct MacWalkTalkHUDHeaderButton: View {
    @ObservedObject var controller = MacWalkAndTalkSessionController.shared
    @ObservedObject var engine = WalkAndTalkEngine.shared

    private var isActive: Bool {
        controller.isLiveOnMac || engine.isSessionActive
    }

    var body: some View {
        Button {
            MacWalkAndTalkWindowController.shared.show(autoStart: false)
        } label: {
            Image(systemName: "headphones")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(
                    isActive
                        ? Color(red: 0.22, green: 0.90, blue: 0.56)
                        : Color.white.opacity(0.48)
                )
                .frame(width: 17, height: 17)
                .background(
                    isActive
                        ? Color(red: 0.20, green: 0.85, blue: 0.54).opacity(0.24)
                        : Color.white.opacity(0.08)
                )
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .help(
            controller.isLiveOnMac
                ? "Walk-and-Talk Dispatcher (Live on Mac — click to open)"
                : "Open Walk-and-Talk Dispatcher (dictate 3-4 ideas & hear updates)"
        )
    }
}

// MARK: - macOS Walk-and-Talk Cockpit Window Controller

@MainActor
final class MacWalkAndTalkWindowController {
    static let shared = MacWalkAndTalkWindowController()

    private var window: NSWindow?
    private var keyMonitor: Any?
    var isPinnedOnTop: Bool = true {
        didSet {
            window?.level = isPinnedOnTop ? .floating : .normal
        }
    }

    private init() {}

    func show(autoStart: Bool = false) {
        MacWalkAndTalkSessionController.shared.refreshAudioDevices()
        Task { await WalkAndTalkEngine.shared.refreshLocalModelsTelemetry() }

        if let existing = window {
            existing.level = isPinnedOnTop ? .floating : .normal
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if autoStart && !MacWalkAndTalkSessionController.shared.isLiveOnMac {
                Task { await MacWalkAndTalkSessionController.shared.startMacSession() }
            }
            return
        }

        let hosting = NSHostingController(rootView: MacWalkAndTalkCockpitView())
        let win = NSWindow(contentViewController: hosting)
        win.title = "Walk & Talk Dispatcher"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.backgroundColor = NSColor(red: 0.055, green: 0.060, blue: 0.075, alpha: 1.0)
        win.minSize = NSSize(width: 400, height: 520)
        win.setContentSize(NSSize(width: 450, height: 650))
        win.center()
        win.level = isPinnedOnTop ? .floating : .normal
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win

        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                // Ignore Space when typing inside a text field
                if let responder = win.firstResponder, responder is NSTextView {
                    return event
                }
                if event.keyCode == 49 && event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                    MacWalkAndTalkSessionController.shared.handlePrimaryOrbAction()
                    return nil
                }
                return event
            }
        }

        if autoStart && !MacWalkAndTalkSessionController.shared.isLiveOnMac {
            Task { await MacWalkAndTalkSessionController.shared.startMacSession() }
        }
    }
}

// MARK: - macOS Walk-and-Talk Cockpit SwiftUI View

struct MacWalkAndTalkCockpitView: View {
    @ObservedObject var controller = MacWalkAndTalkSessionController.shared
    @ObservedObject var engine = WalkAndTalkEngine.shared
    @ObservedObject var monitor = AntigravityMonitor.shared

    @State private var isPinnedOnTop: Bool = MacWalkAndTalkWindowController.shared.isPinnedOnTop
    @State private var quickTextDraft: String = ""
    @FocusState private var isTextFieldFocused: Bool

    private let bg = Color(red: 0.055, green: 0.060, blue: 0.075)
    private let surface = Color(red: 0.098, green: 0.108, blue: 0.132)
    private let surfaceElevated = Color(red: 0.132, green: 0.145, blue: 0.175)
    private let border = Color.white.opacity(0.08)

    private var orbColor: Color {
        switch controller.phase {
        case .inactive:
            return Color(red: 0.28, green: 0.68, blue: 1.0)
        case .warmingUp, .dispatching:
            return Color(red: 0.72, green: 0.48, blue: 1.0)
        case .listeningStandby:
            return Color(red: 0.22, green: 0.84, blue: 0.60)
        case .recordingSpeech:
            return Color(red: 0.16, green: 0.94, blue: 0.56)
        case .speaking:
            return Color(red: 0.30, green: 0.74, blue: 1.0)
        case .muted:
            return Color.orange
        }
    }

    private var orbIcon: String {
        switch controller.phase {
        case .inactive: return "headphones"
        case .warmingUp, .dispatching: return "sparkles"
        case .listeningStandby: return controller.triggerMode == .pushToTalk ? "cursorarrow.click.2" : "waveform"
        case .recordingSpeech: return "arrow.up.circle.fill"
        case .speaking: return "speaker.wave.3.fill"
        case .muted: return "mic.slash.fill"
        }
    }

    private var orbHintText: String {
        switch controller.phase {
        case .inactive:
            return "Click orb to start live Mac & AirPods voice dispatcher"
        case .warmingUp:
            return "Warming up Whisper Large-v3-Turbo & local neural TTS..."
        case .listeningStandby:
            return controller.triggerMode == .autoVAD
                ? "Speak 3-4 ideas naturally · Click orb to force-record"
                : "Click orb to speak your batch of ideas"
        case .recordingSpeech:
            return String(format: "Recording %.0fs · Pause %.1fs or click orb to send now", controller.recordingElapsedSeconds, controller.pauseWindowSeconds)
        case .dispatching:
            return "Transcribing & dispatching background workers in Antigravity..."
        case .speaking:
            return "Click orb to interrupt speech & reply immediately"
        case .muted:
            return "Mic muted · Worker completion & question ear-briefs stay active"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
                .padding(.top, 24)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 14) {
                    modelsCard

                    if let err = controller.errorBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                            Spacer()
                            if err.contains("System Settings") {
                                Button("Open Settings") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.15))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.35), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    orbSection

                    controlsSection

                    if !engine.tasks.isEmpty {
                        dispatchedWorkersSection
                    }

                    liveFeedSection
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }

            Divider().overlay(border)

            bottomComposerBar
        }
        .background(bg)
        .preferredColorScheme(.dark)
    }

    private var topToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "headphones")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(orbColor)
                Text("\(controller.activeOutputName) · \(controller.activeInputName)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(surface)
            .overlay(Capsule().stroke(border, lineWidth: 1))
            .clipShape(Capsule())

            Spacer()

            Button {
                isPinnedOnTop.toggle()
                MacWalkAndTalkWindowController.shared.isPinnedOnTop = isPinnedOnTop
            } label: {
                Image(systemName: isPinnedOnTop ? "pin.fill" : "pin.slash")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isPinnedOnTop ? Color(red: 0.34, green: 0.76, blue: 1.0) : .white.opacity(0.55))
                    .frame(width: 26, height: 26)
                    .background(surface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isPinnedOnTop ? "Pinned above windows" : "Pin window on top")

            if controller.isLiveOnMac {
                Button {
                    controller.stopMacSession()
                } label: {
                    Text("End")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Color.red.opacity(0.78))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Stop Walk-and-Talk and release Mac microphone")
            }
        }
    }

    private var modelsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.daemonReady ? Color.green : Color.orange)
                    .frame(width: 6.5, height: 6.5)
                Text("100% LOCAL APPLE SILICON ENGINE")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if !engine.lastLatencySummary.isEmpty {
                    Text(engine.lastLatencySummary)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.24, green: 0.88, blue: 0.58))
                }
            }

            HStack(spacing: 6) {
                modelPill(icon: "waveform", label: engine.activeSTTModel)
                modelPill(icon: "cpu", label: engine.activeLLMModel)
                modelPill(icon: "speaker.wave.2.fill", label: engine.activeTTSModel)
            }
        }
        .padding(10)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 11))
    }

    private func modelPill(icon: String, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.34, green: 0.74, blue: 1.0))
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(surfaceElevated)
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private var orbSection: some View {
        VStack(spacing: 10) {
            Button {
                controller.handlePrimaryOrbAction()
            } label: {
                ZStack {
                    Circle()
                        .fill(orbColor.opacity(0.11))
                        .frame(
                            width: 146 + controller.micLevel * 38,
                            height: 146 + controller.micLevel * 38
                        )
                        .animation(.easeOut(duration: 0.12), value: controller.micLevel)

                    Circle()
                        .stroke(orbColor.opacity(0.22), lineWidth: 3)
                        .frame(width: 134, height: 134)

                    if controller.phase == .recordingSpeech && controller.silenceProgress > 0.02 {
                        Circle()
                            .trim(from: 0, to: controller.silenceProgress)
                            .stroke(orbColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 134, height: 134)
                    }

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [orbColor.opacity(0.92), orbColor.opacity(0.58)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 114, height: 114)
                        .shadow(color: orbColor.opacity(0.36), radius: 16, y: 5)

                    VStack(spacing: 5) {
                        if controller.phase == .warmingUp || controller.phase == .dispatching {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: orbIcon)
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        Text(controller.isLiveOnMac ? (controller.phase == .recordingSpeech ? "Send Now" : controller.phase.statusLabel) : "Start on Mac")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.95))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 8)
                    }
                }
                .frame(height: 174)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(orbHintText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.60))
                .multilineTextAlignment(.center)
        }
    }

    private var controlsSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(MacWalkAndTalkSessionController.MicTriggerMode.allCases) { mode in
                        Button(mode.label) { controller.triggerMode = mode }
                    }
                } label: {
                    chipLabel(icon: "waveform.badge.mic", text: controller.triggerMode.label)
                }
                .menuStyle(.borderlessButton)

                Menu {
                    Button("Fast (1.6s pause)") { controller.pauseWindowSeconds = 1.6 }
                    Button("Balanced (2.2s pause)") { controller.pauseWindowSeconds = 2.2 }
                    Button("Long Thought (3.0s pause)") { controller.pauseWindowSeconds = 3.0 }
                } label: {
                    chipLabel(icon: "timer", text: String(format: "%.1fs pause", controller.pauseWindowSeconds))
                }
                .menuStyle(.borderlessButton)

                Menu {
                    Button("Auto (RU / EN)") { controller.preferredLanguage = "auto" }
                    Button("English") { controller.preferredLanguage = "en" }
                    Button("Russian") { controller.preferredLanguage = "ru" }
                } label: {
                    chipLabel(icon: "globe", text: controller.preferredLanguage == "auto" ? "Auto RU/EN" : controller.preferredLanguage.uppercased())
                }
                .menuStyle(.borderlessButton)

                if controller.isLiveOnMac {
                    Button {
                        controller.toggleMute()
                    } label: {
                        Image(systemName: controller.isMicMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(controller.isMicMuted ? .orange : .white)
                            .frame(width: 32, height: 30)
                            .background(controller.isMicMuted ? Color.orange.opacity(0.18) : surface)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .help(controller.isMicMuted ? "Unmute microphone" : "Mute microphone")
                }
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(controller.availableInputs) { opt in
                        Button(opt.name) {
                            controller.selectedInputId = opt.id
                        }
                    }
                } label: {
                    chipLabel(
                        icon: "mic",
                        text: controller.availableInputs.first(where: { $0.id == controller.selectedInputId })?.name ?? "Auto Mic"
                    )
                }
                .menuStyle(.borderlessButton)

                Button {
                    controller.requestSpokenStatusSummary()
                } label: {
                    chipLabel(
                        icon: "ear.badge.waveform",
                        text: "Status (\(monitor.activeCount) active · \(monitor.waitingCount) waiting)"
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func chipLabel(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.34, green: 0.76, blue: 1.0))
            Text(text)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .frame(maxWidth: .infinity)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var dispatchedWorkersSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("DISPATCHED WORKERS (\(engine.tasks.count))")
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(.white.opacity(0.55))

            VStack(spacing: 6) {
                ForEach(engine.tasks.prefix(10)) { task in
                    Button {
                        openChatInDesktop(chatId: task.chatId, projectId: task.projectId)
                    } label: {
                        HStack(spacing: 9) {
                            Circle()
                                .fill(colorForStatus(task.status))
                                .frame(width: 8, height: 8)

                            VStack(alignment: .leading, spacing: 1.5) {
                                HStack(spacing: 6) {
                                    Text(task.projectName)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(Color(red: 0.36, green: 0.76, blue: 1.0))
                                    Text(task.shortTitle)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                }
                                Text(task.statusDetail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(labelForStatus(task.status))
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(colorForStatus(task.status))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(colorForStatus(task.status).opacity(0.15))
                                .clipShape(Capsule())
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(surface)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func colorForStatus(_ status: WalkTalkTaskStatus) -> Color {
        switch status {
        case .completed: return Color(red: 0.22, green: 0.86, blue: 0.48)
        case .waiting: return .orange
        case .error: return Color(red: 0.96, green: 0.34, blue: 0.34)
        case .running: return Color(red: 0.30, green: 0.72, blue: 1.0)
        case .launching, .queued: return Color(red: 0.74, green: 0.54, blue: 1.0)
        }
    }

    private func labelForStatus(_ status: WalkTalkTaskStatus) -> String {
        switch status {
        case .completed: return "Done"
        case .waiting: return "Decision"
        case .error: return "Error"
        case .running: return "Running"
        case .launching: return "Starting"
        case .queued: return "Queued"
        }
    }

    private var liveFeedSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("LIVE VOICE CHANNEL")
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(.white.opacity(0.55))

            if engine.recentEvents.isEmpty {
                VStack(spacing: 5) {
                    Text("Dictate 3-4 tasks in one breath right on your Mac")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("Example: \"First, in systemblocks fix mobile landing scroll. Second, in social-media draft a post about local MLX voice. Third, in antigravity-remote check 7-day analytics.\"")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.52))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(13)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 11))
            } else {
                VStack(spacing: 7) {
                    ForEach(engine.recentEvents.suffix(18).reversed()) { ev in
                        eventCard(ev)
                    }
                }
            }
        }
    }

    private func eventCard(_ ev: WalkTalkEarEvent) -> some View {
        let isUser = (ev.kind == .userTurn)
        let tint: Color = {
            switch ev.kind {
            case .workerCompleted: return Color(red: 0.22, green: 0.86, blue: 0.48)
            case .workerWaiting: return .orange
            case .workerError: return Color(red: 0.96, green: 0.34, blue: 0.34)
            case .userTurn: return Color(red: 0.30, green: 0.72, blue: 1.0)
            default: return Color(red: 0.72, green: 0.54, blue: 1.0)
            }
        }()

        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: isUser ? "person.wave.2.fill" : iconForEvent(ev.kind))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(tint.opacity(0.16))
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(isUser ? "You" : ev.projectName)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(tint)
                    Spacer()

                    if !isUser && !ev.spokenText.isEmpty {
                        Button {
                            controller.replayEvent(ev)
                        } label: {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.7))
                                .padding(4)
                                .background(Color.white.opacity(0.08))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Replay voice brief")
                    }

                    if !ev.chatId.isEmpty {
                        Button {
                            openChatInDesktop(chatId: ev.chatId, projectId: ev.projectId)
                        } label: {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(4)
                                .background(Color.white.opacity(0.08))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Open conversation in Antigravity Desktop")
                    }
                }

                Text(ev.subtitleText.isEmpty ? ev.spokenText : ev.subtitleText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.92))
                    .textSelection(.enabled)

                if !ev.options.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(ev.options.prefix(3).enumerated()), id: \.offset) { idx, opt in
                            Button {
                                Task { await controller.sendTypedTurn("Option \(idx + 1): \(opt)") }
                            } label: {
                                Text("\(idx + 1). \(opt)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.orange.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(10)
        .background(isUser ? tint.opacity(0.10) : surface)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(isUser ? tint.opacity(0.28) : border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func iconForEvent(_ kind: WalkTalkEventKind) -> String {
        switch kind {
        case .workerCompleted: return "checkmark.circle.fill"
        case .workerWaiting: return "questionmark.bubble.fill"
        case .workerError: return "exclamationmark.triangle.fill"
        default: return "headphones"
        }
    }

    private var bottomComposerBar: some View {
        HStack(spacing: 8) {
            TextField("Or type 3-4 ideas / decision right here...", text: $quickTextDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .focused($isTextFieldFocused)
                .onSubmit {
                    submitTextDraft()
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 9))

            Button {
                submitTextDraft()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(quickTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .white.opacity(0.25) : orbColor)
            }
            .buttonStyle(.plain)
            .disabled(quickTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(bg)
    }

    private func submitTextDraft() {
        let trimmed = quickTextDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        quickTextDraft = ""
        Task { await controller.sendTypedTurn(trimmed) }
    }

    private func openChatInDesktop(chatId: String, projectId: String) {
        guard !chatId.isEmpty else { return }
        if let live = monitor.items.first(where: { $0.id == chatId }) {
            monitor.activateConversation(live)
        } else {
            let stub = ChatActivity(
                id: chatId,
                title: "",
                projectName: "",
                projectId: projectId,
                workspacePath: nil,
                stepCount: 0,
                activeSubagents: 0,
                currentAction: "",
                actionIcon: "",
                phase: .running,
                startedAt: nil,
                lastModifiedAt: Date(),
                appDataDir: ""
            )
            monitor.activateConversation(stub)
        }
    }
}
