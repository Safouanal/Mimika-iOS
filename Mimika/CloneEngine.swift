import AVFoundation
import FluidAudio
import Foundation

enum CloneEngineError: LocalizedError {
    case empty
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .empty: L10n.t("clone.empty")
        case .noSpeech: L10n.t("clone.noSpeech")
        }
    }
}

actor CloneEngine {
    static let shared = CloneEngine()

    private var managers: [PocketTtsLanguage: PocketTtsManager] = [:]
    private var voices: [String: PocketTtsVoiceData] = [:]

    static func language(for code: LangCode) -> PocketTtsLanguage {
        switch code {
        case .fr: .french24L
        case .en: .english
        case .de: .german24L
        case .es: .spanish24L
        case .it: .italian24L
        }
    }

    func referenceClip(from audio: URL) async throws -> URL {
        let asset = AVURLAsset(url: audio)
        let duration = try await asset.load(.duration)
        // mimi_encoderv2 accepts exactly 10 seconds. Longer audio is cut.
        let seconds = min(10, max(1, CMTimeGetSeconds(duration)))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-ref-\(UUID().uuidString).m4a")
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw MediaError.exportFailed
        }
        session.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600))
        try await session.export(to: output, as: .m4a)
        return output
    }

    func prepare(language: LangCode) async throws {
        _ = try await manager(for: Self.language(for: language))
    }

    func speak(text: String, reference: URL, language: LangCode) async throws -> URL {
        let spoken = Self.clean(text)
        guard !spoken.isEmpty else { throw CloneEngineError.empty }
        let pack = Self.language(for: language)
        let manager = try await manager(for: pack)
        let source = await Self.audibleReference(reference)
        // The Mimi embedding is not tied to a language. One clone serves every pack.
        let key = source.path
        let voice: PocketTtsVoiceData
        if let cached = voices[key] {
            voice = cached
        } else {
            let cloned = try await manager.cloneVoice(from: source)
            voices[key] = cloned
            voice = cloned
        }
        // Capped so the sampler stays on this voice instead of drifting
        // toward the pack's average speaker. English is already tuned to 0.3.
        let temperature = min(0.4, pack.defaultTemperature)
        var wav = try await manager.synthesize(
            text: spoken,
            voiceData: voice,
            temperature: temperature
        )
        guard !wav.isEmpty else { throw CloneEngineError.empty }
        var output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-clone-\(UUID().uuidString).wav")
        try wav.write(to: output, options: .atomic)
        if let gap = MediaService.centsOff(output, from: source), abs(gap) > 180 {
            print(String(format: "[Mimika] same voice drifted %+.0f cents, speaking it again", gap))
            let retry = try await manager.synthesize(text: spoken, voiceData: voice, temperature: min(0.2, temperature))
            if !retry.isEmpty {
                let other = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-clone-\(UUID().uuidString).wav")
                try retry.write(to: other, options: .atomic)
                let again = abs(MediaService.centsOff(other, from: source) ?? gap)
                if again < abs(gap) {
                    wav = retry
                    output = other
                }
            }
        }
        let pitched = MediaService.matchPitch(of: output, to: source)
        return MediaService.colorVoice(of: pitched, like: source)
    }

    /// Studio dialogue is already clean. Denoising pulls an old voice and a
    /// young one toward each other, so it runs only on a noisy reference,
    /// and only when it does not move the pitch.
    private static func audibleReference(_ reference: URL) async -> URL {
        if MediaService.keepsTimbre(of: reference) { return reference }
        let cleaned = await DeepFilter.shared.cleaned(reference)
        if let raw = MediaService.pitchHz(of: reference),
           let next = MediaService.pitchHz(of: cleaned),
           MediaService.pitchGap(raw, next) > 80 {
            print(String(format: "[Mimika] denoise moved the voice %.0f Hz -> %.0f Hz, keeping the original", raw, next))
            return reference
        }
        return cleaned
    }

    private static func clean(_ text: String) -> String {
        var spoken = text
            .replacingOccurrences(of: ". . .", with: "...")
            .replacingOccurrences(of: " . .", with: "...")
        if let range = spoken.range(of: #"^[\s"“”«»']+"#, options: .regularExpression) {
            spoken.removeSubrange(range)
        }
        spoken = spoken.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        spoken = spoken.replacingOccurrences(
            of: #"([a-zàâäéèêëïîôùûüç])\s+(There|The|I|We|She|He|They|It|And|But|So|Then|Well|This|That)\b"#,
            with: "$1. $2",
            options: .regularExpression
        )
        spoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if spoken.hasSuffix(",") {
            spoken.removeLast()
            spoken += "."
        }
        if let last = spoken.last, !".?!…".contains(last) {
            spoken += "."
        }
        return spoken
    }

    private func manager(for language: PocketTtsLanguage) async throws -> PocketTtsManager {
        if let existing = managers[language] { return existing }
        let attempts: [PocketTtsComputeUnits] = [
            .avoidNeuralEngine
        ]
        var lastError: Error?
        for units in attempts {
            let created = PocketTtsManager(
                language: language,
                precision: .fp16,
                placement: .gpu,
                computeUnits: units
            )
            do {
                try await created.initialize()
                managers[language] = created
                return created
            } catch {
                lastError = error
            }
        }
        throw lastError ?? CloneEngineError.empty
    }
}
