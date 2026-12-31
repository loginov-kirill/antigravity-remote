import Foundation
import AppKit
import AVFoundation

// MARK: - Walk-and-Talk Dispatcher Models

enum WalkTalkEventKind: String, Codable {
    case greeting = "greeting"
    case userTurn = "userTurn"
    case dispatcherReply = "dispatcherReply"
    case workerCompleted = "workerCompleted"
    case workerWaiting = "workerWaiting"
    case workerError = "workerError"
    case statusBrief = "statusBrief"
}

enum WalkTalkTaskStatus: String, Codable {
    case queued = "queued"
    case launching = "launching"
    case running = "running"
    case waiting = "waiting"
    case completed = "completed"
    case error = "error"
}

struct WalkTalkTaskItem: Identifiable, Equatable {
    let id: String
    var chatId: String
    var projectId: String
    var projectName: String
    var shortTitle: String
    var prompt: String
    var status: WalkTalkTaskStatus
    var statusDetail: String
    var createdAt: Date
    var updatedAt: Date

    func toJSON(iso: ISO8601DateFormatter) -> [String: Any] {
        [
            "id": id,
            "chatId": chatId,
            "projectId": projectId,
            "projectName": projectName,
            "shortTitle": shortTitle,
            "prompt": prompt,
            "status": status.rawValue,
            "statusDetail": statusDetail,
            "createdAt": iso.string(from: createdAt),
            "updatedAt": iso.string(from: updatedAt)
        ]
    }
}

struct WalkTalkEarEvent: Identifiable {
    let id: String
    let seq: Int64
    let kind: WalkTalkEventKind
    let chatId: String
    let projectId: String
    let projectName: String
    let spokenText: String
    let subtitleText: String
    let options: [String]
    let language: String
    let audioData: Data?
    let audioMimeType: String
    let createdAt: Date

    func toJSON(iso: ISO8601DateFormatter, includeInlineAudio: Bool = false) -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "seq": seq,
            "kind": kind.rawValue,
            "chatId": chatId,
            "projectId": projectId,
            "projectName": projectName,
            "spokenText": spokenText,
            "subtitleText": subtitleText,
            "options": options,
            "language": language,
            "hasAudio": audioData != nil && !(audioData?.isEmpty ?? true),
            "audioMimeType": audioMimeType,
            "createdAt": iso.string(from: createdAt)
        ]
        if includeInlineAudio, let audioData, !audioData.isEmpty {
            dict["audioBase64"] = audioData.base64EncodedString()
        }
        return dict
    }
}

struct WalkTalkPlannedAction {
    enum Kind: String {
        case createChat = "create_chat"
        case answerQuestion = "answer_question"
        case replyChat = "reply_chat"
        case retryChat = "retry_chat"
        case stopChat = "stop_chat"
        case statusBrief = "status_brief"
    }

    let kind: Kind
    var projectId: String
    var projectName: String
    var chatId: String
    var shortTitle: String
    var prompt: String
    var optionIndex: Int?
}

// MARK: - Local MLX Voice Daemon Manager (Whisper Large-v3-Turbo STT + Qwen3-TTS / Kokoro + macOS Neural Fallback)

actor LocalVoiceDaemonManager {
    static let shared = LocalVoiceDaemonManager()

    private let daemonPort: Int = 17391
    private var daemonProcess: Process?
    private var isStartingDaemon = false
    private var lastUsedAt: Date = .distantPast
    private var cachedSTTModelName: String = "whisper-large-v3-turbo (MLX)"
    private var cachedTTSModelName: String = "Qwen3-TTS-0.6B (MLX)"
    private var daemonHealthy: Bool = false

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    struct TranscriptionResult {
        let text: String?
        let language: String
        let model: String
        let elapsedMs: Int
        let error: String?
    }

    struct SynthesisResult {
        let audioData: Data?
        let mimeType: String
        let model: String
        let elapsedMs: Int
    }

    func modelStatusSnapshot() -> (daemonReady: Bool, sttModel: String, ttsModel: String) {
        (daemonHealthy, cachedSTTModelName, cachedTTSModelName)
    }

    func prewarm() async {
        lastUsedAt = Date()
        _ = await ensureDaemonRunning(waitSeconds: 18.0)
    }

    func shutdownDaemon() {
        if let proc = daemonProcess, proc.isRunning {
            proc.terminate()
        }
        daemonProcess = nil
        daemonHealthy = false
    }

    func shutdownIfIdle(maxIdleSeconds: TimeInterval = 2700) {
        guard daemonProcess?.isRunning == true else { return }
        if Date().timeIntervalSince(lastUsedAt) > maxIdleSeconds {
            shutdownDaemon()
        }
    }

    // MARK: Daemon Discovery & Lifecycle

    private func resolveDaemonScriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("local_voice_daemon.py").path,
           FileManager.default.fileExists(atPath: bundled) {
            return bundled
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .deletingLastPathComponent()
        let relativeCandidates = [
            exeDir.appendingPathComponent("../Resources/local_voice_daemon.py").standardized.path,
            exeDir.appendingPathComponent("../../../resources/local_voice_daemon.py").standardized.path,
            FileManager.default.currentDirectoryPath + "/resources/local_voice_daemon.py",
            FileManager.default.currentDirectoryPath + "/antigravity-hud/resources/local_voice_daemon.py"
        ]
        return relativeCandidates.first(where: { FileManager.default.fileExists(atPath: $0) })
    }

    private func resolvePythonExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/share/uv/tools/mlx-audio/bin/python3",
            "\(home)/.local/share/uv/tools/mlx-audio/bin/python",
            "\(home)/.local/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/bin/python3"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    private func checkHealthQuick() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(daemonPort)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.4
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true {
                if let stt = obj["sttModel"] as? String, !stt.isEmpty {
                    cachedSTTModelName = stt
                }
                if let tts = obj["ttsModel"] as? String, !tts.isEmpty {
                    cachedTTSModelName = tts
                }
                daemonHealthy = true
                return true
            }
        } catch {}
        daemonHealthy = false
        return false
    }

    private func ensureDaemonRunning(waitSeconds: TimeInterval = 12.0) async -> Bool {
        lastUsedAt = Date()
        if await checkHealthQuick() {
            return true
        }

        if daemonProcess?.isRunning != true && !isStartingDaemon {
            guard let scriptPath = resolveDaemonScriptPath(),
                  let pythonBin = resolvePythonExecutable() else {
                return false
            }
            isStartingDaemon = true
            defer { isStartingDaemon = false }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pythonBin)
            proc.arguments = [scriptPath, "--port", "\(daemonPort)"]

            let home = FileManager.default.homeDirectoryForCurrentUser.path
            var env = ProcessInfo.processInfo.environment
            let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin"
            env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
            env["PYTHONUNBUFFERED"] = "1"
            env["TOKENIZERS_PARALLELISM"] = "false"
            proc.environment = env
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
                daemonProcess = proc
            } catch {
                return false
            }
        }

        let deadline = Date().addingTimeInterval(waitSeconds)
        while Date() < deadline {
            if await checkHealthQuick() {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    // MARK: Local Transcription (MLX Whisper Large-v3-Turbo Primary)

    func transcribe(
        audioURL: URL,
        languageHint: String = "auto",
        contextTerms: [String] = []
    ) async -> TranscriptionResult {
        lastUsedAt = Date()
        let started = Date()

        if await ensureDaemonRunning(waitSeconds: 14.0),
           let url = URL(string: "http://127.0.0.1:\(daemonPort)/transcribe") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 35

            let payload: [String: Any] = [
                "audioPath": audioURL.path,
                "language": languageHint,
                "promptHint": contextTerms.prefix(24).joined(separator: ", ")
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true,
               let rawText = obj["text"] as? String {
                let cleaned = Self.cleanWhisperTranscript(rawText)
                let lang = (obj["language"] as? String) ?? Self.detectLanguageCode(from: cleaned)
                let model = (obj["model"] as? String) ?? cachedSTTModelName
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                if !cleaned.isEmpty {
                    return TranscriptionResult(text: cleaned, language: lang, model: model, elapsedMs: ms, error: nil)
                } else {
                    return TranscriptionResult(text: nil, language: lang, model: model, elapsedMs: ms, error: "No speech detected")
                }
            }
        }

        // Fallback to WatchBridgeServer's local whisper CLI / Apple Speech
        let fallbackLocale: String
        if languageHint.lowercased().hasPrefix("ru") {
            fallbackLocale = "ru-RU"
        } else {
            fallbackLocale = "en-US"
        }
        let fallback = await WatchBridgeServer.transcribeAudioFileShared(url: audioURL, localeId: fallbackLocale)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if let text = fallback.text.map(Self.cleanWhisperTranscript), !text.isEmpty {
            let lang = Self.detectLanguageCode(from: text)
            return TranscriptionResult(text: text, language: lang, model: "Whisper CLI / Apple Speech", elapsedMs: ms, error: nil)
        }
        return TranscriptionResult(text: nil, language: "en", model: "Fallback STT", elapsedMs: ms, error: fallback.error ?? "Speech not recognized")
    }

    // MARK: Local Neural TTS Synthesis (MLX Qwen3-TTS / Kokoro Primary -> macOS Neural `say` Fallback)

    func synthesize(text: String, language: String = "auto") async -> SynthesisResult {
        lastUsedAt = Date()
        let started = Date()
        let cleanText = Self.prepareTextForSpeech(text)
        guard !cleanText.isEmpty else {
            return SynthesisResult(audioData: nil, mimeType: "audio/mp4", model: "none", elapsedMs: 0)
        }

        let resolvedLang = (language == "auto" || language.isEmpty)
            ? Self.detectLanguageCode(from: cleanText)
            : (language.lowercased().hasPrefix("ru") ? "ru" : "en")

        if await ensureDaemonRunning(waitSeconds: 8.0),
           let url = URL(string: "http://127.0.0.1:\(daemonPort)/synthesize") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 22

            let payload: [String: Any] = [
                "text": cleanText,
                "language": resolvedLang,
                "format": "m4a"
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               !data.isEmpty {
                let mime = http.value(forHTTPHeaderField: "Content-Type") ?? "audio/mp4"
                let model = http.value(forHTTPHeaderField: "X-TTS-Model") ?? cachedTTSModelName
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                return SynthesisResult(audioData: data, mimeType: mime, model: model, elapsedMs: ms)
            }
        }

        // Instant zero-failure local macOS neural voice fallback (`/usr/bin/say` -> AAC `.m4a`)
        if let fallbackAudio = await Self.synthesizeWithMacOSNeuralVoice(text: cleanText, language: resolvedLang) {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return SynthesisResult(
                audioData: fallbackAudio,
                mimeType: "audio/mp4",
                model: resolvedLang == "ru" ? "macOS Neural (Milena)" : "macOS Neural (Samantha)",
                elapsedMs: ms
            )
        }

        return SynthesisResult(audioData: nil, mimeType: "audio/mp4", model: "none", elapsedMs: Int(Date().timeIntervalSince(started) * 1000))
    }

    private static func synthesizeWithMacOSNeuralVoice(text: String, language: String) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            let outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("agy_say_\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: outURL) }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            let voice = (language == "ru") ? "Milena" : "Samantha"
            let rate = (language == "ru") ? "195" : "192"
            proc.arguments = ["-v", voice, "-r", rate, "-o", outURL.path, "--data-format=aac", text]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else { return nil }
                let data = try Data(contentsOf: outURL)
                return data.isEmpty ? nil : data
            } catch {
                return nil
            }
        }.value
    }

    // MARK: Text Hygiene & Hallucination Guardrails

    nonisolated static func detectLanguageCode(from text: String) -> String {
        var cyrillicCount = 0
        var latinCount = 0
        for scalar in text.unicodeScalars {
            if (0x0400...0x04FF).contains(scalar.value) {
                cyrillicCount += 1
            } else if (0x0041...0x005A).contains(scalar.value) || (0x0061...0x007A).contains(scalar.value) {
                latinCount += 1
            }
        }
        return cyrillicCount >= 3 && cyrillicCount * 2 >= latinCount ? "ru" : "en"
    }

    nonisolated static func cleanWhisperTranscript(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let lower = trimmed.lowercased()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))

        let knownHallucinations: Set<String> = [
            "thank you", "thanks for watching", "thank you for watching",
            "subtitles by", "amara org", "you", "bye", "goodbye",
            "субтитры сделал dimatorzok", "субтитры создавал dimatorzok",
            "редактор субтитров", "продолжение следует", "спасибо за просмотр",
            "подписывайтесь на канал"
        ]
        if knownHallucinations.contains(lower) {
            return ""
        }
        for phrase in ["субтитры сделал", "субтитры создавал", "редактор субтитров а.семкин", "amara.org"] {
            if lower.contains(phrase) && lower.count < 75 {
                return ""
            }
        }
        return trimmed
    }

    nonisolated static func prepareTextForSpeech(_ raw: String) -> String {
        var s = raw
        // Strip fenced code blocks for ear output
        s = s.replacingOccurrences(of: #"```[\s\S]*?```"#, with: " ", options: .regularExpression)
        // Strip markdown links [label](url) -> label
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
        // Strip inline backticks & markdown emphasis
        s = s.replacingOccurrences(of: "`", with: "")
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "—", with: ", ")
        s = s.replacingOccurrences(of: "–", with: ", ")
        s = s.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Local Ollama Dispatcher LLM (`qwen3.5-fast:latest` / `qwen3.5:9b` + Deterministic Multi-Task Fallback)

actor LocalDispatcherLLM {
    static let shared = LocalDispatcherLLM()

    private var cachedModelName: String?
    private var lastModelCheckAt: Date = .distantPast

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 9.0
        cfg.timeoutIntervalForResource = 12.0
        return URLSession(configuration: cfg)
    }()

    struct ProjectContextItem {
        let id: String
        let name: String
        let recentTitles: [String]
    }

    struct WaitingChatContextItem {
        let chatId: String
        let projectId: String
        let projectName: String
        let title: String
        let question: String
        let options: [String]
    }

    struct ActiveChatContextItem {
        let chatId: String
        let projectId: String
        let projectName: String
        let title: String
        let phase: String
        let currentAction: String
    }

    struct DispatchPlan {
        let language: String
        let actions: [WalkTalkPlannedAction]
        let spokenReply: String
        let llmModelUsed: String
    }

    func activeModelLabel() async -> String {
        if let model = await resolveOllamaModel() {
            return "\(model) (Ollama)"
        }
        return "Local Heuristic Router"
    }

    func resolveOllamaModel() async -> String? {
        if let cached = cachedModelName, Date().timeIntervalSince(lastModelCheckAt) < 60 {
            return cached
        }
        guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.6
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = obj["models"] as? [[String: Any]] else {
                return nil
            }
            let names = models.compactMap { $0["name"] as? String }
            let preferredOrder = ["qwen3.5-fast:latest", "qwen3.5-fast", "qwen3.5:9b", "qwen3:8b", "llama3.2:latest"]
            for pref in preferredOrder {
                if let match = names.first(where: { $0.lowercased() == pref.lowercased() || $0.lowercased().hasPrefix(pref.lowercased()) }) {
                    cachedModelName = match
                    lastModelCheckAt = Date()
                    return match
                }
            }
            if let first = names.first(where: { !$0.lowercased().contains("embed") }) {
                cachedModelName = first
                lastModelCheckAt = Date()
                return first
            }
        } catch {}
        return nil
    }

    func planTurn(
        transcript: String,
        detectedLanguage: String,
        defaultProject: (id: String, name: String),
        projects: [ProjectContextItem],
        waitingChats: [WaitingChatContextItem],
        activeChats: [ActiveChatContextItem],
        sessionTasks: [WalkTalkTaskItem]
    ) async -> DispatchPlan {
        let lang = detectedLanguage == "ru" ? "ru" : "en"

        if let ollamaModel = await resolveOllamaModel(),
           let llmPlan = await queryOllamaForPlan(
               model: ollamaModel,
               transcript: transcript,
               lang: lang,
               defaultProject: defaultProject,
               projects: projects,
               waitingChats: waitingChats,
               activeChats: activeChats,
               sessionTasks: sessionTasks
           ) {
            return llmPlan
        }

        return Self.heuristicFallbackPlan(
            transcript: transcript,
            lang: lang,
            defaultProject: defaultProject,
            projects: projects,
            waitingChats: waitingChats,
            activeChats: activeChats
        )
    }

    func distillEarBrief(
        kind: WalkTalkEventKind,
        projectName: String,
        chatTitle: String,
        detailText: String,
        options: [String],
        language: String
    ) async -> String {
        let lang = (language == "ru") ? "ru" : "en"
        let cleanDetail = LocalVoiceDaemonManager.prepareTextForSpeech(detailText)
        let clippedDetail = cleanDetail.count > 750 ? String(cleanDetail.prefix(750)) : cleanDetail

        if let ollamaModel = await resolveOllamaModel(),
           let url = URL(string: "http://127.0.0.1:11434/api/chat") {
            let langInstruction = (lang == "ru")
                ? "Respond ONLY in natural spoken Russian (plain tech/project names like '\(projectName)' stay in English)."
                : "Respond ONLY in natural spoken English."
            let eventTypeDesc: String
            switch kind {
            case .workerCompleted:
                eventTypeDesc = "Background coding worker FINISHED its task."
            case .workerWaiting:
                eventTypeDesc = "Background coding worker PAUSED and needs a quick user decision."
            case .workerError:
                eventTypeDesc = "Background coding worker stopped with an ERROR."
            default:
                eventTypeDesc = "Agent update."
            }

            let optionsLine = options.isEmpty
                ? ""
                : "\nSelectable options: " + options.enumerated().map { "\($0.offset + 1)) \($0.element)" }.joined(separator: "; ")

            let sysPrompt = """
            You are a crisp AirPods voice dispatcher summarizing a Mac background agent event for a founder walking outside.
            \(langInstruction)
            Rules:
            - Maximum 18 words, 1 to 2 short spoken clauses.
            - Start directly with the project name and status (e.g. "Ready in \(projectName):" / "Готово в \(projectName):" or "Decision needed in \(projectName):" / "Ждёт решения в \(projectName):").
            - State the concrete outcome or decision options clearly.
            - Zero markdown, zero asterisks, zero file paths, zero em-dashes.
            Return JSON: {"spoken": "..."}
            """

            let userBody = """
            Event: \(eventTypeDesc)
            Project: \(projectName)
            Task title: \(chatTitle)
            Detail: \(clippedDetail)\(optionsLine)
            """

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 4.5

            let reqObj: [String: Any] = [
                "model": ollamaModel,
                "stream": false,
                "think": false,
                "format": "json",
                "keep_alive": "30m",
                "options": [
                    "temperature": 0.15,
                    "num_predict": 110
                ],
                "messages": [
                    ["role": "system", "content": sysPrompt],
                    ["role": "user", "content": userBody]
                ]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: reqObj)

            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = root["message"] as? [String: Any],
               let content = msg["content"] as? String,
               let parsed = Self.extractJSONDictionary(from: content),
               let spoken = parsed["spoken"] as? String {
                let cleaned = LocalVoiceDaemonManager.prepareTextForSpeech(spoken)
                if cleaned.count >= 8 {
                    return cleaned
                }
            }
        }

        // Deterministic instant fallback ear-brief
        return Self.fallbackEarBrief(
            kind: kind,
            projectName: projectName,
            chatTitle: chatTitle,
            detailText: clippedDetail,
            options: options,
            lang: lang
        )
    }

    // MARK: Ollama Multi-Idea Turn Planner

    private func queryOllamaForPlan(
        model: String,
        transcript: String,
        lang: String,
        defaultProject: (id: String, name: String),
        projects: [ProjectContextItem],
        waitingChats: [WaitingChatContextItem],
        activeChats: [ActiveChatContextItem],
        sessionTasks: [WalkTalkTaskItem]
    ) async -> DispatchPlan? {
        guard let url = URL(string: "http://127.0.0.1:11434/api/chat") else { return nil }

        let projectsCatalog = projects.prefix(24).map { p -> String in
            let sample = p.recentTitles.prefix(2).joined(separator: " | ")
            return sample.isEmpty ? "- \(p.name) (id: \(p.id))" : "- \(p.name) (id: \(p.id), recent: \(sample))"
        }.joined(separator: "\n")

        let waitingCatalog = waitingChats.isEmpty
            ? "None"
            : waitingChats.enumerated().map { idx, w in
                let opts = w.options.isEmpty ? "" : " [options: " + w.options.enumerated().map { "\($0.offset + 1)=\($0.element)" }.joined(separator: ", ") + "]"
                return "\(idx + 1). chatId=\(w.chatId) project=\(w.projectName) title=\"\(w.title)\" question=\"\(w.question)\"\(opts)"
            }.joined(separator: "\n")

        let activeCatalog = activeChats.isEmpty
            ? "None"
            : activeChats.prefix(10).map { a in
                "- chatId=\(a.chatId) project=\(a.projectName) phase=\(a.phase) title=\"\(a.title)\""
            }.joined(separator: "\n")

        let sessionCatalog = sessionTasks.isEmpty
            ? "None"
            : sessionTasks.suffix(8).map { t in
                "- chatId=\(t.chatId) project=\(t.projectName) status=\(t.status.rawValue) title=\"\(t.shortTitle)\""
            }.joined(separator: "\n")

        let replyLangRule = (lang == "ru")
            ? "Write \"spokenReply\" in concise natural Russian (1-2 short spoken sentences, max 24 words, keep project names in English)."
            : "Write \"spokenReply\" in concise natural English (1-2 short spoken sentences, max 24 words)."

        let sysPrompt = """
        You are Walk-and-Talk Dispatcher for Google Antigravity on Mac.
        The user is walking outdoors wearing AirPods and speaking ideas or decisions aloud.
        Your job:
        1. If the user dictates 1, 2, 3, 4, or more separate ideas/tasks in one turn, split EVERY distinct idea into its own "create_chat" action and route each one to the best matching workspace project from AVAILABLE PROJECTS (or default project "\(defaultProject.name)" id "\(defaultProject.id)" if unspecified and no semantic match fits).
        2. Write each "create_chat" "prompt" in clear, actionable English for the coding agent (preserving all technical details from the user's speech) and a 3-6 word English "shortTitle".
        3. If the user is answering one of WAITING CHATS, emit "answer_question" with its exact "chatId", optional 0-based "optionIndex" (if picking option 1 -> 0, option 2 -> 1, etc., else null), and "prompt" containing their spoken answer.
        4. If the user sends a follow-up instruction to an existing active/session chat, emit "reply_chat" with its "chatId" and "prompt".
        5. If the user asks to retry a failed chat, emit "retry_chat" with "chatId". If asking to stop/cancel a running chat, emit "stop_chat" with "chatId".
        6. If the user only asks how tasks are going ("what's the status?", "что там по задачам?"), emit a single "status_brief" action and summarize running/waiting tasks in "spokenReply".
        7. \(replyLangRule) Zero markdown, zero asterisks, zero em-dashes in "spokenReply".

        Return STRICT JSON with this schema:
        {
          "actions": [
            {
              "kind": "create_chat" | "answer_question" | "reply_chat" | "retry_chat" | "stop_chat" | "status_brief",
              "projectName": "exact project name from list or Global",
              "chatId": "target chatId if replying/answering/retrying/stopping, else empty string",
              "shortTitle": "3-6 word task label",
              "prompt": "full actionable instruction or answer",
              "optionIndex": null
            }
          ],
          "spokenReply": "short confirmation to speak in AirPods"
        }
        """

        let userPrompt = """
        DEFAULT PROJECT: \(defaultProject.name) (id: \(defaultProject.id))

        AVAILABLE PROJECTS:
        \(projectsCatalog)

        WAITING CHATS (NEED USER DECISION):
        \(waitingCatalog)

        ACTIVE CHATS:
        \(activeCatalog)

        RECENT WALK SESSION TASKS:
        \(sessionCatalog)

        USER SPOKEN TRANSCRIPT:
        \"\"\"\(transcript)\"\"\"
        """

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 7.5

        let bodyObj: [String: Any] = [
            "model": model,
            "stream": false,
            "think": false,
            "format": "json",
            "keep_alive": "30m",
            "options": [
                "temperature": 0.15,
                "num_predict": 700
            ],
            "messages": [
                ["role": "system", "content": sysPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: bodyObj)

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msg = root["message"] as? [String: Any],
                  let content = msg["content"] as? String,
                  let parsed = Self.extractJSONDictionary(from: content) else {
                return nil
            }

            let rawActions = parsed["actions"] as? [[String: Any]] ?? []
            var planned: [WalkTalkPlannedAction] = []

            for item in rawActions {
                let kindRaw = (item["kind"] as? String ?? "create_chat").trimmingCharacters(in: .whitespacesAndNewlines)
                let kind = WalkTalkPlannedAction.Kind(rawValue: kindRaw) ?? .createChat
                let rawProjName = (item["projectName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let matchedProj = Self.resolveProject(
                    spokenOrSuggestedName: rawProjName,
                    defaultProject: defaultProject,
                    projects: projects
                )
                let chatId = (item["chatId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let prompt = (item["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let rawTitle = (item["shortTitle"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let shortTitle = rawTitle.isEmpty ? Self.makeShortTitle(from: prompt) : rawTitle
                let optIdx: Int? = {
                    if let idx = item["optionIndex"] as? Int, idx >= 0 { return idx }
                    return nil
                }()

                if kind == .createChat && prompt.isEmpty { continue }
                planned.append(
                    WalkTalkPlannedAction(
                        kind: kind,
                        projectId: matchedProj.id,
                        projectName: matchedProj.name,
                        chatId: chatId,
                        shortTitle: shortTitle,
                        prompt: prompt,
                        optionIndex: optIdx
                    )
                )
            }

            guard !planned.isEmpty else { return nil }
            let rawSpoken = (parsed["spokenReply"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let spoken = rawSpoken.isEmpty
                ? Self.buildDefaultSpokenConfirmation(actions: planned, lang: lang, activeCount: activeChats.count, waitingCount: waitingChats.count)
                : LocalVoiceDaemonManager.prepareTextForSpeech(rawSpoken)

            return DispatchPlan(
                language: lang,
                actions: planned,
                spokenReply: spoken,
                llmModelUsed: model
            )
        } catch {
            return nil
        }
    }

    // MARK: Deterministic Multi-Task Heuristic Fallback

    nonisolated static func heuristicFallbackPlan(
        transcript: String,
        lang: String,
        defaultProject: (id: String, name: String),
        projects: [ProjectContextItem],
        waitingChats: [WaitingChatContextItem],
        activeChats: [ActiveChatContextItem]
    ) -> DispatchPlan {
        let lower = transcript.lowercased()

        // 1. Check if user is asking for status
        let statusPatterns = [
            "what's the status", "whats the status", "status update", "how are tasks", "what is running",
            "что по задачам", "какой статус", "ну что там", "что сейчас работает", "статус задач"
        ]
        if transcript.count < 60 && statusPatterns.contains(where: { lower.contains($0) }) {
            let action = WalkTalkPlannedAction(
                kind: .statusBrief,
                projectId: defaultProject.id,
                projectName: defaultProject.name,
                chatId: "",
                shortTitle: "Status Check",
                prompt: "",
                optionIndex: nil
            )
            let reply = buildDefaultSpokenConfirmation(
                actions: [action],
                lang: lang,
                activeCount: activeChats.count,
                waitingCount: waitingChats.count
            )
            return DispatchPlan(language: lang, actions: [action], spokenReply: reply, llmModelUsed: "Heuristic Router")
        }

        // 2. If there is a single waiting chat and user gives a short decision answer ("option 1", "первый вариант", "да, продолжай")
        if waitingChats.count == 1, transcript.count < 85 {
            let w = waitingChats[0]
            var pickedIdx: Int? = nil
            let optionTriggers: [(Int, [String])] = [
                (0, ["option 1", "option one", "first option", "первый вариант", "вариант 1", "вариант один"]),
                (1, ["option 2", "option two", "second option", "второй вариант", "вариант 2", "вариант два"]),
                (2, ["option 3", "option three", "third option", "третий вариант", "вариант 3", "вариант три"])
            ]
            for (idx, phrases) in optionTriggers where idx < w.options.count {
                if phrases.contains(where: { lower.contains($0) }) {
                    pickedIdx = idx
                    break
                }
            }
            let directApproval = ["yes proceed", "yes, proceed", "approve", "go ahead", "да продолжай", "да, делай", "подтверждаю", "одобряю"]
            if pickedIdx != nil || directApproval.contains(where: { lower.contains($0) }) {
                let action = WalkTalkPlannedAction(
                    kind: .answerQuestion,
                    projectId: w.projectId,
                    projectName: w.projectName,
                    chatId: w.chatId,
                    shortTitle: w.title,
                    prompt: transcript,
                    optionIndex: pickedIdx
                )
                let reply = (lang == "ru")
                    ? "Отправил решение в \(w.projectName)."
                    : "Sent your decision to \(w.projectName)."
                return DispatchPlan(language: lang, actions: [action], spokenReply: reply, llmModelUsed: "Heuristic Router")
            }
        }

        // 3. Split multi-idea speech on ordinal / list delimiters ("first ... second ... third ...", "первое ... второе ... третье ...")
        let segments = splitMultiIdeaSegments(transcript)
        let availablePairs = projects.map { (id: $0.id, name: $0.name) }
        var actions: [WalkTalkPlannedAction] = []

        for seg in segments {
            let directive = VoiceWakeManager.parseVoiceDirective(
                rawText: seg,
                defaultProject: defaultProject,
                availableProjects: availablePairs,
                checkTrailingStop: false
            )
            if case .sendPrompt(let proj, let body) = directive {
                var resolvedProj = proj
                var cleanedBody = body
                // Also match inline project mentions (e.g. "в проекте systemblocks ..." or "for social-media ...")
                if resolvedProj.id == defaultProject.id,
                   let inlineMatch = matchInlineProject(in: cleanedBody, projects: projects) {
                    resolvedProj = (inlineMatch.id, inlineMatch.name)
                    cleanedBody = inlineMatch.cleanedPrompt
                }
                let trimmed = cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                actions.append(
                    WalkTalkPlannedAction(
                        kind: .createChat,
                        projectId: resolvedProj.id,
                        projectName: resolvedProj.name,
                        chatId: "",
                        shortTitle: makeShortTitle(from: trimmed),
                        prompt: trimmed,
                        optionIndex: nil
                    )
                )
            }
        }

        if actions.isEmpty {
            actions.append(
                WalkTalkPlannedAction(
                    kind: .createChat,
                    projectId: defaultProject.id,
                    projectName: defaultProject.name,
                    chatId: "",
                    shortTitle: makeShortTitle(from: transcript),
                    prompt: transcript,
                    optionIndex: nil
                )
            )
        }

        let spoken = buildDefaultSpokenConfirmation(
            actions: actions,
            lang: lang,
            activeCount: activeChats.count,
            waitingCount: waitingChats.count
        )
        return DispatchPlan(language: lang, actions: actions, spokenReply: spoken, llmModelUsed: "Heuristic Router")
    }

    nonisolated private static func splitMultiIdeaSegments(_ text: String) -> [String] {
        let pattern = #"(?i)(?:^|[.,;!?]\s+|\s+)(?:(?:и\s+)?(?:первая\s+задача|вторая\s+задача|третья\s+задача|четв[её]ртая\s+задача|первое|второе|третье|четв[её]ртое|во-первых|во-вторых|в-третьих|в-четв[её]ртых|дальше\s+в\s+проекте|а\s+ещ[её]\s+в\s+проекте)|(?:and\s+)?(?:first\s+task|second\s+task|third\s+task|fourth\s+task|idea\s+one|idea\s+two|idea\s+three|idea\s+four|firstly|secondly|thirdly|fourthly|next\s+in\s+project|also\s+in\s+project))[:,\-\s]+"#

        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [text]
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard matches.count >= 2 else {
            return [text]
        }

        var parts: [String] = []
        for idx in 0..<matches.count {
            let start = Range(matches[idx].range, in: text)!.upperBound
            let end = (idx + 1 < matches.count)
                ? Range(matches[idx + 1].range, in: text)!.lowerBound
                : text.endIndex
            let slice = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if slice.count >= 4 {
                parts.append(slice)
            }
        }
        return parts.isEmpty ? [text] : parts
    }

    nonisolated private static func matchInlineProject(
        in text: String,
        projects: [ProjectContextItem]
    ) -> (id: String, name: String, cleanedPrompt: String)? {
        let lower = text.lowercased()
        let sortedProjects = projects.sorted { $0.name.count > $1.name.count }
        for proj in sortedProjects where proj.name != "Global" && proj.name.count >= 3 {
            let pLower = proj.name.lowercased()
            let spaced = pLower.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            if lower.contains(pLower) || (spaced.count >= 4 && lower.contains(spaced)) {
                var cleaned = text
                let stripPatterns = [
                    "(?i)^(?:в\\s+проекте|в|для\\s+проекта|по\\s+проекту|in\\s+project|in|for\\s+project|for)\\s+\(NSRegularExpression.escapedPattern(for: proj.name))[,:\\-\\s]*",
                    "(?i)^(?:в\\s+проекте|в|для\\s+проекта|по\\s+проекту|in\\s+project|in|for\\s+project|for)\\s+\(NSRegularExpression.escapedPattern(for: spaced))[,:\\-\\s]*"
                ]
                for pat in stripPatterns {
                    if let r = cleaned.range(of: pat, options: .regularExpression) {
                        cleaned = String(cleaned[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                return (proj.id, proj.name, cleaned.isEmpty ? text : cleaned)
            }
        }
        return nil
    }

    nonisolated private static func resolveProject(
        spokenOrSuggestedName: String,
        defaultProject: (id: String, name: String),
        projects: [ProjectContextItem]
    ) -> (id: String, name: String) {
        let trimmed = spokenOrSuggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return defaultProject }
        if trimmed.lowercased() == "global" || trimmed.lowercased() == "outside-of-project" {
            return ("", "Global")
        }
        if let exact = projects.first(where: { $0.name.lowercased() == trimmed.lowercased() || $0.id.lowercased() == trimmed.lowercased() }) {
            return (exact.id, exact.name)
        }
        let targetPhonetic = VoiceWakeManager.phoneticKey(trimmed)
        if !targetPhonetic.isEmpty,
           let phoneticMatch = projects.first(where: { VoiceWakeManager.phoneticKey($0.name) == targetPhonetic }) {
            return (phoneticMatch.id, phoneticMatch.name)
        }
        if let partial = projects.first(where: {
            $0.name.lowercased().contains(trimmed.lowercased()) || trimmed.lowercased().contains($0.name.lowercased())
        }) {
            return (partial.id, partial.name)
        }
        return defaultProject
    }

    nonisolated private static func makeShortTitle(from prompt: String) -> String {
        let words = prompt
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .prefix(6)
            .map(String.init)
        let joined = words.joined(separator: " ")
        return joined.count > 44 ? String(joined.prefix(44)) + "..." : (joined.isEmpty ? "Voice Task" : joined)
    }

    nonisolated private static func buildDefaultSpokenConfirmation(
        actions: [WalkTalkPlannedAction],
        lang: String,
        activeCount: Int,
        waitingCount: Int
    ) -> String {
        if actions.count == 1, actions[0].kind == .statusBrief {
            if lang == "ru" {
                if activeCount == 0 && waitingCount == 0 {
                    return "Сейчас все воркеры свободны."
                }
                return "В работе \(activeCount) задач, ждут решения \(waitingCount)."
            } else {
                if activeCount == 0 && waitingCount == 0 {
                    return "All workers are currently idle."
                }
                return "\(activeCount) workers running, \(waitingCount) waiting for your decision."
            }
        }

        let created = actions.filter { $0.kind == .createChat }
        if !created.isEmpty {
            let uniqueProjects = Array(NSOrderedSet(array: created.map(\.projectName)).compactMap { $0 as? String })
            let projList = uniqueProjects.prefix(4).joined(separator: ", ")
            if lang == "ru" {
                if created.count == 1 {
                    return "Запустил задачу в \(projList)."
                }
                return "Принял, раздал \(created.count) задачи воркерам: \(projList)."
            } else {
                if created.count == 1 {
                    return "Launching task in \(projList)."
                }
                return "Got it, dispatching \(created.count) tasks across \(projList)."
            }
        }

        return (lang == "ru") ? "Принял, выполняю." : "Got it, on it."
    }

    nonisolated private static func fallbackEarBrief(
        kind: WalkTalkEventKind,
        projectName: String,
        chatTitle: String,
        detailText: String,
        options: [String],
        lang: String
    ) -> String {
        let firstSentence: String = {
            let source = detailText.isEmpty ? chatTitle : detailText
            let split = source.components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { $0.count >= 5 }) ?? chatTitle
            let words = split.split(whereSeparator: \.isWhitespace).prefix(14)
            return words.joined(separator: " ")
        }()

        switch kind {
        case .workerCompleted:
            return (lang == "ru")
                ? "Готово в \(projectName): \(firstSentence)."
                : "Done in \(projectName): \(firstSentence)."
        case .workerWaiting:
            if !options.isEmpty {
                let topOpts = options.prefix(2).enumerated().map { "\($0.offset + 1), \($0.element)" }.joined(separator: "; ")
                return (lang == "ru")
                    ? "Ждёт решения в \(projectName): \(firstSentence). Варианты: \(topOpts)."
                    : "Decision needed in \(projectName): \(firstSentence). Options: \(topOpts)."
            }
            return (lang == "ru")
                ? "Ждёт ответа в \(projectName): \(firstSentence)."
                : "Waiting in \(projectName): \(firstSentence)."
        case .workerError:
            return (lang == "ru")
                ? "Ошибка воркера в \(projectName): \(firstSentence)."
                : "Worker error in \(projectName): \(firstSentence)."
        default:
            return firstSentence
        }
    }

    nonisolated private static func extractJSONDictionary(from raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        if let firstBrace = trimmed.firstIndex(of: "{"),
           let lastBrace = trimmed.lastIndex(of: "}"),
           firstBrace < lastBrace {
            let slice = String(trimmed[firstBrace...lastBrace])
            if let data = slice.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
        }
        return nil
    }
}

// MARK: - Walk-and-Talk Dispatcher Orchestrator (`@MainActor`)

@MainActor
final class WalkAndTalkEngine: ObservableObject {
    static let shared = WalkAndTalkEngine()

    @Published private(set) var isSessionActive: Bool = false
    @Published private(set) var sessionId: String = ""
    @Published private(set) var sessionLanguage: String = "auto" // "auto", "en", "ru"
    @Published private(set) var lastDetectedLanguage: String = "en"
    @Published private(set) var tasks: [WalkTalkTaskItem] = []
    @Published private(set) var recentEvents: [WalkTalkEarEvent] = []
    @Published private(set) var latestEventSeq: Int64 = 0
    @Published private(set) var isDispatchingWorkers: Bool = false
    @Published private(set) var daemonReady: Bool = false
    @Published private(set) var activeSTTModel: String = "Whisper Large-v3-Turbo (MLX)"
    @Published private(set) var activeLLMModel: String = "qwen3.5-fast (Ollama)"
    @Published private(set) var activeTTSModel: String = "Kokoro-82M + Piper-RU"
    @Published private(set) var lastLatencySummary: String = ""

    private var earEvents: [WalkTalkEarEvent] = []
    private let maxStoredEvents = 64
    private var lastClientHeartbeatAt: Date = .distantPast
    private var trackedChatIds: Set<String> = []
    private var announcedTransitionKeys: Set<String> = []
    private var workerQueue: [(taskRecordId: String?, action: WalkTalkPlannedAction)] = []
    private var workerLoopTask: Task<Void, Never>?
    private var idleWatchdogTimer: Timer?

    private static let isoFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { await LocalVoiceDaemonManager.shared.shutdownDaemon() }
        }

        idleWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkSessionIdleExpiry()
            }
        }
    }

    // MARK: Session Lifecycle

    func startSession(preferredLanguage: String = "auto", announceGreeting: Bool = true) async -> [String: Any] {
        let wasActive = isSessionActive
        isSessionActive = true
        lastClientHeartbeatAt = Date()
        if sessionId.isEmpty || !wasActive {
            sessionId = UUID().uuidString
        }
        if !preferredLanguage.isEmpty {
            sessionLanguage = preferredLanguage
        }
        if preferredLanguage == "ru" {
            lastDetectedLanguage = "ru"
        } else if preferredLanguage == "en" {
            lastDetectedLanguage = "en"
        }

        AntigravityMonitor.shared.updateSleepAssertion()

        // Seed existing active/waiting chats into transition tracking so we only announce NEW transitions,
        // while mentioning current waiting/running counts in the initial greeting.
        let monitor = AntigravityMonitor.shared
        for item in monitor.items {
            trackedChatIds.insert(item.id)
            if item.phase == .waitingForUser {
                announcedTransitionKeys.insert("\(item.id):workerWaiting:\(item.stepCount)")
            } else if item.phase.isCompleted {
                announcedTransitionKeys.insert("\(item.id):workerCompleted:\(item.stepCount)")
            }
        }

        // Pre-warm MLX Whisper Large-v3-Turbo + Kokoro/Piper TTS + Ollama asynchronously
        Task { @MainActor [weak self] in
            await LocalVoiceDaemonManager.shared.prewarm()
            _ = await LocalDispatcherLLM.shared.resolveOllamaModel()
            await self?.refreshLocalModelsTelemetry()
        }

        if announceGreeting && !wasActive {
            let activeCount = monitor.activeCount
            let waitingCount = monitor.waitingCount
            let lang = (sessionLanguage == "ru") ? "ru" : lastDetectedLanguage
            let greeting: String
            if lang == "ru" {
                if waitingCount > 0 {
                    let firstWait = monitor.items.first(where: { $0.phase == .waitingForUser })?.projectName ?? "Mac"
                    greeting = "Канал активен. В работе \(activeCount), ждёт решения задача в \(firstWait). Диктуй идеи."
                } else if activeCount > 0 {
                    greeting = "Канал активен. На Маке в работе \(activeCount) задач. Слушаю идеи."
                } else {
                    greeting = "Голосовой диспетчер готов. Называй сразу три четыре идеи."
                }
            } else {
                if waitingCount > 0 {
                    let firstWait = monitor.items.first(where: { $0.phase == .waitingForUser })?.projectName ?? "Mac"
                    greeting = "Walk and talk live. \(activeCount) active, \(waitingCount) waiting in \(firstWait). Ready for your ideas."
                } else if activeCount > 0 {
                    greeting = "Walk and talk live. \(activeCount) workers running on Mac. Go ahead."
                } else {
                    greeting = "Walk and talk dispatcher live. Drop three or four ideas whenever you're ready."
                }
            }

            let synth = await LocalVoiceDaemonManager.shared.synthesize(text: greeting, language: lang)
            _ = appendEvent(
                kind: .greeting,
                chatId: "",
                projectId: "",
                projectName: "Dispatcher",
                spokenText: greeting,
                subtitleText: greeting,
                options: [],
                language: lang,
                audioData: synth.audioData,
                audioMimeType: synth.mimeType
            )
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }

        return await buildStatePayload(afterSeq: max(0, latestEventSeq - 1), includeInlineAudioOnLatest: true)
    }

    func setSessionLanguage(_ lang: String) {
        let cleaned = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        sessionLanguage = (cleaned == "ru" || cleaned == "en") ? cleaned : "auto"
        if sessionLanguage == "ru" {
            lastDetectedLanguage = "ru"
        } else if sessionLanguage == "en" {
            lastDetectedLanguage = "en"
        }
    }

    func refreshLocalModelsTelemetry() async {
        let voiceModels = await LocalVoiceDaemonManager.shared.modelStatusSnapshot()
        let llmLabel = await LocalDispatcherLLM.shared.activeModelLabel()
        daemonReady = voiceModels.daemonReady
        activeSTTModel = voiceModels.sttModel
        activeTTSModel = voiceModels.ttsModel
        activeLLMModel = llmLabel
    }

    func stopSession(keepIfMacLocalLive: Bool = false) -> [String: Any] {
        if keepIfMacLocalLive && MacWalkAndTalkSessionController.shared.isLiveOnMac {
            return [
                "ok": true,
                "isActive": true,
                "latestSeq": latestEventSeq
            ]
        }
        isSessionActive = false
        AntigravityMonitor.shared.updateSleepAssertion()
        WatchBridgeServer.shared.broadcastStatusUpdate()
        return [
            "ok": true,
            "isActive": false,
            "latestSeq": latestEventSeq
        ]
    }

    func recordClientHeartbeat() {
        if isSessionActive {
            lastClientHeartbeatAt = Date()
        }
    }

    private func checkSessionIdleExpiry() {
        if MacWalkAndTalkSessionController.shared.isLiveOnMac {
            lastClientHeartbeatAt = Date()
            return
        }
        if isSessionActive && Date().timeIntervalSince(lastClientHeartbeatAt) > 7200 {
            // Auto-release sleep assertion if client disconnected for > 2 hours
            isSessionActive = false
            AntigravityMonitor.shared.updateSleepAssertion()
        }
        if !isSessionActive {
            Task { await LocalVoiceDaemonManager.shared.shutdownIfIdle(maxIdleSeconds: 2700) }
        }
    }

    // MARK: Process Incoming Voice or Text Turn (3-4 Ideas Fan-Out)

    func processVoiceTurn(audioURL: URL, languageHint: String = "auto") async -> [String: Any] {
        if !isSessionActive {
            _ = await startSession(preferredLanguage: languageHint, announceGreeting: false)
        }
        lastClientHeartbeatAt = Date()

        let monitor = AntigravityMonitor.shared
        let projectGroups = monitor.fetchProjectsWithChats(maxPerProject: 4)
        let contextTerms = projectGroups.map(\.name).filter { !$0.isEmpty && $0 != "Global" }

        let resolvedHint = (languageHint != "auto" && !languageHint.isEmpty) ? languageHint : sessionLanguage
        var rawTranscript: String? = nil
        var usedModel = ""
        var usedElapsedMs = 0
        var detectedLang = resolvedHint

        if HUDSettings.shared.voiceEngine == "parakeet_ultra", ParakeetUltraEngine.isAvailableOnDisk(),
           let parakeetOut = try? await ParakeetUltraEngine.shared.transcribeAudioFile(url: audioURL),
           !parakeetOut.text.isEmpty {
            rawTranscript = parakeetOut.text
            usedModel = parakeetOut.modelLabel
            usedElapsedMs = parakeetOut.elapsedMs
            detectedLang = LocalVoiceDaemonManager.detectLanguageCode(from: parakeetOut.text)
        } else {
            let stt = await LocalVoiceDaemonManager.shared.transcribe(
                audioURL: audioURL,
                languageHint: resolvedHint,
                contextTerms: contextTerms
            )
            rawTranscript = stt.text
            usedModel = stt.model
            usedElapsedMs = stt.elapsedMs
            detectedLang = stt.language
            if (rawTranscript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return [
                    "ok": false,
                    "error": stt.error ?? "No speech detected",
                    "sttModel": stt.model,
                    "sttElapsedMs": stt.elapsedMs
                ]
            }
        }

        let cleanedRaw = (rawTranscript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let transcript = VoiceVocabularyManager.shared.apply(to: cleanedRaw)
        guard !transcript.isEmpty else {
            return [
                "ok": false,
                "error": "No speech detected",
                "sttModel": usedModel,
                "sttElapsedMs": usedElapsedMs
            ]
        }

        _ = DictationHistoryArchiver.shared.archiveAudioFile(
            sourceURL: audioURL,
            source: "walk_and_talk",
            engine: usedModel,
            elapsedMs: usedElapsedMs,
            targetApp: "Walk-and-Talk",
            targetBundleId: "com.solotounicorn.AntigravityRemote",
            rawTranscript: cleanedRaw,
            correctedTranscript: transcript
        )

        return await processTranscribedTurn(
            transcript: transcript,
            detectedLanguage: detectedLang,
            sttModel: usedModel,
            sttElapsedMs: usedElapsedMs
        )
    }

    func processTextTurn(text: String, languageHint: String = "auto") async -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ["ok": false, "error": "Empty message"]
        }
        if !isSessionActive {
            _ = await startSession(preferredLanguage: languageHint, announceGreeting: false)
        }
        lastClientHeartbeatAt = Date()
        let lang = (languageHint == "auto" || languageHint.isEmpty)
            ? LocalVoiceDaemonManager.detectLanguageCode(from: trimmed)
            : (languageHint.lowercased().hasPrefix("ru") ? "ru" : "en")
        return await processTranscribedTurn(
            transcript: trimmed,
            detectedLanguage: lang,
            sttModel: "Text Input",
            sttElapsedMs: 0
        )
    }

    private func processTranscribedTurn(
        transcript: String,
        detectedLanguage: String,
        sttModel: String,
        sttElapsedMs: Int
    ) async -> [String: Any] {
        let effectiveLang: String
        if sessionLanguage == "ru" {
            effectiveLang = "ru"
        } else if sessionLanguage == "en" {
            effectiveLang = "en"
        } else {
            effectiveLang = detectedLanguage
        }
        lastDetectedLanguage = effectiveLang

        // Record user turn event in feed
        _ = appendEvent(
            kind: .userTurn,
            chatId: "",
            projectId: "",
            projectName: "You",
            spokenText: "",
            subtitleText: transcript,
            options: [],
            language: effectiveLang,
            audioData: nil,
            audioMimeType: ""
        )

        let monitor = AntigravityMonitor.shared
        let activeDesktopProj = await monitor.detectActiveDesktopProject()
        let defaultProj = (
            id: activeDesktopProj.projectId,
            name: activeDesktopProj.projectName.isEmpty ? "Global" : activeDesktopProj.projectName
        )

        let projectContexts: [LocalDispatcherLLM.ProjectContextItem] = monitor
            .fetchProjectsWithChats(maxPerProject: 4)
            .filter { !$0.isAutomation }
            .map { grp in
                LocalDispatcherLLM.ProjectContextItem(
                    id: grp.projectId,
                    name: grp.name,
                    recentTitles: grp.chats.prefix(3).map { $0.chat.title }
                )
            }

        let waitingContexts: [LocalDispatcherLLM.WaitingChatContextItem] = monitor.items
            .filter { $0.phase == .waitingForUser }
            .map { chat in
                LocalDispatcherLLM.WaitingChatContextItem(
                    chatId: chat.id,
                    projectId: chat.projectId,
                    projectName: chat.projectName,
                    title: chat.title,
                    question: chat.pendingQuestionText ?? chat.currentAction,
                    options: chat.pendingQuestionOptions
                )
            }

        let activeContexts: [LocalDispatcherLLM.ActiveChatContextItem] = monitor.items
            .filter { $0.phase == .running || $0.phase == .backgroundTask }
            .map { chat in
                LocalDispatcherLLM.ActiveChatContextItem(
                    chatId: chat.id,
                    projectId: chat.projectId,
                    projectName: chat.projectName,
                    title: chat.title,
                    phase: "running",
                    currentAction: chat.currentAction
                )
            }

        let plan = await LocalDispatcherLLM.shared.planTurn(
            transcript: transcript,
            detectedLanguage: effectiveLang,
            defaultProject: defaultProj,
            projects: projectContexts,
            waitingChats: waitingContexts,
            activeChats: activeContexts,
            sessionTasks: tasks
        )

        // Register planned worker cards immediately so the iPhone shows all 3-4 queued tasks right away
        let now = Date()
        var newlyQueuedItems: [(recordId: String?, action: WalkTalkPlannedAction)] = []

        for action in plan.actions {
            switch action.kind {
            case .createChat:
                let recId = UUID().uuidString
                let record = WalkTalkTaskItem(
                    id: recId,
                    chatId: "",
                    projectId: action.projectId,
                    projectName: action.projectName,
                    shortTitle: action.shortTitle,
                    prompt: action.prompt,
                    status: .queued,
                    statusDetail: "Queued for worker launch",
                    createdAt: now,
                    updatedAt: now
                )
                tasks.insert(record, at: 0)
                newlyQueuedItems.append((recId, action))
            case .answerQuestion, .replyChat, .retryChat, .stopChat:
                newlyQueuedItems.append((nil, action))
            case .statusBrief:
                break
            }
        }

        if tasks.count > 40 {
            tasks = Array(tasks.prefix(40))
        }

        // Synthesize spoken confirmation immediately while background workers spin up!
        let tts = await LocalVoiceDaemonManager.shared.synthesize(text: plan.spokenReply, language: effectiveLang)
        activeSTTModel = sttModel
        activeLLMModel = plan.llmModelUsed
        if tts.model != "none" {
            activeTTSModel = tts.model
        }
        var latParts: [String] = []
        if sttElapsedMs > 0 { latParts.append("STT \(sttElapsedMs)ms") }
        if tts.elapsedMs > 0 { latParts.append("TTS \(tts.elapsedMs)ms") }
        if !newlyQueuedItems.isEmpty {
            latParts.append("\(newlyQueuedItems.count) worker\(newlyQueuedItems.count == 1 ? "" : "s")")
        }
        lastLatencySummary = latParts.joined(separator: " · ")

        let replyEvent = appendEvent(
            kind: .dispatcherReply,
            chatId: "",
            projectId: "",
            projectName: "Dispatcher",
            spokenText: plan.spokenReply,
            subtitleText: plan.spokenReply,
            options: [],
            language: effectiveLang,
            audioData: tts.audioData,
            audioMimeType: tts.mimeType
        )

        // Kick off serialized background worker fan-out on Mac
        if !newlyQueuedItems.isEmpty {
            enqueueWorkerActions(newlyQueuedItems)
        }

        WatchBridgeServer.shared.broadcastStatusUpdate()

        let iso = Self.isoFormatter
        var response: [String: Any] = [
            "ok": true,
            "transcript": transcript,
            "language": effectiveLang,
            "replyText": plan.spokenReply,
            "event": replyEvent.toJSON(iso: iso, includeInlineAudio: true),
            "latestSeq": latestEventSeq,
            "dispatchedCount": newlyQueuedItems.count,
            "sttModel": sttModel,
            "sttElapsedMs": sttElapsedMs,
            "llmModel": plan.llmModelUsed,
            "ttsModel": tts.model,
            "ttsElapsedMs": tts.elapsedMs,
            "tasks": tasks.prefix(20).map { $0.toJSON(iso: iso) }
        ]
        if let audioData = tts.audioData, !audioData.isEmpty {
            response["audioBase64"] = audioData.base64EncodedString()
            response["audioMimeType"] = tts.mimeType
        }
        return response
    }

    // MARK: Serialized Background Worker Fan-Out (Prevents CDP Composer Collisions on 3-4 Parallel Ideas)

    private func enqueueWorkerActions(_ items: [(recordId: String?, action: WalkTalkPlannedAction)]) {
        for item in items {
            workerQueue.append((taskRecordId: item.recordId, action: item.action))
        }
        guard workerLoopTask == nil else { return }

        isDispatchingWorkers = true
        workerLoopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isDispatchingWorkers = false
                self.workerLoopTask = nil
            }

            let monitor = AntigravityMonitor.shared
            _ = await monitor.ensureAntigravityReadyForVoice(bringToFront: false)

            while !self.workerQueue.isEmpty {
                let next = self.workerQueue.removeFirst()
                await self.executeSinglePlannedAction(recordId: next.taskRecordId, action: next.action)
                if !self.workerQueue.isEmpty {
                    // Short breathing gap so Desktop's Lexical composer & project context switch cleanly between consecutive chats
                    try? await Task.sleep(nanoseconds: 450_000_000)
                }
            }
        }
    }

    private func executeSinglePlannedAction(recordId: String?, action: WalkTalkPlannedAction) async {
        let monitor = AntigravityMonitor.shared

        switch action.kind {
        case .createChat:
            updateTaskRecord(id: recordId, status: .launching, detail: "Starting worker in \(action.projectName)...")
            WatchBridgeServer.shared.broadcastStatusUpdate()

            let useClaude = HUDSettings.shared.agentProvider == .claudeCode
            let res: (ok: Bool, chatId: String?, error: String?)
            if useClaude {
                res = await ClaudeCodeMonitor.shared.createChatInProject(projectId: action.projectId, text: action.prompt)
            } else {
                res = await monitor.createChatInProject(projectId: action.projectId, text: action.prompt)
            }
            if res.ok {
                let chatId = res.chatId ?? ""
                if !chatId.isEmpty {
                    trackedChatIds.insert(chatId)
                }
                updateTaskRecord(
                    id: recordId,
                    chatId: chatId,
                    status: .running,
                    detail: useClaude ? "Claude Code worker running on Mac" : "Worker running on Mac"
                )
            } else {
                updateTaskRecord(
                    id: recordId,
                    status: .error,
                    detail: res.error ?? "Failed to start chat"
                )
            }
            WatchBridgeServer.shared.broadcastStatusUpdate()

        case .answerQuestion:
            let targetChatId = resolveTargetChatId(suggestedChatId: action.chatId, projectName: action.projectName, preferWaiting: true)
            guard !targetChatId.isEmpty else { return }
            trackedChatIds.insert(targetChatId)
            let isClaude = ClaudeCodeMonitor.isClaudeChatId(targetChatId)

            let stream = monitor.readChatStreamState(conversationId: targetChatId, limit: 4)
            if !stream.pendingQuestions.isEmpty {
                let indices = action.optionIndex.map { [$0] } ?? []
                let writeIn = indices.isEmpty ? action.prompt : ""
                let answerItem = AntigravityMonitor.QuestionAnswerItem(
                    optionIndices: indices,
                    writeIn: writeIn,
                    skip: false
                )
                if isClaude {
                    _ = await ClaudeCodeMonitor.shared.answerPendingQuestion(
                        chatId: targetChatId,
                        answers: [answerItem],
                        action: "submit",
                        questionId: stream.pendingQuestions.first?["questionId"] as? String
                    )
                } else {
                    _ = await monitor.answerPendingQuestion(
                        conversationId: targetChatId,
                        projectId: action.projectId,
                        answers: [answerItem],
                        action: "submit"
                    )
                }
            } else if isClaude {
                _ = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                    chatId: targetChatId,
                    projectId: action.projectId,
                    text: action.prompt,
                    forceSend: true
                )
            } else {
                _ = await monitor.sendMessageToConversation(
                    conversationId: targetChatId,
                    projectId: action.projectId,
                    text: action.prompt,
                    forceSend: true
                )
            }
            syncTaskRecordsWithLiveMonitor()
            WatchBridgeServer.shared.broadcastStatusUpdate()

        case .replyChat:
            let targetChatId = resolveTargetChatId(suggestedChatId: action.chatId, projectName: action.projectName, preferWaiting: false)
            guard !targetChatId.isEmpty else { return }
            trackedChatIds.insert(targetChatId)
            if ClaudeCodeMonitor.isClaudeChatId(targetChatId) {
                _ = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                    chatId: targetChatId,
                    projectId: action.projectId,
                    text: action.prompt,
                    forceSend: true
                )
            } else {
                _ = await monitor.sendMessageToConversation(
                    conversationId: targetChatId,
                    projectId: action.projectId,
                    text: action.prompt,
                    forceSend: true
                )
            }
            syncTaskRecordsWithLiveMonitor()
            WatchBridgeServer.shared.broadcastStatusUpdate()

        case .retryChat:
            let targetChatId = resolveTargetChatId(suggestedChatId: action.chatId, projectName: action.projectName, preferWaiting: true)
            guard !targetChatId.isEmpty else { return }
            if ClaudeCodeMonitor.isClaudeChatId(targetChatId) {
                _ = await ClaudeCodeMonitor.shared.sendMessageToConversation(
                    chatId: targetChatId,
                    projectId: action.projectId,
                    text: "Continue from where the last step stopped."
                )
            } else {
                _ = await monitor.retryConversation(conversationId: targetChatId, projectId: action.projectId)
            }
            WatchBridgeServer.shared.broadcastStatusUpdate()

        case .stopChat:
            let targetChatId = resolveTargetChatId(suggestedChatId: action.chatId, projectName: action.projectName, preferWaiting: false)
            guard !targetChatId.isEmpty else { return }
            if ClaudeCodeMonitor.isClaudeChatId(targetChatId) {
                _ = await ClaudeCodeMonitor.shared.stopConversation(chatId: targetChatId)
            } else {
                _ = await monitor.stopConversation(conversationId: targetChatId, projectId: action.projectId)
            }
            WatchBridgeServer.shared.broadcastStatusUpdate()

        case .statusBrief:
            break
        }
    }

    private func resolveTargetChatId(suggestedChatId: String, projectName: String, preferWaiting: Bool) -> String {
        if !suggestedChatId.isEmpty { return suggestedChatId }
        let monitor = AntigravityMonitor.shared
        if preferWaiting {
            if let byProj = monitor.items.first(where: {
                $0.phase == .waitingForUser && $0.projectName.lowercased() == projectName.lowercased()
            }) {
                return byProj.id
            }
            if let anyWaiting = monitor.items.first(where: { $0.phase == .waitingForUser }) {
                return anyWaiting.id
            }
        }
        if let sessionMatch = tasks.first(where: {
            !$0.chatId.isEmpty && ($0.projectName.lowercased() == projectName.lowercased() || projectName.isEmpty)
        }) {
            return sessionMatch.chatId
        }
        if let activeMatch = monitor.items.first(where: {
            $0.projectName.lowercased() == projectName.lowercased()
        }) {
            return activeMatch.id
        }
        return monitor.items.first?.id ?? ""
    }

    private func updateTaskRecord(
        id: String?,
        chatId: String? = nil,
        status: WalkTalkTaskStatus,
        detail: String
    ) {
        guard let id, let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        if let chatId, !chatId.isEmpty {
            tasks[idx].chatId = chatId
        }
        tasks[idx].status = status
        tasks[idx].statusDetail = detail
        tasks[idx].updatedAt = Date()
    }

    // MARK: Proactive Ear-Briefs When Workers Complete or Need a Decision

    func notifyAgentTransition(kind: WalkTalkEventKind, chat: ChatActivity) {
        // Always update our tracked task card status even if audio session is paused
        syncSingleChatIntoTaskRecords(kind: kind, chat: chat)

        // Only synthesize & queue spoken ear-briefs while Walk-and-Talk is active
        guard isSessionActive else { return }

        let dedupKey = "\(chat.id):\(kind.rawValue):\(chat.stepCount)"
        guard !announcedTransitionKeys.contains(dedupKey) else { return }
        announcedTransitionKeys.insert(dedupKey)
        if announcedTransitionKeys.count > 400 {
            announcedTransitionKeys.removeAll(keepingCapacity: true)
            announcedTransitionKeys.insert(dedupKey)
        }

        let lang = (sessionLanguage == "ru") ? "ru" : (sessionLanguage == "en" ? "en" : lastDetectedLanguage)
        let monitor = AntigravityMonitor.shared

        // Extract rich detail text (last assistant message on completion, or question text + options on waiting)
        let detailText: String
        let options: [String]
        switch kind {
        case .workerCompleted:
            let stream = monitor.readChatStreamState(conversationId: chat.id, appDataDir: chat.appDataDir, limit: 6)
            let lastAssistant = stream.messages.last(where: { ($0["role"] as? String) == "assistant" })
                .map { AGYAssistantTurn.replyText(ofBridgeMessage: $0) }
            detailText = (lastAssistant?.isEmpty == false) ? lastAssistant! : chat.title
            options = []
        case .workerWaiting:
            let qText = (chat.pendingQuestionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            detailText = qText.isEmpty ? chat.title : qText
            options = chat.pendingQuestionOptions
        case .workerError:
            detailText = chat.errorText ?? "Agent terminated due to error"
            options = []
        default:
            detailText = chat.title
            options = []
        }

        Task { @MainActor [weak self] in
            guard let self, self.isSessionActive else { return }
            let spoken = await LocalDispatcherLLM.shared.distillEarBrief(
                kind: kind,
                projectName: chat.projectName,
                chatTitle: chat.title,
                detailText: detailText,
                options: options,
                language: lang
            )
            let synth = await LocalVoiceDaemonManager.shared.synthesize(text: spoken, language: lang)
            _ = self.appendEvent(
                kind: kind,
                chatId: chat.id,
                projectId: chat.projectId,
                projectName: chat.projectName,
                spokenText: spoken,
                subtitleText: spoken,
                options: options,
                language: lang,
                audioData: synth.audioData,
                audioMimeType: synth.mimeType
            )
            WatchBridgeServer.shared.broadcastStatusUpdate()
        }
    }

    private func syncSingleChatIntoTaskRecords(kind: WalkTalkEventKind, chat: ChatActivity) {
        let targetIdx: Int? = {
            if let exact = tasks.firstIndex(where: { !$0.chatId.isEmpty && $0.chatId == chat.id }) {
                return exact
            }
            // Match a recently launched task in the same project whose chatId was not yet returned by CDP
            return tasks.firstIndex(where: {
                $0.chatId.isEmpty
                    && $0.projectName.lowercased() == chat.projectName.lowercased()
                    && ($0.status == .running || $0.status == .launching)
                    && Date().timeIntervalSince($0.createdAt) < 180
            })
        }()

        guard let idx = targetIdx else { return }
        if tasks[idx].chatId.isEmpty {
            tasks[idx].chatId = chat.id
        }
        tasks[idx].updatedAt = Date()
        switch kind {
        case .workerCompleted:
            tasks[idx].status = .completed
            tasks[idx].statusDetail = "Done ✓"
        case .workerWaiting:
            tasks[idx].status = .waiting
            tasks[idx].statusDetail = (chat.pendingQuestionText?.isEmpty == false)
                ? chat.pendingQuestionText!
                : "Waiting for your decision"
        case .workerError:
            tasks[idx].status = .error
            tasks[idx].statusDetail = chat.errorText ?? "Agent error"
        default:
            break
        }
    }

    func syncTaskRecordsWithLiveMonitor() {
        let liveById = Dictionary(uniqueKeysWithValues: AntigravityMonitor.shared.items.map { ($0.id, $0) })
        for idx in tasks.indices {
            let cid = tasks[idx].chatId
            guard !cid.isEmpty, let live = liveById[cid] else { continue }
            switch live.phase {
            case .running, .backgroundTask:
                tasks[idx].status = .running
                tasks[idx].statusDetail = live.currentAction.isEmpty ? "Working..." : live.currentAction
            case .waitingForUser:
                if live.hasError {
                    tasks[idx].status = .error
                    tasks[idx].statusDetail = live.errorText ?? "Agent error"
                } else {
                    tasks[idx].status = .waiting
                    tasks[idx].statusDetail = live.pendingQuestionText ?? "Waiting for decision"
                }
            case .completed:
                tasks[idx].status = .completed
                tasks[idx].statusDetail = "Done ✓"
            }
        }
    }

    // MARK: Event Ring Buffer & State Payloads

    @discardableResult
    private func appendEvent(
        kind: WalkTalkEventKind,
        chatId: String,
        projectId: String,
        projectName: String,
        spokenText: String,
        subtitleText: String,
        options: [String],
        language: String,
        audioData: Data?,
        audioMimeType: String
    ) -> WalkTalkEarEvent {
        latestEventSeq &+= 1
        let event = WalkTalkEarEvent(
            id: UUID().uuidString,
            seq: latestEventSeq,
            kind: kind,
            chatId: chatId,
            projectId: projectId,
            projectName: projectName,
            spokenText: spokenText,
            subtitleText: subtitleText,
            options: options,
            language: language,
            audioData: audioData,
            audioMimeType: audioMimeType.isEmpty ? "audio/mp4" : audioMimeType,
            createdAt: Date()
        )
        earEvents.append(event)
        if earEvents.count > maxStoredEvents {
            earEvents.removeFirst(earEvents.count - maxStoredEvents)
        }
        recentEvents = earEvents
        if MacWalkAndTalkSessionController.shared.isLiveOnMac && kind != .userTurn && !spokenText.isEmpty {
            MacWalkAndTalkSessionController.shared.enqueueMacEarEvent(event)
        }
        return event
    }

    func audioForEvent(id: String) -> (data: Data, mimeType: String)? {
        guard let ev = earEvents.first(where: { $0.id == id }),
              let data = ev.audioData,
              !data.isEmpty else {
            return nil
        }
        return (data, ev.audioMimeType)
    }

    func buildStatePayload(afterSeq: Int64 = 0, includeInlineAudioOnLatest: Bool = false) async -> [String: Any] {
        recordClientHeartbeat()
        syncTaskRecordsWithLiveMonitor()

        let monitor = AntigravityMonitor.shared
        let iso = Self.isoFormatter
        let voiceModels = await LocalVoiceDaemonManager.shared.modelStatusSnapshot()
        let llmLabel = await LocalDispatcherLLM.shared.activeModelLabel()

        let filteredEvents = earEvents.filter { $0.seq > afterSeq }
        let lastEventId = filteredEvents.last?.id

        return [
            "ok": true,
            "isActive": isSessionActive,
            "sessionId": sessionId,
            "sessionLanguage": sessionLanguage,
            "detectedLanguage": lastDetectedLanguage,
            "isDispatchingWorkers": isDispatchingWorkers,
            "activeCount": monitor.activeCount,
            "waitingCount": monitor.waitingCount,
            "completedCount": monitor.completedCount,
            "latestSeq": latestEventSeq,
            "models": [
                "daemonReady": voiceModels.daemonReady,
                "stt": voiceModels.sttModel,
                "tts": voiceModels.ttsModel,
                "llm": llmLabel
            ],
            "tasks": tasks.prefix(24).map { $0.toJSON(iso: iso) },
            "events": filteredEvents.map { ev in
                ev.toJSON(iso: iso, includeInlineAudio: includeInlineAudioOnLatest && ev.id == lastEventId)
            }
        ]
    }
}
