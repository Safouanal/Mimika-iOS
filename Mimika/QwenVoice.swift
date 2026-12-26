import AVFoundation
import Foundation
import Qwen3TTS

/// Qwen3-TTS 0.6B, 8 bits, téléchargé une fois dans l’app.
/// Un seul moteur : Pocket n’est plus chargé en même temps.
actor QwenVoice {
    static let shared = QwenVoice()

    private static let repo = "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit"
    /// Poids connus du dépôt. Un fichier déjà complet n’est pas retéléchargé.
    private static let files: [(path: String, bytes: Int)] = [
        ("config.json", 5_522),
        ("generation_config.json", 245),
        ("merges.txt", 1_671_839),
        ("model.safetensors", 1_304_461_214),
        ("model.safetensors.index.json", 77_731),
        ("preprocessor_config.json", 127),
        ("tokenizer_config.json", 7_344),
        ("vocab.json", 2_776_833),
        ("speech_tokenizer/config.json", 2_336),
        ("speech_tokenizer/configuration.json", 76),
        ("speech_tokenizer/model.safetensors", 682_293_092),
        ("speech_tokenizer/preprocessor_config.json", 234)
    ]

    private var pipeline: Qwen3TTSPipeline?
    private var embeddings: [String: [Float]] = [:]

    func prepare(note: @escaping @Sendable (String) -> Void) async throws {
        if pipeline != nil { return }
        let folder = try await download(note: note)
        note("Chargement de Qwen3-TTS…")
        print("[Mimika] voice engine Qwen3-TTS 0.6B, loading")
        let loaded = try await Task.detached(priority: .userInitiated) {
            try Qwen3TTSPipeline(modelPath: folder)
        }.value
        guard loaded.supportsVoiceCloning else {
            throw CloneEngineError.failed("Qwen n’a pas d’encodeur de voix dans ce modèle.")
        }
        pipeline = loaded
        print("[Mimika] voice engine Qwen3-TTS 0.6B ready, cloning \(loaded.supportsVoiceCloning)")
        note("Qwen3-TTS prêt.")
    }

    func speak(text: String, reference: URL) async throws -> URL {
        guard let pipeline else { throw CloneEngineError.failed("Qwen3-TTS n’est pas chargé.") }
        let key = reference.path
        let embedding: [Float]
        if let cached = embeddings[key] {
            embedding = cached
        } else {
            let samples = try Self.samples24k(reference)
            guard samples.count > 24_000 else { throw CloneEngineError.failed("L’extrait de voix est trop court pour Qwen.") }
            guard let made = pipeline.extractSpeakerEmbedding(audioSamples: samples), !made.isEmpty else {
                throw CloneEngineError.failed("Qwen n’a pas pu prendre la voix de l’extrait.")
            }
            embeddings[key] = made
            embedding = made
        }
        // 0.7 laisse de l’intonation. 0.4, utilisé avec Pocket, aplatissait la voix.
        let samples = await Task.detached(priority: .userInitiated) {
            pipeline.generate(text: text, speakerEmbedding: embedding, temperature: Float(0.7))
        }.value
        guard samples.count > 2_400 else { throw CloneEngineError.empty }
        let url = try Self.write(samples)
        print(String(format: "[Mimika] Qwen spoke %.1fs, no spectral paint", Double(samples.count) / 24_000))
        return url
    }

    private func download(note: @escaping @Sendable (String) -> Void) async throws -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mimika/Qwen3-TTS-0.6B-8bit", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("speech_tokenizer"), withIntermediateDirectories: true)
        let total = Self.files.reduce(0) { $0 + $1.bytes }
        var done = 0
        for file in Self.files {
            let destination = root.appendingPathComponent(file.path)
            if Self.complete(destination, bytes: file.bytes) {
                done += file.bytes
                continue
            }
            let remote = "https://huggingface.co/\(Self.repo)/resolve/main/\(file.path)?download=true"
            guard let url = URL(string: remote) else { throw CloneEngineError.failed("Adresse du modèle incorrecte.") }
            let already = done
            note("Téléchargement de Qwen, \(Self.megabytes(already)) / \(Self.megabytes(total)) Mo")
            print("[Mimika] downloading \(file.path)")
            try await Self.fetch(url, to: destination, bytes: file.bytes) { written in
                let soFar = already + min(file.bytes, written)
                note("Téléchargement de Qwen, \(Self.megabytes(soFar)) / \(Self.megabytes(total)) Mo")
            }
            guard Self.complete(destination, bytes: file.bytes) else {
                throw CloneEngineError.failed("Le fichier \(file.path) est incomplet.")
            }
            done += file.bytes
        }
        print(String(format: "[Mimika] Qwen model on disk, %.0f Mo", Double(total) / 1_000_000))
        return root
    }

    private static func complete(_ url: URL, bytes: Int) -> Bool {
        guard let found = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return found == bytes
    }

    private static func megabytes(_ bytes: Int) -> Int {
        Int((Double(bytes) / 1_000_000).rounded())
    }

    private static func fetch(_ url: URL, to destination: URL, bytes expected: Int, progress: @escaping @Sendable (Int) -> Void) async throws {
        try? FileManager.default.removeItem(at: destination)
        let partial = destination.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: partial)
        let box = DownloadBox(partial: partial)
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 3 * 60 * 60
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: box, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        box.onBytes = progress
        let task = session.downloadTask(with: url)
        let status = try await box.run(task)
        guard status == 200 else {
            try? FileManager.default.removeItem(at: partial)
            throw CloneEngineError.failed("Téléchargement refusé (\(status)).")
        }
        let found = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard found == expected else {
            try? FileManager.default.removeItem(at: partial)
            throw CloneEngineError.failed("Téléchargement incomplet.")
        }
        try FileManager.default.moveItem(at: partial, to: destination)
        progress(expected)
    }

    private static func samples24k(_ url: URL) throws -> [Float] {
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-qwen-\(UUID().uuidString).caf")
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

/// Téléchargement avec la taille déjà reçue. URLSession.download ne la donne pas autrement.
private final class DownloadBox: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let partial: URL
    var onBytes: (@Sendable (Int) -> Void)?
    private var continuation: CheckedContinuation<Int, Error>?
    private var status = 0
    private var lastReport = 0

    init(partial: URL) {
        self.partial = partial
    }

    func run(_ task: URLSessionDownloadTask) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.moveItem(at: location, to: partial)
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let written = Int(truncatingIfNeeded: totalBytesWritten)
        guard written - lastReport >= 8_000_000 else { return }
        lastReport = written
        onBytes?(written)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        finish(.success(status))
    }

    private func finish(_ result: Result<Int, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}
