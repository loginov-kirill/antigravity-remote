import Foundation
import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox
import CoreML
import ApplicationServices
import Carbon.HIToolbox
import IOKit

// MARK: - Off-MainActor Pure Input-Only AUHAL Microphone Recorder (`MacDirectMicRecorder`)
// Bypasses `AVAudioEngine.inputNode` (which constructs full-duplex Aggregate Devices and deadlocks
// in `AVAEHalUtil::GetSubDevices` when macOS CoreAudio process taps / Continuity devices are present).

final class MacDirectMicRecorder: @unchecked Sendable {
    static let shared = MacDirectMicRecorder()

    private let ioQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.DirectAUHAL", qos: .userInteractive)
    private let sampleLock = NSLock()

    private var audioUnit: AudioComponentInstance?
    private var isUnitRunning: Bool = false
    private var warmDeviceId: AudioDeviceID = 0
    private var warmPreferBuiltIn: Bool? = nil
    private var cachedSelectedDeviceId: AudioDeviceID = 0
    private var cachedSelectedPreferBuiltIn: Bool? = nil
    private var cachedLidClosedState: Bool? = nil
    private var didInstallDeviceListener: Bool = false

    private var hardwareSampleRate: Double = 48_000
    private var renderScratchPtr: UnsafeMutableRawPointer?
    private var renderScratchByteCap: Int = 0
    private var capturedSamples: [Float] = []
    private var activeGeneration: UInt64 = 0
    private var isCollecting: Bool = false
    private var isPreStartedFromHID: Bool = false
    private var lastLevelEmitTime: CFAbsoluteTime = 0
    private var levelHandler: ((Float, Bool) -> Void)?
    private var errorHandler: ((String) -> Void)?

    private init() {
        capturedSamples.reserveCapacity(48_000 * 30)
    }

    /// Pre-creates and `AudioUnitInitialize`s the input-only AUHAL off-MainActor without starting I/O
    /// (`kAudioDevicePropertyDeviceIsRunningSomewhere == 0`, 0% idle CPU, zero orange macOS mic indicator),
    /// eliminating ~70-600ms of CoreAudio HAL enumeration + unit construction from the hotkey critical path.
    func prepareWarmUnit(preferBuiltInMic: Bool) {
        sampleLock.lock()
        if capturedSamples.capacity < 48_000 * 30 {
            capturedSamples.reserveCapacity(48_000 * 30)
        }
        sampleLock.unlock()

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.installCoreAudioDeviceListenerIfNeeded()
            if self.isUnitRunning { return }
            let targetDev = self.resolveCachedHardwareInputDeviceOnIOQueue(preferBuiltIn: preferBuiltInMic)
            guard targetDev != 0 else { return }
            if self.audioUnit != nil && self.warmDeviceId == targetDev && self.warmPreferBuiltIn == preferBuiltInMic {
                return
            }
            self.tearDownUnitOnIOQueue()
            try? self.prepareInitializedUnitOnIOQueue(deviceId: targetDev, preferBuiltInMic: preferBuiltInMic)
        }
    }

    /// Triggered directly from the dedicated `.userInteractive` realtime HID thread the instant `⌃⌘` / `⌃⌥` lands,
    /// firing `AudioOutputUnitStart` ~0.15ms after physical keydown before `@MainActor` even finishes waking.
    func preStartFromHID(preferBuiltInMic: Bool) {
        sampleLock.lock()
        if isCollecting {
            sampleLock.unlock()
            return
        }
        activeGeneration &+= 1
        let gen = activeGeneration
        wipeSamplesLocked(keepCapacity: true)
        if capturedSamples.capacity < 48_000 * 30 {
            capturedSamples.reserveCapacity(48_000 * 30)
        }
        isCollecting = true
        isPreStartedFromHID = true
        lastLevelEmitTime = 0
        sampleLock.unlock()

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.startCaptureOnIOQueue(generation: gen, preferBuiltInMic: preferBuiltInMic)
        }
    }

    func startRecording(
        preferBuiltInMic: Bool,
        onLevel: @escaping (Float, Bool) -> Void,
        onError: @escaping (String) -> Void
    ) {
        sampleLock.lock()
        if isCollecting && isPreStartedFromHID {
            // Adopt the zero-latency stream already started 0.2ms ago on the realtime HID thread!
            isPreStartedFromHID = false
            levelHandler = onLevel
            errorHandler = onError
            sampleLock.unlock()
            return
        }
        activeGeneration &+= 1
        let gen = activeGeneration
        wipeSamplesLocked(keepCapacity: true)
        if capturedSamples.capacity < 48_000 * 30 {
            capturedSamples.reserveCapacity(48_000 * 30)
        }
        isCollecting = true
        isPreStartedFromHID = false
        levelHandler = onLevel
        errorHandler = onError
        lastLevelEmitTime = 0
        sampleLock.unlock()

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.startCaptureOnIOQueue(generation: gen, preferBuiltInMic: preferBuiltInMic)
        }
    }

    func cancelAndClear() {
        sampleLock.lock()
        activeGeneration &+= 1
        isCollecting = false
        isPreStartedFromHID = false
        levelHandler = nil
        errorHandler = nil
        wipeSamplesLocked(keepCapacity: true)
        sampleLock.unlock()

        ioQueue.async { [weak self] in
            self?.stopRunningUnitKeepWarmOnIOQueue()
        }
    }

    func cancelIfPreStartedOnly() {
        sampleLock.lock()
        guard isCollecting && isPreStartedFromHID else {
            sampleLock.unlock()
            return
        }
        activeGeneration &+= 1
        isCollecting = false
        isPreStartedFromHID = false
        levelHandler = nil
        errorHandler = nil
        wipeSamplesLocked(keepCapacity: true)
        sampleLock.unlock()

        ioQueue.async { [weak self] in
            self?.stopRunningUnitKeepWarmOnIOQueue()
        }
    }

    private func beginStoppingSync() -> UInt64 {
        sampleLock.lock()
        let stoppingGen = activeGeneration
        isPreStartedFromHID = false
        levelHandler = nil
        errorHandler = nil
        sampleLock.unlock()
        return stoppingGen
    }

    func stopAndCollect16kPCM() async -> [Float] {
        let stoppingGen = beginStoppingSync()

        return await withCheckedContinuation { continuation in
            // Brief 38ms tail drain captures the final consonant still inside the CoreAudio DMA input buffer
            // when Hold-to-Talk is released right on the last syllable, while UI already shows `.sending`.
            ioQueue.asyncAfter(deadline: .now() + 0.038) { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                self.sampleLock.lock()
                let sameGen = (self.activeGeneration == stoppingGen)
                if sameGen {
                    self.isCollecting = false
                    self.activeGeneration &+= 1
                }
                let rate = self.hardwareSampleRate
                let rawCopy = sameGen ? self.capturedSamples : []
                if sameGen {
                    self.wipeSamplesLocked(keepCapacity: true)
                }
                self.sampleLock.unlock()

                if sameGen {
                    self.stopRunningUnitKeepWarmOnIOQueue()
                }

                let resampled = Self.resampleTo16k(samples: rawCopy, fromRate: rate)
                continuation.resume(returning: resampled)
            }
        }
    }

    private func wipeSamplesLocked(keepCapacity: Bool) {
        if !capturedSamples.isEmpty {
            capturedSamples.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    memset(base, 0, buf.count * MemoryLayout<Float>.size)
                }
            }
        }
        capturedSamples.removeAll(keepingCapacity: keepCapacity)
    }

    private func installCoreAudioDeviceListenerIfNeeded() {
        guard !didInstallDeviceListener else { return }
        didInstallDeviceListener = true

        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice
        ]
        for sel in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                ioQueue
            ) { [weak self] _, _ in
                guard let self else { return }
                self.cachedSelectedDeviceId = 0
                self.cachedSelectedPreferBuiltIn = nil
                if !self.isUnitRunning, let pref = self.warmPreferBuiltIn {
                    let nextDev = self.resolveCachedHardwareInputDeviceOnIOQueue(preferBuiltIn: pref)
                    if nextDev != 0 && nextDev != self.warmDeviceId {
                        self.tearDownUnitOnIOQueue()
                        try? self.prepareInitializedUnitOnIOQueue(deviceId: nextDev, preferBuiltInMic: pref)
                    }
                }
            }
        }
    }

    private func resolveCachedHardwareInputDeviceOnIOQueue(preferBuiltIn: Bool) -> AudioDeviceID {
        let lidClosed = Self.isLidClosed()
        if cachedSelectedDeviceId != 0,
           cachedSelectedPreferBuiltIn == preferBuiltIn,
           cachedLidClosedState == lidClosed {
            return cachedSelectedDeviceId
        }
        let chosen = Self.selectDirectHardwareInputDevice(preferBuiltIn: preferBuiltIn, lidClosed: lidClosed)
        if chosen != 0 {
            cachedSelectedDeviceId = chosen
            cachedSelectedPreferBuiltIn = preferBuiltIn
            cachedLidClosedState = lidClosed
        }
        return chosen
    }

    private func startCaptureOnIOQueue(generation: UInt64, preferBuiltInMic: Bool) {
        installCoreAudioDeviceListenerIfNeeded()

        sampleLock.lock()
        let stillValid = isCollecting && (activeGeneration == generation)
        sampleLock.unlock()
        guard stillValid else { return }

        // Fast path: warm AUHAL is already initialized for this mic preference -> single AudioOutputUnitStart!
        let targetDev = resolveCachedHardwareInputDeviceOnIOQueue(preferBuiltIn: preferBuiltInMic)
        if let au = audioUnit,
           warmDeviceId == targetDev,
           targetDev != 0,
           warmPreferBuiltIn == preferBuiltInMic {
            if isUnitRunning {
                return
            }
            if AudioOutputUnitStart(au) == noErr {
                isUnitRunning = true
                return
            }
            // Device became stale — fall through to clean rebuild
        }

        tearDownUnitOnIOQueue()
        cachedSelectedDeviceId = 0
        let freshDev = resolveCachedHardwareInputDeviceOnIOQueue(preferBuiltIn: preferBuiltInMic)

        sampleLock.lock()
        let stillValidAfterScan = isCollecting && (activeGeneration == generation)
        sampleLock.unlock()
        guard stillValidAfterScan else { return }

        do {
            try prepareInitializedUnitOnIOQueue(deviceId: freshDev, preferBuiltInMic: preferBuiltInMic)
            guard let au = audioUnit, AudioOutputUnitStart(au) == noErr else {
                tearDownUnitOnIOQueue()
                throw NSError(domain: "MacDirectMicRecorder", code: 507, userInfo: [NSLocalizedDescriptionKey: "Failed to start microphone capture"])
            }
            isUnitRunning = true
        } catch {
            let msg = error.localizedDescription
            sampleLock.lock()
            let errCb = (activeGeneration == generation) ? errorHandler : nil
            if activeGeneration == generation {
                isCollecting = false
                isPreStartedFromHID = false
            }
            sampleLock.unlock()
            if let errCb {
                DispatchQueue.main.async {
                    errCb(msg)
                }
            }
        }
    }

    private func prepareInitializedUnitOnIOQueue(deviceId chosenDev: AudioDeviceID, preferBuiltInMic: Bool) throws {
        guard chosenDev != 0 else {
            throw NSError(
                domain: "MacDirectMicRecorder",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No hardware microphone found"]
            )
        }

        var compDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &compDesc) else {
            throw NSError(domain: "MacDirectMicRecorder", code: 501, userInfo: [NSLocalizedDescriptionKey: "AUHAL component unavailable"])
        }

        var auOpt: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &auOpt) == noErr, let au = auOpt else {
            throw NSError(domain: "MacDirectMicRecorder", code: 502, userInfo: [NSLocalizedDescriptionKey: "Failed to create AUHAL instance"])
        }

        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        guard AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableInput, 4) == noErr,
              AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableOutput, 4) == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "MacDirectMicRecorder", code: 503, userInfo: [NSLocalizedDescriptionKey: "Failed to configure input-only AUHAL"])
        }

        var devId = chosenDev
        guard AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devId,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "MacDirectMicRecorder", code: 504, userInfo: [NSLocalizedDescriptionKey: "Failed to bind microphone device"])
        }

        var hwDesc = AudioStreamBasicDescription()
        var descSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwDesc, &descSize) == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "MacDirectMicRecorder", code: 505, userInfo: [NSLocalizedDescriptionKey: "Failed to query microphone format"])
        }

        let rate = hwDesc.mSampleRate > 0 ? hwDesc.mSampleRate : 48_000
        self.hardwareSampleRate = rate

        var clientDesc = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientDesc, descSize) == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "MacDirectMicRecorder", code: 506, userInfo: [NSLocalizedDescriptionKey: "Failed to set mono Float32 capture stream"])
        }

        // Pre-allocate scratch render buffer (16,384 Float32 frames) so zero heap allocations occur on the realtime audio thread
        let capBytes = 16_384 * MemoryLayout<Float>.size
        if renderScratchPtr == nil || renderScratchByteCap < capBytes {
            renderScratchPtr?.deallocate()
            renderScratchPtr = UnsafeMutableRawPointer.allocate(byteCount: capBytes, alignment: 16)
            renderScratchByteCap = capBytes
        }

        var callbackStruct = AURenderCallbackStruct(
            inputProc: { refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ -> OSStatus in
                let recorder = Unmanaged<MacDirectMicRecorder>.fromOpaque(refCon).takeUnretainedValue()
                return recorder.handleRealtimeInput(
                    ioActionFlags: ioActionFlags,
                    inTimeStamp: inTimeStamp,
                    inBusNumber: inBusNumber,
                    inNumberFrames: inNumberFrames
                )
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        guard AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ) == noErr,
        AudioUnitInitialize(au) == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "MacDirectMicRecorder", code: 507, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize microphone AUHAL"])
        }

        self.audioUnit = au
        self.isUnitRunning = false
        self.warmDeviceId = chosenDev
        self.warmPreferBuiltIn = preferBuiltInMic
    }

    private func handleRealtimeInput(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        inTimeStamp: UnsafePointer<AudioTimeStamp>,
        inBusNumber: UInt32,
        inNumberFrames: UInt32
    ) -> OSStatus {
        guard let au = audioUnit,
              let scratch = renderScratchPtr else {
            return noErr
        }
        let frames = Int(inNumberFrames)
        let byteCount = frames * MemoryLayout<Float>.size
        guard frames > 0, byteCount <= renderScratchByteCap else { return noErr }

        let buf = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(byteCount), mData: scratch)
        var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: buf)
        let status = AudioUnitRender(au, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl)
        guard status == noErr else { return status }

        let fPtr = scratch.assumingMemoryBound(to: Float.self)
        var sumSq: Float = 0
        let step = frames > 512 ? 2 : 1
        var cnt = 0
        var i = 0
        while i < frames {
            let v = fPtr[i]
            sumSq += v * v
            cnt += 1
            i += step
        }
        let rms = cnt > 0 ? sqrt(sumSq / Float(cnt)) : 0
        let isSpeech = rms >= 0.0075

        var callbackToFire: ((Float, Bool) -> Void)? = nil
        let now = CFAbsoluteTimeGetCurrent()

        sampleLock.lock()
        if isCollecting {
            let maxSamples = Int(hardwareSampleRate * 120.0)
            if capturedSamples.count + frames <= maxSamples {
                capturedSamples.append(contentsOf: UnsafeBufferPointer(start: fPtr, count: frames))
            }
            if now - lastLevelEmitTime >= 0.036 || isSpeech {
                if now - lastLevelEmitTime >= 0.032 {
                    lastLevelEmitTime = now
                    callbackToFire = levelHandler
                }
            }
        }
        sampleLock.unlock()

        if let cb = callbackToFire {
            DispatchQueue.main.async {
                cb(rms, isSpeech)
            }
        }
        return noErr
    }

    private func stopRunningUnitKeepWarmOnIOQueue() {
        if let au = audioUnit, isUnitRunning {
            AudioOutputUnitStop(au)
            isUnitRunning = false
        }
    }

    private func tearDownUnitOnIOQueue() {
        if let au = audioUnit {
            if isUnitRunning {
                AudioOutputUnitStop(au)
            }
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        isUnitRunning = false
        warmDeviceId = 0
        warmPreferBuiltIn = nil
    }

    private static func isLidClosed() -> Bool {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        if let prop = IORegistryEntryCreateCFProperty(entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
            return prop
        }
        return false
    }

    private static func selectDirectHardwareInputDevice(preferBuiltIn: Bool, lidClosed: Bool? = nil) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return 0 }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return 0
        }

        let isClosed = lidClosed ?? isLidClosed()
        var builtInCandidate: AudioDeviceID = 0
        var externalHardwareCandidate: AudioDeviceID = 0

        for dev in ids {
            // Query TransportType FIRST so we NEVER poke Continuity Camera ('ccwd' = 0x63637764) / Aggregate / Virtual devices over AWDL IPC!
            var transAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var tSize: UInt32 = 4
            _ = AudioObjectGetPropertyData(dev, &transAddr, 0, nil, &tSize, &transport)

            if transport == kAudioDeviceTransportTypeAggregate
                || transport == kAudioDeviceTransportTypeVirtual
                || transport == 0x63637764 {
                continue
            }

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
            var alive: UInt32 = 1
            var aliveSize: UInt32 = 4
            _ = AudioObjectGetPropertyData(dev, &aliveAddr, 0, nil, &aliveSize, &alive)
            guard alive != 0 else { continue }

            if transport == kAudioDeviceTransportTypeBuiltIn {
                if builtInCandidate == 0 { builtInCandidate = dev }
                if preferBuiltIn && !isClosed {
                    return dev
                }
            } else if externalHardwareCandidate == 0 {
                externalHardwareCandidate = dev
            }
        }

        if preferBuiltIn && !isClosed && builtInCandidate != 0 {
            return builtInCandidate
        }
        if externalHardwareCandidate != 0 {
            return externalHardwareCandidate
        }
        if builtInCandidate != 0 {
            return builtInCandidate
        }

        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defDev: AudioDeviceID = 0
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defDev)
        return defDev
    }

    private static func resampleTo16k(samples: [Float], fromRate: Double) -> [Float] {
        guard !samples.isEmpty, fromRate > 0 else { return [] }
        if abs(fromRate - 16_000.0) < 1.0 {
            return samples
        }
        // Fast exact 3:1 low-pass decimation for 48kHz -> 16kHz
        if abs(fromRate - 48_000.0) < 1.0 {
            let outCount = samples.count / 3
            guard outCount > 0 else { return [] }
            var out = [Float](repeating: 0, count: outCount)
            for i in 0..<outCount {
                let base = i * 3
                out[i] = (samples[base] + samples[base + 1] + samples[base + 2]) * (1.0 / 3.0)
            }
            return out
        }

        let ratio = fromRate / 16_000.0
        let outCount = Int(Double(samples.count) / ratio)
        guard outCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: outCount)
        let maxIdx = samples.count - 1
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let i0 = min(maxIdx, Int(srcPos))
            let i1 = min(maxIdx, i0 + 1)
            let frac = Float(srcPos - Double(i0))
            out[i] = samples[i0] * (1.0 - frac) + samples[i1] * frac
        }
        return out
    }
}

// MARK: - Native Apple Neural Engine Parakeet Ultra CoreML ASR (`ParakeetUltraEngine`)

actor ParakeetUltraEngine {
    static let shared = ParakeetUltraEngine()

    struct TranscriptionOutput {
        let text: String
        let elapsedMs: Int
        let modelLabel: String
    }

    private var preprocessor: MLModel?
    private var encoder: MLModel?
    private var decoder: MLModel?
    private var joint: MLModel?
    private var vocab: [Int: String] = [:]
    private var blankId: Int = 8192
    private var loadedModelDir: String = ""

    nonisolated static func discoverModelDirectory() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default

        let directCandidates: [URL] = [
            home.appendingPathComponent("Library/Application Support/FluidAudio/Models/parakeet-ultra", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/AntigravityHUD/models/parakeet-ultra", isDirectory: true)
        ]
        for dir in directCandidates where hasRequiredModelFiles(in: dir, fm: fm) {
            return dir
        }

        let hfSnapshots = home.appendingPathComponent(
            ".cache/huggingface/hub/models--FluidInference--parakeet-tdt-0.6b-v3-coreml/snapshots",
            isDirectory: true
        )
        if let entries = try? fm.contentsOfDirectory(at: hfSnapshots, includingPropertiesForKeys: nil) {
            for snap in entries.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                if hasRequiredModelFiles(in: snap, fm: fm) {
                    return snap
                }
            }
        }
        return nil
    }

    nonisolated private static func hasRequiredModelFiles(in dir: URL, fm: FileManager) -> Bool {
        let required = ["Preprocessor.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc"]
        for item in required {
            if !fm.fileExists(atPath: dir.appendingPathComponent(item).path) {
                return false
            }
        }
        let hasEncoder = fm.fileExists(atPath: dir.appendingPathComponent("Encoder.mlmodelc").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("Encoder_v2.mlmodelc").path)
        let hasVocab = fm.fileExists(atPath: dir.appendingPathComponent("parakeet_v3_vocab.json").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("parakeet_vocab.json").path)
        return hasEncoder && hasVocab
    }

    nonisolated static func isAvailableOnDisk() -> Bool {
        discoverModelDirectory() != nil
    }

    func warmup() async -> Bool {
        do {
            try ensureLoaded()
            return true
        } catch {
            return false
        }
    }

    private func ensureLoaded() throws {
        if preprocessor != nil, encoder != nil, decoder != nil, joint != nil, !vocab.isEmpty {
            return
        }
        guard let dir = Self.discoverModelDirectory() else {
            throw NSError(
                domain: "ParakeetUltraEngine",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Parakeet Ultra CoreML models not found on disk"]
            )
        }

        let fm = FileManager.default
        let aneCfg = MLModelConfiguration()
        aneCfg.computeUnits = .cpuAndNeuralEngine

        let cpuCfg = MLModelConfiguration()
        cpuCfg.computeUnits = .cpuOnly

        let preURL = dir.appendingPathComponent("Preprocessor.mlmodelc")
        let encV2URL = dir.appendingPathComponent("Encoder_v2.mlmodelc")
        let encURL = fm.fileExists(atPath: encV2URL.path) ? encV2URL : dir.appendingPathComponent("Encoder.mlmodelc")
        let decURL = dir.appendingPathComponent("Decoder.mlmodelc")
        let jointURL = dir.appendingPathComponent("JointDecisionv3.mlmodelc")

        let vocabV3 = dir.appendingPathComponent("parakeet_v3_vocab.json")
        let vocabURL = fm.fileExists(atPath: vocabV3.path) ? vocabV3 : dir.appendingPathComponent("parakeet_vocab.json")

        let preModel = try MLModel(contentsOf: preURL, configuration: aneCfg)
        let encModel = try MLModel(contentsOf: encURL, configuration: aneCfg)
        let decModel = try MLModel(contentsOf: decURL, configuration: cpuCfg)
        let jointModel = try MLModel(contentsOf: jointURL, configuration: cpuCfg)

        let vocabData = try Data(contentsOf: vocabURL)
        guard let rawDict = try JSONSerialization.jsonObject(with: vocabData) as? [String: String] else {
            throw NSError(
                domain: "ParakeetUltraEngine",
                code: 422,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Parakeet vocabulary JSON"]
            )
        }

        var parsedVocab: [Int: String] = [:]
        parsedVocab.reserveCapacity(rawDict.count)
        for (k, v) in rawDict {
            if let idx = Int(k) {
                parsedVocab[idx] = v
            }
        }

        self.preprocessor = preModel
        self.encoder = encModel
        self.decoder = decModel
        self.joint = jointModel
        self.vocab = parsedVocab
        self.blankId = parsedVocab.count
        self.loadedModelDir = dir.path
    }

    func transcribeAudioFile(url: URL) throws -> TranscriptionOutput {
        var samples = try Self.decodeFileTo16kMono(url: url)
        defer {
            if !samples.isEmpty {
                samples.withUnsafeMutableBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        memset(base, 0, ptr.count * MemoryLayout<Float>.size)
                    }
                }
            }
        }
        return try transcribePCM16k(samples)
    }

    func transcribePCM16k(_ samples: [Float]) throws -> TranscriptionOutput {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard samples.count >= 2400 else {
            return TranscriptionOutput(text: "", elapsedMs: 0, modelLabel: "Parakeet Ultra")
        }

        var peak: Float = 0
        var sumSq: Float = 0
        for s in samples {
            let a = abs(s)
            if a > peak { peak = a }
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(samples.count))
        if peak < 0.007 || rms < 0.0016 {
            return TranscriptionOutput(text: "", elapsedMs: 0, modelLabel: "Parakeet Ultra")
        }

        try ensureLoaded()
        guard let pre = preprocessor,
              let enc = encoder,
              let dec = decoder,
              let jnt = joint else {
            throw NSError(domain: "ParakeetUltraEngine", code: 500)
        }

        let maxChunkSamples = 240_000 // 15.0s @ 16kHz
        var chunks: [ArraySlice<Float>] = []
        var pos = 0
        while pos < samples.count {
            if samples.count - pos <= maxChunkSamples {
                chunks.append(samples[pos..<samples.count])
                break
            }
            let searchStart = pos + 184_000 // 11.5s
            let searchEnd = min(samples.count - 320, pos + 236_800) // 14.8s
            var bestCut = min(samples.count, pos + 232_000)
            var bestEnergy = Float.greatestFiniteMagnitude
            var s = searchStart
            while s <= searchEnd {
                var e: Float = 0
                for k in 0..<320 {
                    let v = samples[s + k]
                    e += v * v
                }
                if e < bestEnergy {
                    bestEnergy = e
                    bestCut = s + 160
                }
                s += 160
            }
            chunks.append(samples[pos..<bestCut])
            pos = bestCut
        }

        let zeroH = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        let zeroC = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        let targetLen = try MLMultiArray(shape: [1], dataType: .int32)
        targetLen[0] = NSNumber(value: 1)

        func decoderStep(token: Int, hIn: MLMultiArray, cIn: MLMultiArray) throws -> (MLMultiArray, MLMultiArray, MLMultiArray) {
            let targets = try MLMultiArray(shape: [1, 1], dataType: .int32)
            targets[0] = NSNumber(value: Int32(token))
            let prov = try MLDictionaryFeatureProvider(dictionary: [
                "targets": targets,
                "target_length": targetLen,
                "h_in": hIn,
                "c_in": cIn
            ])
            let out = try dec.prediction(from: prov)
            guard let dOut = out.featureValue(for: "decoder")?.multiArrayValue,
                  let hOut = out.featureValue(for: "h_out")?.multiArrayValue,
                  let cOut = out.featureValue(for: "c_out")?.multiArrayValue else {
                throw NSError(domain: "ParakeetUltraEngine", code: 501)
            }
            return (dOut, hOut, cOut)
        }

        var pieces: [String] = []
        let sig = try MLMultiArray(shape: [1, 240_000], dataType: .float32)
        let sigPtr = sig.dataPointer.assumingMemoryBound(to: Float.self)
        defer {
            memset(sigPtr, 0, 240_000 * MemoryLayout<Float>.size)
        }

        for chunk in chunks {
            memset(zeroH.dataPointer, 0, zeroH.count * MemoryLayout<Float>.size)
            memset(zeroC.dataPointer, 0, zeroC.count * MemoryLayout<Float>.size)
            var (decOut, hCur, cCur) = try decoderStep(token: blankId, hIn: zeroH, cIn: zeroC)

            memset(sigPtr, 0, 240_000 * MemoryLayout<Float>.size)
            chunk.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    memcpy(sigPtr, base, chunk.count * MemoryLayout<Float>.size)
                }
            }
            let lenArr = try MLMultiArray(shape: [1], dataType: .int32)
            lenArr[0] = NSNumber(value: Int32(chunk.count))

            let preOut = try pre.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "audio_signal": sig,
                "audio_length": lenArr
            ]))
            guard let mel = preOut.featureValue(for: "mel")?.multiArrayValue,
                  let melLen = preOut.featureValue(for: "mel_length")?.multiArrayValue else {
                continue
            }

            let encOut = try enc.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "mel": mel,
                "mel_length": melLen
            ]))
            guard let encTensor = encOut.featureValue(for: "encoder")?.multiArrayValue,
                  let encLenArr = encOut.featureValue(for: "encoder_length")?.multiArrayValue else {
                continue
            }
            let encLen = Int(encLenArr[0].int32Value)
            let strides = encTensor.strides.map { $0.intValue }
            guard strides.count >= 3 else { continue }
            let strideD = strides[1]
            let strideT = strides[2]
            let encPtr = encTensor.dataPointer.assumingMemoryBound(to: Float.self)

            let encStep = try MLMultiArray(shape: [1, 1024, 1], dataType: .float32)
            let stepStrideD = encStep.strides[1].intValue
            let encStepPtr = encStep.dataPointer.assumingMemoryBound(to: Float.self)

            var t = 0
            var symbolsAtFrame = 0
            var tokenIds: [Int] = []

            while t < encLen {
                for d in 0..<1024 {
                    encStepPtr[d * stepStrideD] = encPtr[d * strideD + t * strideT]
                }
                let jOut = try jnt.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "encoder_step": encStep,
                    "decoder_step": decOut
                ]))
                guard let tokArr = jOut.featureValue(for: "token_id")?.multiArrayValue,
                      let durArr = jOut.featureValue(for: "duration")?.multiArrayValue else {
                    break
                }
                let tokId = Int(tokArr[0].int32Value)
                let dur = Int(durArr[0].int32Value)

                if tokId != blankId {
                    tokenIds.append(tokId)
                    let next = try decoderStep(token: tokId, hIn: hCur, cIn: cCur)
                    decOut = next.0
                    hCur = next.1
                    cCur = next.2
                }

                if dur > 0 {
                    t += dur
                    symbolsAtFrame = 0
                } else if tokId == blankId {
                    t += 1
                    symbolsAtFrame = 0
                } else {
                    symbolsAtFrame += 1
                    if symbolsAtFrame >= 10 {
                        t += 1
                        symbolsAtFrame = 0
                    }
                }
            }

            var segmentText = ""
            for id in tokenIds {
                guard let piece = vocab[id] else { continue }
                if piece.hasPrefix("<|") && piece.hasSuffix("|>") { continue }
                if piece == "<unk>" || piece == "<pad>" { continue }
                segmentText += piece.replacingOccurrences(of: "▁", with: " ")
            }
            let trimmed = segmentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                pieces.append(trimmed)
            }
        }

        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        let joined = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return TranscriptionOutput(text: joined, elapsedMs: elapsedMs, modelLabel: "Parakeet Ultra")
    }

    nonisolated static func resampleBuffersTo16kMono(_ buffers: [AVAudioPCMBuffer]) -> [Float] {
        guard let first = buffers.first else { return [] }
        let srcFormat = first.format
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            return []
        }

        let totalSrcFrames = buffers.reduce(0) { $0 + Int($1.frameLength) }
        guard totalSrcFrames > 0 else { return [] }
        let ratio = 16_000.0 / max(1.0, srcFormat.sampleRate)
        let cap = AVAudioFrameCount(Double(totalSrcFrames) * ratio) + 2048
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: max(2048, cap)) else {
            return []
        }

        var idx = 0
        var error: NSError?
        _ = converter.convert(to: outBuf, error: &error) { _, outStatus in
            while idx < buffers.count {
                let b = buffers[idx]
                idx += 1
                if b.frameLength > 0 {
                    outStatus.pointee = .haveData
                    return b
                }
            }
            outStatus.pointee = .endOfStream
            return nil
        }

        let count = Int(outBuf.frameLength)
        guard count > 0, let ptr = outBuf.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }

    nonisolated private static func decodeFileTo16kMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: file.processingFormat, to: dstFormat) else {
            throw NSError(domain: "ParakeetUltraEngine", code: 415)
        }

        let ratio = 16_000.0 / max(1.0, file.processingFormat.sampleRate)
        let estFrames = AVAudioFrameCount(Double(file.length) * ratio) + 4096
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: max(4096, estFrames)),
              let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw NSError(domain: "ParakeetUltraEngine", code: 416)
        }

        var eof = false
        var convErr: NSError?
        _ = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            if eof {
                outStatus.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: inBuf)
                if inBuf.frameLength == 0 {
                    eof = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inBuf
            } catch {
                eof = true
                outStatus.pointee = .endOfStream
                return nil
            }
        }
        if let convErr { throw convErr }
        let count = Int(outBuf.frameLength)
        guard count > 0, let ptr = outBuf.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }
}

// MARK: - Canonical Shared Lifelog + Spokenly Self-Learning Vocabulary (`VoiceVocabularyManager`)

struct VoiceVocabularyRule: Identifiable, Equatable, Codable {
    var id: String
    var original: String
    var replacement: String
    var source: String
    var count: Int
    var phoneticSimilarity: Double
    var createdAt: Double
    var updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case id
        case original
        case replacement
        case source
        case count
        case phoneticSimilarity = "phonetic_similarity"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(
        id: String = UUID().uuidString.uppercased(),
        original: String,
        replacement: String,
        source: String = "manual",
        count: Int = 1,
        phoneticSimilarity: Double = 1.0,
        createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.original = original
        self.replacement = replacement
        self.source = source
        self.count = count
        self.phoneticSimilarity = phoneticSimilarity
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let now = Date().timeIntervalSince1970
        self.id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString.uppercased()
        self.original = (try? c.decodeIfPresent(String.self, forKey: .original)) ?? ""
        self.replacement = (try? c.decodeIfPresent(String.self, forKey: .replacement)) ?? ""
        self.source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? "manual"
        self.count = (try? c.decodeIfPresent(Int.self, forKey: .count)) ?? 1
        self.phoneticSimilarity = (try? c.decodeIfPresent(Double.self, forKey: .phoneticSimilarity)) ?? 1.0
        self.createdAt = (try? c.decodeIfPresent(Double.self, forKey: .createdAt)) ?? now
        self.updatedAt = (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? now
    }
}

private struct VoiceVocabularyFileEnvelope: Codable {
    var version: Int
    var updatedAt: Double
    var rules: [VoiceVocabularyRule]
    var deletedOriginals: [String]
    var pendingCandidates: [String: Int]

    enum CodingKeys: String, CodingKey {
        case version
        case updatedAt = "updated_at"
        case rules
        case deletedOriginals = "deleted_originals"
        case pendingCandidates = "pending_candidates"
    }

    init(
        version: Int = 1,
        updatedAt: Double = Date().timeIntervalSince1970,
        rules: [VoiceVocabularyRule] = [],
        deletedOriginals: [String] = [],
        pendingCandidates: [String: Int] = [:]
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.rules = rules
        self.deletedOriginals = deletedOriginals
        self.pendingCandidates = pendingCandidates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        self.updatedAt = (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? Date().timeIntervalSince1970
        self.rules = (try? c.decodeIfPresent([VoiceVocabularyRule].self, forKey: .rules)) ?? []
        self.deletedOriginals = (try? c.decodeIfPresent([String].self, forKey: .deletedOriginals)) ?? []
        self.pendingCandidates = (try? c.decodeIfPresent([String: Int].self, forKey: .pendingCandidates)) ?? [:]
    }
}

@MainActor
final class VoiceVocabularyManager: ObservableObject {
    static let shared = VoiceVocabularyManager()

    @Published private(set) var rules: [VoiceVocabularyRule] = []
    @Published private(set) var lastLearnedBanner: String = ""
    @Published private(set) var spokenlySyncStatus: String = "Synced"

    struct RecentDictationEntry {
        let id: String?
        let text: String
        let bundleId: String
        let timestamp: Date
    }

    private let vocabURL: URL
    private let icloudExportURL: URL
    private let spokenlyBridgeURL = URL(string: "http://127.0.0.1:51089")!
    private var lastLoadedModDate: Date = .distantPast
    private var envelope = VoiceVocabularyFileEnvelope()
    private var compiledPatterns: [(regex: NSRegularExpression, replacement: String)] = []
    private var recentDictations: [RecentDictationEntry] = []
    private var processedSubmittedFingerprints: Set<String> = []
    private var processedSpokenlyIds: Set<String> = []

    // Active post-paste Accessibility edit watcher (runs strictly for <=18s after a paste; 0% idle CPU)
    private var axWatchTimer: Timer?
    private var axWatchStartedAt: Date = .distantPast
    private var axWatchedElement: AXUIElement?
    private var axWatchedDictationId: String?
    private var axInitialFullValue: String = ""
    private var axPastedSlice: String = ""
    private var axLatestEditedValue: String = ""
    private var axReturnKeyMonitor: Any?

    // Generic developer, AI & macOS/iOS vocabulary defaults (personal company/city rules load from local personal_seed_rules.json)
    private static let defaultSeedRules: [(String, String)] = [
        ("полкенли, поукенли, полканли, споукенли, споукен ли, спокен ли, сполкан ли, споукен", "Spokenly"),
        ("минос поклей", "меня Spokenly"),
        ("паракид ультра, паракит ультра", "Parakeet Ultra"),
        ("паракид, паракит", "Parakeet"),
        ("антигравити, анти-гравити, анти гравити, эти гравити, антигравите, монти gravity, anti-gravity", "Antigravity"),
        ("лайфлог, лайф лог, лайфлога, лайфлоге", "Lifelog"),
        ("когни", "Cognee"),
        ("тудуист, тутуист, туду ист, todo east", "Todoist"),
        ("ноушен, ноушене", "Notion"),
        ("обсидиан, обсидиана, обсидиане", "Obsidian"),
        ("в анки", "в Anki"),
        ("зохо", "Zoho"),
        ("третс, тредс, третса, третсом", "Threads"),
        ("в трессе", "в Threads"),
        ("линкедин, линкедине, винке дун", "LinkedIn"),
        ("гитхаб, гетхаб, гиткап, гитхабе, гетхабе, гитхаба, гетхаба, гит хаб", "GitHub"),
        ("гитлаб силай", "GitLab CLI"),
        ("гитлаб, гитлабе", "GitLab"),
        ("гидкракен, гиткракен", "GitKraken"),
        ("опенраутер, опен раутер, open раутер, open router", "OpenRouter"),
        ("опен хэндс, open hands", "OpenHands"),
        ("дипсик, дипсика, deep seek, deepsig, deep sig", "DeepSeek"),
        ("джемини, джеммини, гемини", "Gemini"),
        ("клод код, клауд код, clod code", "Claude Code"),
        ("виспер, уиспер", "Whisper"),
        ("элевен лабс, элевен лапс, eleven laps, eleven lapses, 11 labs", "ElevenLabs"),
        ("ламопарс, ламапарс", "LlamaParse"),
        ("гугл флоу", "Google Flow"),
        ("гугл ван", "Google One"),
        ("гугл драйв, гугл драйва", "Google Drive"),
        ("лангфьюз, ланг фьюз", "Langfuse"),
        ("лайвкит, лайв кит", "LiveKit"),
        ("клаудфлейр, клаудфлеер, клаудфлар", "Cloudflare"),
        ("хетцнер, хетзнер, хезнер, хедзнер, хедзнера", "Hetzner"),
        ("кантаб, контабо", "Contabo"),
        ("селектел, селектеле, селектейле", "Selectel"),
        ("в бегете, на бегете", "в Beget"),
        ("тейлскейл, tail scale", "Tailscale"),
        ("супабейз, супабейзе", "Supabase"),
        ("постгрейсквэл, постгрес", "PostgreSQL"),
        ("монгадебере, монгодб", "MongoDB"),
        ("тдлиб, тдлибе", "TDLib"),
        ("плейрайт, плейрайта, плейрайтов", "Playwright"),
        ("флаттер, флаттере, флаттеру", "Flutter"),
        ("пайтон", "Python"),
        ("свифт юай", "SwiftUI"),
        ("экскод, икскод, кскод", "Xcode"),
        ("тестфлайт, тест флайт", "TestFlight"),
        ("апстор, апстором, app storm", "App Store"),
        ("плейстор, плей стор", "Play Store"),
        ("страйп", "Stripe"),
        ("паддл, пэддл", "Paddle"),
        ("ревеню кэт, ревенюкэт", "RevenueCat"),
        ("капкат, capcat", "CapCut"),
        ("гопро", "GoPro"),
        ("биг блу баттен", "BigBlueButton"),
        ("авиасейлс, aviasils", "Aviasales"),
        ("айтерм", "iTerm2"),
        ("апл вотч, эппл вотч", "Apple Watch"),
        ("наушники рпс", "наушники AirPods"),
        ("эйрподс, аирподс", "AirPods"),
        ("макос, макось", "macOS"),
        ("мсп тул", "MCP tool"),
        ("мспи, мцп", "MCP"),
        ("апий", "API"),
        ("ю икс юай", "UX/UI"),
        ("пва, pva", "PWA"),
        ("атвс", "AWS"),
        ("джейсан", "JSON"),
        ("смтп", "SMTP"),
        ("яй бота, яй-бота", "AI-бота"),
        ("яй-ботов", "AI-ботов"),
        ("я-агентов", "AI-агентов"),
        ("по версии хока, по версиях хохан", "поверх всех окон")
    ]

    private static let stopwords: Set<String> = [
        "а", "без", "более", "будет", "будто", "бы", "был", "была", "были", "было", "быть",
        "в", "вам", "вас", "весь", "во", "вот", "все", "всего", "всех", "вы", "где", "да",
        "давай", "даже", "для", "до", "его", "ее", "если", "есть", "еще", "же", "за", "здесь",
        "и", "из", "или", "им", "их", "к", "как", "какая", "какой", "когда", "кто", "ли",
        "либо", "мне", "может", "мой", "мы", "на", "надо", "нам", "нас", "не", "него", "нее",
        "нет", "ни", "них", "но", "ну", "о", "об", "один", "он", "она", "они", "оно", "от",
        "очень", "по", "под", "пока", "после", "потом", "при", "про", "просто", "раз", "с",
        "сам", "свои", "свой", "себе", "себя", "сейчас", "скажи", "со", "так", "такая", "такое",
        "такой", "там", "тебе", "тебя", "тем", "то", "тоже", "только", "том", "тут", "ты",
        "у", "уже", "хотя", "чего", "чем", "через", "что", "чтобы", "чуть", "эта", "эти",
        "это", "этого", "этой", "этом", "этот", "эту", "я",
        "a", "about", "after", "all", "also", "am", "an", "and", "any", "are", "as", "at",
        "be", "been", "before", "but", "by", "can", "could", "did", "do", "does", "done",
        "for", "from", "get", "got", "had", "has", "have", "he", "her", "here", "him", "his",
        "how", "i", "if", "in", "into", "is", "it", "its", "just", "like", "make", "me",
        "more", "my", "need", "new", "no", "not", "now", "of", "on", "one", "only", "or",
        "other", "our", "out", "over", "same", "see", "she", "should", "so", "some", "such",
        "than", "that", "the", "their", "them", "then", "there", "these", "they", "this",
        "to", "too", "up", "use", "very", "want", "was", "we", "were", "what", "when",
        "where", "which", "who", "why", "will", "with", "would", "you", "your"
    ]

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.vocabURL = home.appendingPathComponent("Library/Application Support/Lifelog/voice_vocabulary.json")
        self.icloudExportURL = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/spokenly-word-replacements.json")
        reloadIfNeeded(force: true)
        Task {
            await syncWithSpokenly()
        }
    }

    var canonicalFilePath: String {
        vocabURL.path
    }

    var totalVariantCount: Int {
        rules.reduce(0) { $0 + Self.splitVariants($1.original).count }
    }

    var autoLearnedCount: Int {
        rules.filter { $0.source == "auto_learned" }.count
    }

    func reloadIfNeeded(force: Bool = false) {
        let fm = FileManager.default
        if fm.fileExists(atPath: vocabURL.path),
           let attrs = try? fm.attributesOfItem(atPath: vocabURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            if !force && modDate == lastLoadedModDate {
                return
            }
            if let data = try? Data(contentsOf: vocabURL),
               let decoded = try? JSONDecoder().decode(VoiceVocabularyFileEnvelope.self, from: data) {
                self.envelope = decoded
                self.lastLoadedModDate = modDate
                if seedMissingDefaults() {
                    saveToDisk()
                } else {
                    publishAndCompile()
                }
                return
            }
        }

        self.envelope = VoiceVocabularyFileEnvelope()
        _ = seedMissingDefaults()
        saveToDisk()
    }

    private func loadPersonalSeedRules() -> [(String, String)] {
        let personalURL = vocabURL.deletingLastPathComponent().appendingPathComponent("personal_seed_rules.json")
        guard let data = try? Data(contentsOf: personalURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var out: [(String, String)] = []
        for item in arr {
            let orig = (item["original"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let repl = (item["replacement"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !orig.isEmpty && !repl.isEmpty {
                out.append((orig, repl))
            }
        }
        return out
    }

    private func seedMissingDefaults() -> Bool {
        let deleted = Set(envelope.deletedOriginals.map { $0.lowercased() })
        var existingVariants = Set<String>()
        var indexByRepl: [String: Int] = [:]

        for (idx, r) in envelope.rules.enumerated() {
            indexByRepl[r.replacement.lowercased()] = idx
            for v in Self.splitVariants(r.original) {
                existingVariants.insert(v.lowercased())
            }
        }

        var changed = false
        let now = Date().timeIntervalSince1970
        let combinedSeeds = Self.defaultSeedRules + loadPersonalSeedRules()
        for (origSpec, repl) in combinedSeeds {
            let newVars = Self.splitVariants(origSpec).filter {
                !existingVariants.contains($0.lowercased()) && !deleted.contains($0.lowercased())
            }
            guard !newVars.isEmpty else { continue }
            if let idx = indexByRepl[repl.lowercased()] {
                let merged = Self.splitVariants(envelope.rules[idx].original) + newVars
                envelope.rules[idx].original = merged.joined(separator: ", ")
                envelope.rules[idx].updatedAt = now
            } else {
                let r = VoiceVocabularyRule(
                    original: newVars.joined(separator: ", "),
                    replacement: repl,
                    source: "seeded",
                    count: 1,
                    phoneticSimilarity: 1.0,
                    createdAt: now,
                    updatedAt: now
                )
                envelope.rules.append(r)
                indexByRepl[repl.lowercased()] = envelope.rules.count - 1
            }
            for v in newVars {
                existingVariants.insert(v.lowercased())
            }
            changed = true
        }
        return changed
    }

    private func saveToDisk() {
        envelope.updatedAt = Date().timeIntervalSince1970
        let fm = FileManager.default
        let dir = vocabURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(envelope) {
            let tmp = dir.appendingPathComponent(".voice_vocabulary.\(ProcessInfo.processInfo.processIdentifier).tmp")
            try? data.write(to: tmp, options: .atomic)
            _ = try? fm.replaceItemAt(vocabURL, withItemAt: tmp)
            if let attrs = try? fm.attributesOfItem(atPath: vocabURL.path),
               let modDate = attrs[.modificationDate] as? Date {
                lastLoadedModDate = modDate
            }
        }
        publishAndCompile()
        _ = exportSpokenlyJSONData(writeICloud: true)
    }

    /// Exports Spokenly-compatible Word Replacements JSON array and mirrors it to iCloud Drive for 2-tap iPhone import.
    @discardableResult
    func exportSpokenlyJSONData(writeICloud: Bool = true) -> Data? {
        let appleReferenceEpoch: Double = 978_307_200.0
        var items: [[String: Any]] = []
        for r in envelope.rules {
            let orig = r.original.trimmingCharacters(in: .whitespacesAndNewlines)
            let repl = r.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !orig.isEmpty, !repl.isEmpty else { continue }
            items.append([
                "createdAt": r.createdAt - appleReferenceEpoch,
                "id": r.id.uppercased(),
                "isRegex": false,
                "original": orig,
                "replacement": repl,
                "timing": "both"
            ])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        if writeICloud {
            let fm = FileManager.default
            let icloudDir = icloudExportURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: icloudDir.path, isDirectory: &isDir), isDir.boolValue {
                try? data.write(to: icloudExportURL, options: .atomic)
            }
        }
        return data
    }

    private func publishAndCompile() {
        let sortedRules = envelope.rules.sorted { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.replacement < b.replacement
        }
        self.rules = sortedRules

        var pairs: [(variant: String, replacement: String)] = []
        for rule in sortedRules {
            let repl = rule.replacement
            for variant in Self.splitVariants(rule.original) {
                if variant == repl { continue }
                pairs.append((variant, repl))
            }
        }
        pairs.sort { a, b in
            if a.variant.count != b.variant.count { return a.variant.count > b.variant.count }
            return a.variant.lowercased() < b.variant.lowercased()
        }

        let boundary = "0-9A-Za-z\\u0400-\\u04FF"
        var compiled: [(NSRegularExpression, String)] = []
        for (variant, repl) in pairs {
            var escaped = NSRegularExpression.escapedPattern(for: variant)
            escaped = escaped.replacingOccurrences(of: " ", with: "\\s+")
            let pattern = "(?<![\(boundary)])\(escaped)(?![\(boundary)])"
            if let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                compiled.append((rx, repl))
            }
        }
        self.compiledPatterns = compiled
    }

    func apply(to text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        reloadIfNeeded()

        var out = text
        let safeTemplate: (String) -> String = { NSRegularExpression.escapedTemplate(for: $0) }
        for (rx, repl) in compiledPatterns {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = rx.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: safeTemplate(repl))
        }
        return out
    }

    @discardableResult
    func upsertRule(
        original: String,
        replacement: String,
        source: String = "manual",
        phoneticSimilarity: Double? = nil,
        pushToSpokenly: Bool = true
    ) -> VoiceVocabularyRule? {
        reloadIfNeeded()
        let cleanRepl = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        let variants = Self.splitVariants(original).filter { $0.lowercased() != cleanRepl.lowercased() }
        guard !variants.isEmpty, !cleanRepl.isEmpty else { return nil }

        let incomingLower = Set(variants.map { $0.lowercased() })
        envelope.deletedOriginals.removeAll { incomingLower.contains($0.lowercased()) }

        var kept: [VoiceVocabularyRule] = []
        var targetIndex: Int? = nil

        for var r in envelope.rules {
            if r.replacement.lowercased() == cleanRepl.lowercased() {
                targetIndex = kept.count
                kept.append(r)
                continue
            }
            let rem = Self.splitVariants(r.original).filter { !incomingLower.contains($0.lowercased()) }
            if !rem.isEmpty {
                r.original = rem.joined(separator: ", ")
                kept.append(r)
            }
        }
        envelope.rules = kept

        let now = Date().timeIntervalSince1970
        let saved: VoiceVocabularyRule
        if let idx = targetIndex {
            var existingVars = Self.splitVariants(envelope.rules[idx].original)
            var existingLower = Set(existingVars.map { $0.lowercased() })
            var addedAny = false
            for v in variants where !existingLower.contains(v.lowercased()) {
                existingVars.append(v)
                existingLower.insert(v.lowercased())
                addedAny = true
            }
            envelope.rules[idx].original = existingVars.joined(separator: ", ")
            envelope.rules[idx].replacement = cleanRepl
            if addedAny || source == "auto_learned" {
                envelope.rules[idx].count += 1
            }
            if source == "auto_learned" {
                envelope.rules[idx].source = "auto_learned"
            }
            if let sim = phoneticSimilarity {
                envelope.rules[idx].phoneticSimilarity = sim
            }
            envelope.rules[idx].updatedAt = now
            saved = envelope.rules[idx]
        } else {
            let sim = phoneticSimilarity ?? Self.phoneticSimilarity(variants[0], cleanRepl)
            let created = VoiceVocabularyRule(
                original: variants.joined(separator: ", "),
                replacement: cleanRepl,
                source: source,
                count: 1,
                phoneticSimilarity: sim,
                createdAt: now,
                updatedAt: now
            )
            envelope.rules.append(created)
            saved = created
        }

        saveToDisk()

        if pushToSpokenly {
            let origToPush = saved.original
            let replToPush = saved.replacement
            Task {
                await pushRuleToSpokenly(original: origToPush, replacement: replToPush)
            }
        }
        return saved
    }

    func removeRule(id: String) {
        reloadIfNeeded()
        guard let idx = envelope.rules.firstIndex(where: { $0.id == id }) else { return }
        let removed = envelope.rules.remove(at: idx)
        for v in Self.splitVariants(removed.original) {
            let low = v.lowercased()
            if !envelope.deletedOriginals.contains(low) {
                envelope.deletedOriginals.append(low)
            }
        }
        saveToDisk()
        let origSpec = removed.original
        Task {
            await removeRuleFromSpokenly(original: origSpec)
        }
    }

    // MARK: - Self-Learning From User Edits (Accessibility + Antigravity Transcript + Spokenly History)

    func recordRecentDictation(text: String, bundleId: String, dictationId: String? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 3 else { return }
        let now = Date()
        recentDictations.removeAll { now.timeIntervalSince($0.timestamp) > 120 }
        recentDictations.append(RecentDictationEntry(id: dictationId, text: clean, bundleId: bundleId, timestamp: now))
    }

    /// Invoked by `AntigravityMonitor` whenever a `USER_INPUT` message lands in `transcript.jsonl`.
    /// Learns corrections from BOTH our own hotkey pastes AND recent Spokenly pastes!
    func observeSubmittedAntigravityUserInput(text: String, createdAtISO: String?) {
        guard HUDSettings.shared.voiceAutoLearnCorrections else { return }
        let submitted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard submitted.count >= 4 else { return }

        let fp = "\(createdAtISO ?? "")|\(submitted.prefix(160))"
        if processedSubmittedFingerprints.contains(fp) { return }
        processedSubmittedFingerprints.insert(fp)
        if processedSubmittedFingerprints.count > 400 {
            processedSubmittedFingerprints.removeAll()
            processedSubmittedFingerprints.insert(fp)
        }

        // Pull recent Spokenly dictations from today's Spokenly History folder so Spokenly edits auto-learn too
        ingestRecentSpokenlyDictations()

        let now = Date()
        recentDictations.removeAll { now.timeIntervalSince($0.timestamp) > 120 }

        var bestCandidate: RecentDictationEntry? = nil
        var bestScore: Double = 0
        for cand in recentDictations.reversed() {
            if cand.text == submitted { return }
            let overlap = Self.wordSequenceSimilarity(cand.text, submitted)
            if overlap >= 0.55 && overlap > bestScore {
                bestScore = overlap
                bestCandidate = cand
            }
        }

        if let matched = bestCandidate {
            _ = learnFromEdit(pastedText: matched.text, editedText: submitted, dictationId: matched.id)
        }
    }

    private func ingestRecentSpokenlyDictations() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let todayFolder = home.appendingPathComponent("Library/Application Support/Spokenly/History/\(fmt.string(from: Date()))")
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: todayFolder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-95)
        for url in urls where url.pathExtension == "json" {
            let stem = url.deletingPathExtension().lastPathComponent
            if processedSpokenlyIds.contains(stem) { continue }
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let mdate = vals.contentModificationDate,
                  mdate >= cutoff else {
                continue
            }
            processedSpokenlyIds.insert(stem)
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = root["content"] as? [String: Any],
                  let dict = content["dictation"] as? [String: Any],
                  let d0 = dict["_0"] as? [String: Any],
                  let succ = d0["success"] as? [String: Any],
                  let s0 = succ["_0"] as? [String: Any],
                  let stages = s0["stages"] as? [[String: Any]],
                  let lastText = (stages.last?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !lastText.isEmpty else {
                continue
            }
            let bundleId = (s0["pasteDestination"] as? [String: Any])?["bundleIdentifier"] as? String ?? ""
            let corrected = apply(to: lastText)
            recordRecentDictation(text: lastText, bundleId: bundleId)
            if corrected != lastText {
                recordRecentDictation(text: corrected, bundleId: bundleId)
            }
        }
    }

    /// Watches the focused macOS Accessibility text element for up to 18s after a Smart Paste
    /// so manual corrections in Telegram, Chrome, Notes, etc. auto-learn with 0% idle CPU.
    func startPostPasteAccessibilityWatch(pastedText: String, dictationId: String? = nil) {
        stopPostPasteAccessibilityWatch(commitPending: true)
        guard HUDSettings.shared.voiceAutoLearnCorrections,
              AXIsProcessTrusted() else { return }

        let sysWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return
        }
        let elem = focused as! AXUIElement
        let initialVal = Self.readAXStringValue(elem) ?? ""

        self.axWatchedElement = elem
        self.axWatchedDictationId = dictationId
        self.axInitialFullValue = initialVal
        self.axPastedSlice = pastedText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.axLatestEditedValue = initialVal
        self.axWatchStartedAt = Date()

        // Capture Return/Enter key press before chat apps clear the text box on send
        axReturnKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 36 || event.keyCode == 76 {
                Task { @MainActor in
                    self?.stopPostPasteAccessibilityWatch(commitPending: true)
                }
            }
        }

        axWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickPostPasteAccessibilityWatch()
            }
        }
    }

    private func tickPostPasteAccessibilityWatch() {
        guard let elem = axWatchedElement else {
            stopPostPasteAccessibilityWatch(commitPending: false)
            return
        }
        if Date().timeIntervalSince(axWatchStartedAt) > 18.0 {
            stopPostPasteAccessibilityWatch(commitPending: true)
            return
        }
        if let val = Self.readAXStringValue(elem) {
            let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty && !axLatestEditedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Input field was just submitted/cleared! Commit what the user edited right before clearing.
                stopPostPasteAccessibilityWatch(commitPending: true)
                return
            }
            if !trimmed.isEmpty {
                if axInitialFullValue.isEmpty {
                    axInitialFullValue = val
                }
                axLatestEditedValue = val
            }
        }
    }

    func stopPostPasteAccessibilityWatch(commitPending: Bool) {
        axWatchTimer?.invalidate()
        axWatchTimer = nil
        if let mon = axReturnKeyMonitor {
            NSEvent.removeMonitor(mon)
            axReturnKeyMonitor = nil
        }

        let initial = axInitialFullValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let latest = axLatestEditedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let pasted = axPastedSlice
        let watchedId = axWatchedDictationId

        axWatchedElement = nil
        axWatchedDictationId = nil
        axInitialFullValue = ""
        axLatestEditedValue = ""
        axPastedSlice = ""

        if commitPending, !latest.isEmpty {
            let baseline = initial.isEmpty ? pasted : initial
            if !baseline.isEmpty, baseline != latest {
                _ = learnFromEdit(pastedText: baseline, editedText: latest, dictationId: watchedId)
            }
        }
    }

    nonisolated private static func readAXStringValue(_ element: AXUIElement) -> String? {
        var valRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef) == .success,
           let str = valRef as? String {
            return str
        }
        return nil
    }

    @discardableResult
    func learnFromEdit(pastedText: String, editedText: String, dictationId: String? = nil) -> [VoiceVocabularyRule] {
        let srcClean = pastedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let dstClean = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !srcClean.isEmpty, !dstClean.isEmpty, srcClean != dstClean else { return [] }

        let srcTokens = Self.extractWordTokens(srcClean)
        let dstTokens = Self.extractWordTokens(dstClean)
        guard !srcTokens.isEmpty, !dstTokens.isEmpty else { return [] }

        let ops = Self.diffReplaceSpans(
            src: srcTokens.map { $0.lowercased() },
            dst: dstTokens.map { $0.lowercased() }
        )
        guard ops.similarity >= 0.55 else { return [] }

        reloadIfNeeded()
        var learnedRules: [VoiceVocabularyRule] = []

        for span in ops.replacements {
            let srcLen = span.srcRange.count
            let dstLen = span.dstRange.count
            guard (1...3).contains(srcLen), (1...3).contains(dstLen) else { continue }

            var origPhrase = srcTokens[span.srcRange].joined(separator: " ")
            var replPhrase = dstTokens[span.dstRange].joined(separator: " ")
            var origLower = origPhrase.lowercased()
            let replLower = replPhrase.lowercased()

            if origLower == replLower { continue }
            if origLower.count < 3 || replPhrase.count < 2 { continue }
            if origLower.allSatisfy(\.isNumber) || replPhrase.allSatisfy(\.isNumber) { continue }
            if srcLen == 1 && Self.stopwords.contains(origLower) { continue }
            if srcTokens[span.srcRange].allSatisfy({ Self.stopwords.contains($0.lowercased()) }) { continue }

            var sim = Self.phoneticSimilarity(origPhrase, replPhrase)

            // Isolate sharpest single-word phonetic pair inside a 2-3 word edit span
            if srcLen >= 2 && dstLen >= 2 && sim < 0.62 {
                var bestSub: (String, String, Double)? = nil
                for sw in srcTokens[span.srcRange] where sw.count >= 4 && !Self.stopwords.contains(sw.lowercased()) {
                    for dw in dstTokens[span.dstRange] where dw.count >= 3 && sw.lowercased() != dw.lowercased() {
                        let subSim = Self.phoneticSimilarity(sw, dw)
                        if subSim >= 0.62 && (bestSub == nil || subSim > bestSub!.2) {
                            bestSub = (sw, dw, subSim)
                        }
                    }
                }
                if let bestSub {
                    origPhrase = bestSub.0
                    replPhrase = bestSub.1
                    origLower = origPhrase.lowercased()
                    sim = bestSub.2
                }
            }

            var promote = false
            if sim >= 0.62 {
                promote = true
            } else if sim >= 0.50 {
                let key = "\(origLower)=>\(replPhrase)"
                let cnt = (envelope.pendingCandidates[key] ?? 0) + 1
                envelope.pendingCandidates[key] = cnt
                saveToDisk()
                if cnt >= 2 {
                    promote = true
                }
            }

            if promote,
               let saved = upsertRule(
                original: origPhrase,
                replacement: replPhrase,
                source: "auto_learned",
                phoneticSimilarity: sim,
                pushToSpokenly: true
               ) {
                learnedRules.append(saved)
                lastLearnedBanner = "Auto-learned: \(origPhrase) -> \(replPhrase)"
            }
        }

        // Always persist user edit back into Lifelog DictationHistory so future AI agent passes can audit exact diffs + audio
        DictationHistoryArchiver.shared.recordUserEdit(
            dictationId: dictationId,
            pastedText: srcClean,
            finalEditedText: dstClean,
            learnedRules: learnedRules
        )

        return learnedRules
    }

    // MARK: - Spokenly Two-Way Local Bridge Sync (`127.0.0.1:51089`)

    private func callSpokenlyTool(name: String, arguments: [String: Any]) async -> Any? {
        var req = URLRequest(url: spokenlyBridgeURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.2
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments
            ]
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        req.httpBody = reqData

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.2
        cfg.timeoutIntervalForResource = 1.8
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any] else {
            return nil
        }
        if let content = result["content"] as? [[String: Any]],
           let txt = content.first?["text"] as? String {
            if let innerData = txt.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: innerData) {
                return parsed
            }
            return txt
        }
        return result
    }

    private func pushRuleToSpokenly(original: String, replacement: String) async {
        _ = await callSpokenlyTool(name: "add_word_replacement", arguments: [
            "original": original,
            "replacement": replacement,
            "timing": "both"
        ])
    }

    private func removeRuleFromSpokenly(original: String) async {
        _ = await callSpokenlyTool(name: "remove_word_replacement", arguments: [
            "original": original
        ])
    }

    func syncWithSpokenly() async {
        reloadIfNeeded()
        guard let list = await callSpokenlyTool(name: "list_word_replacements", arguments: [:]) as? [[String: Any]] else {
            spokenlySyncStatus = "Local Lifelog dictionary active (Spokenly closed)"
            return
        }

        var remoteVars = Set<String>()
        var imported = 0
        for item in list {
            let orig = ((item["original"] as? String) ?? (item["find"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let repl = ((item["replacement"] as? String) ?? (item["replace"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !orig.isEmpty, !repl.isEmpty else { continue }
            for v in Self.splitVariants(orig) {
                remoteVars.insert(v.lowercased())
            }
            let localVars = Set(rules.flatMap { Self.splitVariants($0.original).map { $0.lowercased() } })
            if Self.splitVariants(orig).contains(where: { !localVars.contains($0.lowercased()) }) {
                if upsertRule(original: orig, replacement: repl, source: "spokenly_sync", pushToSpokenly: false) != nil {
                    imported += 1
                }
            }
        }

        var exported = 0
        for r in rules {
            let vars = Self.splitVariants(r.original)
            if vars.contains(where: { !remoteVars.contains($0.lowercased()) }) {
                await pushRuleToSpokenly(original: r.original, replacement: r.replacement)
                exported += 1
            }
        }
        spokenlySyncStatus = "Synced with Spokenly + Lifelog (\(rules.count) rules, +\(imported) in / +\(exported) out)"
    }

    // MARK: - Bilingual RU/EN Phonetic Skeleton & Token Alignment Helpers

    nonisolated static func splitVariants(_ spec: String) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for part in spec.split(separator: ",") {
            let cleaned = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let key = cleaned.lowercased()
            if !cleaned.isEmpty && !seen.contains(key) {
                seen.insert(key)
                out.append(cleaned)
            }
        }
        return out
    }

    nonisolated static func extractWordTokens(_ text: String) -> [String] {
        let pattern = "[0-9A-Za-z\\u0400-\\u04FF]+(?:[-'][0-9A-Za-z\\u0400-\\u04FF]+)*"
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return rx.matches(in: text, range: nsRange).compactMap { m in
            Range(m.range, in: text).map { String(text[$0]) }
        }
    }

    nonisolated private static let cyrMap: [Character: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "o",
        "ж": "zh", "з": "z", "и": "i", "й": "i", "к": "k", "л": "l", "м": "m",
        "н": "n", "о": "a", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
        "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sh",
        "ъ": "", "ы": "i", "ь": "", "э": "e", "ю": "u", "я": "a"
    ]

    nonisolated static func phoneticSkeleton(_ input: String) -> String {
        var s = input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        let clusters: [(String, String)] = [
            ("ight", "ait"), ("ough", "o"), ("ph", "f"), ("ck", "k"), ("qu", "kv"),
            ("sh", "§"), ("ch", "‡"), ("zh", "ž"), ("th", "t"), ("gh", "g"),
            ("ee", "i"), ("ea", "i"), ("oo", "u"), ("ou", "au"), ("ow", "au"),
            ("ai", "ei"), ("ay", "ei")
        ]
        for (src, dst) in clusters {
            s = s.replacingOccurrences(of: src, with: dst)
        }

        var mapped = ""
        for ch in s {
            if let cyr = cyrMap[ch] {
                mapped += cyr
            } else if ch == "§" {
                mapped += "sh"
            } else if ch == "‡" {
                mapped += "ch"
            } else if ch == "ž" {
                mapped += "zh"
            } else if ch >= "a" && ch <= "z" {
                switch ch {
                case "c", "q": mapped += "k"
                case "w":      mapped += "v"
                case "x":      mapped += "ks"
                case "y":      mapped += "i"
                case "o":      mapped += "a"
                default:       mapped.append(ch)
                }
            } else if ch.isNumber {
                mapped.append(ch)
            }
        }

        mapped = mapped.replacingOccurrences(of: "dt", with: "t").replacingOccurrences(of: "td", with: "t")
        guard !mapped.isEmpty else { return "" }

        var collapsed = ""
        var prev: Character? = nil
        for ch in mapped where ch != prev {
            collapsed.append(ch)
            prev = ch
        }
        return collapsed
    }

    nonisolated static func phoneticSimilarity(_ a: String, _ b: String) -> Double {
        let pa = Array(phoneticSkeleton(a))
        let pb = Array(phoneticSkeleton(b))
        guard !pa.isEmpty, !pb.isEmpty else { return 0 }
        if pa == pb { return 1.0 }

        let fullSim = charSequenceRatio(pa, pb)
        let vowels: Set<Character> = ["a", "e", "i", "u"]
        let fold: (Character) -> Character = { c in
            switch c {
            case "d": return "t"
            case "g": return "k"
            case "b": return "p"
            case "z": return "s"
            default:  return c
            }
        }
        let ca = pa.filter { !vowels.contains($0) }.map(fold)
        let cb = pb.filter { !vowels.contains($0) }.map(fold)
        if !ca.isEmpty && !cb.isEmpty {
            let consSim = charSequenceRatio(ca, cb)
            return max(fullSim, 0.45 * fullSim + 0.55 * consSim)
        }
        return fullSim
    }

    nonisolated private static func charSequenceRatio(_ a: [Character], _ b: [Character]) -> Double {
        let total = a.count + b.count
        guard total > 0 else { return 1.0 }
        let lcs = lcsLength(a, b)
        return Double(2 * lcs) / Double(total)
    }

    nonisolated static func wordSequenceSimilarity(_ a: String, _ b: String) -> Double {
        let ta = extractWordTokens(a).map { $0.lowercased() }
        let tb = extractWordTokens(b).map { $0.lowercased() }
        let total = ta.count + tb.count
        guard total > 0 else { return 0 }
        return Double(2 * lcsLength(ta, tb)) / Double(total)
    }

    nonisolated private static func lcsLength<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty || b.isEmpty { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            for (j, y) in b.enumerated() {
                curr[j + 1] = (x == y) ? (prev[j] + 1) : max(prev[j + 1], curr[j])
            }
            swap(&prev, &curr)
            for k in 0..<curr.count { curr[k] = 0 }
        }
        return prev[b.count]
    }

    struct ReplaceSpan {
        let srcRange: Range<Int>
        let dstRange: Range<Int>
    }

    nonisolated private static func diffReplaceSpans(src: [String], dst: [String]) -> (similarity: Double, replacements: [ReplaceSpan]) {
        let n = src.count
        let m = dst.count
        guard n > 0, m > 0 else { return (0, []) }

        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if src[i] == dst[j] {
                    dp[i][j] = 1 + dp[i + 1][j + 1]
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        let sim = Double(2 * dp[0][0]) / Double(n + m)
        var matches: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < n && j < m {
            if src[i] == dst[j] {
                matches.append((i, j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        matches.append((n, m))

        var spans: [ReplaceSpan] = []
        var prevI = 0
        var prevJ = 0
        for (mi, mj) in matches {
            if mi > prevI && mj > prevJ {
                spans.append(ReplaceSpan(srcRange: prevI..<mi, dstRange: prevJ..<mj))
            }
            prevI = mi + 1
            prevJ = mj + 1
        }
        return (sim, spans)
    }
}

// MARK: - Universal Spokenly-Style Smart Paste (`MacSmartPasteService`)

// MARK: - Zero-Latency Text Formatting & Voice Edit Selected Text (`VoiceTextFormatter`, `VoiceSelectedTextEditor`)

enum VoiceTextFormatter {
    private static let preservedTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(https?://\S+|(?:~|/(?:Users|Applications|Library|System|var|tmp|opt|etc))/\S+)"#,
        options: []
    )

    /// Deterministic <0.05 ms lowercase transform that preserves URLs and Unix file paths.
    nonisolated static func applyLowercasePreservingURLs(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        guard let regex = preservedTokenRegex else {
            return text.localizedLowercase
        }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        if matches.isEmpty {
            return text.localizedLowercase
        }

        var result = ""
        result.reserveCapacity(text.count)
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let seg = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                result.append(seg.localizedLowercase)
            }
            result.append(ns.substring(with: m.range))
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
            result.append(tail.localizedLowercase)
        }
        return result
    }

    nonisolated static func instructionRequestsFormalOrUppercase(_ instruction: String) -> Bool {
        let low = instruction.localizedLowercase
        let markers = [
            "капсом", "заглавн", "большими буквами", "с большой буквы",
            "формальн", "официальн", "делов", "uppercase", "all caps",
            "capitalize", "formal", "business tone"
        ]
        return markers.contains { low.contains($0) }
    }

    private static let defaultBlacklistedFillers: [String] = [
        "uh", "uhh", "uhhh", "um", "umm", "ummm", "erm", "hmm", "hmmm", "oh oh"
    ]

    /// Deterministic <0.1 ms stripper for English hesitation fillers (`uh`, `um`, `oh oh`, etc.) and custom blacklisted words.
    /// Preserves surrounding punctuation cleanly without touching partial word matches (e.g., `ohio`, `umbrella`).
    nonisolated static func stripBlacklistedFillers(_ text: String, blacklistSpec: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        var rawItems = blacklistSpec
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if rawItems.isEmpty {
            rawItems = defaultBlacklistedFillers
        }

        // Deduplicate case-insensitively and sort longest-first so multi-word entries ("oh oh") match before single words
        var seen = Set<String>()
        var items: [String] = []
        for item in rawItems {
            let key = item.lowercased()
            if seen.insert(key).inserted {
                items.append(item)
            }
        }
        items.sort { $0.count > $1.count }

        let boundary = "0-9A-Za-z\\u0400-\\u04FF"
        var out = trimmed

        // 1. Always collapse repeated "oh oh" / "oh, oh, oh" hesitation chains (2+ consecutive "oh"s)
        if let repeatedOhRx = try? NSRegularExpression(
            pattern: "(?<![\(boundary)])oh(?:[\\s,]+oh)+(?![\(boundary)])",
            options: [.caseInsensitive]
        ) {
            out = stripMatchesPreservingPunctuation(in: out, corePattern: "(?<![\(boundary)])oh(?:[\\s,]+oh)+(?![\(boundary)])")
            _ = repeatedOhRx
        }

        // 2. Strip each blacklisted word/phrase with whole-word boundaries
        for item in items {
            let escaped = NSRegularExpression.escapedPattern(for: item)
                .replacingOccurrences(of: "\\ ", with: "[\\s,]+")
            let corePattern = "(?<![\(boundary)])\(escaped)(?![\(boundary)])"
            out = stripMatchesPreservingPunctuation(in: out, corePattern: corePattern)
        }

        // 3. Clean up any punctuation/whitespace artifacts left after removal
        let cleanupRules: [(String, String)] = [
            (#"\s{2,}"#, " "),
            (#"\s+([,.!?;:])"#, "$1"),
            (#"([,;:])(?:\s*[,;:])+"#, "$1"),
            (#"([.!?])\s*[,;:]+"#, "$1"),
            (#"^\s*[,;:\-]+\s*"#, ""),
            (#"\s*[,;:]+\s*$"#, ""),
            (#"\s{2,}"#, " "),
        ]
        for (pat, repl) in cleanupRules {
            if let rx = try? NSRegularExpression(pattern: pat, options: []) {
                let ns = out as NSString
                out = rx.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: repl)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func stripMatchesPreservingPunctuation(in text: String, corePattern: String) -> String {
        var out = text
        // Case A: ", <filler>," -> ","
        if let rx = try? NSRegularExpression(pattern: ",\\s*\(corePattern)\\s*,", options: [.caseInsensitive]) {
            let ns = out as NSString
            out = rx.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: ",")
        }
        // Case B: ", <filler>" right before sentence-ending punctuation or end of string
        if let rx = try? NSRegularExpression(pattern: ",\\s*\(corePattern)(?=\\s*[.!?]|\\s*$)", options: [.caseInsensitive]) {
            let ns = out as NSString
            out = rx.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        // Case C: leading "<filler>," at start of string or right after sentence boundary
        if let rx = try? NSRegularExpression(pattern: "(?:^|(?<=[.!?]\\s))\(corePattern)\\s*,\\s*", options: [.caseInsensitive]) {
            let ns = out as NSString
            out = rx.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        // Case D: standalone occurrence anywhere else
        if let rx = try? NSRegularExpression(pattern: corePattern, options: [.caseInsensitive]) {
            let ns = out as NSString
            out = rx.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        return out
    }

    /// Cleans up stutters, repeated words, verbal restarts, and broken dictation punctuation on long messages (>= 16 words or >= 100 chars)
    /// using fast local Ollama (`qwen3.5-fast`). Falls back instantaneously to the input text if Ollama is unavailable or slow.
    nonisolated static func polishLongMessageIfNeeded(
        _ text: String,
        blacklistSpec: String,
        stripFillers: Bool,
        applyLowercase: Bool
    ) async -> (text: String, didPolish: Bool, elapsedMs: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        guard wordCount >= 16 || trimmed.count >= 100 else {
            return (trimmed, false, 0)
        }

        let t0 = Date()
        guard let model = await VoiceSelectedTextEditor.resolveFastOllamaModel(),
              let url = URL(string: "http://127.0.0.1:11434/api/chat") else {
            return (trimmed, false, 0)
        }

        let systemPrompt = """
        You are a silent voice-dictation cleanup editor.
        Return ONLY the cleaned message text. Never add explanations, greetings, quotes, or markdown.
        Rules:
        - Keep the exact same language (English, Russian, or mixed RU+EN) and the speaker's exact meaning and tone.
        - Remove spoken stutters, accidental word repetitions (e.g. "speech. speech", "in my in my"), verbal restarts/self-corrections (keep only the corrected phrase), and hesitation fillers (uh, um, oh oh, erm, hmm).
        - Smooth broken dictation punctuation and sentence flow so it reads naturally.
        - Preserve all technical terms, brand names, filenames, URLs, and numbers verbatim.
        - Never use long dashes (— or –). Never invent or omit substantive ideas.
        """

        let payload: [String: Any] = [
            "model": model,
            "stream": false,
            "think": false,
            "keep_alive": "15m",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": trimmed]
            ],
            "options": [
                "temperature": 0.15,
                "num_predict": max(256, min(1024, trimmed.count + 120))
            ]
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return (trimmed, false, 0)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 6.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msg = obj["message"] as? [String: Any],
                  let rawContent = msg["content"] as? String else {
                return (trimmed, false, 0)
            }
            var cleaned = sanitizeEditedOutput(rawContent, instruction: "", applyLowercase: applyLowercase)
            if stripFillers {
                cleaned = stripBlacklistedFillers(cleaned, blacklistSpec: blacklistSpec)
            }
            // Length sanity guard: never accept drastic truncation or hallucinated expansion
            let minLen = max(12, Int(Double(trimmed.count) * 0.45))
            let maxLen = Int(Double(trimmed.count) * 1.45) + 24
            guard !cleaned.isEmpty, cleaned.count >= minLen, cleaned.count <= maxLen else {
                return (trimmed, false, 0)
            }
            let elapsedMs = max(1, Int(Date().timeIntervalSince(t0) * 1000.0))
            return (cleaned, true, elapsedMs)
        } catch {
            return (trimmed, false, 0)
        }
    }

    nonisolated static func sanitizeEditedOutput(_ raw: String, instruction: String, applyLowercase: Bool) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip <think>...</think> reasoning blocks if emitted by a local model
        if let thinkRegex = try? NSRegularExpression(pattern: #"(?s)<think>.*?</think>"#, options: []) {
            text = thinkRegex.stringByReplacingMatches(
                in: text,
                options: [],
                range: NSRange(location: 0, length: (text as NSString).length),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip outer markdown code fence if the model wrapped plain text in ```
        if text.hasPrefix("```"), text.hasSuffix("```") {
            let lines = text.components(separatedBy: .newlines)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Strip a single matching pair of outer quotes if wrapped
        if text.count >= 2 {
            let pairs: [(Character, Character)] = [("\"", "\""), ("«", "»"), ("“", "”")]
            for (open, close) in pairs {
                if text.first == open && text.last == close {
                    let inner = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !inner.contains(open) {
                        text = inner
                    }
                    break
                }
            }
        }
        // Replace long dashes with clean punctuation
        text = text.replacingOccurrences(of: " — ", with: ", ")
            .replacingOccurrences(of: " – ", with: ", ")
            .replacingOccurrences(of: "—", with: ", ")
            .replacingOccurrences(of: "–", with: "-")

        if applyLowercase && !instructionRequestsFormalOrUppercase(instruction) {
            text = applyLowercasePreservingURLs(text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum VoiceSelectedTextEditor {
    struct SelectionSnapshot: Sendable {
        let text: String
        let isEditable: Bool
    }

    private static let editCommandTriggers: [String] = [
        // Russian edit / rewrite / translate / reply verbs & patterns
        "перевед", "перевести", "сделай", "перепиш", "исправ", "сократ", "укороч",
        "короче", "подлиннее", "расшир", "добавь", "убери", "удали", "замени",
        "ответь", "напиши ответ", "сформулир", "улучш", "подправ", "оформи",
        "в список", "списком", "по пунктам", "помягче", "мягче", "вежлив",
        "формальн", "делов", "проще", "попроще", "кратко", "резюмир", "суммариз",
        "саммари", "объясни", "раскрой", "почист", "перефразир", "на английск",
        "на русск", "на вьетнамск", "на испанск", "в стиле", "капсом",
        "заглавн", "маленькими", "поправь", "убери воду", "без воды",
        // English edit / rewrite / translate / reply verbs & patterns
        "translate", "rewrite", "rephrase", "shorten", "make it", "make this",
        "fix ", "proofread", "summarize", "summary", "expand", "reply", "respond",
        "turn into", "convert to", "bullet", "more polite", "more casual",
        "more formal", "shorter", "longer", "simpler", "cleaner", "in english",
        "in russian", "in vietnamese", "in spanish", "edit this", "change to",
        "replace with", "clean up", "polish"
    ]

    /// Fast (<0.1 ms) check whether spoken text is an edit/transform instruction on highlighted text
    /// rather than normal dictation meant to overwrite a typo.
    nonisolated static func isEditInstruction(_ spoken: String) -> Bool {
        let low = spoken.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        guard !low.isEmpty else { return false }
        return editCommandTriggers.contains { low.contains($0) }
    }

    /// Captures highlighted text in the frontmost app via macOS Accessibility without touching the clipboard.
    nonisolated static func captureFocusedSelection(pid: pid_t?) -> SelectionSnapshot? {
        guard AXIsProcessTrusted() else { return nil }

        let sysWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        var elem: AXUIElement?

        if AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let raw = focusedRef {
            elem = (raw as! AXUIElement)
        } else if let pid {
            let appElem = AXUIElementCreateApplication(pid)
            var appFocusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &appFocusedRef) == .success,
               let raw = appFocusedRef {
                elem = (raw as! AXUIElement)
            }
        }

        // For Chromium/Electron apps where AX tree isn't awake yet, request AXEnhancedUserInterface once and retry
        if elem == nil, let pid {
            let appElem = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            var retryRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &retryRef) == .success,
               let raw = retryRef {
                elem = (raw as! AXUIElement)
            }
        }

        guard let focused = elem else { return nil }

        var selectedStr: String?
        var selRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &selRef) == .success,
           let s = selRef as? String, !s.isEmpty {
            selectedStr = s
        }

        // Fallback: slice kAXValueAttribute via kAXSelectedTextRangeAttribute
        if selectedStr == nil {
            var rangeRef: CFTypeRef?
            var valRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
               let rVal = rangeRef,
               CFGetTypeID(rVal) == AXValueGetTypeID() {
                var cfRange = CFRange(location: 0, length: 0)
                if AXValueGetValue(rVal as! AXValue, .cfRange, &cfRange), cfRange.length > 0,
                   AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valRef) == .success,
                   let fullVal = valRef as? String {
                    let ns = fullVal as NSString
                    if cfRange.location >= 0 && cfRange.location + cfRange.length <= ns.length {
                        selectedStr = ns.substring(with: NSRange(location: cfRange.location, length: cfRange.length))
                    }
                }
            }
        }

        guard let rawSelected = selectedStr else { return nil }
        let trimmed = rawSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }

        let capped = rawSelected.count > 12_000 ? String(rawSelected.prefix(12_000)) : rawSelected

        var isEditable = false
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue {
            isEditable = true
        } else {
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String {
                let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]
                isEditable = editableRoles.contains(role)
            }
        }

        return SelectionSnapshot(text: capped, isEditable: isEditable)
    }

    nonisolated static func resolveFastOllamaModel() async -> String? {
        guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = obj["models"] as? [[String: Any]] else {
                return nil
            }
            let names = models.compactMap { $0["name"] as? String }
            if let gemmaMoE = names.first(where: { $0.lowercased().contains("gemma4:26b") }) {
                return gemmaMoE
            }
            if let gemma4 = names.first(where: { $0.lowercased().hasPrefix("gemma4") }) {
                return gemma4
            }
            if let fast = names.first(where: { $0.lowercased().contains("qwen3.5-fast") }) {
                return fast
            }
            if let qwen = names.first(where: { $0.lowercased().contains("qwen") }) {
                return qwen
            }
            return names.first
        } catch {
            return nil
        }
    }

    /// Rewrites/translates/replies to `selectedText` following `instruction` via local Ollama (~400 ms warm, 0 cloud cost).
    nonisolated static func transform(
        selectedText: String,
        instruction: String,
        applyLowercase: Bool
    ) async -> (text: String, elapsedMs: Int)? {
        let t0 = Date()
        guard let model = await resolveFastOllamaModel(),
              let url = URL(string: "http://127.0.0.1:11434/api/chat") else {
            return nil
        }

        let systemPrompt = """
        You are an inline text editor and translator. Follow the user's voice instruction on the selected text.
        Rules:
        - Return ONLY the final resulting text with zero preamble, zero explanation, zero surrounding quotes, and zero markdown code fences.
        - Never use long dashes (— or –); use commas, parentheses, or newlines instead.
        - If writing a reply to someone's message in Vietnamese, use natural casual 'mình' and 'bạn' (never 'shop' or 'quý khách').
        - Keep the phrasing concise, natural, and human.
        """

        let userPrompt = "Instruction: \(instruction)\n\nSelected text:\n\(selectedText)"

        let payload: [String: Any] = [
            "model": model,
            "stream": false,
            "think": false,
            "keep_alive": "15m",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ],
            "options": [
                "temperature": 0.2,
                "num_predict": 1024
            ]
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 18.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msg = obj["message"] as? [String: Any],
                  let rawContent = msg["content"] as? String else {
                return nil
            }
            let cleaned = VoiceTextFormatter.sanitizeEditedOutput(
                rawContent,
                instruction: instruction,
                applyLowercase: applyLowercase
            )
            guard !cleaned.isEmpty else { return nil }
            let elapsedMs = max(1, Int(Date().timeIntervalSince(t0) * 1000.0))
            return (cleaned, elapsedMs)
        } catch {
            return nil
        }
    }
}

@MainActor
enum MacSmartPasteService {
    struct PasteOutcome {
        let ok: Bool
        let pastedIntoField: Bool
        let copiedToClipboard: Bool
        let summary: String
        let needsAccessibilityHint: Bool
    }

    private enum FocusEditability {
        case editable(AXUIElement?)
        case notEditable(String)
        case unknown
    }

    private static let terminalBundleIds: Set<String> = [
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm"
    ]

    private static let editableRoles: Set<String> = [
        "AXTextArea", "AXTextField", "AXComboBox", "AXSearchField", "AXSecureTextField"
    ]

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func promptAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Checks whether the currently focused UI element in `frontApp` can receive pasted text.
    private static func inspectFocusedElement(frontApp: NSRunningApplication?) -> FocusEditability {
        guard AXIsProcessTrusted() else { return .unknown }
        let bundleId = frontApp?.bundleIdentifier ?? ""
        if terminalBundleIds.contains(bundleId) {
            return .editable(nil)
        }

        let sysWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        var elem: AXUIElement?

        if AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let raw = focusedRef {
            elem = (raw as! AXUIElement)
        } else if let pid = frontApp?.processIdentifier {
            let appElem = AXUIElementCreateApplication(pid)
            var appFocusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &appFocusedRef) == .success,
               let raw = appFocusedRef {
                elem = (raw as! AXUIElement)
            } else {
                // Wake Chromium/Electron AX tree once and retry
                AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                var retryRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &retryRef) == .success,
                   let raw = retryRef {
                    elem = (raw as! AXUIElement)
                }
            }
        }

        guard let focused = elem else {
            return .unknown
        }

        // 1. Direct AX settable value or selected-text check
        var valueSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &valueSettable) == .success,
           valueSettable.boolValue {
            return .editable(focused)
        }
        var selSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &selSettable) == .success,
           selSettable.boolValue {
            return .editable(focused)
        }

        // 2. WebKit / Chromium contenteditable (`AXEditable == true`)
        var editableAttr: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, "AXEditable" as CFString, &editableAttr) == .success,
           let flag = editableAttr as? Bool, flag {
            return .editable(focused)
        }

        // 3. Explicit editable role / subrole
        var roleStr = ""
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &roleRef) == .success,
           let r = roleRef as? String {
            roleStr = r
            if editableRoles.contains(r) {
                return .editable(focused)
            }
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let sr = subroleRef as? String,
           editableRoles.contains(sr) {
            return .editable(focused)
        }

        // 4. Chromium/WebView editors sometimes report `AXWebArea` or `AXGroup` with an active insertion point (`kAXSelectedTextRangeAttribute`)
        if roleStr == "AXWebArea" || roleStr == "AXGroup" {
            var numCharsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXNumberOfCharactersAttribute as CFString, &numCharsRef) == .success {
                return .editable(focused)
            }
        }

        return .notEditable(roleStr.isEmpty ? "non-editable" : roleStr)
    }

    private static func readAXTextSnapshot(_ elem: AXUIElement) -> String? {
        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &valRef) == .success,
              let str = valRef as? String,
              str.count <= 60_000 else {
            return nil
        }
        return str
    }

    /// Pastes `text` directly at the active cursor in any macOS app (preserving user clipboard),
    /// with automatic Spokenly-style clipboard fallback when no editable text field is focused or paste does not land.
    static func pasteIntoFocusedApp(
        text: String,
        targetApp: NSRunningApplication?,
        dictationId: String? = nil,
        appendTrailingSpace: Bool = true
    ) async -> PasteOutcome {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return PasteOutcome(
                ok: false,
                pastedIntoField: false,
                copiedToClipboard: false,
                summary: "Empty transcript",
                needsAccessibilityHint: false
            )
        }

        let frontApp = targetApp ?? NSWorkspace.shared.frontmostApplication
        let bundleId = frontApp?.bundleIdentifier ?? ""
        let appName = frontApp?.localizedName ?? "App"
        let pasteString = appendTrailingSpace ? (clean + " ") : clean

        VoiceVocabularyManager.shared.recordRecentDictation(text: clean, bundleId: bundleId, dictationId: dictationId)

        // Path 1: Full universal Smart Paste across all macOS apps via Accessibility + layout-independent Cmd+V
        if AXIsProcessTrusted() {
            if let frontApp, !frontApp.isActive {
                frontApp.activate()
                try? await Task.sleep(nanoseconds: 45_000_000)
            }

            let focusState = inspectFocusedElement(frontApp: frontApp)

            if case .notEditable = focusState {
                // If inside Antigravity Desktop, try direct CDP composer insertion before falling back to clipboard
                if bundleId == "com.google.antigravity" || appName.lowercased().contains("antigravity") {
                    let inserted = await AntigravityMonitor.shared.insertDictationIntoFocusedComposer(text: pasteString)
                    if inserted {
                        return PasteOutcome(
                            ok: true,
                            pastedIntoField: true,
                            copiedToClipboard: false,
                            summary: "Pasted in Antigravity",
                            needsAccessibilityHint: false
                        )
                    }
                }
                // Spokenly-style safe fallback: do NOT send Cmd+V into the void and do NOT wipe clipboard!
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(clean, forType: .string)
                return PasteOutcome(
                    ok: true,
                    pastedIntoField: false,
                    copiedToClipboard: true,
                    summary: "No text field · Copied",
                    needsAccessibilityHint: false
                )
            }

            let focusedElemForVerify: AXUIElement?
            if case .editable(let el) = focusState {
                focusedElemForVerify = el
            } else {
                focusedElemForVerify = nil
            }
            let beforeValue = focusedElemForVerify.flatMap { readAXTextSnapshot($0) }

            let pb = NSPasteboard.general
            let savedSnapshot = snapshotPasteboard(pb)

            pb.clearContents()
            pb.setString(pasteString, forType: .string)
            let swapChangeCount = pb.changeCount

            postCommandVKeystroke()
            VoiceVocabularyManager.shared.startPostPasteAccessibilityWatch(pastedText: clean, dictationId: dictationId)

            // If we had a readable native AX value before pasting, verify that text actually landed in the field
            if let beforeValue, let elem = focusedElemForVerify {
                try? await Task.sleep(nanoseconds: 170_000_000)
                if let afterValue = readAXTextSnapshot(elem), afterValue == beforeValue {
                    // Paste did not mutate the field — keep clean text on clipboard so speech is never lost!
                    pb.clearContents()
                    pb.setString(clean, forType: .string)
                    return PasteOutcome(
                        ok: true,
                        pastedIntoField: false,
                        copiedToClipboard: true,
                        summary: "Couldn't paste · Copied",
                        needsAccessibilityHint: false
                    )
                }
                // Paste landed — restore previous clipboard after short remaining window
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 210_000_000)
                    if pb.changeCount == swapChangeCount {
                        restorePasteboard(pb, snapshot: savedSnapshot)
                    }
                }
            } else {
                // Restore previous clipboard contents after target app finishes reading pasteboard
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 380_000_000)
                    if pb.changeCount == swapChangeCount {
                        restorePasteboard(pb, snapshot: savedSnapshot)
                    }
                }
            }

            return PasteOutcome(
                ok: true,
                pastedIntoField: true,
                copiedToClipboard: false,
                summary: "Pasted in \(appName)",
                needsAccessibilityHint: false
            )
        }

        // Path 2: Zero-Accessibility native CDP composer insertion when dictating inside Antigravity Desktop
        if bundleId == "com.google.antigravity" || appName.lowercased().contains("antigravity") {
            let inserted = await AntigravityMonitor.shared.insertDictationIntoFocusedComposer(text: pasteString)
            if inserted {
                return PasteOutcome(
                    ok: true,
                    pastedIntoField: true,
                    copiedToClipboard: false,
                    summary: "Pasted in Antigravity",
                    needsAccessibilityHint: false
                )
            }
        }

        // Path 3: Fallback — copy clean text to clipboard & open 1-time Accessibility permission prompt
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clean, forType: .string)
        promptAccessibilityPermission()
        return PasteOutcome(
            ok: true,
            pastedIntoField: false,
            copiedToClipboard: true,
            summary: "Copied (enable Accessibility for auto-paste)",
            needsAccessibilityHint: true
        )
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        var snapshot: [[NSPasteboard.PasteboardType: Data]] = []
        for item in items {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) {
                    dict[t] = d
                }
            }
            if !dict.isEmpty {
                snapshot.append(dict)
            }
        }
        return snapshot
    }

    private static func restorePasteboard(_ pb: NSPasteboard, snapshot: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !snapshot.isEmpty else { return }
        var newItems: [NSPasteboardItem] = []
        for entry in snapshot {
            let item = NSPasteboardItem()
            for (t, d) in entry {
                item.setData(d, forType: t)
            }
            newItems.append(item)
        }
        pb.writeObjects(newItems)
    }

    private static func postCommandVKeystroke() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let vKey = CGKeyCode(kVK_ANSI_V) // Virtual keycode 9 (works across RU & EN keyboard layouts)
        guard let keyDown = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

// MARK: - Permanent Dictation Audio & Transcript Log Archiver (`DictationHistoryArchiver`)
// Persists on-demand dictation WAV/M4A clips + raw/corrected/edited JSON sidecars + JSONL index
// in `~/Library/Application Support/Lifelog/DictationHistory/` for ongoing AI agent dictionary refinement.

final class DictationHistoryArchiver: @unchecked Sendable {
    static let shared = DictationHistoryArchiver()

    private let archiveQueue = DispatchQueue(label: "com.solotounicorn.AntigravityHUD.DictationArchiver", qos: .utility)
    let historyRootURL: URL

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.historyRootURL = home.appendingPathComponent("Library/Application Support/Lifelog/DictationHistory")
    }

    @discardableResult
    func archivePCM16k(
        id: String = UUID().uuidString.uppercased(),
        samples16k: [Float],
        source: String,
        engine: String,
        elapsedMs: Int,
        targetApp: String,
        targetBundleId: String,
        rawTranscript: String,
        correctedTranscript: String
    ) -> String {
        let rawClean = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let corrClean = correctedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrClean.isEmpty || !rawClean.isEmpty else { return id }

        let now = Date()
        archiveQueue.async { [weak self] in
            guard let self else { return }
            let day = Self.dayKey(for: now)
            let dayDir = self.historyRootURL.appendingPathComponent(day)
            try? FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

            var relAudioPath = ""
            if !samples16k.isEmpty {
                let wavName = "\(id).wav"
                let wavURL = dayDir.appendingPathComponent(wavName)
                let wavData = Self.encodeWAV16kMono16Bit(samples: samples16k)
                if (try? wavData.write(to: wavURL, options: .atomic)) != nil {
                    relAudioPath = "\(day)/\(wavName)"
                }
            }

            let durationSec = Double(samples16k.count) / 16_000.0
            self.writeMetadataAndLogOnQueue(
                id: id,
                now: now,
                day: day,
                dayDir: dayDir,
                source: source,
                engine: engine,
                durationSec: round(durationSec * 100.0) / 100.0,
                elapsedMs: elapsedMs,
                targetApp: targetApp,
                targetBundleId: targetBundleId,
                relAudioPath: relAudioPath,
                rawTranscript: rawClean,
                correctedTranscript: corrClean
            )
        }
        return id
    }

    @discardableResult
    func archiveAudioBuffers(
        id: String = UUID().uuidString.uppercased(),
        buffers: [AVAudioPCMBuffer],
        source: String,
        engine: String,
        elapsedMs: Int,
        targetApp: String,
        targetBundleId: String,
        rawTranscript: String,
        correctedTranscript: String
    ) -> String {
        var mono16k: [Float] = []
        if let firstRate = buffers.first?.format.sampleRate, firstRate > 0 {
            var rawMono: [Float] = []
            for buf in buffers {
                let n = Int(buf.frameLength)
                if n > 0, let ch0 = buf.floatChannelData?[0] {
                    rawMono.append(contentsOf: UnsafeBufferPointer(start: ch0, count: n))
                }
            }
            if !rawMono.isEmpty {
                if abs(firstRate - 16_000.0) < 1.0 {
                    mono16k = rawMono
                } else {
                    let ratio = firstRate / 16_000.0
                    let outCount = Int(Double(rawMono.count) / ratio)
                    if outCount > 0 {
                        mono16k.reserveCapacity(outCount)
                        for idx in 0..<outCount {
                            let srcIdx = min(rawMono.count - 1, Int(Double(idx) * ratio))
                            mono16k.append(rawMono[srcIdx])
                        }
                    }
                }
            }
        }
        return archivePCM16k(
            id: id,
            samples16k: mono16k,
            source: source,
            engine: engine,
            elapsedMs: elapsedMs,
            targetApp: targetApp,
            targetBundleId: targetBundleId,
            rawTranscript: rawTranscript,
            correctedTranscript: correctedTranscript
        )
    }

    @discardableResult
    func archiveAudioFile(
        id: String = UUID().uuidString.uppercased(),
        sourceURL: URL,
        source: String,
        engine: String,
        elapsedMs: Int,
        targetApp: String = "",
        targetBundleId: String = "",
        rawTranscript: String,
        correctedTranscript: String
    ) -> String {
        let rawClean = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let corrClean = correctedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrClean.isEmpty || !rawClean.isEmpty else { return id }

        // Snapshot audio bytes immediately before caller cleans up temporary upload files
        let audioSnapshot = try? Data(contentsOf: sourceURL)
        let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension.lowercased()
        let now = Date()

        archiveQueue.async { [weak self] in
            guard let self else { return }
            let day = Self.dayKey(for: now)
            let dayDir = self.historyRootURL.appendingPathComponent(day)
            try? FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

            var relAudioPath = ""
            if let audioSnapshot, !audioSnapshot.isEmpty {
                let fileName = "\(id).\(ext)"
                let destURL = dayDir.appendingPathComponent(fileName)
                if (try? audioSnapshot.write(to: destURL, options: .atomic)) != nil {
                    relAudioPath = "\(day)/\(fileName)"
                }
            }

            self.writeMetadataAndLogOnQueue(
                id: id,
                now: now,
                day: day,
                dayDir: dayDir,
                source: source,
                engine: engine,
                durationSec: 0,
                elapsedMs: elapsedMs,
                targetApp: targetApp,
                targetBundleId: targetBundleId,
                relAudioPath: relAudioPath,
                rawTranscript: rawClean,
                correctedTranscript: corrClean
            )
        }
        return id
    }

    func recordUserEdit(
        dictationId: String?,
        pastedText: String,
        finalEditedText: String,
        learnedRules: [VoiceVocabularyRule]
    ) {
        let ruleSummaries: [[String: String]] = learnedRules.map {
            ["original": $0.original, "replacement": $0.replacement]
        }
        let now = Date()
        archiveQueue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            var matchedJSONURL: URL? = nil
            var resolvedId = dictationId ?? ""

            let candidateDays = [
                Self.dayKey(for: now),
                Self.dayKey(for: now.addingTimeInterval(-86_400))
            ]

            if let did = dictationId, !did.isEmpty {
                for d in candidateDays {
                    let candidate = self.historyRootURL.appendingPathComponent(d).appendingPathComponent("\(did).json")
                    if fm.fileExists(atPath: candidate.path) {
                        matchedJSONURL = candidate
                        break
                    }
                }
            }

            if matchedJSONURL == nil {
                // Fallback match by recent `corrected_transcript`
                let todayDir = self.historyRootURL.appendingPathComponent(candidateDays[0])
                if let files = try? fm.contentsOfDirectory(at: todayDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                    let sorted = files.filter { $0.pathExtension == "json" }.sorted { a, b in
                        let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        return da > db
                    }
                    for f in sorted.prefix(15) {
                        if let d = try? Data(contentsOf: f),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                           let corr = obj["corrected_transcript"] as? String,
                           corr.trimmingCharacters(in: .whitespacesAndNewlines) == pastedText {
                            matchedJSONURL = f
                            resolvedId = (obj["id"] as? String) ?? f.deletingPathExtension().lastPathComponent
                            break
                        }
                    }
                }
            }

            if let jsonURL = matchedJSONURL,
               let data = try? Data(contentsOf: jsonURL),
               var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                obj["final_edited_transcript"] = finalEditedText
                obj["edited_at"] = now.timeIntervalSince1970
                var existingLearned = (obj["learned_replacements"] as? [[String: String]]) ?? []
                for item in ruleSummaries {
                    if !existingLearned.contains(where: { $0["original"] == item["original"] && $0["replacement"] == item["replacement"] }) {
                        existingLearned.append(item)
                    }
                }
                obj["learned_replacements"] = existingLearned
                if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                    try? updated.write(to: jsonURL, options: .atomic)
                }
            }

            let editLogEntry: [String: Any] = [
                "event": "user_edit",
                "dictation_id": resolvedId,
                "edited_at": now.timeIntervalSince1970,
                "edited_at_iso": Self.isoTimestamp(for: now),
                "pasted_text": pastedText,
                "final_edited_transcript": finalEditedText,
                "learned_replacements": ruleSummaries
            ]
            self.appendJSONLineOnQueue(editLogEntry)
        }
    }

    func listRecentEntries(limit: Int = 50) -> [[String: Any]] {
        let fm = FileManager.default
        guard let dayURLs = try? fm.contentsOfDirectory(at: historyRootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        let dayDirs = dayURLs.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }

        var entries: [[String: Any]] = []
        let cap = max(1, min(500, limit))
        for dir in dayDirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            let jsonFiles = files.filter { $0.pathExtension == "json" }.sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            for jf in jsonFiles {
                if let data = try? Data(contentsOf: jf),
                   var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let rel = obj["audio_path"] as? String, !rel.isEmpty {
                        let absAudio = historyRootURL.appendingPathComponent(rel)
                        obj["audio_exists"] = fm.fileExists(atPath: absAudio.path)
                    }
                    entries.append(obj)
                    if entries.count >= cap { break }
                }
            }
            if entries.count >= cap { break }
        }
        return entries
    }

    private func writeMetadataAndLogOnQueue(
        id: String,
        now: Date,
        day: String,
        dayDir: URL,
        source: String,
        engine: String,
        durationSec: Double,
        elapsedMs: Int,
        targetApp: String,
        targetBundleId: String,
        relAudioPath: String,
        rawTranscript: String,
        correctedTranscript: String
    ) {
        let payload: [String: Any] = [
            "id": id,
            "created_at": now.timeIntervalSince1970,
            "created_at_iso": Self.isoTimestamp(for: now),
            "day": day,
            "source": source,
            "engine": engine,
            "duration_sec": durationSec,
            "elapsed_ms": elapsedMs,
            "target_app": targetApp,
            "target_bundle_id": targetBundleId,
            "audio_path": relAudioPath,
            "raw_transcript": rawTranscript,
            "corrected_transcript": correctedTranscript,
            "applied_dictionary": rawTranscript != correctedTranscript,
            "final_edited_transcript": NSNull(),
            "learned_replacements": [[String: String]]()
        ]

        let jsonURL = dayDir.appendingPathComponent("\(id).json")
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? jsonData.write(to: jsonURL, options: .atomic)
        }

        var logLine = payload
        logLine["event"] = "dictation"
        appendJSONLineOnQueue(logLine)
    }

    private func appendJSONLineOnQueue(_ obj: [String: Any]) {
        try? FileManager.default.createDirectory(at: historyRootURL, withIntermediateDirectories: true)
        guard let lineData = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        var withNewline = lineData
        withNewline.append(0x0A)
        let logURL = historyRootURL.appendingPathComponent("dictation_logs.jsonl")
        if FileManager.default.fileExists(atPath: logURL.path),
           let fh = try? FileHandle(forWritingTo: logURL) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: withNewline)
        } else {
            try? withNewline.write(to: logURL, options: .atomic)
        }
    }

    private static func encodeWAV16kMono16Bit(samples: [Float]) -> Data {
        let sampleRate: UInt32 = 16_000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataByteCount = UInt32(samples.count * 2)
        let riffChunkSize = UInt32(36) &+ dataByteCount

        var data = Data(capacity: 44 + Int(dataByteCount))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        var leRiff = riffChunkSize.littleEndian
        withUnsafeBytes(of: &leRiff) { data.append(contentsOf: $0) }
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        var leFmtSize: UInt32 = 16
        withUnsafeBytes(of: &leFmtSize) { data.append(contentsOf: $0) }
        var leAudioFmt: UInt16 = 1 // PCM
        withUnsafeBytes(of: &leAudioFmt) { data.append(contentsOf: $0) }
        var leCh = numChannels.littleEndian
        withUnsafeBytes(of: &leCh) { data.append(contentsOf: $0) }
        var leRate = sampleRate.littleEndian
        withUnsafeBytes(of: &leRate) { data.append(contentsOf: $0) }
        var leByteRate = byteRate.littleEndian
        withUnsafeBytes(of: &leByteRate) { data.append(contentsOf: $0) }
        var leAlign = blockAlign.littleEndian
        withUnsafeBytes(of: &leAlign) { data.append(contentsOf: $0) }
        var leBits = bitsPerSample.littleEndian
        withUnsafeBytes(of: &leBits) { data.append(contentsOf: $0) }
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        var leDataSize = dataByteCount.littleEndian
        withUnsafeBytes(of: &leDataSize) { data.append(contentsOf: $0) }

        var int16Buf = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            int16Buf[i] = Int16(clamped * 32_767.0).littleEndian
        }
        int16Buf.withUnsafeBytes { rawBuf in
            data.append(contentsOf: rawBuf)
        }
        return data
    }

    private static func dayKey(for date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    private static func isoTimestamp(for date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.timeZone = .current
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: date)
    }
}
