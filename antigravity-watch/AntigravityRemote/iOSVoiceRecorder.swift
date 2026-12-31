import Foundation
import AVFoundation
import UIKit

/// Text that is already there says more about the spoken language than the system setting.
func dictationLanguage(near text: String) -> String {
    if text.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil { return "ru-RU" }
    return Locale.preferredLanguages.first ?? "en-US"
}

@MainActor
final class iOSVoiceRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var elapsedSeconds = 0
    @Published var errorMessage: String?
    @Published var permissionDenied = false

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var timer: Timer?

    func startRecording() async -> Bool {
        errorMessage = nil
        permissionDenied = false

        let granted = await requestMicPermission()
        guard granted else {
            permissionDenied = true
            errorMessage = "Allow microphone access in iPhone Settings"
            return false
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
        } catch {
            errorMessage = "Audio session error: \(error.localizedDescription)"
            return false
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy_ios_voice_\(UUID().uuidString).m4a")
        recordingURL = url

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.prepareToRecord()
            guard rec.record() else {
                errorMessage = "Failed to start recording"
                return false
            }
            recorder = rec
            isRecording = true
            elapsedSeconds = 0
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()

            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.elapsedSeconds += 1
                }
            }
            return true
        } catch {
            errorMessage = "Recording error: \(error.localizedDescription)"
            return false
        }
    }

    func stopAndReadData() -> Data? {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        elapsedSeconds = 0
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let url = recordingURL else { return nil }
        let data = try? Data(contentsOf: url)
        try? FileManager.default.removeItem(at: url)
        recordingURL = nil
        return data
    }

    func cancelRecording() {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        elapsedSeconds = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func requestMicPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }
}
