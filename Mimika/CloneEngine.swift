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
        let cleanReference = await DeepFilter.shared.cleaned(reference)
        // The Mimi embedding is not tied to a language. One clone serves every pack.
        let key = cleanReference.path
        let voice: PocketTtsVoiceData
        if let cached = voices[key] {
            voice = cached
        } else {
            let cloned = try await manager.cloneVoice(from: cleanReference)
            voices[key] = cloned
            voice = cloned
        }
        let wav = try await manager.synthesize(
            text: spoken,
            voiceData: voice,
            temperature: 0.35
        )
        guard !wav.isEmpty else { throw CloneEngineError.empty }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-clone-\(UUID().uuidString).wav")
        try wav.write(to: output, options: .atomic)
        let pitched = MediaService.matchPitch(of: output, to: cleanReference)
        if let colored = await OpenVoice.shared.color(pitched, like: cleanReference) {
            return colored
        }
        return pitched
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
        let attempts: [(PocketTtsModelPlacement, PocketTtsComputeUnits)] = [
            (.gpu, .default)
        ]
        var lastError: Error?
        for (placement, units) in attempts {
            let created = PocketTtsManager(
                language: language,
                precision: .fp16,
                placement: placement,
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
