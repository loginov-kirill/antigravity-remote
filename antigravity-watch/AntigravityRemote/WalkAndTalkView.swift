import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

// MARK: - Walk-and-Talk Client Models

struct WalkTalkClientTask: Identifiable, Equatable, Codable {
    let id: String
    let chatId: String
    let projectId: String
    let projectName: String
    let shortTitle: String
    let prompt: String
    let status: String
    let statusDetail: String
    let createdAt: String
    let updatedAt: String
}

struct WalkTalkClientEvent: Identifiable, Equatable, Codable {
    let id: String
    let seq: Int64
    let kind: String
    let chatId: String
    let projectId: String
    let projectName: String
    let spokenText: String
    let subtitleText: String
    let options: [String]
    let language: String
    let hasAudio: Bool
    let audioMimeType: String
    let audioBase64: String?
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, seq, kind, chatId, projectId, projectName
        case spokenText, subtitleText, options, language
        case hasAudio, audioMimeType, audioBase64, createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.seq = try c.decodeIfPresent(Int64.self, forKey: .seq) ?? 0
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "dispatcherReply"
        self.chatId = try c.decodeIfPresent(String.self, forKey: .chatId) ?? ""
        self.projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "Dispatcher"
        self.spokenText = try c.decodeIfPresent(String.self, forKey: .spokenText) ?? ""
        self.subtitleText = try c.decodeIfPresent(String.self, forKey: .subtitleText) ?? ""
        self.options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.hasAudio = try c.decodeIfPresent(Bool.self, forKey: .hasAudio) ?? false
        self.audioMimeType = try c.decodeIfPresent(String.self, forKey: .audioMimeType) ?? "audio/mp4"
        self.audioBase64 = try c.decodeIfPresent(String.self, forKey: .audioBase64)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

struct WalkTalkModelsInfo: Equatable, Codable {
    var daemonReady: Bool = false
    var stt: String = "whisper-large-v3-turbo (MLX)"
    var tts: String = "Qwen3-TTS-0.6B (MLX)"
    var llm: String = "qwen3.5-fast (Ollama)"

    enum CodingKeys: String, CodingKey {
        case daemonReady, stt, tts, llm
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.daemonReady = try c.decodeIfPresent(Bool.self, forKey: .daemonReady) ?? false
        self.stt = try c.decodeIfPresent(String.self, forKey: .stt) ?? "whisper-large-v3-turbo (MLX)"
        self.tts = try c.decodeIfPresent(String.self, forKey: .tts) ?? "Qwen3-TTS-0.6B (MLX)"
        self.llm = try c.decodeIfPresent(String.self, forKey: .llm) ?? "qwen3.5-fast (Ollama)"
    }
}

private struct WalkTalkStateResponse: Codable {
    let ok: Bool
    let isActive: Bool?
    let sessionId: String?
    let isDispatchingWorkers: Bool?
    let latestSeq: Int64?
    let models: WalkTalkModelsInfo?
    let tasks: [WalkTalkClientTask]?
    let events: [WalkTalkClientEvent]?
}

private struct WalkTalkTurnResponse: Codable {
    let ok: Bool
    let error: String?
    let transcript: String?
    let language: String?
    let replyText: String?
    let event: WalkTalkClientEvent?
    let latestSeq: Int64?
    let dispatchedCount: Int?
    let sttModel: String?
    let sttElapsedMs: Int?
    let llmModel: String?
    let ttsModel: String?
    let ttsElapsedMs: Int?
    let audioBase64: String?
    let audioMimeType: String?
    let tasks: [WalkTalkClientTask]?
}

// MARK: - Subtle AirPods Harmonic Earcon Synthesizer (Zero External Audio Assets)

private enum WalkTalkEarconKind {
    case listenOpen
    case turnCaptured
    case workerDone
    case workerWaiting
    case muted
}

private enum WalkTalkEarconSynth {
    private static var cachedWAVs: [WalkTalkEarconKind: Data] = [:]

    static func wavData(for kind: WalkTalkEarconKind) -> Data {
        if let cached = cachedWAVs[kind] {
            return cached
        }
        let data: Data
        switch kind {
        case .listenOpen:
            data = makeTwoToneWAV(freq1: 523.25, dur1: 0.055, freq2: 783.99, dur2: 0.085, gain: 0.14)
        case .turnCaptured:
            data = makeTwoToneWAV(freq1: 659.25, dur1: 0.048, freq2: 880.00, dur2: 0.075, gain: 0.13)
        case .workerDone:
            data = makeTwoToneWAV(freq1: 587.33, dur1: 0.060, freq2: 880.00, dur2: 0.105, gain: 0.15)
        case .workerWaiting:
            data = makeTwoToneWAV(freq1: 739.99, dur1: 0.070, freq2: 587.33, dur2: 0.095, gain: 0.16)
        case .muted:
            data = makeTwoToneWAV(freq1: 493.88, dur1: 0.055, freq2: 369.99, dur2: 0.080, gain: 0.12)
        }
        cachedWAVs[kind] = data
        return data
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

// MARK: - Walk-and-Talk Pocket & AirPods Session Manager

@MainActor
final class WalkAndTalkSessionManager: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = WalkAndTalkSessionManager()

    enum Phase: Equatable {
        case inactive
        case connecting
        case listeningStandby
        case recordingSpeech
        case dispatching
        case speaking
        case muted

        var statusLabel: String {
            switch self {
            case .inactive: return "Offline"
            case .connecting: return "Warming up local models..."
            case .listeningStandby: return "Listening in AirPods"
            case .recordingSpeech: return "Hearing you..."
            case .dispatching: return "Dispatching ideas to Mac..."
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
            case .pushToTalk: return "Tap / Stem"
            }
        }
    }

    @Published var isCockpitPresented: Bool = false
    @Published private(set) var isSessionActive: Bool = false
    @Published private(set) var phase: Phase = .inactive
    @Published private(set) var micLevel: CGFloat = 0.0
    @Published private(set) var silenceProgress: Double = 0.0
    @Published private(set) var recordingElapsedSeconds: Double = 0.0
    @Published private(set) var audioRouteName: String = "iPhone"
    @Published private(set) var isHeadphonesConnected: Bool = false
    @Published private(set) var modelsInfo = WalkTalkModelsInfo()
    @Published private(set) var tasks: [WalkTalkClientTask] = []
    @Published private(set) var events: [WalkTalkClientEvent] = []
    @Published private(set) var lastLatencyBadge: String = ""
    @Published private(set) var errorBanner: String?

    @Published var triggerMode: MicTriggerMode {
        didSet {
            UserDefaults.standard.set(triggerMode.rawValue, forKey: "walkTalkTriggerModeV1")
            if isSessionActive && phase == .listeningStandby && triggerMode == .pushToTalk {
                silenceProgress = 0
            }
        }
    }

    @Published var pauseWindowSeconds: Double {
        didSet {
            UserDefaults.standard.set(pauseWindowSeconds, forKey: "walkTalkPauseSecondsV1")
        }
    }

    @Published var preferredLanguage: String {
        didSet {
            UserDefaults.standard.set(preferredLanguage, forKey: "walkTalkLanguageV1")
        }
    }

    @Published private(set) var isMicMuted: Bool = false

    // Audio Capture & VAD State
    private var audioEngine: AVAudioEngine?
    private var audioConverter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var activeOutputFile: AVAudioFile?
    private var activeRecordingURL: URL?
    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private let maxPreRollFrames: AVAudioFrameCount = 16_000 // 1.0s @ 16kHz

    private var noiseFloorRMS: Float = 0.006
    private var consecutiveSpeechFrames: Int = 0
    private var recordingStartedAt: Date = .distantPast
    private var lastVoiceDetectedAt: Date = .distantPast
    private var playbackCooldownUntil: Date = .distantPast

    // Playback Queue (Mac Neural TTS + iOS Neural Fallback)
    private var audioPlayer: AVAudioPlayer?
    private var earconPlayer: AVAudioPlayer?
    private let fallbackSynthesizer = AVSpeechSynthesizer()
    private var playbackContinuation: CheckedContinuation<Void, Never>?
    private var pendingPlaybackQueue: [WalkTalkClientEvent] = []
    private var isProcessingPlaybackQueue = false
    private var playedEventIds: Set<String> = []
    private var inlineAudioCache: [String: Data] = [:]

    // Sync & Remote Controls
    private var lastSyncedSeq: Int64 = 0
    private var syncPollTask: Task<Void, Never>?
    private var isPullingEvents = false
    private var didRegisterRemoteCommands = false

    override private init() {
        let savedMode = UserDefaults.standard.string(forKey: "walkTalkTriggerModeV1") ?? MicTriggerMode.autoVAD.rawValue
        self.triggerMode = MicTriggerMode(rawValue: savedMode) ?? .autoVAD
        let savedPause = UserDefaults.standard.double(forKey: "walkTalkPauseSecondsV1")
        self.pauseWindowSeconds = savedPause >= 1.2 ? savedPause : 2.2
        self.preferredLanguage = UserDefaults.standard.string(forKey: "walkTalkLanguageV1") ?? "auto"
        super.init()
        fallbackSynthesizer.delegate = self
        observeAudioSessionNotifications()
        refreshAudioRouteInfo()
    }

    // MARK: - Public Controls

    func openCockpitAndStartIfNeeded(autoStart: Bool = false) {
        isCockpitPresented = true
        if autoStart && !isSessionActive {
            Task { await startSession() }
        } else if isSessionActive {
            Task { await pullPendingEvents() }
        }
    }

    func startSession() async {
        guard !isSessionActive && phase != .connecting else { return }
        errorBanner = nil
        phase = .connecting

        let micGranted = await requestMicrophonePermission()
        guard micGranted else {
            phase = .inactive
            errorBanner = "Enable Microphone access in iPhone Settings for Walk & Talk."
            return
        }

        guard configureLiveAudioSession() else {
            phase = .inactive
            return
        }

        isSessionActive = true
        isMicMuted = false
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        registerLockScreenAndAirPodsControls()
        startCaptureEngineIfNeeded()
        playEarcon(.listenOpen)

        // Start Walk-and-Talk on Mac & pre-warm MLX Whisper Large-v3-Turbo + Qwen3-TTS + Ollama
        let bodyDict: [String: Any] = [
            "lang": preferredLanguage,
            "announce": true
        ]
        let bodyData = try? JSONSerialization.data(withJSONObject: bodyDict)
        if let data = await iOSBridgeClient.shared.performWalkTalkRequest(
            path: "/api/walk-talk/start",
            method: "POST",
            contentType: "application/json",
            body: bodyData,
            timeout: 22.0
        ), let decoded = try? JSONDecoder().decode(WalkTalkStateResponse.self, from: data), decoded.ok {
            applyStateResponse(decoded, enqueueNewAudio: true)
        } else {
            errorBanner = "Connected locally — waiting for Mac voice bridge..."
        }

        if phase == .connecting {
            phase = isMicMuted ? .muted : .listeningStandby
        }
        updateNowPlayingCard()
        startBackgroundSyncLoop()
    }

    func stopSession() {
        syncPollTask?.cancel()
        syncPollTask = nil
        cancelActiveRecordingFile()
        stopCaptureEngine()
        stopAllPlayback()
        pendingPlaybackQueue.removeAll()
        unregisterLockScreenAndAirPodsControls()

        let wasActive = isSessionActive
        isSessionActive = false
        isMicMuted = false
        phase = .inactive
        micLevel = 0
        silenceProgress = 0
        recordingElapsedSeconds = 0

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        if wasActive {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task {
                _ = await iOSBridgeClient.shared.performWalkTalkRequest(
                    path: "/api/walk-talk/stop",
                    method: "POST",
                    timeout: 6.0
                )
            }
            if UIApplication.shared.applicationState != .active {
                iOSBridgeClient.shared.handleEnterBackground()
            }
        }
    }

    /// Primary giant-orb / AirPods-stem action while walking without looking at the screen.
    func handlePrimaryOrbTap() {
        if !isSessionActive {
            Task { await startSession() }
            return
        }

        switch phase {
        case .speaking:
            // Interrupt TTS brief immediately so user can talk right away
            interruptCurrentSpeechAndListen()
        case .recordingSpeech:
            // Immediately finalize and dispatch the multi-idea utterance without waiting for silence timer
            finalizeAndDispatchCurrentRecording()
        case .muted:
            toggleMute()
        case .listeningStandby:
            if triggerMode == .pushToTalk {
                beginManualPushToTalkRecording()
            } else {
                beginManualPushToTalkRecording()
            }
        case .connecting, .dispatching, .inactive:
            break
        }
    }

    func toggleMute() {
        guard isSessionActive else { return }
        isMicMuted.toggle()
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        if isMicMuted {
            cancelActiveRecordingFile()
            phase = (audioPlayer?.isPlaying == true || fallbackSynthesizer.isSpeaking) ? .speaking : .muted
            playEarcon(.muted)
        } else {
            playbackCooldownUntil = Date().addingTimeInterval(0.25)
            if phase == .muted {
                phase = .listeningStandby
            }
            playEarcon(.listenOpen)
        }
        updateNowPlayingCard()
    }

    func sendTypedTurn(_ rawText: String) async {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !isSessionActive {
            await startSession()
        }
        phase = .dispatching
        errorBanner = nil

        let payload: [String: Any] = [
            "text": trimmed,
            "lang": preferredLanguage
        ]
        let body = try? JSONSerialization.data(withJSONObject: payload)
        guard let respData = await iOSBridgeClient.shared.performWalkTalkRequest(
            path: "/api/walk-talk/turn",
            queryItems: [URLQueryItem(name: "lang", value: preferredLanguage)],
            method: "POST",
            contentType: "application/json",
            body: body,
            timeout: 35.0
        ) else {
            errorBanner = "Could not reach Mac dispatcher."
            restorePostTurnPhase()
            return
        }

        handleTurnResponseData(respData, userFallbackTranscript: trimmed)
    }

    func requestSpokenStatusSummary() {
        guard isSessionActive else { return }
        let prompt = (preferredLanguage == "ru") ? "Какой статус задач?" : "What's the status?"
        Task { await sendTypedTurn(prompt) }
    }

    func replayEventAudio(_ event: WalkTalkClientEvent) {
        guard !event.spokenText.isEmpty else { return }
        playedEventIds.remove(event.id)
        pendingPlaybackQueue.insert(event, at: 0)
        processPlaybackQueueIfNeeded()
    }

    func handleRemoteSeqUpdate(_ remoteSeq: Int64) {
        guard isSessionActive, remoteSeq > lastSyncedSeq else { return }
        Task { await pullPendingEvents() }
    }

    // MARK: - Background Event Sync

    private func startBackgroundSyncLoop() {
        syncPollTask?.cancel()
        syncPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard let self, self.isSessionActive, !Task.isCancelled else { break }
                await self.pullPendingEvents()
            }
        }
    }

    func pullPendingEvents() async {
        guard isSessionActive, !isPullingEvents else { return }
        isPullingEvents = true
        defer { isPullingEvents = false }

        guard let data = await iOSBridgeClient.shared.performWalkTalkRequest(
            path: "/api/walk-talk/state",
            queryItems: [URLQueryItem(name: "after", value: "\(lastSyncedSeq)")],
            method: "GET",
            timeout: 10.0
        ), let decoded = try? JSONDecoder().decode(WalkTalkStateResponse.self, from: data), decoded.ok else {
            return
        }

        applyStateResponse(decoded, enqueueNewAudio: true)
        updateNowPlayingCard()
    }

    private func applyStateResponse(_ decoded: WalkTalkStateResponse, enqueueNewAudio: Bool) {
        if let models = decoded.models {
            self.modelsInfo = models
        }
        if let updatedTasks = decoded.tasks {
            self.tasks = updatedTasks
        }
        if let incomingEvents = decoded.events, !incomingEvents.isEmpty {
            var existingIds = Set(self.events.map(\.id))
            for ev in incomingEvents {
                if ev.seq > lastSyncedSeq {
                    lastSyncedSeq = ev.seq
                }
                if let b64 = ev.audioBase64, !b64.isEmpty, let audioBytes = Data(base64Encoded: b64) {
                    inlineAudioCache[ev.id] = audioBytes
                }
                if !existingIds.contains(ev.id) {
                    existingIds.insert(ev.id)
                    self.events.append(ev)
                    if enqueueNewAudio && !ev.spokenText.isEmpty && ev.kind != "userTurn" && !playedEventIds.contains(ev.id) {
                        pendingPlaybackQueue.append(ev)
                    }
                }
            }
            if self.events.count > 60 {
                self.events.removeFirst(self.events.count - 60)
            }
        }
        if let latest = decoded.latestSeq, latest > lastSyncedSeq {
            lastSyncedSeq = latest
        }
        processPlaybackQueueIfNeeded()
    }

    // MARK: - Live Audio Session & 1.0s Pre-Roll VAD Capture

    private func configureLiveAudioSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker, .duckOthers]
            )
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            refreshAudioRouteInfo()
            return true
        } catch {
            errorBanner = "Audio session error: \(error.localizedDescription)"
            return false
        }
    }

    private func startCaptureEngineIfNeeded() {
        if let engine = audioEngine, engine.isRunning {
            return
        }
        stopCaptureEngine()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            errorBanner = "Microphone audio route unavailable."
            return
        }

        guard let desiredFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else { return }

        guard let localConverter = AVAudioConverter(from: hwFormat, to: desiredFormat) else { return }
        self.targetFormat = desiredFormat
        self.audioConverter = localConverter
        self.preRollBuffers.removeAll()
        self.consecutiveSpeechFrames = 0

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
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
            errorBanner = "Could not start voice stream: \(error.localizedDescription)"
        }
    }

    private func stopCaptureEngine() {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        audioConverter = nil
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
        guard isSessionActive else { return }

        let now = Date()
        if isMicMuted || phase == .speaking || phase == .dispatching || now < playbackCooldownUntil {
            micLevel = micLevel * 0.7
            return
        }

        let normalizedLevel = min(1.0, max(0.0, CGFloat((rms - 0.004) / 0.085)))
        micLevel = micLevel * 0.55 + normalizedLevel * 0.45

        let speechThreshold = max(0.017, min(0.055, noiseFloorRMS * 2.75))
        let isVoiceFrame = rms >= speechThreshold

        if phase == .listeningStandby {
            // Keep rolling 1.0s pre-roll buffer in RAM
            appendPreRollBuffer(buffer)

            if !isVoiceFrame {
                noiseFloorRMS = noiseFloorRMS * 0.96 + rms * 0.04
                consecutiveSpeechFrames = max(0, consecutiveSpeechFrames - 1)
            } else if triggerMode == .autoVAD {
                consecutiveSpeechFrames += 1
                if consecutiveSpeechFrames >= 4 {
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

                // Auto-send after generous thinking pause (or hard 95s safety cap)
                if (elapsed >= 0.75 && quietDuration >= effectiveLimit) || elapsed >= 95.0 {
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

    private func beginManualPushToTalkRecording() {
        guard isSessionActive else { return }
        if isMicMuted {
            isMicMuted = false
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        beginActiveUtteranceFile(flushingPreRoll: true)
    }

    private func beginActiveUtteranceFile(flushingPreRoll: Bool) {
        guard activeOutputFile == nil, let fmt = targetFormat else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy_walktalk_rec_\(UUID().uuidString).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000
        ]

        do {
            let outFile = try AVAudioFile(
                forWriting: url,
                settings: settings,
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
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        } catch {
            errorBanner = "Recorder error: \(error.localizedDescription)"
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
              let audioData = try? Data(contentsOf: url),
              !audioData.isEmpty,
              duration >= 0.45 else {
            if let url { try? FileManager.default.removeItem(at: url) }
            restorePostTurnPhase()
            return
        }
        try? FileManager.default.removeItem(at: url)

        phase = .dispatching
        errorBanner = nil
        playEarcon(.turnCaptured)

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let respData = await iOSBridgeClient.shared.performWalkTalkRequest(
                path: "/api/walk-talk/turn",
                queryItems: [URLQueryItem(name: "lang", value: self.preferredLanguage)],
                method: "POST",
                contentType: "audio/mp4",
                body: audioData,
                timeout: 45.0
            ) else {
                self.errorBanner = "Connection lost while sending audio to Mac."
                self.restorePostTurnPhase()
                return
            }
            self.handleTurnResponseData(respData, userFallbackTranscript: nil)
        }
    }

    private func handleTurnResponseData(_ data: Data, userFallbackTranscript: String?) {
        guard let decoded = try? JSONDecoder().decode(WalkTalkTurnResponse.self, from: data) else {
            errorBanner = "Invalid response from Mac dispatcher."
            restorePostTurnPhase()
            return
        }

        guard decoded.ok else {
            // Quiet/empty noise clip -> silently return to listening standby without nagging error toast
            let errText = decoded.error ?? ""
            if !errText.lowercased().contains("no speech") {
                errorBanner = errText.isEmpty ? "Speech not recognized" : errText
            }
            restorePostTurnPhase()
            return
        }

        var badgeParts: [String] = []
        if let sttMs = decoded.sttElapsedMs, sttMs > 0 {
            badgeParts.append("STT \(sttMs)ms")
        }
        if let ttsMs = decoded.ttsElapsedMs, ttsMs > 0 {
            badgeParts.append("TTS \(ttsMs)ms")
        }
        if let cnt = decoded.dispatchedCount, cnt > 0 {
            badgeParts.append("\(cnt) worker\(cnt == 1 ? "" : "s")")
        }
        lastLatencyBadge = badgeParts.joined(separator: " · ")

        if let sttName = decoded.sttModel, !sttName.isEmpty { modelsInfo.stt = sttName }
        if let llmName = decoded.llmModel, !llmName.isEmpty { modelsInfo.llm = llmName }
        if let ttsName = decoded.ttsModel, !ttsName.isEmpty { modelsInfo.tts = ttsName }
        if let updatedTasks = decoded.tasks { self.tasks = updatedTasks }
        if let seq = decoded.latestSeq, seq > lastSyncedSeq { lastSyncedSeq = seq }

        // Add user bubble immediately if not already synced
        if let transcript = decoded.transcript ?? userFallbackTranscript, !transcript.isEmpty {
            let alreadyShown = events.suffix(4).contains { $0.kind == "userTurn" && $0.subtitleText == transcript }
            if !alreadyShown, let rawUserDict = try? JSONSerialization.data(withJSONObject: [
                "id": UUID().uuidString,
                "seq": max(0, (decoded.latestSeq ?? lastSyncedSeq) - 1),
                "kind": "userTurn",
                "projectName": "You",
                "spokenText": "",
                "subtitleText": transcript,
                "language": decoded.language ?? "en"
            ]), let userEv = try? JSONDecoder().decode(WalkTalkClientEvent.self, from: rawUserDict) {
                events.append(userEv)
            }
        }

        if let replyEv = decoded.event {
            if let b64 = decoded.audioBase64 ?? replyEv.audioBase64,
               let audioBytes = Data(base64Encoded: b64) {
                inlineAudioCache[replyEv.id] = audioBytes
            }
            if !events.contains(where: { $0.id == replyEv.id }) {
                events.append(replyEv)
            }
            if !playedEventIds.contains(replyEv.id) {
                pendingPlaybackQueue.append(replyEv)
            }
        }

        restorePostTurnPhase()
        processPlaybackQueueIfNeeded()
        updateNowPlayingCard()

        // Trigger status refresh so main Active tab reflects newly created workers right away
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            await iOSBridgeClient.shared.refreshStatus()
            await self.pullPendingEvents()
        }
    }

    private func restorePostTurnPhase() {
        guard isSessionActive else {
            phase = .inactive
            return
        }
        if audioPlayer?.isPlaying == true || fallbackSynthesizer.isSpeaking {
            phase = .speaking
        } else {
            phase = isMicMuted ? .muted : .listeningStandby
        }
    }

    // MARK: - Ear-Brief Playback Queue (Mac Neural TTS -> On-Device iOS Voice Fallback)

    private func processPlaybackQueueIfNeeded() {
        guard isSessionActive, !isProcessingPlaybackQueue else { return }
        // Never talk over the user while they are actively speaking an idea!
        guard phase != .recordingSpeech && phase != .dispatching else { return }
        guard !pendingPlaybackQueue.isEmpty else { return }

        isProcessingPlaybackQueue = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isProcessingPlaybackQueue = false
                self.playbackCooldownUntil = Date().addingTimeInterval(0.38)
                self.restorePostTurnPhase()
            }

            while !self.pendingPlaybackQueue.isEmpty && self.isSessionActive {
                if self.phase == .recordingSpeech || self.phase == .dispatching {
                    break
                }
                let nextEvent = self.pendingPlaybackQueue.removeFirst()
                self.playedEventIds.insert(nextEvent.id)
                await self.playSingleEarEvent(nextEvent)
            }
        }
    }

    private func playSingleEarEvent(_ event: WalkTalkClientEvent) async {
        guard isSessionActive, !event.spokenText.isEmpty else { return }
        phase = .speaking

        // Subtle earcon cue before proactive background worker transitions
        switch event.kind {
        case "workerCompleted":
            playEarcon(.workerDone)
            try? await Task.sleep(nanoseconds: 190_000_000)
        case "workerWaiting", "workerError":
            playEarcon(.workerWaiting)
            try? await Task.sleep(nanoseconds: 210_000_000)
        default:
            break
        }

        var audioBytes: Data? = inlineAudioCache.removeValue(forKey: event.id)
        if audioBytes == nil, let b64 = event.audioBase64, !b64.isEmpty {
            audioBytes = Data(base64Encoded: b64)
        }
        if audioBytes == nil && event.hasAudio {
            audioBytes = await iOSBridgeClient.shared.performWalkTalkRequest(
                path: "/api/walk-talk/audio/\(event.id)",
                method: "GET",
                timeout: 8.0
            )
        }

        if let audioBytes, !audioBytes.isEmpty {
            let played = await playAudioDataAsync(audioBytes)
            if played { return }
        }

        // Offline / cellular packet-drop fallback: on-device iOS neural speech synthesizer
        await speakWithLocalFallbackAsync(text: event.spokenText, language: event.language)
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

    private func speakWithLocalFallbackAsync(text: String, language: String) async {
        let utterance = AVSpeechUtterance(string: text)
        let localeCode = language.lowercased().hasPrefix("ru") ? "ru-RU" : "en-US"
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == localeCode }
        let bestVoice = voices.sorted { $0.quality.rawValue > $1.quality.rawValue }.first
            ?? AVSpeechSynthesisVoice(language: localeCode)
        utterance.voice = bestVoice
        utterance.rate = 0.52
        utterance.pitchMultiplier = 1.0

        fallbackSynthesizer.speak(utterance)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.playbackContinuation = cont
        }
    }

    private func interruptCurrentSpeechAndListen() {
        stopAllPlayback()
        pendingPlaybackQueue.removeAll()
        playbackCooldownUntil = Date().addingTimeInterval(0.18)
        if isMicMuted { isMicMuted = false }
        phase = .listeningStandby
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        beginManualPushToTalkRecording()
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

    private func playEarcon(_ kind: WalkTalkEarconKind) {
        let wav = WalkTalkEarconSynth.wavData(for: kind)
        if let p = try? AVAudioPlayer(data: wav) {
            p.volume = 0.55
            p.prepareToPlay()
            p.play()
            earconPlayer = p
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
            guard let self else { return }
            if let cont = self.playbackContinuation {
                self.playbackContinuation = nil
                cont.resume()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let cont = self.playbackContinuation {
                self.playbackContinuation = nil
                cont.resume()
            }
        }
    }

    // MARK: - AirPods Stem Controls & Lock Screen Card (`MPRemoteCommandCenter`)

    private func registerLockScreenAndAirPodsControls() {
        guard !didRegisterRemoteCommands else { return }
        didRegisterRemoteCommands = true

        UIApplication.shared.beginReceivingRemoteControlEvents()
        let center = MPRemoteCommandCenter.shared()

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.handlePrimaryOrbTap()
            }
            return .success
        }

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.handlePrimaryOrbTap()
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if self?.phase == .recordingSpeech {
                    self?.finalizeAndDispatchCurrentRecording()
                } else {
                    self?.toggleMute()
                }
            }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.requestSpokenStatusSummary()
            }
            return .success
        }
    }

    private func unregisterLockScreenAndAirPodsControls() {
        guard didRegisterRemoteCommands else { return }
        didRegisterRemoteCommands = false

        let center = MPRemoteCommandCenter.shared()
        center.togglePlayPauseCommand.removeTarget(nil)
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        UIApplication.shared.endReceivingRemoteControlEvents()
    }

    private func updateNowPlayingCard() {
        guard isSessionActive else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let client = iOSBridgeClient.shared
        let subtitle = "\(client.activeCount) active · \(client.waitingCount) waiting · \(phase.statusLabel)"
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Walk & Talk Dispatcher",
            MPMediaItemPropertyArtist: subtitle,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: isMicMuted ? 0.0 : 1.0
        ]
    }

    // MARK: - Route & Interruption Observers

    private func observeAudioSessionNotifications() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAudioRouteInfo()
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                guard let self, self.isSessionActive, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.cancelActiveRecordingFile()
                    self.stopAllPlayback()
                case .ended:
                    _ = self.configureLiveAudioSession()
                    self.startCaptureEngineIfNeeded()
                    self.restorePostTurnPhase()
                @unknown default:
                    break
                }
            }
        }
    }

    func refreshAudioRouteInfo() {
        let route = AVAudioSession.sharedInstance().currentRoute
        if let out = route.outputs.first {
            audioRouteName = out.portName
            let pType = out.portType
            isHeadphonesConnected = (
                pType == .bluetoothHFP
                    || pType == .bluetoothA2DP
                    || pType == .bluetoothLE
                    || pType == .headphones
            )
        } else {
            audioRouteName = "iPhone"
            isHeadphonesConnected = false
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { cont in
                AVAudioApplication.requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }
}

// MARK: - Isolated 120Hz Host Views for iOSContentView (Prevents 20Hz Mic Level Updates From Invalidating LazyVStack)

struct WalkAndTalkHeaderButton: View {
    @ObservedObject var manager = WalkAndTalkSessionManager.shared
    var onBeforeOpen: (() -> Void)? = nil

    var body: some View {
        Button {
            onBeforeOpen?()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            manager.openCockpitAndStartIfNeeded(autoStart: false)
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "airpodspro")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(
                        manager.isSessionActive
                            ? Color(red: 0.22, green: 0.88, blue: 0.56)
                            : Color(red: 0.56, green: 0.58, blue: 0.63)
                    )
                    .frame(width: 30, height: 30)
                    .background(
                        manager.isSessionActive
                            ? Color(red: 0.22, green: 0.88, blue: 0.56).opacity(0.16)
                            : Color.clear
                    )
                    .clipShape(Circle())
                if manager.isSessionActive {
                    Circle()
                        .fill(Color(red: 0.22, green: 0.88, blue: 0.56))
                        .frame(width: 7, height: 7)
                        .offset(x: 1, y: 1)
                }
            }
        }
        .accessibilityLabel("Walk and Talk Dispatcher")
    }
}

struct WalkAndTalkLiveBannerContainer: View {
    @ObservedObject var manager = WalkAndTalkSessionManager.shared

    var body: some View {
        if manager.isSessionActive {
            WalkAndTalkLiveBanner()
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

struct WalkAndTalkCockpitSheetPresenter: ViewModifier {
    @ObservedObject var manager = WalkAndTalkSessionManager.shared

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $manager.isCockpitPresented) {
                WalkAndTalkCockpitSheet { targetChatId in
                    manager.isCockpitPresented = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        iOSBridgeClient.shared.routeToChat(chatId: targetChatId)
                    }
                }
            }
    }
}

// MARK: - Floating Live Mini-Pill Banner (Shown Across App While Walk-and-Talk Is Active)

struct WalkAndTalkLiveBanner: View {
    @ObservedObject var manager = WalkAndTalkSessionManager.shared

    private var accentColor: Color {
        switch manager.phase {
        case .recordingSpeech:
            return Color(red: 0.20, green: 0.90, blue: 0.58)
        case .speaking:
            return Color(red: 0.32, green: 0.72, blue: 1.0)
        case .dispatching, .connecting:
            return Color(red: 0.72, green: 0.52, blue: 1.0)
        case .muted:
            return Color.orange
        default:
            return Color(red: 0.24, green: 0.84, blue: 0.58)
        }
    }

    var body: some View {
        if manager.isSessionActive {
            HStack(spacing: 10) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    manager.isCockpitPresented = true
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .fill(accentColor.opacity(0.22))
                                .frame(width: 26, height: 26)
                            Image(systemName: manager.isHeadphonesConnected ? "airpodspro" : "waveform")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(accentColor)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text("Walk & Talk · \(manager.audioRouteName)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(manager.phase.statusLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(accentColor)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    manager.toggleMute()
                } label: {
                    Image(systemName: manager.isMicMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(manager.isMicMuted ? .orange : .white)
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.09))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)

                Button {
                    manager.stopSession()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.24))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(red: 0.11, green: 0.125, blue: 0.15))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(accentColor.opacity(0.42), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
        }
    }
}

// MARK: - Full Pocket-Ready Walk-and-Talk Cockpit Sheet

struct WalkAndTalkCockpitSheet: View {
    @ObservedObject var manager = WalkAndTalkSessionManager.shared
    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss

    var onSelectChat: ((String) -> Void)? = nil

    @State private var quickTextDraft = ""
    @FocusState private var isTextFocused: Bool

    private let bg = Color(red: 0.05, green: 0.055, blue: 0.068)
    private let surface = Color(red: 0.095, green: 0.105, blue: 0.128)
    private let surfaceElevated = Color(red: 0.13, green: 0.142, blue: 0.17)
    private let border = Color.white.opacity(0.08)

    private var orbColor: Color {
        switch manager.phase {
        case .inactive:
            return Color(red: 0.28, green: 0.68, blue: 1.0)
        case .connecting, .dispatching:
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
        switch manager.phase {
        case .inactive:
            return "airpodspro"
        case .connecting, .dispatching:
            return "sparkles"
        case .listeningStandby:
            return manager.triggerMode == .pushToTalk ? "hand.tap.fill" : "waveform"
        case .recordingSpeech:
            return "arrow.up.circle.fill"
        case .speaking:
            return "speaker.wave.3.fill"
        case .muted:
            return "mic.slash.fill"
        }
    }

    private var orbHintText: String {
        switch manager.phase {
        case .inactive:
            return "Tap to open live AirPods voice channel"
        case .connecting:
            return "Warming up Whisper Large-v3-Turbo & Qwen3-TTS..."
        case .listeningStandby:
            return manager.triggerMode == .autoVAD
                ? "Speak 3-4 ideas naturally · Stem or tap to force-talk"
                : "Tap orb or squeeze AirPods stem to speak"
        case .recordingSpeech:
            return String(format: "Recording %.0fs · Pause %.1fs or tap to send now", manager.recordingElapsedSeconds, manager.pauseWindowSeconds)
        case .dispatching:
            return "Transcribing & fanning out workers on Mac..."
        case .speaking:
            return "Tap orb or squeeze AirPods stem to interrupt & reply"
        case .muted:
            return "Mic muted · You will still hear worker updates in ear"
        }
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar

                ScrollView {
                    VStack(spacing: 16) {
                        localModelsTelemetryCard

                        if let err = manager.errorBanner {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(err)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.white)
                                Spacer()
                            }
                            .padding(10)
                            .background(Color.orange.opacity(0.15))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.35), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }

                        orbCenterpiece

                        controlsRow

                        if !manager.tasks.isEmpty {
                            dispatchedWorkersSection
                        }

                        voiceConversationSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 22)
                }

                silentQuickComposerBar
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            manager.refreshAudioRouteInfo()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: manager.isHeadphonesConnected ? "airpodspro" : "iphone.radiowaves.left.and.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(orbColor)
                Text(manager.audioRouteName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(surface)
            .overlay(Capsule().stroke(border, lineWidth: 1))
            .clipShape(Capsule())

            Spacer()

            Text("Walk & Talk")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)

            Spacer()

            if manager.isSessionActive {
                Button {
                    manager.stopSession()
                } label: {
                    Text("End")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.75))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                isTextFocused = false
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 30, height: 30)
                    .background(surface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var localModelsTelemetryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(manager.modelsInfo.daemonReady ? Color.green : Color.orange)
                    .frame(width: 6.5, height: 6.5)
                Text("100% LOCAL MAC ENGINE")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if !manager.lastLatencyBadge.isEmpty {
                    Text(manager.lastLatencyBadge)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.24, green: 0.86, blue: 0.60))
                }
            }

            HStack(spacing: 6) {
                modelBadge(icon: "waveform", label: manager.modelsInfo.stt)
                modelBadge(icon: "cpu", label: manager.modelsInfo.llm)
                modelBadge(icon: "speaker.wave.2.fill", label: manager.modelsInfo.tts)
            }
        }
        .padding(10)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func modelBadge(icon: String, label: String) -> some View {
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

    private var orbCenterpiece: some View {
        VStack(spacing: 12) {
            Button {
                manager.handlePrimaryOrbTap()
            } label: {
                ZStack {
                    // Outer reactive voice energy halo
                    Circle()
                        .fill(orbColor.opacity(0.11))
                        .frame(
                            width: 164 + manager.micLevel * 44,
                            height: 164 + manager.micLevel * 44
                        )
                        .animation(.easeOut(duration: 0.12), value: manager.micLevel)

                    // Silence endpoint countdown ring while speaking
                    Circle()
                        .stroke(orbColor.opacity(0.22), lineWidth: 3)
                        .frame(width: 150, height: 150)

                    if manager.phase == .recordingSpeech && manager.silenceProgress > 0.02 {
                        Circle()
                            .trim(from: 0, to: manager.silenceProgress)
                            .stroke(orbColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 150, height: 150)
                    }

                    // Main tactile orb button
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    orbColor.opacity(0.92),
                                    orbColor.opacity(0.58)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 126, height: 126)
                        .shadow(color: orbColor.opacity(0.38), radius: 18, y: 6)

                    VStack(spacing: 6) {
                        if manager.phase == .connecting || manager.phase == .dispatching {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.2)
                        } else {
                            Image(systemName: orbIcon)
                                .font(.system(size: 32, weight: .bold))
                                .foregroundStyle(.white)
                        }

                        Text(manager.isSessionActive ? (manager.phase == .recordingSpeech ? "Send Now" : manager.phase.statusLabel) : "Start Walk")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.95))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 10)
                    }
                }
                .frame(height: 196)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(orbHintText)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
        }
        .padding(.vertical, 6)
    }

    private var controlsRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                // Hands-Free VAD vs Tap / AirPods Stem toggle
                Menu {
                    ForEach(WalkAndTalkSessionManager.MicTriggerMode.allCases) { mode in
                        Button {
                            manager.triggerMode = mode
                        } label: {
                            HStack {
                                Text(mode.label)
                                if manager.triggerMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    controlChip(
                        icon: manager.triggerMode == .autoVAD ? "waveform.badge.mic" : "hand.tap",
                        title: manager.triggerMode.label
                    )
                }

                // Pause tolerance selector (essential when listing 3-4 ideas with pauses!)
                Menu {
                    Button("Fast (1.6s pause)") { manager.pauseWindowSeconds = 1.6 }
                    Button("Balanced (2.2s pause)") { manager.pauseWindowSeconds = 2.2 }
                    Button("Long Thought (3.0s pause)") { manager.pauseWindowSeconds = 3.0 }
                } label: {
                    controlChip(
                        icon: "timer",
                        title: String(format: "%.1fs pause", manager.pauseWindowSeconds)
                    )
                }

                // Spoken language selector
                Menu {
                    Button("Auto (RU / EN)") { manager.preferredLanguage = "auto" }
                    Button("English") { manager.preferredLanguage = "en" }
                    Button("Russian") { manager.preferredLanguage = "ru" }
                } label: {
                    controlChip(
                        icon: "globe",
                        title: manager.preferredLanguage == "auto" ? "Auto" : manager.preferredLanguage.uppercased()
                    )
                }

                if manager.isSessionActive {
                    Button {
                        manager.toggleMute()
                    } label: {
                        Image(systemName: manager.isMicMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(manager.isMicMuted ? .orange : .white)
                            .frame(width: 36, height: 34)
                            .background(manager.isMicMuted ? Color.orange.opacity(0.18) : surface)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }

            if manager.isSessionActive {
                HStack(spacing: 8) {
                    Button {
                        manager.requestSpokenStatusSummary()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "ear.badge.waveform")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("Speak Status Brief (\(client.activeCount) active · \(client.waitingCount) waiting)")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(Color(red: 0.34, green: 0.76, blue: 1.0))
                        .frame(maxWidth: .infinity)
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

    private func controlChip(icon: String, title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 0.34, green: 0.76, blue: 1.0))
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .frame(maxWidth: .infinity)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Dispatched Background Workers Strip (3-4 Ideas Fan-Out)

    private var dispatchedWorkersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("DISPATCHED MAC WORKERS (\(manager.tasks.count))")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
            }

            VStack(spacing: 7) {
                ForEach(manager.tasks.prefix(10)) { task in
                    Button {
                        guard !task.chatId.isEmpty else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if let onSelectChat {
                            onSelectChat(task.chatId)
                        } else {
                            dismiss()
                            client.routeToChat(chatId: task.chatId)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(statusColor(for: task.status))
                                .frame(width: 8.5, height: 8.5)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(task.projectName)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(Color(red: 0.36, green: 0.76, blue: 1.0))
                                    Text(task.shortTitle)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                }
                                Text(task.statusDetail)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.58))
                                    .lineLimit(1)
                            }

                            Spacer()

                            Text(statusBadgeLabel(for: task.status))
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(statusColor(for: task.status))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(statusColor(for: task.status).opacity(0.15))
                                .clipShape(Capsule())
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(surface)
                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func statusColor(for status: String) -> Color {
        switch status {
        case "completed": return Color(red: 0.22, green: 0.86, blue: 0.48)
        case "waiting": return .orange
        case "error": return Color(red: 0.96, green: 0.34, blue: 0.34)
        case "running": return Color(red: 0.30, green: 0.72, blue: 1.0)
        default: return Color(red: 0.74, green: 0.54, blue: 1.0)
        }
    }

    private func statusBadgeLabel(for status: String) -> String {
        switch status {
        case "completed": return "Done"
        case "waiting": return "Decision"
        case "error": return "Error"
        case "running": return "Running"
        case "launching": return "Starting"
        default: return "Queued"
        }
    }

    // MARK: - Voice Channel Transcript & Ear-Brief Feed

    private var voiceConversationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LIVE VOICE CHANNEL")
                .font(.system(size: 11, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(.white.opacity(0.55))

            if manager.events.isEmpty {
                VStack(spacing: 6) {
                    Text("Say 3-4 tasks in one go")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("Example: \"First, in systemblocks fix mobile landing scroll. Second, in social-media draft a post on local MLX models. Third, in antigravity-remote verify 7-day analytics.\"")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.52))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 8) {
                    ForEach(manager.events.suffix(18).reversed()) { ev in
                        eventBubble(ev)
                    }
                }
            }
        }
    }

    private func eventBubble(_ ev: WalkTalkClientEvent) -> some View {
        let isUser = (ev.kind == "userTurn")
        let tint: Color = {
            switch ev.kind {
            case "workerCompleted": return Color(red: 0.22, green: 0.86, blue: 0.48)
            case "workerWaiting": return .orange
            case "workerError": return Color(red: 0.96, green: 0.34, blue: 0.34)
            case "userTurn": return Color(red: 0.30, green: 0.72, blue: 1.0)
            default: return Color(red: 0.72, green: 0.54, blue: 1.0)
            }
        }()

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: isUser ? "person.wave.2.fill" : iconForEventKind(ev.kind))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.15))
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(isUser ? "You" : ev.projectName)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(tint)
                    Text(labelForEventKind(ev.kind))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                    Spacer()

                    if !isUser && !ev.spokenText.isEmpty {
                        Button {
                            manager.replayEventAudio(ev)
                        } label: {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.65))
                                .padding(5)
                                .background(Color.white.opacity(0.07))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    if !ev.chatId.isEmpty {
                        Button {
                            if let onSelectChat {
                                onSelectChat(ev.chatId)
                            } else {
                                dismiss()
                                client.routeToChat(chatId: ev.chatId)
                            }
                        } label: {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.7))
                                .padding(5)
                                .background(Color.white.opacity(0.07))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text(ev.subtitleText.isEmpty ? ev.spokenText : ev.subtitleText)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)

                if !ev.options.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(ev.options.prefix(3).enumerated()), id: \.offset) { idx, opt in
                            Button {
                                Task { await manager.sendTypedTurn("Option \(idx + 1): \(opt)") }
                            } label: {
                                Text("\(idx + 1). \(opt)")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.orange.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(11)
        .background(isUser ? tint.opacity(0.10) : surface)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(isUser ? tint.opacity(0.28) : border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func iconForEventKind(_ kind: String) -> String {
        switch kind {
        case "workerCompleted": return "checkmark.circle.fill"
        case "workerWaiting": return "questionmark.bubble.fill"
        case "workerError": return "exclamationmark.triangle.fill"
        default: return "airpodspro"
        }
    }

    private func labelForEventKind(_ kind: String) -> String {
        switch kind {
        case "workerCompleted": return "Task Ready"
        case "workerWaiting": return "Needs Decision"
        case "workerError": return "Agent Error"
        case "greeting": return "Channel Ready"
        case "userTurn": return "Voice Batch"
        default: return "Dispatched"
        }
    }

    private var silentQuickComposerBar: some View {
        HStack(spacing: 8) {
            TextField("Or type multiple tasks / decision...", text: $quickTextDraft)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .focused($isTextFocused)
                .submitLabel(.send)
                .onSubmit {
                    submitTypedDraft()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 11))

            Button {
                submitTypedDraft()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(quickTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .white.opacity(0.25) : orbColor)
            }
            .buttonStyle(.plain)
            .disabled(quickTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(bg)
    }

    private func submitTypedDraft() {
        let text = quickTextDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        quickTextDraft = ""
        isTextFocused = false
        Task { await manager.sendTypedTurn(text) }
    }
}
