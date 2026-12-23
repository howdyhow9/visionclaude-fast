import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs Voice Directory

struct ElevenLabsVoice: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let description: String
    let gender: String

    var icon: String {
        gender == "female" ? "person.crop.circle.fill" : "person.crop.circle"
    }

    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm & warm", gender: "female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep & strong", gender: "male"),
        ElevenLabsVoice(id: "5Q0t7uMcjvnagumLfvZi", name: "Paul", description: "Ground news", gender: "male"),
        ElevenLabsVoice(id: "AZnzlk1XvdvUeBnXmlld", name: "Domi", description: "Assertive", gender: "female"),
        ElevenLabsVoice(id: "CYw3kZ02Hs0563khs1Fj", name: "Dave", description: "British conversational", gender: "male"),
        ElevenLabsVoice(id: "D38z5RcWu1voky8WS1ja", name: "Fin", description: "Irish", gender: "male"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft & young", gender: "female"),
        ElevenLabsVoice(id: "ErXwobaYiN019PkySvjV", name: "Antoni", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young & emotional", gender: "female"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

// MARK: - ElevenLabs REST TTS Client (no package dependency)

class ElevenLabsTTSClient {
    private let apiKey: String
    private let session = URLSession.shared

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Synthesize with optimized latency settings
    func synthesize(text: String, voiceId: String) async throws -> Data {
        // Use streaming endpoint for lower time-to-first-byte
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "text": text,
            // Flash model — ~75% faster than multilingual_v2, still high quality
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "use_speaker_boost": true
            ],
            // Optimize for low latency
            "optimize_streaming_latency": 3
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "ElevenLabs", code: statusCode,
                         userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API error \(statusCode): \(errorBody)"])
        }

        return data
    }
}

// MARK: - Audio Player for MP3 data

class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    func play(data: Data, completion: @escaping () -> Void) {
        self.completion = completion

        do {
            if WakeWord.isEnabled {
                // Keep the mic available so "Hey Jarvis, stop" works while this plays.
                try AudioSessionManager.shared.configureForVoiceChat()
            } else {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try session.setActive(true)
            }

            player = try AVAudioPlayer(data: data)
            player?.delegate = self
            player?.play()
        } catch {
            print("[AudioPlayer] Error: \(error)")
            completion()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        completion?()
        completion = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.completion?()
            self.completion = nil
        }
    }
}

// MARK: - Speech Manager

/// Lets the audio thread feed whichever recognition request is current.
final class RecognitionRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = r; lock.unlock() }
    func append(_ buffer: AVAudioPCMBuffer) { lock.lock(); request?.append(buffer); lock.unlock() }
}

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false

    // STT
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private let requestBox = RecognitionRequestBox()

    // Voice ID: recent mic audio and where the current utterance sits in it
    let voiceBuffer = VoiceAudioBuffer()
    private var utteranceStart = 0
    private var speechSpan: (start: TimeInterval, end: TimeInterval)?
    /// 16 kHz audio of the last utterance handed to `onSpeechPause`, for the voice check.
    private(set) var lastUtterance: [Float] = []
    private var captureStart = 0
    private var engineStartedForCapture = false

    // TTS — ElevenLabs (direct REST, no package)
    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel default

    // Fallback TTS — Apple (if no ElevenLabs key)
    private let appleSynthesizer = AVSpeechSynthesizer()

    // Pause detection
    private var silenceTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?
    /// Recognition stopped on its own without delivering text (error, timeout or empty final result).
    var onListeningEnded: (() -> Void)?
    /// Bumped on every start, so callbacks from an older, cancelled recognition task are ignored.
    private var listenGeneration = 0
    /// Listening during a spoken reply, only to catch "Hey Jarvis, stop".
    private(set) var isBargeInListening = false
    var onStopCommand: (() -> Void)?

    override init() {
        super.init()
        appleSynthesizer.delegate = self
        VoiceID.shared.captureSource = self
    }

    // MARK: - Configuration

    func configureElevenLabs(apiKey: String, voiceId: String? = nil) {
        if !apiKey.isEmpty {
            elevenLabsClient = ElevenLabsTTSClient(apiKey: apiKey)
            if let voiceId { elevenLabsVoiceId = voiceId }
            let voice = ElevenLabsVoice.voice(for: elevenLabsVoiceId)
            print("[Speech] ElevenLabs TTS configured (voice: \(voice.name))")
        } else {
            elevenLabsClient = nil
            print("[Speech] No ElevenLabs key — using Apple TTS fallback")
        }
    }

    func setVoice(_ voiceId: String) {
        elevenLabsVoiceId = voiceId
        let voice = ElevenLabsVoice.voice(for: voiceId)
        print("[Speech] Voice changed to: \(voice.name)")
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    // MARK: - STT (Apple Speech — on-device)

    /// `whileSpeaking`: keep the current reply playing and only listen for "Hey Jarvis, stop".
    func startListening(whileSpeaking: Bool = false) throws {
        // Stop any current speech first, then wait for audio session to settle
        if isSpeaking && !whileSpeaking {
            stopSpeaking()
            // Give audio session time to transition before reconfiguring
            Thread.sleep(forTimeInterval: 0.15)
        }
        endRecognition()

        // In wake-phrase mode the mic engine stays running between turns, so switching between
        // normal listening and "stop" listening never interrupts audio that is playing.
        if !audioEngine.isRunning {
            if !whileSpeaking { try? AudioSessionManager.shared.configureForVoiceChat() }
            try startAudioEngine()
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.contextualStrings = ["Jarvis", "Hey Jarvis", "Grok", "Grok bot", "ask Grok", "ask my bot"]
            + BotRelay.names.flatMap { [$0, "\($0) bot", "ask \($0)"] }
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if speechRecognizer?.supportsOnDeviceRecognition == true {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        requestBox.set(request)
        utteranceStart = voiceBuffer.totalSamples
        speechSpan = nil

        listenGeneration += 1
        let generation = listenGeneration
        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, generation == self.listenGeneration, self.isListening else { return }
                if self.isBargeInListening {
                    // Act on partial results right away; never show or send the text.
                    if let text = result?.bestTranscription.formattedString, WakeWord.isStopCommand(text) {
                        self.stopListening()
                        self.onStopCommand?()
                    } else if error != nil || result?.isFinal == true {
                        self.stopListening()
                    }
                    return
                }
                if let result {
                    self.transcribedText = result.bestTranscription.formattedString
                    let segs = result.bestTranscription.segments
                    if let first = segs.first, let last = segs.last, last.timestamp + last.duration > 0 {
                        self.speechSpan = (first.timestamp, last.timestamp + last.duration)
                    }
                    self.resetSilenceTimer()
                    if result.isFinal {
                        self.handleFinalResult()
                        return
                    }
                }
                if error != nil {
                    self.stopListening()
                    self.onListeningEnded?()
                }
            }
        }

        isListening = true
        isBargeInListening = whileSpeaking
        transcribedText = ""
    }

    private func startAudioEngine() throws {
        // Reset audio engine to pick up current route (iPhone mic vs Bluetooth)
        audioEngine.reset()
        let inputNode = audioEngine.inputNode
        NoiseFilter.apply(to: inputNode)
        // Use the node's ACTUAL output format — this adapts to whatever
        // audio route is active (iPhone mic = 48kHz, Bluetooth HFP = 16kHz)
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        // Guard against zero-channel format (happens during route transitions)
        guard recordingFormat.channelCount > 0, recordingFormat.sampleRate > 0 else {
            throw NSError(domain: "SpeechManager", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "Audio input not ready — try again"])
        }
        let box = requestBox
        let voice = voiceBuffer
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { buffer, _ in
            box.append(buffer) // audio thread: goes to whichever recognition is current, if any
            voice.append(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch where inputNode.isVoiceProcessingEnabled {
            // Some Bluetooth routes refuse voice processing: fall back to the plain mic rather than going deaf.
            print("[Audio] Engine failed with noise filtering on, retrying without: \(error)")
            inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            try? inputNode.setVoiceProcessingEnabled(false)
            let plain = inputNode.outputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: plain) { buffer, _ in box.append(buffer); voice.append(buffer) }
            audioEngine.prepare()
            try audioEngine.start()
        }
    }

    /// Ends the current recognition but leaves the mic engine running.
    private func endRecognition() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        requestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
        isBargeInListening = false
    }

    /// Ends recognition. The mic engine keeps running in wake-phrase mode (unless `releaseMic`),
    /// so the next listen starts without an audio-route hiccup.
    func stopListening(releaseMic: Bool = false) {
        endRecognition()
        if releaseMic || !WakeWord.isEnabled, audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
    }

    /// Words a sentence rarely ends on. If the text so far ends with one ("ask Grok bot",
    /// "what's the", "remind me to"), wait longer before treating the pause as the end.
    private static let unfinishedEndings: Set<String> = [
        "ask", "my", "the", "a", "an", "to", "for", "on", "about", "and", "or", "of", "in", "with",
        "is", "are", "what", "what's", "whats", "who", "who's", "how", "when", "where", "why", "which",
        "can", "could", "would", "will", "please", "tell", "me", "from", "at", "if", "that", "but", "so",
        "then", "question", "jarvis", "hey", "bot", "grok", "grog", "crock", "crockpot", "crock-pot", "pot",
        "um", "uh", "like", "set", "remind", "send", "open", "play", "search", "find", "turn", "check"
    ]

    static func soundsUnfinished(_ text: String) -> Bool {
        let words = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'-"))) }
            .filter { !$0.isEmpty }
        guard let last = words.last else { return false }
        if text.trimmingCharacters(in: .whitespaces).hasSuffix("?") { return false }
        let botWords = Set(BotRelay.names.flatMap { $0.lowercased().split(separator: " ").map(String.init) })
        return unfinishedEndings.contains(last) || botWords.contains(last)
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        let wait = Self.soundsUnfinished(transcribedText) ? max(pauseThreshold, 1.5) + 1.5 : pauseThreshold
        silenceTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleSpeechPause() }
        }
    }

    /// Audio of what was just said: the recognizer's word timings when it has them, else the voiced
    /// part of the last few seconds.
    private func captureUtterance() {
        let rate = VoiceAudioBuffer.sampleRate
        if let span = speechSpan {
            let from = utteranceStart + Int((span.start - 0.15) * rate)
            let to = utteranceStart + Int((span.end + 0.25) * rate)
            lastUtterance = voiceBuffer.samples(from: max(from, utteranceStart), to: to)
        } else {
            let recent = max(utteranceStart, voiceBuffer.totalSamples - Int(10 * rate))
            lastUtterance = VoiceAudioBuffer.voicedOnly(voiceBuffer.samples(from: recent))
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        captureUtterance()
        stopListening()
        onSpeechPause?(text)
    }

    private func handleFinalResult() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        captureUtterance()
        stopListening()
        if text.isEmpty { onListeningEnded?() } else { onSpeechPause?(text) }
    }

    // MARK: - TTS

    func speak(_ text: String, appleOnly: Bool = false) {
        isSpeaking = true

        if !appleOnly, let client = elevenLabsClient {
            speakWithElevenLabs(client, text: text)
        } else {
            speakWithApple(text)
        }
    }

    func stopSpeaking() {
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    /// Play TTS audio from a remote URL (used in channel mode where server generates TTS)
    func playRemoteAudio(url: URL, completion: @escaping () -> Void) {
        isSpeaking = true
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    print("[Speech] Remote audio fetch failed")
                    await MainActor.run { self.isSpeaking = false }
                    completion()
                    return
                }
                print("[Speech] Playing remote audio: \(data.count) bytes from \(url.lastPathComponent)")
                AudioDataPlayer.shared.play(data: data) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        print("[Speech] Remote audio playback finished")
                    }
                    completion()
                }
            } catch {
                print("[Speech] Remote audio error: \(error)")
                await MainActor.run { self.isSpeaking = false }
                completion()
            }
        }
    }

    private func speakWithElevenLabs(_ client: ElevenLabsTTSClient, text: String) {
        Task {
            do {
                let voiceName = ElevenLabsVoice.voice(for: elevenLabsVoiceId).name
                print("[Speech] ElevenLabs: synthesizing (voice: \(voiceName))...")
                let audioData = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                print("[Speech] ElevenLabs: received \(audioData.count) bytes, playing...")

                AudioDataPlayer.shared.play(data: audioData) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        self?.onSpeechFinished?()
                        print("[Speech] ElevenLabs playback finished")
                    }
                }
            } catch {
                print("[Speech] ElevenLabs error: \(error.localizedDescription)")
                print("[Speech] Falling back to Apple TTS...")
                speakWithApple(text)
            }
        }
    }

    private func speakWithApple(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.chosenVoice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.04 // a touch quicker, more casual
        utterance.pitchMultiplier = 1.05

        appleSynthesizer.speak(utterance)
    }

    /// Prefer a young, casual female voice, at the best quality downloaded on the phone
    /// (Settings → Accessibility → Read & Speak → Voices → English). Premium > Enhanced > default.
    /// Looked up once per app launch (listing voices is slow); reopen the app after downloading a voice.
    private static let chosenVoice = bestAppleVoice()

    private static func bestAppleVoice() -> AVSpeechSynthesisVoice? {
        let preferred = ["Zoe", "Ava", "Allison", "Susan", "Samantha"]
        // American first, then British/Australian/Irish. Other accents (e.g. Isha, en-IN) are skipped.
        let accents = ["en-US", "en-GB", "en-AU", "en-IE"]
        let english = AVSpeechSynthesisVoice.speechVoices()
            .filter { accents.contains($0.language) }
            .sorted { accents.firstIndex(of: $0.language)! < accents.firstIndex(of: $1.language)! }
        for quality in [AVSpeechSynthesisVoiceQuality.premium, .enhanced] {
            let good = english.filter { $0.quality == quality }
            // 1) a preferred young female voice, 2) any female voice, 3) any voice — at this quality
            if let voice = preferred.lazy.compactMap({ name in good.first { $0.name.hasPrefix(name) } }).first
                ?? good.first(where: { $0.gender == .female })
                ?? good.first {
                return voice
            }
        }
        return english.first { $0.name.hasPrefix("Samantha") } ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

// MARK: - AVSpeechSynthesizerDelegate (Apple TTS fallback)

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
            self.onSpeechFinished?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}

// MARK: - Wake phrase ("Hey Jarvis")

enum WakeWord {
    static let enabledKey = "wakeWordEnabled"
    /// Seconds after a reply finishes during which a follow-up needs no wake phrase.
    static let followUpWindow: TimeInterval = 10
    /// Seconds to wait for a command after saying only "Hey Jarvis".
    static let commandWindow: TimeInterval = 8

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    // "Jarvis" on its own, or a greeting plus a common mis-hearing of it.
    private static let pattern = try! NSRegularExpression(
        pattern: #"\b(?:(?:hey|hi|ok|okay)[\s,]+(?:jarvis|jarvi|jervis|jarvas|jarvus|javis|travis)|jarvis)\b[\s,.!?:;-]*"#,
        options: [.caseInsensitive])

    /// nil when the wake phrase wasn't said. Otherwise the words spoken after it ("" if none).
    static func command(in text: String) -> String? {
        let ns = text as NSString
        guard let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let rest = ns.substring(from: match.range.location + match.range.length)
        return rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static let stopWords = ["stop", "quiet", "be quiet", "shut up", "cancel", "enough", "that's enough",
                                    "never mind", "nevermind", "pause", "hush", "silence", "okay stop", "ok stop"]

    /// "Hey Jarvis, stop", "Jarvis be quiet", "hey Jarvis, never mind"…
    static func isStopCommand(_ text: String) -> Bool {
        guard let rest = command(in: text)?.lowercased(), !rest.isEmpty else { return false }
        // Only the stop word, optionally with a polite/short tail: "stop", "stop talking", "be quiet please".
        let tails = ["", " please", " now", " it", " talking", " that", " right now"]
        return stopWords.contains { word in tails.contains { rest == word + $0 } }
    }
}

// MARK: - Instant on-phone answers

/// Answers a few very common questions locally, in the Jarvis style, with no network round trip.
/// Matches only short, whole questions so anything more specific still goes to Claude.
enum QuickAnswers {
    static func answer(for text: String, now: Date = Date()) -> String? {
        let q = text.lowercased()
            .replacingOccurrences(of: #"[^a-z' ]"#, with: " ", options: .regularExpression)
            .split(separator: " ").joined(separator: " ")
            .replacingOccurrences(of: #"^(please )|( please)$|( jarvis)$"#, with: "", options: .regularExpression)
        let hour = Calendar.current.component(.hour, from: now)
        let partOfDay = hour < 12 ? "morning" : hour < 17 ? "afternoon" : "evening"

        if q.range(of: #"^(hi|hello|hey|hiya|yo|good (morning|afternoon|evening|day)|morning|evening|afternoon|you there|are you there)$"#,
                   options: .regularExpression) != nil {
            return "Good \(partOfDay), Sir. How can I help?"
        }
        if q.range(of: #"^(what time is it|what's the time|what is the time|time|what time is it now|tell me the time|got the time)$"#,
                   options: .regularExpression) != nil {
            let f = DateFormatter(); f.dateFormat = "h:mm a"
            return "It's \(f.string(from: now)), Sir."
        }
        if q.range(of: #"^(what's the date|what is the date|what's today's date|what is today's date|today's date|what day is it|what day is it today|what's today|what is today|date)$"#,
                   options: .regularExpression) != nil {
            let f = DateFormatter(); f.dateFormat = "EEEE, MMMM d"
            return "It's \(f.string(from: now)), Sir."
        }
        return nil
    }
}

// MARK: - Noise filtering

/// Apple's voice processing on the mic: noise suppression, echo cancelling and automatic gain.
/// It also makes the system "Voice Isolation" mic mode available for this app.
enum NoiseFilter {
    static let enabledKey = "noiseFilter.enabled"
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// Call while the engine is stopped, before reading the input format.
    static func apply(to input: AVAudioInputNode) {
        let want = isEnabled
        if input.isVoiceProcessingEnabled != want {
            do {
                try input.setVoiceProcessingEnabled(want)
            } catch {
                print("[Audio] Voice processing \(want ? "on" : "off") failed: \(error)")
                return
            }
        }
        guard want else { return }
        input.isVoiceProcessingAGCEnabled = true
        input.isVoiceProcessingBypassed = false
        if #available(iOS 17.0, *) {
            // Don't turn music or Jarvis's own voice right down while listening.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
    }

    /// The mic mode the user picked in Control Center (Standard, Voice Isolation, Wide Spectrum).
    static var micModeName: String {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .voiceIsolation: return "Voice Isolation"
        case .wideSpectrum: return "Wide Spectrum"
        default: return "Standard"
        }
    }

    /// Opens the system mic-mode picker so the user can choose Voice Isolation.
    static func showMicModePicker() {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }
}

// MARK: - Voice ID setup recording

extension SpeechManager: VoiceCaptureSource {
    func beginVoiceCapture() throws {
        if !audioEngine.isRunning {
            try AudioSessionManager.shared.configureForVoiceChat()
            try startAudioEngine()
            engineStartedForCapture = true
        }
        captureStart = voiceBuffer.totalSamples
    }

    func endVoiceCapture() -> [Float] {
        let audio = VoiceAudioBuffer.voicedOnly(voiceBuffer.samples(from: captureStart))
        if engineStartedForCapture, !isListening {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        engineStartedForCapture = false
        return audio
    }
}
