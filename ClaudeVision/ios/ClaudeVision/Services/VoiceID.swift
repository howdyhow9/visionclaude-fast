import Foundation
import AVFoundation
import CoreML
import SwiftUI

// MARK: - Audio capture for voice ID

/// Keeps the last 30 s of mic audio as 16 kHz mono, fed from the speech engine's tap (audio thread).
final class VoiceAudioBuffer: @unchecked Sendable {
    static let sampleRate = 16_000.0
    private let capacity = 16_000 * 30
    private var ring: [Float]
    private var total: Int = 0
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var converterFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    init() { ring = [Float](repeating: 0, count: capacity) }

    var totalSamples: Int { lock.lock(); defer { lock.unlock() }; return total }

    func append(_ buffer: AVAudioPCMBuffer) {
        if converterFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
            converterFormat = buffer.format
        }
        guard let converter, buffer.frameLength > 0 else { return }
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacityFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacityFrames) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        lock.lock()
        for i in 0..<n { ring[(total + i) % capacity] = data[i] }
        total += n
        lock.unlock()
    }

    /// Samples from absolute index `start` up to `end` (default: now), clipped to what's still held.
    func samples(from start: Int, to end: Int? = nil) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let stop = min(end ?? total, total)
        let begin = max(start, total - capacity, 0)
        guard stop > begin else { return [] }
        return (begin..<stop).map { ring[$0 % capacity] }
    }

    /// Keeps only the voiced parts (simple energy detector), so silence and room noise don't dilute the voiceprint.
    static func voicedOnly(_ s: [Float]) -> [Float] {
        let frame = 320 // 20 ms
        guard s.count >= frame * 5 else { return s }
        var energies: [Float] = []
        var i = 0
        while i + frame <= s.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += s[j] * s[j] }
            energies.append((sum / Float(frame)).squareRoot())
            i += frame
        }
        let sorted = energies.sorted()
        let floor = sorted[sorted.count / 10]
        let threshold = max(floor * 2.5, 0.004)
        var out: [Float] = []
        out.reserveCapacity(s.count)
        var hangover = 0
        for (k, e) in energies.enumerated() {
            if e > threshold { hangover = 8 } else if hangover > 0 { hangover -= 1 } else { continue }
            out.append(contentsOf: s[(k * frame)..<((k + 1) * frame)])
        }
        return out
    }
}

/// Lets the setup screen record through the speech engine that already owns the mic.
@MainActor
protocol VoiceCaptureSource: AnyObject {
    func beginVoiceCapture() throws
    func endVoiceCapture() -> [Float]
}

// MARK: - Voice ID

/// On-device speaker check: requests are only acted on if they sound like the enrolled user.
@MainActor
final class VoiceID: ObservableObject {
    static let shared = VoiceID()

    enum Sensitivity: String, CaseIterable, Identifiable {
        case relaxed = "Relaxed", normal = "Normal", strict = "Strict"
        var id: String { rawValue }
        var threshold: Float { self == .relaxed ? 0.35 : self == .strict ? 0.55 : 0.45 }
    }

    enum Decision { case accepted(Float), rejected(Float), skipped }

    static let enabledKey = "voiceID.enabled"
    static let sensitivityKey = "voiceID.sensitivity"

    @Published private(set) var isEnrolled = false
    @Published private(set) var lastScore: Float?
    @Published private(set) var lastAccepted: Bool?
    /// While the setup screen records, spoken input is ignored.
    @Published var isEnrolling = false

    weak var captureSource: VoiceCaptureSource?

    private var enrolled: [[Float]] = []
    private var adapted: [[Float]] = []
    private var model: MLModel?
    private let maxAdapted = 30

    var isEnabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
    var isActive: Bool { isEnabled && isEnrolled }
    var sensitivity: Sensitivity {
        Sensitivity(rawValue: UserDefaults.standard.string(forKey: Self.sensitivityKey) ?? "") ?? .normal
    }

    private init() { load() }

    // MARK: Checking

    func check(_ samples: [Float]) async -> Decision {
        guard isActive else { return .skipped }
        guard samples.count >= 4_000 else { return .rejected(0) } // under 0.25 s: nothing to go on
        guard let emb = await embedding(samples) else { return .skipped } // model trouble: don't lock the user out
        let score = dot(emb, centroid())
        let seconds = Double(samples.count) / VoiceAudioBuffer.sampleRate
        let threshold = sensitivity.threshold - (seconds < 1.5 ? 0.08 : 0)
        let accepted = score >= threshold
        lastScore = score
        lastAccepted = accepted
        // Keep learning from clear, confident matches (different rooms, the glasses' mic, a cold).
        if accepted, seconds >= 1.5, score >= threshold + 0.12 {
            adapted.append(emb)
            if adapted.count > maxAdapted { adapted.removeFirst(adapted.count - maxAdapted) }
            save()
        }
        return accepted ? .accepted(score) : .rejected(score)
    }

    // MARK: Enrolment

    /// Returns nil on success, or a short reason to show the user.
    func enroll(_ recordings: [[Float]]) async -> String? {
        var embs: [[Float]] = []
        for r in recordings {
            guard r.count >= 16_000 else { return "One recording was too short. Read the whole sentence." }
            guard let e = await embedding(r) else { return "Voice ID couldn't run on this phone." }
            embs.append(e)
        }
        var worst: Float = 1
        for i in 0..<embs.count { for j in (i + 1)..<embs.count { worst = min(worst, dot(embs[i], embs[j])) } }
        if worst < 0.4 { return "The recordings didn't sound alike. Try again somewhere quieter." }
        enrolled = embs
        adapted = []
        isEnrolled = true
        lastScore = nil
        lastAccepted = nil
        save()
        return nil
    }

    func forget() {
        enrolled = []
        adapted = []
        isEnrolled = false
        lastScore = nil
        lastAccepted = nil
        try? FileManager.default.removeItem(at: storeURL)
    }

    // MARK: Model

    private func embedding(_ samples: [Float]) async -> [Float]? {
        if model == nil {
            guard let url = Bundle.main.url(forResource: "SpeakerEmbedding", withExtension: "mlmodelc") else { return nil }
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndGPU // the model runs in float32
            model = try? MLModel(contentsOf: url, configuration: config)
        }
        guard let model else { return nil }
        var audio = Array(samples.suffix(16_000 * 20))
        if audio.count < 8_000 { // the model needs 0.5 s: repeat short clips
            let original = audio
            while audio.count < 8_000 { audio += original }
        }
        let input = audio
        return await Task.detached(priority: .userInitiated) { () -> [Float]? in
            guard let array = try? MLMultiArray(shape: [1, NSNumber(value: input.count)], dataType: .float32) else { return nil }
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: input.count)
            input.withUnsafeBufferPointer { ptr.update(from: $0.baseAddress!, count: input.count) }
            guard let features = try? MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: array)]),
                  let out = try? model.prediction(from: features),
                  let emb = out.featureValue(for: "embedding")?.multiArrayValue else { return nil }
            return (0..<emb.count).map { Float(truncating: emb[$0]) }
        }.value
    }

    private func centroid() -> [Float] {
        let all = enrolled + adapted
        guard let first = all.first else { return [] }
        var c = [Float](repeating: 0, count: first.count)
        // Enrolment recordings count double so the voiceprint can't drift too far.
        for (k, e) in all.enumerated() {
            let w: Float = k < enrolled.count ? 2 : 1
            for i in 0..<c.count { c[i] += w * e[i] }
        }
        let norm = c.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? c.map { $0 / norm } : c
    }

    private func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var s: Float = 0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }

    // MARK: Storage (voiceprints stay on this phone, encrypted while it's locked)

    private var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("voiceid.json")
    }

    private struct Store: Codable { var enrolled: [[Float]]; var adapted: [[Float]] }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let s = try? JSONDecoder().decode(Store.self, from: data), !s.enrolled.isEmpty else { return }
        enrolled = s.enrolled
        adapted = s.adapted
        isEnrolled = true
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Store(enrolled: enrolled, adapted: adapted)) else { return }
        try? data.write(to: storeURL, options: [.atomic, .completeFileProtection])
    }
}

// MARK: - Setup screen

struct VoiceIDSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    @State private var recordings: [[Float]] = []
    @State private var isRecording = false
    @State private var message: String?
    @State private var working = false
    @State private var autoStop: Task<Void, Never>?

    private let sentences = [
        "Hey Jarvis, what's on my calendar for tomorrow morning?",
        "Please remind me to call the office when I get back home.",
        "The quick brown fox jumps over the lazy dog near the river.",
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                if step < sentences.count {
                    Text("Sentence \(step + 1) of \(sentences.count)")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("“\(sentences[step])”")
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button(action: toggleRecording) {
                        Label(isRecording ? "Done" : "Record", systemImage: isRecording ? "stop.circle.fill" : "mic.circle.fill")
                            .font(.title3.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(isRecording ? Color.red : Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }
                    .disabled(working)
                    .padding(.horizontal)
                    Text("Wear your glasses if you use them with Jarvis, so it learns your voice through their mic. Read at a normal volume.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                } else {
                    if working {
                        ProgressView("Learning your voice…")
                    } else {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
                        Text("Voice ID is on").font(.title2.weight(.semibold))
                        Text("Jarvis will ignore requests that don't sound like you.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    }
                }
                if let message {
                    Text(message).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center).padding(.horizontal)
                }
            }
            .padding(.vertical, 32)
            .navigationTitle("Set Up Voice ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { finishCapture(); dismiss() }
                }
            }
            .onAppear { VoiceID.shared.isEnrolling = true }
            .onDisappear { finishCapture(); VoiceID.shared.isEnrolling = false }
        }
    }

    private func toggleRecording() {
        message = nil
        if isRecording { stopRecording(); return }
        guard let source = VoiceID.shared.captureSource else {
            message = "The microphone isn't ready. Go back and tap Connect first."
            return
        }
        do {
            try source.beginVoiceCapture()
            isRecording = true
            autoStop = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if isRecording { stopRecording() }
            }
        } catch {
            message = "Couldn't start the microphone: \(error.localizedDescription)"
        }
    }

    private func stopRecording() {
        autoStop?.cancel()
        isRecording = false
        let audio = VoiceID.shared.captureSource?.endVoiceCapture() ?? []
        guard audio.count >= 16_000 else {
            message = "I didn't hear enough. Try that sentence again, a little closer."
            return
        }
        recordings.append(audio)
        step += 1
        if step == sentences.count { learn() }
    }

    private func learn() {
        working = true
        Task { @MainActor in
            let problem = await VoiceID.shared.enroll(recordings)
            working = false
            if let problem {
                message = problem
                recordings = []
                step = 0
            }
        }
    }

    private func finishCapture() {
        autoStop?.cancel()
        if isRecording { _ = VoiceID.shared.captureSource?.endVoiceCapture(); isRecording = false }
    }
}
