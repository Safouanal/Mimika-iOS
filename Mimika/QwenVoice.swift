import AVFoundation
import Darwin
import Foundation
import MLX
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
        Self.tightenMemory()
        let folder = try await download(note: note)
        note("Préparation de l’encodeur de voix…")
        try await Task.detached(priority: .userInitiated) {
            try Self.alignSpeakerWeights(in: folder)
        }.value
        note("Chargement de Qwen3-TTS…")
        print("[Mimika] voice engine Qwen3-TTS 0.6B, loading")
        let loaded = try await Task.detached(priority: .userInitiated) {
            try Qwen3TTSPipeline(modelPath: folder)
        }.value
        guard loaded.supportsVoiceCloning else {
            throw CloneEngineError.failed("Qwen n’a pas d’encodeur de voix dans ce modèle.")
        }
        pipeline = loaded
        QwenRunLog.add("modèle chargé, clonage \(loaded.supportsVoiceCloning)")
        note("Qwen3-TTS prêt.")
    }

    func speak(text: String, reference: URL) async throws -> URL {
        guard let pipeline else { throw CloneEngineError.failed("Qwen3-TTS n’est pas chargé.") }
        let key = reference.path
        let embedding: [Float]
        if let cached = embeddings[key] {
            embedding = cached
            QwenRunLog.add("voix déjà en mémoire, \(cached.count) valeurs, \(reference.lastPathComponent)")
        } else {
            let samples = try Self.samples24k(reference)
            QwenRunLog.add("lecture de l’extrait \(reference.lastPathComponent), \(samples.count) échantillons")
            guard samples.count > 24_000 else { throw CloneEngineError.failed("L’extrait de voix est trop court pour Qwen.") }
            guard let made = pipeline.extractSpeakerEmbedding(audioSamples: samples), !made.isEmpty else {
                QwenRunLog.add("échec de la prise de voix")
                throw CloneEngineError.failed("Qwen n’a pas pu prendre la voix de l’extrait.")
            }
            embeddings[key] = made
            embedding = made
            QwenRunLog.add("voix prise, \(made.count) valeurs")
        }
        // 0.7 laisse de l’intonation. 0.4, utilisé avec Pocket, aplatissait la voix.
        let started = Date()
        let samples = await Task.detached(priority: .userInitiated) {
            pipeline.generate(text: text, speakerEmbedding: embedding, temperature: Float(0.7))
        }.value
        let seconds = Double(samples.count) / 24_000
        QwenRunLog.add(String(format: "phrase écrite, %.1f s d’audio en %.0f s", seconds, Date().timeIntervalSince(started)))
        guard samples.count > 2_400 else {
            QwenRunLog.add("audio trop court, \(samples.count) échantillons")
            throw CloneEngineError.empty
        }
        return try Self.write(samples)
    }

    /// Le cache à 48 Mo forçait MLX à réallouer à chaque pas : une phrase de
    /// 15 s prenait plus d’une minute. 512 Mo tiennent dans la marge libre
    /// (la dernière mesure était à 1,5 Go). On ne vide plus entre les phrases.
    private static var didCapMemory = false

    private static func tightenMemory() {
        Memory.cacheLimit = 1024 * 1024 * 1024
        guard !didCapMemory else { return }
        let available = Int(os_proc_available_memory())
        let margin = 1_200_000_000
        let cap = max(3_200_000_000, available - margin)
        Memory.memoryLimit = cap
        didCapMemory = true
        print(String(format: "[Mimika] Qwen memory cap %.0f Mo, cache 1024 Mo, %.0f Mo still free", Double(cap) / 1_000_000, Double(available) / 1_000_000))
        QwenRunLog.add(String(format: "mémoire plafonnée à %.0f Mo, cache 1024 Mo, %.0f Mo libres", Double(cap) / 1_000_000, Double(available) / 1_000_000))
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

    /// Les poids MLX sont déjà (sortie, noyau, entrée). Le paquet les tourne
    /// encore une fois et le premier conv plante. On les remet dans l’autre sens,
    /// une seule fois, sans retélécharger. L’original n’est remplacé qu’à la fin.
    private static func alignSpeakerWeights(in folder: URL) throws {
        let model = folder.appendingPathComponent("model.safetensors")
        let marker = folder.appendingPathComponent("speaker-encoder-ready")
        if FileManager.default.fileExists(atPath: marker.path) { return }

        let plan = try speakerPlan(model)
        guard !plan.turns.isEmpty else {
            try Data("ready\n".utf8).write(to: marker)
            return
        }
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values.volumeAvailableCapacityForImportantUsage, free < plan.fileSize + 200_000_000 {
            throw CloneEngineError.failed("Pas assez de place pour préparer Qwen. Libère environ 1,3 Go et relance.")
        }

        let temp = folder.appendingPathComponent("model.safetensors.turning")
        if FileManager.default.fileExists(atPath: temp.path) {
            try FileManager.default.removeItem(at: temp)
        }
        try writeTurnedCopy(
            from: model,
            to: temp,
            header: plan.header,
            headerCount: plan.headerCount,
            turns: plan.turns,
            fileSize: plan.fileSize
        )
        _ = try FileManager.default.replaceItemAt(model, withItemAt: temp)
        try Data("ready\n".utf8).write(to: marker)
        print("[Mimika] speaker weights turned once, \(plan.turns.count) tensors")
    }

    private static func speakerPlan(_ model: URL) throws -> (header: Data, headerCount: UInt64, turns: [(offset: Int64, a: Int, b: Int, c: Int)], fileSize: Int64) {
        let input = try FileHandle(forReadingFrom: model)
        defer { try? input.close() }
        guard let countData = try input.read(upToCount: 8), countData.count == 8 else {
            throw CloneEngineError.failed("Le modèle Qwen est illisible.")
        }
        let headerCount = countData.withUnsafeBytes { $0.load(as: UInt64.self) }
        guard let headerData = try input.read(upToCount: Int(headerCount)),
              headerData.count == Int(headerCount),
              var header = String(data: headerData, encoding: .utf8),
              let json = try JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw CloneEngineError.failed("Le modèle Qwen est illisible.")
        }
        var turns: [(offset: Int64, a: Int, b: Int, c: Int)] = []
        let keys = json.keys.filter { $0.hasPrefix("speaker_encoder.") && $0.hasSuffix(".weight") }.sorted()
        for key in keys {
            guard let info = json[key] as? [String: Any],
                  (info["dtype"] as? String) == "BF16",
                  let shape = (info["shape"] as? [NSNumber])?.map(\.intValue), shape.count == 3,
                  let offsets = (info["data_offsets"] as? [NSNumber])?.map(\.int64Value), offsets.count == 2 else { continue }
            let a = shape[0], b = shape[1], c = shape[2]
            let bytes = offsets[1] - offsets[0]
            guard b > 0, c > 0, bytes == Int64(a * b * c * 2) else {
                throw CloneEngineError.failed("Poids de voix inattendu : \(key).")
            }
            // Le noyau est au milieu. S’il est déjà à la fin, le fichier est prêt.
            guard b < c else { continue }
            header = try swapShape(header, key: key, from: (a, b, c), to: (a, c, b))
            turns.append((offset: offsets[0], a: a, b: b, c: c))
        }
        let rewritten = Data(header.utf8)
        guard rewritten.count == Int(headerCount) else {
            throw CloneEngineError.failed("Le format du modèle ne peut pas être corrigé.")
        }
        let fileSize = (try model.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard fileSize > Int64(headerCount) + 8 else {
            throw CloneEngineError.failed("Le modèle Qwen est illisible.")
        }
        return (rewritten, headerCount, turns, fileSize)
    }

    private static func writeTurnedCopy(
        from model: URL,
        to temp: URL,
        header rewritten: Data,
        headerCount: UInt64,
        turns: [(offset: Int64, a: Int, b: Int, c: Int)],
        fileSize: Int64
    ) throws {
        let input = try FileHandle(forReadingFrom: model)
        defer { try? input.close() }
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        let countBytes = withUnsafeBytes(of: headerCount.littleEndian) { Data($0) }
        try output.write(contentsOf: countBytes)
        try output.write(contentsOf: rewritten)

        let dataStart = UInt64(8) + headerCount
        try input.seek(toOffset: dataStart)
        var cursor: Int64 = 0
        let dataLength = fileSize - Int64(dataStart)
        for turn in turns.sorted(by: { $0.offset < $1.offset }) {
            guard turn.offset >= cursor else {
                throw CloneEngineError.failed("Poids de voix en désordre.")
            }
            if turn.offset > cursor {
                try copyBytes(from: input, to: output, count: Int(turn.offset - cursor))
            }
            let nbytes = turn.a * turn.b * turn.c * 2
            guard let raw = try input.read(upToCount: nbytes), raw.count == nbytes else {
                throw CloneEngineError.failed("Lecture des poids de voix impossible.")
            }
            try output.write(contentsOf: transposeBF16(raw, a: turn.a, b: turn.b, c: turn.c))
            cursor = turn.offset + Int64(nbytes)
        }
        if cursor < dataLength {
            try copyBytes(from: input, to: output, count: Int(dataLength - cursor))
        }
        try output.synchronize()
    }

    private static func copyBytes(from input: FileHandle, to output: FileHandle, count: Int) throws {
        var left = count
        while left > 0 {
            let chunk = min(left, 8_000_000)
            guard let data = try input.read(upToCount: chunk), data.count == chunk else {
                throw CloneEngineError.failed("Copie du modèle interrompue.")
            }
            try output.write(contentsOf: data)
            left -= chunk
        }
    }

    private static func swapShape(_ header: String, key: String, from: (Int, Int, Int), to: (Int, Int, Int)) throws -> String {
        guard let keyRange = header.range(of: "\"\(key)\"") else {
            throw CloneEngineError.failed("Poids introuvable : \(key).")
        }
        let oldShape = "\"shape\":[\(from.0),\(from.1),\(from.2)]"
        let newShape = "\"shape\":[\(to.0),\(to.1),\(to.2)]"
        guard oldShape.utf8.count == newShape.utf8.count else {
            throw CloneEngineError.failed("Le format du modèle ne peut pas être corrigé.")
        }
        let rest = header[keyRange.upperBound...]
        let windowEnd = rest.range(of: "},\"")?.lowerBound ?? rest.endIndex
        let window = rest[..<windowEnd]
        if window.range(of: newShape) != nil { return header }
        guard let shapeRange = window.range(of: oldShape) else {
            throw CloneEngineError.failed("Forme inattendue pour \(key).")
        }
        var copy = header
        copy.replaceSubrange(shapeRange, with: newShape)
        return copy
    }

    private static func transposeBF16(_ data: Data, a: Int, b: Int, c: Int) -> Data {
        var output = Data(count: data.count)
        data.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                let input = source.bindMemory(to: UInt16.self)
                let turned = destination.bindMemory(to: UInt16.self)
                for ia in 0..<a {
                    for ib in 0..<b {
                        for ic in 0..<c {
                            turned[(ia * c + ic) * b + ib] = input[(ia * b + ib) * c + ic]
                        }
                    }
                }
            }
        }
        return output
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
