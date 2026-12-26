import AVFoundation
import CosyVoiceTTS
import Foundation

/// Ce que CosyVoice fait, relu par le menu Debug.
enum CosyLog {
    private static let lock = NSLock()
    private static var items: [String] = []

    static func add(_ line: String) {
        let clock = Date.now.formatted(date: .omitted, time: .standard)
        lock.lock()
        items.append("\(clock)  \(line)")
        if items.count > 400 { items.removeFirst(items.count - 400) }
        lock.unlock()
        print("[Mimika] \(line)")
    }

    static func lines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// CosyVoice3 0.5B, 8 bits. La phrase est prédite, puis le vocodeur
/// fabrique tout l’audio. L’empreinte de voix passe par le Neural Engine.
actor CosyVoice {
    static let shared = CosyVoice()

    private static let modelId = "aufklarer/CosyVoice3-0.5B-MLX-8bit"

    private var model: CosyVoiceTTSModel?
    private var encoder: CamPlusPlusSpeaker?
    private var voices: [String: [Float]] = [:]

    func prepare(note: @escaping @Sendable (String) -> Void) async throws {
        if model != nil, encoder != nil { return }
        note("Téléchargement de CosyVoice…")
        CosyLog.add("chargement \(Self.modelId)")
        let loaded = try await CosyVoiceTTSModel.fromPretrained(modelId: Self.modelId) { progress, _ in
            let percent = Int((progress * 100).rounded())
            note("CosyVoice \(percent) %")
        }
        note("Empreinte de voix…")
        let campp = try await CamPlusPlusSpeaker.fromPretrained { progress, _ in
            let percent = Int((progress * 100).rounded())
            note("Empreinte \(percent) %")
        }
        model = loaded
        encoder = campp
        CosyLog.add("CosyVoice prêt, empreinte sur le Neural Engine")
        note("CosyVoice prêt.")
    }

    func speak(text: String, reference: URL, language: LangCode) async throws -> URL {
        guard let model, let encoder else {
            throw CloneEngineError.failed("CosyVoice n’est pas chargé.")
        }
        let embedding: [Float]
        if let cached = voices[reference.path] {
            embedding = cached
            CosyLog.add("voix déjà en mémoire, \(reference.lastPathComponent)")
        } else {
            let samples = try Self.samples(reference)
            guard samples.count > 16_000 else {
                throw CloneEngineError.failed("L’extrait de voix est trop court pour CosyVoice.")
            }
            let made = try encoder.embed(audio: samples, sampleRate: 24_000)
            guard made.count == CamPlusPlusSpeaker.embeddingDim else {
                throw CloneEngineError.failed("L’empreinte de voix est incomplète.")
            }
            voices[reference.path] = made
            embedding = made
            CosyLog.add("voix prise, \(made.count) valeurs, \(reference.lastPathComponent)")
        }
        let started = Date()
        let languageName = Self.languageName(language)
        CosyLog.add("phrase « \(text) » langue \(languageName)")
        let samples = await Task.detached(priority: .userInitiated) {
            model.synthesize(text: text, language: languageName, speakerEmbedding: embedding)
        }.value
        let seconds = Double(samples.count) / 24_000
        let elapsed = Date().timeIntervalSince(started)
        CosyLog.add(String(format: "phrase écrite, %.1f s d’audio en %.1f s", seconds, elapsed))
        guard samples.count > 2_400 else { throw CloneEngineError.empty }
        return try Self.write(samples)
    }

    private static func languageName(_ code: LangCode) -> String {
        switch code {
        case .fr: "french"
        case .en: "english"
        case .de: "german"
        case .es: "spanish"
        case .it: "italian"
        }
    }

    private static func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard file.length > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw CloneEngineError.failed("Lecture de l’extrait impossible.")
        }
        try file.read(into: input)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * 24_000 / format.sampleRate) + 64) else {
            throw CloneEngineError.failed("Conversion de l’extrait impossible.")
        }
        var used = false
        var failed: NSError?
        converter.convert(to: output, error: &failed) { _, status in
            if used {
                status.pointee = .endOfStream
                return nil
            }
            used = true
            status.pointee = .haveData
            return input
        }
        if let failed { throw failed }
        guard let channel = output.floatChannelData?[0] else { throw CloneEngineError.empty }
        let count = min(Int(output.frameLength), 24_000 * 12)
        return Array(UnsafeBufferPointer(start: channel, count: count))
    }

    private static func write(_ samples: [Float]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-cosy-\(UUID().uuidString).caf")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.floatChannelData?[0] else {
            throw CloneEngineError.empty
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for index in samples.indices { destination[index] = samples[index] }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
