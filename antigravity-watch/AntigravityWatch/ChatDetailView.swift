import SwiftUI
import AVFoundation
import WatchKit

struct ChatDetailView: View {
    let chat: WatchChatItem

    @ObservedObject var client = BridgeClient.shared
    @StateObject private var recorder = VoiceRecorder()
    @State private var messages: [WatchMessage] = []
    @State private var liveThinking: String = ""
    @State private var liveTools: [String] = []
    @State private var queuedMessages: [QueuedMessage] = []
    @State private var sendingQueuedId: String? = nil
    @State private var pendingQuestions: [PendingQuestion] = []
    @State private var selectedOptionsByQ: [Int: Set<Int>] = [:]
    @State private var isSubmittingAnswer = false
    @State private var isLoadingMessages = true
    @State private var isSending = false
    @State private var isStopping = false
    @State private var isSpeaking = false
    @State private var speechSynthesizer = AVSpeechSynthesizer()
    @State private var feedbackBanner: String?
    @State private var feedbackIsError = false
    @State private var hasScrolledInitially = false
    @State private var awaitingAgentResponseSince: Date? = nil
    @State private var awaitingBaselineAssistantId: String? = nil
    @State private var awaitingObservedRunning = false
    @State private var agentError: AgentErrorInfo? = nil
    @State private var isRetryingError = false
    @State private var isHandingOff = false

    private var effectiveAgentError: AgentErrorInfo? {
        if liveChat.isWorking || isOptimisticallyThinking { return nil }
        if let agentError { return agentError }
        if let txt = liveChat.errorText, !txt.isEmpty {
            return AgentErrorInfo(title: "Agent terminated due to error", message: txt)
        }
        return nil
    }

    private var isOptimisticallyThinking: Bool {
        guard let since = awaitingAgentResponseSince else { return false }
        return Date().timeIntervalSince(since) < 25
    }

    private var shouldShowThinkingCard: Bool {
        guard pendingQuestions.isEmpty else {
            return liveChat.isWorking && (!liveThinking.isEmpty || !liveTools.isEmpty)
        }
        return liveChat.isWorking || isOptimisticallyThinking
    }

    private var liveChat: WatchChatItem {
        client.resolveChat(byId: chat.id) ?? chat
    }

    private var formattedTimer: String {
        let mins = recorder.elapsedSeconds / 60
        let secs = recorder.elapsedSeconds % 60
        return String(format: "%d:%02d", mins, secs)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    // Compact chat info + Open on Mac at the top (scroll up to see)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 6, height: 6)
                            Text(liveChat.projectName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(statusColor)
                                .lineLimit(1)
                            WatchEngineBadge(engine: liveChat.resolvedEngine)
                            Spacer(minLength: 2)
                            Text(liveChat.phaseLabel)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Text(liveChat.title)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(2)

                        HStack(spacing: 4) {
                            Button {
                                Task {
                                    await client.openOnMac(chatId: liveChat.id, projectId: liveChat.projectId)
                                }
                            } label: {
                                Label("Mac", systemImage: "laptopcomputer")
                                    .font(.system(size: 10))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Button {
                                guard !isHandingOff else { return }
                                Task { await handoffFromWatch() }
                            } label: {
                                HStack(spacing: 2) {
                                    if isHandingOff {
                                        ProgressView().frame(width: 9, height: 9)
                                    } else {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    Text(liveChat.resolvedEngine.opposite.shortLabel)
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(liveChat.isClaudeCode ? .cyan : Color(red: 0.94, green: 0.58, blue: 0.38))
                            .controlSize(.mini)
                            .disabled(isHandingOff)

                            if let lastAssistant = messages.last(where: { !$0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                                Button {
                                    toggleSpeak(lastAssistant.text)
                                } label: {
                                    Image(systemName: isSpeaking ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(.bordered)
                                .tint(isSpeaking ? .orange : .cyan)
                                .controlSize(.mini)
                                .frame(width: 36)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.gray.opacity(0.16))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    // Messages (oldest -> newest, auto-scrolled to bottom on open)
                    if isLoadingMessages {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    } else if messages.isEmpty {
                        Text("No messages yet")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 8)
                    } else {
                        // A turn that has only working notes so far is covered by the live card below
                        ForEach(messages.filter { $0.hasText || !$0.attachments.isEmpty }) { msg in
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(msg.isUser ? "You" : "Agent")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(msg.isUser ? .cyan : .orange)
                                if !msg.attachments.isEmpty {
                                    Text(msg.attachments.count == 1 ? "📎 1 attachment" : "📎 \(msg.attachments.count) attachments")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                                if !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    if msg.isUser {
                                        Text(msg.text)
                                            .font(.system(size: 11))
                                            .fixedSize(horizontal: false, vertical: true)
                                    } else {
                                        WatchMarkdownView(markdown: msg.text)
                                    }
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(msg.isUser ? Color.cyan.opacity(0.18) : Color.gray.opacity(0.18))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }

                    // Live reasoning & active tools stream card
                    if shouldShowThinkingCard {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .frame(width: 10, height: 10)
                                    .tint(.secondary)
                                Text(liveChat.activeSubagents > 0 ? "Working (+\(liveChat.activeSubagents))" : "Thinking")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.primary.opacity(0.85))
                            }
                            if !liveTools.isEmpty {
                                Text(liveTools.joined(separator: " · "))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.72))
                                    .lineLimit(2)
                            }
                            if !liveThinking.isEmpty {
                                Text(WatchMarkdownView.inlineAttributed(liveThinking, baseSize: 10, defaultColor: .secondary))
                                    .lineLimit(6)
                            } else if let last = messages.last, !last.hasText, let note = last.notes.last {
                                Text(WatchMarkdownView.inlineAttributed(note.text, baseSize: 10, defaultColor: .secondary))
                                    .lineLimit(6)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9)
                                .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }

                    // Interactive Pending Questions card (choose answer right on Apple Watch!)
                    if !pendingQuestions.isEmpty {
                        watchPendingQuestionsCard
                            .id("watch-pending-questions")
                    }

                    // Agent Terminated Due to Error card + Retry button on Apple Watch
                    if let errInfo = effectiveAgentError {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.red)
                                Text(errInfo.title.isEmpty ? "Agent terminated due to error" : errInfo.title)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                            if !errInfo.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(errInfo.message)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                            }
                            Button {
                                guard !isRetryingError else { return }
                                Task { await retryFromWatch() }
                            } label: {
                                HStack(spacing: 4) {
                                    if isRetryingError {
                                        ProgressView().frame(width: 11, height: 11)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    Text(isRetryingError ? "Retrying..." : "Retry")
                                        .font(.system(size: 11, weight: .bold))
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(.red)
                            .disabled(isRetryingError || isHandingOff)

                            Button {
                                guard !isHandingOff else { return }
                                Task { await handoffFromWatch() }
                            } label: {
                                HStack(spacing: 4) {
                                    if isHandingOff {
                                        ProgressView().frame(width: 11, height: 11)
                                    } else {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    Text(isHandingOff ? "Switching..." : "Continue in \(liveChat.resolvedEngine.opposite.shortLabel)")
                                        .font(.system(size: 10.5, weight: .bold))
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(liveChat.isClaudeCode ? .cyan : Color(red: 0.94, green: 0.58, blue: 0.38))
                            .disabled(isHandingOff || isRetryingError)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.red.opacity(0.45), lineWidth: 0.75)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .id("watch-agent-error")
                    }

                    // Queued messages waiting for the agent
                    if !queuedMessages.isEmpty {
                        ForEach(queuedMessages) { q in
                            let isSendingNow = (sendingQueuedId == q.id)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 4) {
                                    Text("⏳ Queued")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.orange)
                                    Spacer(minLength: 4)
                                    Button {
                                        guard sendingQueuedId == nil else { return }
                                        Task { await sendQueuedNowFromWatch(q) }
                                    } label: {
                                        HStack(spacing: 2.5) {
                                            Image(systemName: "bolt.fill")
                                                .font(.system(size: 8, weight: .bold))
                                            Text(isSendingNow ? "Sending..." : "Send Now")
                                                .font(.system(size: 9, weight: .bold))
                                        }
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange)
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(sendingQueuedId != nil)
                                }
                                Text(q.text)
                                    .font(.system(size: 11))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }

                    if let banner = feedbackBanner {
                        Text(banner)
                            .font(.system(size: 10))
                            .foregroundStyle(feedbackIsError ? .red : .green)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if liveChat.isWorking {
                        Button {
                            Task { await stopGeneration() }
                        } label: {
                            HStack(spacing: 4) {
                                if isStopping {
                                    ProgressView().frame(width: 11, height: 11)
                                } else {
                                    Image(systemName: "stop.fill").font(.system(size: 10))
                                }
                                Text(isStopping ? "Stopping..." : "Stop")
                                    .font(.system(size: 11, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .tint(.red)
                        .disabled(isStopping)
                    }

                    // 1-TAP DIRECT VOICE BUTTON AT THE VERY BOTTOM (immediately visible on open!)
                    Group {
                        if recorder.isRecording {
                            HStack(spacing: 5) {
                                Button {
                                    Task { await finishAndSendVoice() }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "stop.circle.fill")
                                            .font(.system(size: 13))
                                        Text("Send \(formattedTimer)")
                                            .font(.system(size: 12, weight: .bold))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .tint(.red)

                                Button {
                                    recorder.cancelRecording()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11, weight: .bold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .frame(width: 34)
                            }
                        } else {
                            Button {
                                Task {
                                    feedbackBanner = nil
                                    let started = await recorder.startRecording()
                                    if !started, let err = recorder.errorMessage {
                                        feedbackIsError = true
                                        feedbackBanner = err
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    if isSending {
                                        ProgressView()
                                            .frame(width: 13, height: 13)
                                    } else {
                                        Image(systemName: "mic.fill")
                                            .font(.system(size: 13))
                                    }
                                    Text(isSending ? "Transcribing..." : (pendingQuestions.isEmpty ? "Speak" : "Reply by Voice"))
                                        .font(.system(size: 13, weight: .bold))
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(.cyan)
                            .disabled(isSending)
                        }
                    }
                    .padding(.top, 2)
                    .id("voice-dock")
                }
                .padding(.horizontal, 1)
            }
            .onChange(of: messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("voice-dock", anchor: .bottom)
                }
            }
            .onChange(of: pendingQuestions.count) { oldCount, newCount in
                if newCount > 0 {
                    if oldCount == 0 {
                        WKInterfaceDevice.current().play(.notification)
                    }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("watch-pending-questions", anchor: .top)
                    }
                }
            }
            .onChange(of: isLoadingMessages) { _, loading in
                if !loading && !hasScrolledInitially {
                    hasScrolledInitially = true
                    proxy.scrollTo(pendingQuestions.isEmpty ? "voice-dock" : "watch-pending-questions", anchor: .bottom)
                }
            }
            .onAppear {
                client.currentlyViewedChatId = chat.id
                client.markCompletedAsSeenLocally(chatId: chat.id)
                DispatchQueue.main.async {
                    proxy.scrollTo("voice-dock", anchor: .bottom)
                }
            }
        }
        .navigationTitle(liveChat.projectName)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            if client.currentlyViewedChatId == chat.id {
                client.currentlyViewedChatId = nil
            }
            if recorder.isRecording {
                recorder.cancelRecording()
            }
            if speechSynthesizer.isSpeaking {
                speechSynthesizer.stopSpeaking(at: .immediate)
                isSpeaking = false
            }
        }
        .task {
            await loadMessages()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await loadMessages()
            }
        }
    }

    private var statusColor: Color {
        if liveChat.hasError || effectiveAgentError != nil {
            return .red
        }
        switch liveChat.phase {
        case "waitingForUser": return .orange
        case "running":        return .cyan
        case "backgroundTask": return .purple
        case "completed":      return .green
        default:               return .gray
        }
    }

    private func beginOptimisticThinking() {
        agentError = nil
        awaitingAgentResponseSince = Date()
        awaitingBaselineAssistantId = messages.last(where: { !$0.isUser })?.id
        awaitingObservedRunning = liveChat.isWorking
    }

    private func retryFromWatch() async {
        guard !isRetryingError else { return }
        isRetryingError = true
        feedbackBanner = nil
        let res = await client.retryChat(chatId: liveChat.id, projectId: liveChat.projectId)
        isRetryingError = false
        if res.ok {
            beginOptimisticThinking()
            feedbackIsError = false
            feedbackBanner = "✓ Retrying..."
            try? await Task.sleep(nanoseconds: 400_000_000)
            await loadMessages()
        } else {
            feedbackIsError = true
            feedbackBanner = res.error ?? "Failed to retry"
        }
    }

    private func clearOptimisticThinking() {
        awaitingAgentResponseSince = nil
        awaitingBaselineAssistantId = nil
        awaitingObservedRunning = false
    }

    private func loadMessages() async {
        guard let stream = await client.fetchChatStream(chatId: chat.id, limit: 8) else { return }
        await MainActor.run {
            self.messages = stream.messages
            self.liveThinking = stream.liveThinking ?? ""
            self.liveTools = stream.liveTools ?? []
            self.queuedMessages = stream.queuedMessages ?? []
            let incoming = stream.pendingQuestions ?? []
            if incoming != self.pendingQuestions {
                // Options ticked for the previous question must not carry over to the next one.
                let shownId = self.pendingQuestions.first?.questionId
                let isAnotherQuestion = shownId != nil && incoming.first?.questionId != shownId
                self.pendingQuestions = incoming
                if incoming.isEmpty || isAnotherQuestion {
                    self.selectedOptionsByQ = [:]
                }
            }
            let nextError = self.liveChat.isWorking ? nil : stream.agentError
            if nextError != self.agentError {
                self.agentError = nextError
            }
            if let since = self.awaitingAgentResponseSince {
                let latestAssistantId = stream.messages.last(where: { !$0.isUser })?.id
                let gotNewAssistantReply = (latestAssistantId != nil && latestAssistantId != self.awaitingBaselineAssistantId)
                let isCurrentlyActive = self.liveChat.isWorking || !self.liveThinking.isEmpty || !self.liveTools.isEmpty
                if isCurrentlyActive {
                    self.awaitingObservedRunning = true
                }
                if !incoming.isEmpty
                    || nextError != nil
                    || gotNewAssistantReply
                    || (self.awaitingObservedRunning && !isCurrentlyActive)
                    || Date().timeIntervalSince(since) >= 25 {
                    self.clearOptimisticThinking()
                }
            }
            self.isLoadingMessages = false
        }
    }

    private var isSingleTapMode: Bool {
        pendingQuestions.count == 1 && !(pendingQuestions.first?.isMultiSelect ?? true)
    }

    private func sendQueuedNowFromWatch(_ q: QueuedMessage) async {
        sendingQueuedId = q.id
        feedbackBanner = nil
        let res = await client.sendQueuedMessageNow(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            text: q.text
        )
        sendingQueuedId = nil
        if res.ok {
            queuedMessages.removeAll { $0.id == q.id }
            feedbackIsError = false
            feedbackBanner = "✓ Sent immediately"
            await loadMessages()
        } else {
            feedbackIsError = true
            feedbackBanner = res.error ?? "Failed to force-send"
        }
    }

    private var hasAnyWatchSelection: Bool {
        pendingQuestions.contains { q in !(selectedOptionsByQ[q.index] ?? []).isEmpty }
    }

    @ViewBuilder
    private var watchPendingQuestionsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.orange)
                Text(pendingQuestions.count > 1 ? "Waiting for reply (\(pendingQuestions.count))" : "Waiting for reply")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.orange)
            }

            ForEach(pendingQuestions) { q in
                VStack(alignment: .leading, spacing: 4) {
                    Text(WatchMarkdownView.inlineAttributed(
                        pendingQuestions.count > 1 ? "\(q.index + 1). \(q.question)" : q.question,
                        baseSize: 11,
                        weight: .semibold
                    ))
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(Array(q.options.enumerated()), id: \.offset) { optIdx, optText in
                        let isSelected = (selectedOptionsByQ[q.index] ?? []).contains(optIdx)
                        Button {
                            if isSingleTapMode {
                                selectedOptionsByQ[q.index] = [optIdx]
                                let tapped = pendingQuestions
                                Task { await submitWatchAnswers(for: tapped) }
                            } else {
                                var set = selectedOptionsByQ[q.index] ?? []
                                if q.isMultiSelect {
                                    if set.contains(optIdx) { set.remove(optIdx) } else { set.insert(optIdx) }
                                } else {
                                    set = [optIdx]
                                }
                                selectedOptionsByQ[q.index] = set
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 5) {
                                Image(systemName: q.isMultiSelect
                                    ? (isSelected ? "checkmark.square.fill" : "square")
                                    : (isSelected ? "largecircle.fill.circle" : "circle"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(isSelected ? .orange : .secondary)
                                    .padding(.top, 1)
                                Text(WatchMarkdownView.inlineAttributed(
                                    optText,
                                    baseSize: 10.5,
                                    weight: isSelected ? .semibold : .regular
                                ))
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 2)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected ? Color.orange.opacity(0.24) : Color.gray.opacity(0.22))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .disabled(isSubmittingAnswer)
                    }
                }
            }

            if !isSingleTapMode {
                Button {
                    let shown = pendingQuestions
                    Task { await submitWatchAnswers(for: shown) }
                } label: {
                    HStack(spacing: 4) {
                        if isSubmittingAnswer {
                            ProgressView().frame(width: 11, height: 11)
                        } else {
                            Image(systemName: "paperplane.fill").font(.system(size: 10))
                        }
                        Text(isSubmittingAnswer ? "Sending..." : "Submit")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .tint(.orange)
                .disabled(isSubmittingAnswer || !hasAnyWatchSelection)
            }

            Button {
                Task { await skipWatchQuestion() }
            } label: {
                Text("Skip")
                    .font(.system(size: 10))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(isSubmittingAnswer)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.45), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func submitWatchAnswers(for questions: [PendingQuestion]) async {
        guard !questions.isEmpty else { return }
        isSubmittingAnswer = true
        feedbackBanner = nil

        let payload: [QuestionAnswerPayload] = questions.map { q in
            let indices = Array((selectedOptionsByQ[q.index] ?? []).sorted())
            return QuestionAnswerPayload(optionIndices: indices, writeIn: "", skip: indices.isEmpty)
        }

        let res = await client.answerQuestion(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            answers: payload,
            questionId: questions.first?.questionId
        )
        isSubmittingAnswer = false
        if res.isAccepted {
            feedbackIsError = false
            feedbackBanner = "✓ Answer sent"
            pendingQuestions = []
            selectedOptionsByQ = [:]
            beginOptimisticThinking()
            try? await Task.sleep(nanoseconds: 450_000_000)
            await loadMessages()
            await client.refreshStatus()
        } else {
            feedbackIsError = true
            feedbackBanner = QuestionApproval.message(for: res, action: .answer, onCloud: client.isUsingCloudFallback)
            await loadMessages()
        }
    }

    private func skipWatchQuestion() async {
        isSubmittingAnswer = true
        feedbackBanner = nil
        let res = await client.answerQuestion(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            answers: [],
            action: "skip",
            questionId: pendingQuestions.first?.questionId
        )
        isSubmittingAnswer = false
        if res.isAccepted {
            feedbackIsError = false
            feedbackBanner = "✓ Skipped"
            pendingQuestions = []
            selectedOptionsByQ = [:]
            beginOptimisticThinking()
            try? await Task.sleep(nanoseconds: 450_000_000)
            await loadMessages()
            await client.refreshStatus()
        } else {
            feedbackIsError = true
            feedbackBanner = QuestionApproval.message(for: res, action: .skip, onCloud: client.isUsingCloudFallback)
            await loadMessages()
        }
    }

    private func finishAndSendVoice() async {
        guard let audioData = recorder.stopAndReadData(), !audioData.isEmpty else {
            feedbackIsError = true
            feedbackBanner = "Recording is empty"
            return
        }

        isSending = true
        feedbackBanner = nil
        beginOptimisticThinking()

        let res = await client.sendVoice(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            audioData: audioData
        )

        isSending = false
        if res.ok {
            feedbackIsError = false
            if let text = res.text, !text.isEmpty {
                feedbackBanner = "✓ \"\(text)\""
            } else {
                feedbackBanner = "✓ Sent to chat"
            }
            try? await Task.sleep(nanoseconds: 450_000_000)
            await loadMessages()
            await client.refreshStatus()
        } else {
            clearOptimisticThinking()
            feedbackIsError = true
            feedbackBanner = res.error ?? "Failed to send voice"
        }
    }

    private func stopGeneration() async {
        isStopping = true
        feedbackBanner = nil
        clearOptimisticThinking()
        let res = await client.stopChat(chatId: liveChat.id, projectId: liveChat.projectId)
        isStopping = false
        if res.ok {
            feedbackIsError = false
            feedbackBanner = "✓ Stopped"
            try? await Task.sleep(nanoseconds: 500_000_000)
            await loadMessages()
        } else {
            feedbackIsError = true
            feedbackBanner = res.error ?? "Failed to stop"
        }
    }

    private func handoffFromWatch() async {
        let targetEngine = liveChat.resolvedEngine.opposite
        isHandingOff = true
        feedbackBanner = nil
        let res = await client.handoffChat(
            chatId: liveChat.id,
            projectId: liveChat.projectId,
            targetEngine: targetEngine
        )
        isHandingOff = false
        if res.ok {
            feedbackIsError = false
            feedbackBanner = "✓ Continued in \(targetEngine.shortLabel)"
            if let newCid = res.chatId, !newCid.isEmpty {
                client.routeToChat(chatId: newCid)
            }
        } else {
            feedbackIsError = true
            feedbackBanner = res.error ?? "Handoff failed"
        }
    }

    private func toggleSpeak(_ text: String) {
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
            isSpeaking = false
            return
        }
        let cleaned = WatchMarkdownView.plainTextForSpeech(text)
        guard !cleaned.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: String(cleaned.prefix(800)))
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        isSpeaking = true
        speechSynthesizer.speak(utterance)
    }
}

// MARK: - Compact Markdown Renderer for Apple Watch

private struct WatchMarkdownView: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, number: String, text: String)
        case quote(id: Int, text: String)
        case codeBlock(id: Int, code: String)
        case table(id: Int, rows: [[String]])
        case divider(id: Int)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .quote(let id, _),
                 .codeBlock(let id, _),
                 .table(let id, _),
                 .divider(let id):
                return id
            }
        }
    }

    var body: some View {
        let blocks = parseBlocks(markdown)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    Text(Self.inlineAttributed(text, baseSize: level <= 2 ? 12 : 11.5, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)

                case .paragraph(_, let text):
                    if let tldr = ChatOutcomeFormatter.parseTLDRLine(text) {
                        HStack(alignment: .top, spacing: 5) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.green)
                                .frame(width: 2.5)
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text("TL;DR")
                                    .font(.system(size: 9, weight: .heavy))
                                    .foregroundStyle(.green)
                                Text(Self.inlineAttributed(tldr, baseSize: 11, weight: .medium))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else if let act = ChatOutcomeFormatter.parseActionLine(text) {
                        HStack(alignment: .top, spacing: 5) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.orange)
                                .frame(width: 2.5)
                            Text(Self.inlineAttributed("**Action:** \(act)", baseSize: 10.5))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        Text(Self.inlineAttributed(text, baseSize: 11))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case .bullet(_, let text):
                    if let act = ChatOutcomeFormatter.parseActionLine(text) {
                        HStack(alignment: .top, spacing: 5) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.orange)
                                .frame(width: 2.5)
                            Text(Self.inlineAttributed("**Action:** \(act)", baseSize: 10.5))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        HStack(alignment: .top, spacing: 4) {
                            Text("•")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(Self.inlineAttributed(text, baseSize: 11))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                case .numbered(_, let number, let text):
                    HStack(alignment: .top, spacing: 4) {
                        Text("\(number).")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(Self.inlineAttributed(text, baseSize: 11))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case .quote(_, let text):
                    HStack(alignment: .top, spacing: 5) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.cyan.opacity(0.6))
                            .frame(width: 2)
                        Text(Self.inlineAttributed(text, baseSize: 10.5, defaultColor: .secondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 1)

                case .codeBlock(_, let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Color(red: 0.85, green: 0.90, blue: 0.96))
                            .fixedSize(horizontal: true, vertical: true)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                case .table(_, let rows):
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, cells in
                            let joined = cells.joined(separator: " · ")
                            Text(Self.inlineAttributed(
                                joined,
                                baseSize: 10,
                                weight: rIdx == 0 ? .semibold : .regular,
                                defaultColor: rIdx == 0 ? .primary : .secondary
                            ))
                            .fixedSize(horizontal: false, vertical: true)
                            if rIdx == 0 && rows.count > 1 {
                                Rectangle()
                                    .fill(Color.white.opacity(0.16))
                                    .frame(height: 0.75)
                            }
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.28))
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                case .divider:
                    Rectangle()
                        .fill(Color.white.opacity(0.18))
                        .frame(height: 0.75)
                        .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func parseBlocks(_ raw: String) -> [Block] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [Block] = []
        var nextId = 0
        var i = 0
        var paraLines: [String] = []

        func flushParagraph() {
            let joined = paraLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(id: nextId, text: joined))
                nextId += 1
            }
            paraLines.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block ```...```
            if trimmed.hasPrefix("```") {
                flushParagraph()
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    let cl = lines[i]
                    if cl.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(cl)
                    i += 1
                }
                let code = codeLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
                if !code.isEmpty {
                    blocks.append(.codeBlock(id: nextId, code: code))
                    nextId += 1
                }
                continue
            }

            // Blank line
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // Horizontal rule
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                blocks.append(.divider(id: nextId))
                nextId += 1
                i += 1
                continue
            }

            // Markdown table
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") && trimmed.count >= 3 {
                flushParagraph()
                var rows: [[String]] = []
                while i < lines.count {
                    let tl = lines[i].trimmingCharacters(in: .whitespaces)
                    guard tl.hasPrefix("|") && tl.hasSuffix("|") else { break }
                    let inner = String(tl.dropFirst().dropLast())
                    let cells = inner.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    let isSeparator = cells.allSatisfy { cell in
                        let stripped = cell.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "")
                        return stripped.isEmpty
                    }
                    if !isSeparator && !cells.allSatisfy({ $0.isEmpty }) {
                        rows.append(cells)
                    }
                    i += 1
                }
                if !rows.isEmpty {
                    blocks.append(.table(id: nextId, rows: rows))
                    nextId += 1
                }
                continue
            }

            // Heading (# to ######)
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }
                let after = trimmed.dropFirst(hashes.count)
                if hashes.count <= 6 && after.first == " " {
                    flushParagraph()
                    let text = String(after).trimmingCharacters(in: .whitespaces)
                    blocks.append(.heading(id: nextId, level: hashes.count, text: text))
                    nextId += 1
                    i += 1
                    continue
                }
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                flushParagraph()
                let text = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    blocks.append(.quote(id: nextId, text: text))
                    nextId += 1
                }
                i += 1
                continue
            }

            // Bullet list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                let text = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    blocks.append(.bullet(id: nextId, text: text))
                    nextId += 1
                }
                i += 1
                continue
            }

            // Numbered list (e.g. "1. Item")
            if let dotIdx = trimmed.firstIndex(of: "."), dotIdx != trimmed.startIndex {
                let prefix = trimmed[..<dotIdx]
                let afterDot = trimmed.index(after: dotIdx)
                if prefix.count <= 3 && prefix.allSatisfy(\.isNumber) && afterDot < trimmed.endIndex && trimmed[afterDot] == " " {
                    flushParagraph()
                    let text = String(trimmed[trimmed.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
                    blocks.append(.numbered(id: nextId, number: String(prefix), text: text))
                    nextId += 1
                    i += 1
                    continue
                }
            }

            paraLines.append(line)
            i += 1
        }

        flushParagraph()
        return blocks
    }

    static func inlineAttributed(
        _ raw: String,
        baseSize: CGFloat,
        weight: Font.Weight = .regular,
        defaultColor: Color = .primary
    ) -> AttributedString {
        let cleaned = raw.replacingOccurrences(of: "\\$", with: "$")
        var result = AttributedString()
        let chars = Array(cleaned)
        var i = 0
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            var seg = AttributedString(buffer)
            seg.font = .system(size: baseSize, weight: weight)
            seg.foregroundColor = defaultColor
            result.append(seg)
            buffer = ""
        }

        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && ["$", "+", "_", "*", "[", "]"].contains(chars[i + 1]) {
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            // Inline code: `code`
            if chars[i] == "`" {
                var j = i + 1
                while j < chars.count && chars[j] != "`" { j += 1 }
                if j < chars.count {
                    flushBuffer()
                    let codeText = String(chars[(i + 1)..<j]).replacingOccurrences(of: "\\$", with: "$")
                    var seg = AttributedString(codeText)
                    seg.font = .system(size: max(9.5, baseSize - 0.5), weight: .medium, design: .monospaced)
                    seg.foregroundColor = Color(red: 0.92, green: 0.80, blue: 0.56)
                    result.append(seg)
                    i = j + 1
                    continue
                }
            }

            // Bold: **text** or __text__
            if (chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*") ||
               (chars[i] == "_" && i + 1 < chars.count && chars[i + 1] == "_") {
                let delim = chars[i]
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == delim && chars[j + 1] == delim) { j += 1 }
                if j + 1 < chars.count {
                    flushBuffer()
                    let inner = String(chars[(i + 2)..<j])
                    let nested = inlineAttributed(inner, baseSize: baseSize, weight: .bold, defaultColor: .primary)
                    result.append(nested)
                    i = j + 2
                    continue
                }
            }

            // Strikethrough: ~~text~~
            if chars[i] == "~" && i + 1 < chars.count && chars[i + 1] == "~" {
                var j = i + 2
                while j + 1 < chars.count && !(chars[j] == "~" && chars[j + 1] == "~") { j += 1 }
                if j + 1 < chars.count {
                    flushBuffer()
                    let inner = String(chars[(i + 2)..<j])
                    var seg = AttributedString(inner)
                    seg.font = .system(size: baseSize, weight: weight)
                    seg.foregroundColor = .secondary
                    seg.strikethroughStyle = .single
                    result.append(seg)
                    i = j + 2
                    continue
                }
            }

            // Markdown link: [label](url) -> render clean label only
            if chars[i] == "[" {
                var closeBracket = i + 1
                while closeBracket < chars.count && chars[closeBracket] != "]" { closeBracket += 1 }
                if closeBracket + 1 < chars.count && chars[closeBracket + 1] == "(" {
                    var closeParen = closeBracket + 2
                    while closeParen < chars.count && chars[closeParen] != ")" { closeParen += 1 }
                    if closeParen < chars.count {
                        flushBuffer()
                        let label = String(chars[(i + 1)..<closeBracket])
                        let trimmedLabel = label.trimmingCharacters(in: .whitespaces)
                        if trimmedLabel.hasPrefix("`") && trimmedLabel.hasSuffix("`") && trimmedLabel.count >= 2 {
                            let codeLabel = String(trimmedLabel.dropFirst().dropLast())
                            var seg = AttributedString(codeLabel)
                            seg.font = .system(size: max(9.5, baseSize - 0.5), weight: .medium, design: .monospaced)
                            seg.foregroundColor = .cyan
                            result.append(seg)
                        } else {
                            var seg = AttributedString(label)
                            seg.font = .system(size: baseSize, weight: .medium)
                            seg.foregroundColor = .cyan
                            result.append(seg)
                        }
                        i = closeParen + 1
                        continue
                    }
                }
            }

            // Italic: *text* (single asterisk, not followed by space)
            if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] != " " && chars[i + 1] != "*" {
                var j = i + 1
                while j < chars.count && chars[j] != "*" { j += 1 }
                if j < chars.count && j > i + 1 {
                    flushBuffer()
                    let inner = String(chars[(i + 1)..<j])
                    var seg = AttributedString(inner)
                    seg.font = .system(size: baseSize, weight: weight).italic()
                    seg.foregroundColor = defaultColor
                    result.append(seg)
                    i = j + 1
                    continue
                }
            }

            buffer.append(chars[i])
            i += 1
        }

        flushBuffer()
        return result
    }

    static func plainTextForSpeech(_ raw: String) -> String {
        var text = raw
        // Replace [label](url) with label
        if let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^\)]+\)"#) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
        }
        // Strip markdown syntax tokens
        for token in ["```", "`", "**", "__", "~~", "### ", "## ", "# "] {
            text = text.replacingOccurrences(of: token, with: " ")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
