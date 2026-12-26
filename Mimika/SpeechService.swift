import AVFoundation
import CoreML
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
        case .needsOS26: L10n.t("speech.os26")
        case .unavailable: L10n.t("speech.unavailable")
        case .localeUnsupported: L10n.t("speech.locale")
        case .assetMissing: L10n.t("speech.asset")
        case .empty: L10n.t("speech.empty")
        case .denied: L10n.t("speech.denied")
        case .detail(let text): text
        }
    }
}

enum SpeechEngine {
    struct TimedPhrase: Sendable {
        var text: String
        var start: Double
        var end: Double
    }

    struct Outcome {
        var text: String
        var note: String
        var phrases: [TimedPhrase] = []
    }

    static func transcribe(audioURL: URL, locale: Locale, progress: @escaping @MainActor (String) -> Void) async throws -> Outcome {
        #if targetEnvironment(simulator)
        await progress(L10n.t("speech.sim"))
        let text = try await LocalTranscriber.shared.transcribe(url: audioURL, progress: progress)
        return Outcome(text: text, note: L10n.t("speech.simNote"))
        #else
        await progress(L10n.t("speech.ask"))
        do {
            try await authorize()
            if #available(iOS 26, *), SpeechTranscriber.isAvailable {
                do {
                    await progress(L10n.t("speech.long"))
                    let spoken = try await Transcriber26.transcribe(audioURL: audioURL, locale: locale, progress: progress)
                    return Outcome(text: spoken.text, note: L10n.t("speech.longNote"), phrases: spoken.phrases)
                } catch SpeechEngineError.empty {
                    await progress(L10n.t("speech.longEmpty"))
                } catch {
                    await progress("Moteur long : \(error.localizedDescription)")
                }
            } else {
                await progress(L10n.t("speech.longDown"))
            }
            return try await FileTranscriber.transcribe(audioURL: audioURL, preferred: locale, progress: progress)
        } catch {
            await progress(L10n.t("speech.appleDown"))
            do {
                let text = try await LocalTranscriber.shared.transcribe(url: audioURL, progress: progress)
                return Outcome(text: text, note: L10n.t("speech.localNote"))
            } catch let local {
                throw SpeechEngineError.detail("Apple : \(error.localizedDescription)\nLocal : \(local.localizedDescription)")
            }
        }
        #endif
    }

    static func warm() async {
        await LocalTranscriber.shared.prepare()
    }

    static func releaseLocal() async {
        await LocalTranscriber.shared.release()
    }

    static func transcribeSlice(audioURL: URL) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await appleSlice(audioURL)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 12_000_000_000)
                throw SpeechEngineError.empty
            }
            do {
                let value = try await group.next() ?? ""
                group.cancelAll()
                return value
            } catch {
                group.cancelAll()
                return ""
            }
        }
    }

    /// Short samples use Apple's on-device speech. The local Parakeet file is
    /// large and, when the download is cut off, retries for minutes.
    private static func appleSlice(_ url: URL) async throws -> String {
        try await authorize()
        for identifier in ["fr-FR", "en-US", "de-DE", "es-ES", "it-IT"] {
            let locale = Locale(identifier: identifier)
            guard let recognizer = SFSpeechRecognizer(locale: locale),
                  recognizer.isAvailable,
                  recognizer.supportsOnDeviceRecognition else { continue }
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            let gate = SpeechGate()
            let text = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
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
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        throw SpeechEngineError.empty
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
    static func transcribe(audioURL: URL, locale: Locale, progress: @escaping @MainActor (String) -> Void) async throws -> (text: String, phrases: [SpeechEngine.TimedPhrase]) {
        guard SpeechTranscriber.isAvailable else { throw SpeechEngineError.unavailable }
        await progress(L10n.t("speech.check"))
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechEngineError.localeUnsupported
        }
        let transcriber = SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            break
        case .supported:
            await progress(L10n.t("speech.download"))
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
        await progress(L10n.t("speech.read"))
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
            _ = await collected
            throw error
        }
        let spoken = await collected
        let trimmed = spoken.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechEngineError.empty }
        return (text: trimmed, phrases: spoken.phrases)
    }

    static func collect(_ transcriber: SpeechTranscriber) async -> (text: String, phrases: [SpeechEngine.TimedPhrase]) {
        var result = AttributedString()
        var phrases: [SpeechEngine.TimedPhrase] = []
        do {
            for try await partial in transcriber.results {
            guard partial.isFinal else { continue }
            result += partial.text
            var timed = 0
            for run in partial.text.runs {
                let piece = String(partial.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty, let range = run.audioTimeRange else { continue }
                let start = range.start.seconds
                let end = range.end.seconds
                guard start.isFinite, end.isFinite, end > start + 0.02 else { continue }
                phrases.append(SpeechEngine.TimedPhrase(text: piece, start: start, end: end))
                timed += 1
            }
            if timed == 0 {
                let piece = String(partial.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let range = partial.range
                let start = range.start.seconds
                let end = range.end.seconds
                if !piece.isEmpty, start.isFinite, end.isFinite, end > start + 0.02 {
                    phrases.append(SpeechEngine.TimedPhrase(text: piece, start: start, end: end))
                }
            }
            }
        } catch {
            return (String(result.characters), phrases)
        }
        return (String(result.characters), phrases)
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
                    let line = L10n.f("speech.noEngine", L10n.language, [name])
                    reasons.append(line)
                    await progress(line)
                    continue
                }
                let mode = onDevice ? L10n.t("speech.device") : L10n.t("speech.network")
                if onDevice && !recognizer.supportsOnDeviceRecognition {
                    let line = L10n.f("speech.noOnDevice", L10n.language, [name])
                    reasons.append(line)
                    await progress(line)
                    continue
                }
                if !recognizer.isAvailable {
                    let line = L10n.f("speech.engineDown", L10n.language, [name, mode])
                    reasons.append(line)
                    await progress(line)
                    lastError = SpeechEngineError.detail(line)
                    continue
                }
                await progress(L10n.f("speech.chunking", L10n.language, [name, mode]))
                do {
                    let text = try await chunks(audioURL: audioURL, locale: locale, onDevice: onDevice, progress: progress)
                    if !text.isEmpty {
                        let note = onDevice
                            ? L10n.f("speech.noteDevice", L10n.language, [name])
                            : L10n.t("speech.noteOff")
                        return SpeechEngine.Outcome(text: text, note: note)
                    }
                    let line = L10n.f("speech.noWords", L10n.language, [name, mode])
                    reasons.append(line)
                    await progress(line)
                } catch {
                    let line = L10n.f("speech.fail", L10n.language, [name, mode, error.localizedDescription])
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
            await progress(L10n.f("speech.extract", L10n.language, [index, count]))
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
                throw SpeechEngineError.detail(L10n.t("speech.timeout"))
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

    func prepare() async {
        _ = try? await ready()
    }

    func release() {
        manager = nil
    }

    func transcribe(url: URL, progress: @escaping @MainActor (String) -> Void) async throws -> String {
        await progress(L10n.t("speech.localFirst"))
        let engine = try await ready()
        await progress(L10n.t("speech.localNow"))
        var state = TdtDecoderState.make()
        let result = try await engine.transcribe(url, decoderState: &state)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SpeechEngineError.empty }
        return text
    }

    private func ready() async throws -> AsrManager {
        if let manager { return manager }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        configuration.allowLowPrecisionAccumulationOnGPU = true
        let models = try await AsrModels.downloadAndLoad(
            configuration: configuration,
            version: .v3,
            encoderComputeUnits: .cpuAndGPU
        )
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

    static func code(of text: String) -> LangCode? {
        map(NLLanguageRecognizer.dominantLanguage(for: text))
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
