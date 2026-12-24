import AVFoundation
import FluidAudio
import Foundation

enum CloneEngineError: LocalizedError {
    case empty
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .empty:
            "Le modèle n’a pas produit d’audio."
        case .noSpeech:
            "Aucun passage traduit à dire avec la voix clonée."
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
        let seconds = min(12, max(1, CMTimeGetSeconds(duration)))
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

    func speak(text: String, reference: URL, language: LangCode) async throws -> URL {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { throw CloneEngineError.empty }
        let pack = Self.language(for: language)
        let manager = try await manager(for: pack)
        let key = "\(pack.rawValue)|\(reference.path)"
        let voice: PocketTtsVoiceData
        if let cached = voices[key] {
            voice = cached
        } else {
            let cloned = try await manager.cloneVoice(from: reference)
            voices[key] = cloned
            voice = cloned
        }
        let wav = try await manager.synthesize(text: String(spoken.prefix(500)), voiceData: voice)
        guard !wav.isEmpty else { throw CloneEngineError.empty }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-clone-\(UUID().uuidString).wav")
        try wav.write(to: output, options: .atomic)
        return output
    }

    private func manager(for language: PocketTtsLanguage) async throws -> PocketTtsManager {
        if let existing = managers[language] { return existing }
        #if targetEnvironment(simulator)
        let created = PocketTtsManager(
            language: language,
            precision: .int8,
            placement: .gpu,
            computeUnits: .avoidNeuralEngine
        )
        #else
        let created = PocketTtsManager(language: language, precision: .int8)
        #endif
        try await created.initialize()
        managers[language] = created
        return created
    }
}
