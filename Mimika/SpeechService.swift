import AVFoundation
import Foundation
import NaturalLanguage
import Speech

enum SpeechEngineError: LocalizedError {
    case needsOS26
    case unavailable
    case localeUnsupported
    case assetMissing
    case empty

    var errorDescription: String? {
        switch self {
        case .needsOS26:
            "La transcription longue nécessite iOS 26. Vous pouvez encore indiquer les langues à la main."
        case .unavailable:
            "La transcription sur l’appareil n’est pas disponible ici."
        case .localeUnsupported:
            "Cette langue de transcription n’est pas proposée par le système sur cet iPhone."
        case .assetMissing:
            "Le modèle de transcription du système n’est pas installé."
        case .empty:
            "Aucune parole n’a été reconnue."
        }
    }
}

enum SpeechEngine {
    static func transcribe(audioURL: URL, locale: Locale) async throws -> String {
        guard #available(iOS 26, *) else { throw SpeechEngineError.needsOS26 }
        return try await Transcriber26.transcribe(audioURL: audioURL, locale: locale)
    }
}

@available(iOS 26, *)
private enum Transcriber26 {
    static func transcribe(audioURL: URL, locale: Locale) async throws -> String {
        guard SpeechTranscriber.isAvailable else { throw SpeechEngineError.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechEngineError.localeUnsupported
        }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            break
        case .supported:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                throw SpeechEngineError.assetMissing
            }
        case .downloading:
            throw SpeechEngineError.assetMissing
        case .unsupported:
            throw SpeechEngineError.localeUnsupported
        @unknown default:
            throw SpeechEngineError.unavailable
        }

        let audioFile = try AVAudioFile(forReading: audioURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        async let collected = collect(transcriber)
        do {
            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            _ = try? await collected
            throw error
        }
        let text = try await collected
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechEngineError.empty }
        return trimmed
    }

    static func collect(_ transcriber: SpeechTranscriber) async throws -> String {
        var result = AttributedString()
        for try await partial in transcriber.results {
            if partial.isFinal {
                result += partial.text
            }
        }
        return String(result.characters)
    }
}

enum LanguageSplit {
    struct Piece: Equatable {
        var code: LangCode?
        var text: String
        var share: Int
    }

    static func pieces(from transcript: String) -> [Piece] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = transcript
        var raw: [(LangCode?, String)] = []
        tokenizer.enumerateTokens(in: transcript.startIndex..<transcript.endIndex) { range, _ in
            let sentence = String(transcript[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sentence.isEmpty else { return true }
            let recognized = NLLanguageRecognizer.dominantLanguage(for: sentence)
            raw.append((map(recognized), sentence))
            return true
        }
        if raw.isEmpty {
            let recognized = NLLanguageRecognizer.dominantLanguage(for: transcript)
            raw = [(map(recognized), transcript)]
        }
        var merged: [(LangCode?, String)] = []
        for item in raw {
            if let last = merged.last, last.0 == item.0 {
                merged[merged.count - 1].1 += " " + item.1
            } else {
                merged.append(item)
            }
        }
        let weights = merged.map { max(1, $0.1.count) }
        let shares = PlanLogic.rescale(weights)
        return zip(merged, shares).map { item, share in
            Piece(code: item.0, text: item.1, share: share)
        }
    }

    private static func map(_ language: NLLanguage?) -> LangCode? {
        switch language {
        case .french: .fr
        case .english: .en
        case .german: .de
        case .spanish: .es
        case .italian: .it
        default: nil
        }
    }
}
