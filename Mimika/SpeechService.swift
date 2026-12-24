import AVFoundation
import FluidAudio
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
    case detail(String)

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
        case .detail(let text):
            text
        }
    }
}

enum SpeechEngine {
    struct Outcome {
        var text: String
        var note: String
    }

    static func transcribe(audioURL: URL, locale: Locale, progress: @escaping @MainActor (String) -> Void) async throws -> Outcome {
        #if targetEnvironment(simulator)
        await progress("Simulateur : la dictée Apple n’existe pas. Modèle local.")
        let text = try await LocalTranscriber.shared.transcribe(url: audioURL, progress: progress)
        return Outcome(text: text, note: "Dictée locale FluidAudio. Le simulateur n’a pas la dictée Apple.")
        #else
        await progress("Demande d’accès à la dictée…")
        do {
            try await authorize()
            if #available(iOS 26, *), SpeechTranscriber.isAvailable {
                do {
                    await progress("Modèle de dictée longue, sur l’appareil…")
                    let text = try await Transcriber26.transcribe(audioURL: audioURL, locale: locale, progress: progress)
                    return Outcome(text: text, note: "Transcription longue, modèle du système sur l’appareil.")
                } catch SpeechEngineError.empty {
                    await progress("Moteur long : aucune parole.")
                } catch {
                    await progress("Moteur long : \(error.localizedDescription)")
                }
            } else {
                await progress("Moteur long indisponible. Dictée par extraits…")
            }
            return try await FileTranscriber.transcribe(audioURL: audioURL, preferred: locale, progress: progress)
        } catch {
            await progress("Dictée Apple impossible. Modèle local…")
            do {
                let text = try await LocalTranscriber.shared.transcribe(url: audioURL, progress: progress)
                return Outcome(text: text, note: "Dictée locale FluidAudio. Le service Apple n’a pas abouti.")
            } catch let local {
                throw SpeechEngineError.detail("Apple : \(error.localizedDescription)\nLocal : \(local.localizedDescription)")
            }
        }
        #endif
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
    static func transcribe(audioURL: URL, locale: Locale, progress: @escaping @MainActor (String) -> Void) async throws -> String {
        guard SpeechTranscriber.isAvailable else { throw SpeechEngineError.unavailable }
        await progress("Vérification de la langue du modèle…")
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechEngineError.localeUnsupported
        }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            break
        case .supported:
            await progress("Téléchargement du modèle de dictée Apple…")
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
        await progress("Lecture de la piste…")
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
    static func transcribe(audioURL: URL, preferred: Locale, progress: @escaping @MainActor (String) -> Void) async throws -> SpeechEngine.Outcome {
        let locales = orderedLocales(preferred)
        var lastError: Error = SpeechEngineError.unavailable
        var reasons: [String] = []
        for onDevice in [true, false] {
            for locale in locales {
                let name = locale.identifier(.bcp47)
                guard let recognizer = SFSpeechRecognizer(locale: locale) else {
                    let line = "\(name) : pas de moteur."
                    reasons.append(line)
                    await progress(line)
                    continue
                }
                let mode = onDevice ? "sur l’appareil" : "réseau Apple"
                if onDevice && !recognizer.supportsOnDeviceRecognition {
                    let line = "\(name) : pas de dictée sur l’appareil."
                    reasons.append(line)
                    await progress(line)
                    continue
                }
                if !recognizer.isAvailable {
                    let line = "\(name) (\(mode)) : moteur indisponible."
                    reasons.append(line)
                    await progress(line)
                    lastError = SpeechEngineError.detail(line)
                    continue
                }
                await progress("\(name) (\(mode)) : extrait en cours.")
                do {
                    let text = try await chunks(audioURL: audioURL, locale: locale, onDevice: onDevice, progress: progress)
                    if !text.isEmpty {
                        let note = onDevice
                            ? "Dictée sur l’appareil (\(name), par extraits)."
                            : "Dictée Apple hors de l’app : le modèle local n’était pas disponible. Ce n’est pas un serveur Mimika."
                        return SpeechEngine.Outcome(text: text, note: note)
                    }
                    let line = "\(name) (\(mode)) : aucune parole reconnue."
                    reasons.append(line)
                    await progress(line)
                } catch {
                    let line = "\(name) (\(mode)) : \(error.localizedDescription)"
                    reasons.append(line)
                    await progress(line)
                    lastError = error
                }
            }
        }
        if reasons.isEmpty { throw lastError }
        throw SpeechEngineError.detail(reasons.suffix(4).joined(separator: "\n"))
    }

    private static func orderedLocales(_ preferred: Locale) -> [Locale] {
        var seen = Set<String>()
        return ([preferred] + ["fr-FR", "en-US", "de-DE", "es-ES", "it-IT"].map { Locale(identifier: $0) }).filter { locale in
            let key = locale.identifier(.bcp47)
            return seen.insert(key).inserted
        }
    }

    private static func chunks(audioURL: URL, locale: Locale, onDevice: Bool, progress: @escaping @MainActor (String) -> Void) async throws -> String {
        let asset = AVURLAsset(url: audioURL)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard duration.isFinite, duration > 0 else { throw SpeechEngineError.unavailable }
        var start = 0.0
        var index = 1
        let count = max(1, Int(ceil(duration / 40)))
        var parts: [String] = []
        while start < duration - 0.05 {
            await progress("Extrait \(index)/\(count)…")
            let length = min(40, duration - start)
            let piece = try await exportSlice(asset: asset, start: start, seconds: length)
            let text = try await recognize(url: piece, locale: locale, onDevice: onDevice)
            if !text.isEmpty { parts.append(text) }
            start += length
            index += 1
        }
        return parts.joined(separator: " ")
    }

    private static func exportSlice(asset: AVURLAsset, start: Double, seconds: Double) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-chunk-\(UUID().uuidString).m4a")
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw SpeechEngineError.unavailable
        }
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: max(0.2, seconds), preferredTimescale: 600)
        )
        try await session.export(to: url, as: .m4a)
        return url
    }

    private static func recognize(url: URL, locale: Locale, onDevice: Bool) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await recognizeOnce(url: url, locale: locale, onDevice: onDevice)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 45_000_000_000)
                throw SpeechEngineError.detail("Aucune réponse de la dictée après 45 s.")
            }
            let value = try await group.next() ?? ""
            group.cancelAll()
            return value
        }
    }

    private static func recognizeOnce(url: URL, locale: Locale, onDevice: Bool) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SpeechEngineError.unavailable
        }
        if onDevice && !recognizer.supportsOnDeviceRecognition {
            throw SpeechEngineError.assetMissing
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        let gate = SpeechGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.arm(continuation)
                gate.task = recognizer.recognitionTask(with: request) { result, error in
                    if let result {
                        gate.latest = result.bestTranscription.formattedString
                        if result.isFinal { gate.finish(.success(gate.latest)) }
                        return
                    }
                    if gate.latest.isEmpty {
                        gate.finish(.failure(error ?? SpeechEngineError.empty))
                    } else {
                        gate.finish(.success(gate.latest))
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }
}

private final class SpeechGate: @unchecked Sendable {
    var latest = ""
    var task: SFSpeechRecognitionTask?
    private var resumed = false
    private var continuation: CheckedContinuation<String, Error>?

    func arm(_ continuation: CheckedContinuation<String, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<String, Error>) {
        guard !resumed else { return }
        resumed = true
        task?.cancel()
        continuation?.resume(with: result)
        continuation = nil
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }
}

private actor LocalTranscriber {
    static let shared = LocalTranscriber()
    private var manager: AsrManager?

    func transcribe(url: URL, progress: @escaping @MainActor (String) -> Void) async throws -> String {
        await progress("Modèle de dictée local : téléchargement la première fois.")
        let engine = try await ready()
        await progress("Dictée locale en cours.")
        var state = TdtDecoderState.make()
        let result = try await engine.transcribe(url, decoderState: &state)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SpeechEngineError.empty }
        return text
    }

    private func ready() async throws -> AsrManager {
        if let manager { return manager }
        #if targetEnvironment(simulator)
        let models = try await AsrModels.downloadAndLoad(version: .v3, encoderComputeUnits: .cpuAndGPU)
        #else
        let models = try await AsrModels.downloadAndLoad(version: .v3)
        #endif
        let created = AsrManager()
        try await created.loadModels(models)
        manager = created
        return created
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
