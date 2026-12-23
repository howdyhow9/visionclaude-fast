import Foundation
import Combine
import UIKit
import AudioToolbox

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published private(set) var provider = AssistantProvider(rawValue: UserDefaults.standard.string(forKey: "assistantProvider") ?? "") ?? .claude
    @Published private(set) var shareFrame = UserDefaults.standard.bool(forKey: "grokShareFrame")
    private var grokHistory: [GrokAPI.Turn] = []
    private var grokRequest: Task<String, Error>?
    private var botRequest: Task<Void, Never>?
    /// After a bare "ask Grok bot", the next thing said goes to the bot.
    private var botFollowUpUntil: Date?
    private var botFollowUpName: String?
    private var generation = UUID()

    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel
    /// Speech is sent without the wake phrase until this time (after "Hey Jarvis" or a reply).
    @Published private(set) var awakeUntil: Date?
    private var stoppedByUser = false
    /// The Mac (Claude Code session) is connected. The phone can still answer when it isn't.
    @Published private(set) var macConnected = false
    private var directHistory: [ClaudeDirect.Turn] = []
    private var lastMacProbe = Date.distantPast
    private var dropNextReply = false

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet {
            if provider == .grok { UserDefaults.standard.set(activeFrameSource.rawValue, forKey: "grokCamera") }
            switchFrameSource()
        }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        if provider == .grok {
            activeFrameSource = FrameSourceType(rawValue: UserDefaults.standard.string(forKey: "grokCamera") ?? "") ?? .iPhone
        }
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        rayBanManager.startMonitoringRegistration()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .sink { [weak self] connected in
                guard let self, self.provider == .claude else { return }
                self.macConnected = connected
                // With an Anthropic key on the phone, the session stays usable without the Mac.
                let usable = connected || ClaudeKey.exists
                if usable != self.isConnected { self.isConnected = usable }
                if usable && self.state == .disconnected { self.state = .idle }
            }
            .store(in: &cancellables)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self, self.provider == .claude else { return }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false
                if self.dropNextReply {
                    // The user said "stop" before this answer arrived: show it, don't speak it.
                    self.dropNextReply = false
                    self.resumeWakeListening(after: 0.1)
                    return
                }

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.isConnected, self.state == .speaking else { return }
                            self.startListening()
                        }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.provider == .claude && status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    try? AudioSessionManager.shared.configureForVoiceChat()
                    self.startActiveFrameSource()
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                // Without the Mac the phone can still answer if it has its own key.
                if self?.provider == .claude && !ClaudeKey.exists { self?.state = .disconnected }
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if provider == .claude && modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func select(_ next: AssistantProvider, frames: Bool) async {
        if provider != next {
            // Switching AI providers need not interrupt an active glasses stream.
            let keepGlasses = activeFrameSource == .rayBan && (next != .grok || frames)
            disconnect(keepGlasses: keepGlasses)
            transcript.removeAll()
            grokHistory.removeAll()
            provider = next
            UserDefaults.standard.set(next.rawValue, forKey: "assistantProvider")
        }
        if next == .grok {
            UserDefaults.standard.set(activeFrameSource.rawValue, forKey: "grokCamera")
            shareFrame = frames
            UserDefaults.standard.set(frames, forKey: "grokShareFrame")
        }
        await connect()
    }

    func connect() async {
        errorMessage = nil

        if provider == .grok {
            isConnected = GrokKey.read() != nil
            guard isConnected else {
                state = .disconnected
                errorMessage = "Open Settings and add your xAI API key."
                return
            }
            if !isProcessing && !speechManager.isListening && !speechManager.isSpeaking { state = .idle }
            try? AudioSessionManager.shared.configureForVoiceChat()
            if activeFrameSource == .rayBan { AudioSessionManager.shared.routeToBluetoothMicIfAvailable() }
            startActiveFrameSource()
            return
        }

        // Phone-direct Claude needs no Mac: become ready right away, then look for the Mac too.
        if ClaudeKey.exists {
            isConnected = true
            if !isProcessing && !speechManager.isListening && !speechManager.isSpeaking { state = .idle }
            try? AudioSessionManager.shared.configureForVoiceChat()
            if activeFrameSource == .rayBan { AudioSessionManager.shared.routeToBluetoothMicIfAvailable() }
            startActiveFrameSource()
        }

        // Try channel mode first (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect(keepGlasses: Bool = false) {
        generation = UUID()
        grokRequest?.cancel()
        grokRequest = nil
        isProcessing = false
        isConnected = false
        speechManager.stopListening(releaseMic: true)
        speechManager.stopSpeaking()
        cameraManager.stop()
        if !keepGlasses {
            rayBanManager.stop()
            frameSourceStatus = .disconnected
        }
        bridge.disconnect()
        state = .disconnected
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()

        if activeFrameSource == .rayBan {
            // Reconfigure audio session for Bluetooth, then route mic
            try? AudioSessionManager.shared.configureForVoiceChat()
            // Retry mic routing after DAT SDK has had time to set up streaming
            // The SDK may reset the audio route when it starts
            for delay in [0.5, 1.5, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AudioSessionManager.shared.routeToBluetoothMicIfAvailable()
                }
            }
            if provider == .claude && isConnected && !speechManager.isListening {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    if self?.provider == .claude { self?.startListening() }
                }
            }
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        if provider == .grok && !shareFrame {
            cameraManager.stop()
            rayBanManager.stop()
            frameSourceStatus = .disconnected
            return
        }
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice

    func toggleListening() {
        if speechManager.isListening {
            speechManager.stopListening(releaseMic: true)
            state = .idle
        } else {
            startListening()
        }
    }

    func startListening() {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        do {
            try speechManager.startListening()
            state = .listening
            errorMessage = nil
        } catch {
            errorMessage = "Mic: \(error.localizedDescription)"
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                await self?.handleHeard(text)
            }
        }

        // Recognition can stop by itself (timeouts, route changes). In wake mode keep listening.
        speechManager.onListeningEnded = { [weak self] in
            Task { @MainActor in self?.resumeWakeListening(after: 0.5) }
        }

        // While a reply plays, listen only for "Hey Jarvis, stop".
        // After it ends, allow a follow-up without the wake phrase (unless the user stopped it).
        speechManager.$isSpeaking
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] speaking in
                guard let self, WakeWord.isEnabled, self.isConnected else { return }
                if speaking {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        guard let self, self.speechManager.isSpeaking, !self.speechManager.isListening else { return }
                        try? self.speechManager.startListening(whileSpeaking: true)
                    }
                } else if self.stoppedByUser {
                    self.stoppedByUser = false
                    self.awakeUntil = nil
                } else {
                    self.awakeUntil = Date().addingTimeInterval(WakeWord.followUpWindow)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .jarvisSay)
            .compactMap { $0.object as? String }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in self?.speakInstant(user: "", answer: text) }
            .store(in: &cancellables)

        speechManager.onStopCommand = { [weak self] in
            Task { @MainActor in self?.stopReply() }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.speechManager.stopListening(releaseMic: true)
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await answerOrSend(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Wake phrase

    /// Spoken input only goes to the assistant after "Hey Jarvis", or as a follow-up
    /// shortly after the wake phrase or a reply. Everything else is dropped on the phone.
    private func handleHeard(_ text: String) async {
        if VoiceID.shared.isEnrolling { // the setup screen is recording
            currentTranscription = ""
            return
        }
        guard WakeWord.isEnabled else {
            if await soundsLikeOwner(text) { await answerOrSend(text) } else { startListening() }
            return
        }
        let awake = awakeUntil.map { Date() < $0 } ?? false
        let command = WakeWord.command(in: text)

        if WakeWord.isStopCommand(text) {
            // "Hey Jarvis, stop" is handled on the phone and never sent.
            currentTranscription = ""
            stopReply()
            resumeWakeListening(after: 0.3)
        } else if (command != nil || awake), !(await soundsLikeOwner(text)) {
            // Someone else said it: ignore quietly and keep listening.
            resumeWakeListening(after: 0.2)
        } else if let command, command.isEmpty {
            // Only "Hey Jarvis": acknowledge and wait for the request.
            wakeAcknowledged()
            awakeUntil = Date().addingTimeInterval(WakeWord.commandWindow)
            currentTranscription = ""
            resumeWakeListening(after: 0.2)
        } else if let command {
            wakeAcknowledged()
            awakeUntil = nil
            await answerOrSend(command)
        } else if awake {
            awakeUntil = nil
            await answerOrSend(text)
        } else {
            // Not addressed to Jarvis: ignore it and keep listening.
            awakeUntil = nil
            currentTranscription = ""
            resumeWakeListening(after: 0.2)
        }
    }

    /// Easy questions (greetings, time, date) are answered on the phone instantly; the rest go to Claude.
    /// "Ask my bot …" is routed to the Existing Grok Bot webhook before Claude or Grok API.
    private func answerOrSend(_ text: String) async {
        if let until = botFollowUpUntil, Date() < until, !text.isEmpty, !WakeWord.isStopCommand(text) {
            botFollowUpUntil = nil
            await askExistingBot(text, displayed: text, botName: botFollowUpName)
            return
        }
        botFollowUpUntil = nil
        // A bot by name: "ask Research bot …", "Coach bot, …". Grok phrasings are handled below.
        let otherBots = BotRelay.names.filter { $0.caseInsensitiveCompare("Grok") != .orderedSame }
        if !isProcessing, let hit = BotVoice.namedRequest(text, names: otherBots) {
            if hit.question.isEmpty {
                botFollowUpName = hit.name
                botFollowUpUntil = Date().addingTimeInterval(25)
                speakInstant(user: text, answer: "What shall I ask \(Self.spoken(hit.name)), Sir?")
            } else {
                await askExistingBot(hit.question, displayed: text, botName: hit.name)
            }
            return
        }
        if !isProcessing, BotVoice.isBareInvocation(text) {
            botFollowUpName = nil
            botFollowUpUntil = Date().addingTimeInterval(25)
            speakInstant(user: text, answer: "What shall I ask Grok, Sir?")
            return
        }
        let corrected = BotVoice.correctInvocation(text)
        if let question = BotVoice.request(
            corrected,
            enabled: UserDefaults.standard.bool(forKey: "existingBot.enabled")
        ) {
            await askExistingBot(question, displayed: corrected)
            return
        }
        // Device commands (battery, flashlight, volume, timers, "lock my Mac" …) skip Claude entirely.
        let instant = isProcessing ? nil : InstantCommands.match(text)
        // Grok Bot chip selected: everything else goes straight to the bot.
        if instant == nil, !text.isEmpty, modeManager.activeMode.id == VisionMode.grokBot.id {
            await askExistingBot(text, displayed: text)
            return
        }
        if instant == nil, !text.isEmpty, let name = VisionMode.botName(modeManager.activeMode) {
            await askExistingBot(text, displayed: text, botName: name)
            return
        }
        if let command = instant {
            currentTranscription = ""
            let answer = await InstantCommands.run(command)
            speakInstant(user: text, answer: answer)
            return
        }
        guard !isProcessing, let answer = QuickAnswers.answer(for: text) else {
            await handleUserSpeech(text)
            return
        }
        speakInstant(user: text, answer: answer)
    }

    /// Show and speak an answer produced on the phone (no Claude call).
    private func speakInstant(user text: String, answer: String) {
        if !text.isEmpty { transcript.append(TranscriptMessage(role: .user, text: text)) }
        transcript.append(TranscriptMessage(role: .assistant, text: answer))
        currentTranscription = ""
        state = .speaking
        speechManager.speak(answer, appleOnly: true)
        observeSpeechCompletion()
    }

    /// Webhook → Grok Bot routine → Mac tunnel reply → Apple TTS (text only, no camera).
    private static func spoken(_ name: String) -> String {
        name.lowercased().hasSuffix("bot") ? name : name + " bot"
    }

    /// No name: the bot called Grok, else the first one saved.
    private func askExistingBot(_ question: String, displayed: String, botName: String? = nil) async {
        guard !isProcessing else { return }
        isProcessing = true
        botRequest?.cancel()
        transcript.append(TranscriptMessage(role: .user, text: displayed))
        currentTranscription = ""
        errorMessage = nil
        dropNextReply = false
        if speechManager.isListening { speechManager.stopListening() }
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        state = .thinking
        let current = generation
        let name = botName ?? (BotRelay.names.first { $0.caseInsensitiveCompare("Grok") == .orderedSame } ?? BotRelay.names.first ?? "Grok")
        // Say something right away: the bot's routine can take a while to start.
        speechManager.speak("Asking \(Self.spoken(name)), Sir.", appleOnly: true)
        let style = "For your own spoken answer, be warm, concise and lightly witty. Address me as Sir. Preserve any quoted text and verbatim email exactly."
        let task = Task { @MainActor in
            let answer: String
            do {
                guard let relay = BotRelay.named(name) ?? BotRelay.load() else {
                    throw BotRelay.Problem("Unlock the phone and set up your bots in Settings, under Grok Bots.")
                }
                answer = try await relay.ask(question + "\n" + style) { status in
                    guard current == self.generation else { return }
                    self.errorMessage = status
                }
            } catch {
                answer = error.localizedDescription
            }
            guard current == self.generation else { return }
            if Task.isCancelled {
                self.errorMessage = nil
                self.isProcessing = false
                self.state = self.isConnected ? .listening : .idle
                self.resumeWakeListening(after: 0.1)
                return
            }
            self.errorMessage = nil
            self.isProcessing = false
            self.transcript.append(TranscriptMessage(role: .assistant, text: answer))
            if self.dropNextReply {
                self.dropNextReply = false
                self.state = .listening
                self.resumeWakeListening(after: 0.1)
                return
            }
            if self.speechManager.isSpeaking { self.speechManager.stopSpeaking() }
            if self.speechManager.isListening { self.speechManager.stopListening() }
            self.state = .speaking
            self.speechManager.speak(answer, appleOnly: true)
            self.observeSpeechCompletion()
        }
        botRequest = task
        await task.value
        if current == generation { botRequest = nil }
    }

    /// Stop talking now. If Claude is still working on an answer, don't speak it when it arrives.
    func stopReply() {
        awakeUntil = nil
        InstantCommands.stopMac()
        botRequest?.cancel()
        botRequest = nil
        if isProcessing && !speechManager.isSpeaking {
            dropNextReply = true
            isProcessing = false
        }
        if speechManager.isSpeaking {
            stoppedByUser = true
            speechManager.stopSpeaking() // the normal end-of-speech path resumes listening
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Voice ID: true if the last utterance sounds like the enrolled user (or voice ID is off).
    private func soundsLikeOwner(_ text: String) async -> Bool {
        switch await VoiceID.shared.check(speechManager.lastUtterance) {
        case .accepted, .skipped:
            return true
        case .rejected(let score):
            currentTranscription = ""
            transcript.append(TranscriptMessage(role: .assistant,
                text: "Ignored “\(text)”: it didn't sound like you (match \(Int(score * 100))%)."))
            return false
        }
    }

    private func wakeAcknowledged() {
        AudioServicesPlaySystemSound(1113) // short "begin" tone
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func resumeWakeListening(after delay: TimeInterval) {
        guard WakeWord.isEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isConnected, !self.isProcessing,
                  !self.speechManager.isListening, !self.speechManager.isSpeaking,
                  self.state == .listening else { return } // .idle means the user turned the mic off
            self.startListening()
        }
    }

    private func handleUserSpeech(_ text: String) async {
        guard !isProcessing else { return }
        isProcessing = true

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        let stateBeforeSend = state
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraManager.consumeFrame()
            source = "iphone"
        case .rayBan:
            image = rayBanManager.consumeFrame()
            source = "rayban"
        }

        if provider == .grok {
            let resumeMic = stateBeforeSend == .listening
            if speechManager.isListening { speechManager.stopListening() }
            if speechManager.isSpeaking { speechManager.stopSpeaking() }
            if shareFrame && (image == nil || (activeFrameSource == .rayBan && !rayBanManager.isRunning)) {
                errorMessage = "No camera frame yet. Wait for preview or switch off sharing."
                state = .idle
                isProcessing = false
                return
            }
            let sentImage = shareFrame ? image : nil
            let history = grokHistory
            let current = generation
            let task = Task {
                try await GrokAPI.ask(question: text, mode: modeContext, image: sentImage, history: history)
            }
            grokRequest = task
            do {
                let answer = try await task.value
                guard current == generation else { return }
                grokHistory = Array((history + [.init(question: text, answer: answer)]).suffix(4))
                transcript.append(TranscriptMessage(role: .assistant, text: answer))
                state = .speaking
                speechManager.speak(answer, appleOnly: true)
                observeSpeechCompletion(resumeMic: resumeMic)
            } catch {
                guard current == generation else { return }
                errorMessage = error.localizedDescription
                state = .idle
            }
            grokRequest = nil
            isProcessing = false
            return
        }

        if useDirect(for: text) {
            await askDirect(text, mode: modeContext, image: image)
            return
        }

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    private func observeSpeechCompletion(resumeMic: Bool = true) {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isConnected, self.state == .speaking else { return }
                if resumeMic { self.startListening() } else { self.state = .idle }
            }
            .store(in: &cancellables)
    }

    // MARK: - Phone-direct Claude

    private func useDirect(for text: String) -> Bool {
        guard ClaudeKey.exists else { return false }
        if !bridge.isConnected {
            // Look for the Mac again (at most every 30 s), so it's used once it's back.
            if Date().timeIntervalSince(lastMacProbe) > 30 {
                lastMacProbe = Date()
                bridge.connectWebSocket()
            }
            return true
        }
        return DirectRouting.current == .phoneFirst && !DirectRouting.needsMac(text)
    }

    private func askDirect(_ text: String, mode: String, image: Data?) async {
        if speechManager.isListening { speechManager.stopListening() }
        let history = directHistory
        let current = generation
        do {
            let answer = try await ClaudeDirect.ask(question: text, mode: mode, image: image, history: history)
            guard current == generation else { return }
            isProcessing = false
            directHistory = Array((history + [.init(question: text, answer: answer)]).suffix(4))
            transcript.append(TranscriptMessage(role: .assistant, text: answer))
            if dropNextReply {
                dropNextReply = false
                state = .listening
                resumeWakeListening(after: 0.1)
                return
            }
            state = .speaking
            speechManager.speak(answer, appleOnly: true)
            observeSpeechCompletion()
        } catch {
            guard current == generation else { return }
            isProcessing = false
            errorMessage = error.localizedDescription
            state = .speaking
            speechManager.speak("Sorry, Sir. \(error.localizedDescription)", appleOnly: true)
            observeSpeechCompletion()
        }
    }

    func resetConversation() async {
        generation = UUID()
        directHistory.removeAll()
        grokRequest?.cancel()
        grokRequest = nil
        grokHistory.removeAll()
        botRequest?.cancel()
        botRequest = nil
        if provider == .grok {
            isProcessing = false
            speechManager.stopListening(releaseMic: true)
            speechManager.stopSpeaking()
            state = isConnected ? .idle : .disconnected
        }
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }
}
