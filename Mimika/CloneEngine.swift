import AVFoundation
import Foundation

enum CloneEngineError: LocalizedError {
    case empty
    case noSpeech
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .empty: L10n.t("clone.empty")
        case .noSpeech: L10n.t("clone.noSpeech")
        case .failed(let message): message
        }
    }
}

actor CloneEngine {
    static let shared = CloneEngine()

    func referenceClip(from audio: URL) async throws -> URL {
        let asset = AVURLAsset(url: audio)
        let duration = try await asset.load(.duration)
        // Qwen prend au plus 10 secondes de la voix.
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

    func prepare(language: LangCode, note: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        _ = language
        try await QwenVoice.shared.prepare(note: note)
    }

    func audition(_ reference: URL) async -> URL {
        await Self.audibleReference(reference)
    }

    func speak(text: String, reference: URL, language: LangCode, denoise: Bool = true, maxTokens: Int = 240) async throws -> URL {
        _ = language
        let spoken = Self.clean(text)
        guard !spoken.isEmpty else { throw CloneEngineError.empty }
        let source = denoise ? await Self.audibleReference(reference) : reference
        let output = try await QwenVoice.shared.speak(text: spoken, reference: source, maxTokens: maxTokens)
        // Le décalage de hauteur n’est corrigé que s’il est net.
        // Un petit décalage passé dans le vocodeur rendait Pocket métallique.
        if let gap = MediaService.centsOff(output, from: source) {
            print(String(format: "[Mimika] Qwen pitch gap %+.0f cents", gap))
            if abs(gap) >= 100, abs(gap) <= 350 {
                return MediaService.matchPitch(of: output, to: source)
            }
        }
        return output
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
}
