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

    case denied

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
        case .denied:
            "L’accès à la reconnaissance vocale a été refusé. Autorisez-le dans Réglages > Mimika."
        }
    }
}

enum SpeechEngine {
    struct Outcome {
        var text: String
        var note: String
    }

    static func transcribe(audioURL: URL, locale: Locale) async throws -> Outcome {
        try await authorize()
        if #available(iOS 26, *), SpeechTranscriber.isAvailable {
            do {
                let text = try await Transcriber26.transcribe(audioURL: audioURL, locale: locale)
                return Outcome(text: text, note: "Transcription longue, modèle du système sur l’appareil.")
            } catch SpeechEngineError.empty {
                throw SpeechEngineError.empty
            } catch {
                // Le moteur long n’a pas abouti : la dictée par extraits prend le relais.
            }
        }
        return try await FileTranscriber.transcribe(audioURL: audioURL, preferred: locale)
    }

    private static func authorize() async throws {
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        switch status {
        case .authorized:
            return
        case .denied, .restricted:
            throw SpeechEngineError.denied
        case .notDetermined:
            throw SpeechEngineError.unavailable
        @unknown default:
            throw SpeechEngineError.unavailable
        }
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

private enum FileTranscriber {
    static func transcribe(audioURL: URL, preferred: Locale) async throws -> SpeechEngine.Outcome {
        let locales = orderedLocales(preferred)
        var lastError: Error = SpeechEngineError.unavailable
        for locale in locales {
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else { continue }
            do {
                let text = try await chunks(audioURL: audioURL, locale: locale, onDevice: true)
                if !text.isEmpty {
                    return SpeechEngine.Outcome(text: text, note: "Dictée sur l’appareil (\(locale.identifier(.bcp47)), par extraits).")
                }
            } catch {
                lastError = error
            }
        }
        for locale in locales {
            do {
                let text = try await chunks(audioURL: audioURL, locale: locale, onDevice: false)
                if !text.isEmpty {
                    return SpeechEngine.Outcome(
                        text: text,
                        note: "Dictée Apple hors de l’app : le modèle local n’était pas disponible. Ce n’est pas un serveur Mimika."
                    )
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func orderedLocales(_ preferred: Locale) -> [Locale] {
        var seen = Set<String>()
        return ([preferred] + ["fr-FR", "en-US", "de-DE", "es-ES", "it-IT"].map { Locale(identifier: $0) }).filter { locale in
            let key = locale.identifier(.bcp47)
            return seen.insert(key).inserted
        }
    }

    private static func chunks(audioURL: URL, locale: Locale, onDevice: Bool) async throws -> String {
        let file = try AVAudioFile(forReading: audioURL)
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { throw SpeechEngineError.unavailable }
        let chunk = AVAudioFramePosition(sampleRate * 40)
        var position: AVAudioFramePosition = 0
        var parts: [String] = []
        while position < file.length {
            let frames = AVAudioFrameCount(min(chunk, file.length - position))
            let piece = try writeChunk(file: file, start: position, frames: frames)
            let text = try await recognize(url: piece, locale: locale, onDevice: onDevice)
            if !text.isEmpty { parts.append(text) }
            position += AVAudioFramePosition(frames)
        }
        return parts.joined(separator: " ")
    }

    private static func writeChunk(file: AVAudioFile, start: AVAudioFramePosition, frames: AVAudioFrameCount) throws -> URL {
        let source = file.processingFormat
        guard let dest = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: dest) else {
            throw SpeechEngineError.unavailable
        }
        file.framePosition = start
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames) else {
            throw SpeechEngineError.unavailable
        }
        try file.read(into: input, frameCount: frames)
        let ratio = dest.sampleRate / source.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: dest, frameCapacity: max(capacity, 32)) else {
            throw SpeechEngineError.unavailable
        }
        var consumed = false
        var convertError: NSError?
        converter.convert(to: output, error: &convertError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if let convertError { throw convertError }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-chunk-\(UUID().uuidString).caf")
        let writer = try AVAudioFile(forWriting: url, settings: dest.settings)
        try writer.write(from: output)
        return url
    }

    private static func recognize(url: URL, locale: Locale, onDevice: Bool) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SpeechEngineError.unavailable
        }
        if onDevice && !recognizer.supportsOnDeviceRecognition {
            throw SpeechEngineError.assetMissing
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        return try await withCheckedThrowingContinuation { continuation in
            let gate = SpeechGate()
            gate.task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    gate.latest = result.bestTranscription.formattedString
                    if result.isFinal { gate.finish(.success(gate.latest), continuation) }
                    return
                }
                if gate.latest.isEmpty {
                    gate.finish(.failure(error ?? SpeechEngineError.empty), continuation)
                } else {
                    gate.finish(.success(gate.latest), continuation)
                }
            }
        }
    }
}

private final class SpeechGate: @unchecked Sendable {
    var latest = ""
    var task: SFSpeechRecognitionTask?
    private var resumed = false

    func finish(_ result: Result<String, Error>, _ continuation: CheckedContinuation<String, Error>) {
        guard !resumed else { return }
        resumed = true
        task?.cancel()
        continuation.resume(with: result)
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
