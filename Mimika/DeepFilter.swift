import AVFoundation
import CoreML
import Foundation

/// DeepFilterNet3 on the Neural Engine. Cleans a reference before it is cloned.
/// Adapted from soniqo/speech-swift (Apache-2.0). If the model is missing, the original clip is kept.
actor DeepFilter {
    static let shared = DeepFilter()

    private var ready: Filter?
    private var cache: [String: URL] = [:]
    private var failed = false

    func cleaned(_ source: URL) async -> URL {
        if let cached = cache[source.path] { return cached }
        if failed { return source }
        do {
            let filter = try await load()
            let samples = try AudioIO.samples(url: source, rate: 48_000)
            let clean = try filter.enhance(samples)
            let url = try AudioIO.writeWav(clean, rate: 48_000)
            cache[source.path] = url
            print("[Mimika] DeepFilterNet3 cleaned the reference")
            return url
        } catch {
            failed = true
            print("[Mimika] DeepFilterNet3 skipped: \(error)")
            return source
        }
    }

    /// The CoreML model stays resident. Drop it before the voice engine loads.
    func unload() {
        ready = nil
    }

    private func load() async throws -> Filter {
        if let ready { return ready }
        let folder = try await ModelFetch.directory(
            named: "deepfilternet3",
            files: [
                "auxiliary.npz",
                "DeepFilterNet3.mlmodelc/analytics/coremldata.bin",
                "DeepFilterNet3.mlmodelc/coremldata.bin",
                "DeepFilterNet3.mlmodelc/model.mil",
                "DeepFilterNet3.mlmodelc/weights/weight.bin"
            ],
            base: "https://huggingface.co/aufklarer/DeepFilterNet3-CoreML/resolve/main/"
        )
        let filter = try Filter(directory: folder)
        ready = filter
        return filter
    }
}

private final class Filter {
    let config = DeepFilterNet3Config.default
    let network: DeepFilterNet
    let stft: STFTProcessor
    let erbFb: [Float]
    let erbInvFb: [Float]
    var meanState: [Float]
    var unitState: [Float]
    var analysisMem: [Float]
    var synthesisMem: [Float]

    init(directory: URL) throws {
        let modelURL = directory.appendingPathComponent("DeepFilterNet3.mlmodelc")
        let auxURL = directory.appendingPathComponent("auxiliary.npz")
        let arrays = try Npz.read(auxURL)
        guard let erb = arrays["erb_fb"], let inverse = arrays["erb_inv_fb"], let window = arrays["window"],
              let mean = arrays["mean_norm_state"], let unit = arrays["unit_norm_state"] else {
            throw ModelFetchError.missing
        }
        network = try DeepFilterNet(modelURL: modelURL)
        stft = STFTProcessor(fftSize: config.fftSize, hopSize: config.hopSize, window: window)
        erbFb = erb
        erbInvFb = inverse
        meanState = mean
        unitState = unit
        analysisMem = [Float](repeating: 0, count: config.fftSize - config.hopSize)
        synthesisMem = analysisMem
    }

    func enhance(_ samples: [Float]) throws -> [Float] {
        let freqBins = config.freqBins
        let padded = samples + [Float](repeating: 0, count: config.fftSize)
        let (specReal, specImag) = stft.forward(audio: padded, analysisMem: &analysisMem)
        let frames = specReal.count / freqBins
        guard frames > 0 else { return samples }
        var erb = computeERBFeatures(real: specReal, imag: specImag, erbFb: erbFb, freqBins: freqBins, erbBands: config.erbBands, numFrames: frames)
        applyMeanNormalization(&erb, state: &meanState, alpha: config.normAlpha, erbBands: config.erbBands, numFrames: frames)
        var realFeat = [Float](repeating: 0, count: frames * config.dfBins)
        var imagFeat = [Float](repeating: 0, count: frames * config.dfBins)
        for t in 0..<frames {
            for f in 0..<config.dfBins {
                realFeat[t * config.dfBins + f] = specReal[t * freqBins + f]
                imagFeat[t * config.dfBins + f] = specImag[t * freqBins + f]
            }
        }
        applyUnitNormalization(real: &realFeat, imag: &imagFeat, state: &unitState, alpha: config.normAlpha, dfBins: config.dfBins, numFrames: frames)
        let (mask, coefsRaw) = try network.predict(erb: erb, real: realFeat, imag: imagFeat, frames: frames, bands: config.erbBands, bins: config.dfBins, order: config.dfOrder)
        var coefs = [Float](repeating: 0, count: coefsRaw.count)
        for t in 0..<frames {
            for f in 0..<config.dfBins {
                for o in 0..<config.dfOrder {
                    let src = ((o * frames + t) * config.dfBins + f) * 2
                    let dst = ((t * config.dfBins + f) * config.dfOrder + o) * 2
                    coefs[dst] = coefsRaw[src]
                    coefs[dst + 1] = coefsRaw[src + 1]
                }
            }
        }
        var enhancedReal = specReal
        var enhancedImag = specImag
        applyERBMask(specReal: &enhancedReal, specImag: &enhancedImag, erbMask: mask, erbInvFb: erbInvFb, erbBands: config.erbBands, freqBins: freqBins, numFrames: frames)
        let filtered = applyDeepFiltering(specReal: specReal, specImag: specImag, coefs: coefs, dfBins: config.dfBins, dfOrder: config.dfOrder, dfLookahead: config.dfLookahead, numFrames: frames, freqBins: freqBins)
        for t in 0..<frames {
            for f in 0..<config.dfBins {
                enhancedReal[t * freqBins + f] = filtered.real[t * config.dfBins + f]
                enhancedImag[t * freqBins + f] = filtered.imag[t * config.dfBins + f]
            }
        }
        let raw = stft.inverse(real: enhancedReal, imag: enhancedImag, synthesisMem: &synthesisMem)
        let trim = config.fftSize - config.hopSize
        let end = min(trim + samples.count, raw.count)
        guard end > trim else { return samples }
        return Array(raw[trim..<end])
    }
}

private struct DeepFilterNet {
    let model: MLModel

    init(modelURL: URL) throws {
        let order: [MLComputeUnits] = [.cpuAndNeuralEngine, .cpuAndGPU, .all, .cpuOnly]
        var last: Error = ModelFetchError.missing
        for units in order {
            let config = MLModelConfiguration()
            config.computeUnits = units
            do {
                model = try MLModel(contentsOf: modelURL, configuration: config)
                print("[Mimika] DeepFilterNet3 ready, compute \(units.rawValue)")
                return
            } catch {
                last = error
                print("[Mimika] DeepFilterNet3 \(units.rawValue) refused: \(error.localizedDescription)")
            }
        }
        throw last
    }

    func predict(erb: [Float], real: [Float], imag: [Float], frames: Int, bands: Int, bins: Int, order: Int) throws -> (mask: [Float], coefs: [Float]) {
        let erbInput = try MLMultiArray(shape: [1, 1, frames as NSNumber, bands as NSNumber], dataType: .float32)
        let erbPtr = erbInput.dataPointer.assumingMemoryBound(to: Float.self)
        erb.withUnsafeBufferPointer { erbPtr.update(from: $0.baseAddress!, count: erb.count) }
        let specInput = try MLMultiArray(shape: [1, 2, frames as NSNumber, bins as NSNumber], dataType: .float32)
        let specPtr = specInput.dataPointer.assumingMemoryBound(to: Float.self)
        let stride = frames * bins
        real.withUnsafeBufferPointer { specPtr.update(from: $0.baseAddress!, count: stride) }
        imag.withUnsafeBufferPointer { (specPtr + stride).update(from: $0.baseAddress!, count: stride) }
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "feat_erb": MLFeatureValue(multiArray: erbInput),
            "feat_spec": MLFeatureValue(multiArray: specInput)
        ])
        let output = try model.prediction(from: input)
        guard let maskArray = output.featureValue(for: "erb_mask")?.multiArrayValue,
              let coefArray = output.featureValue(for: "df_coefs")?.multiArrayValue else {
            throw ModelFetchError.missing
        }
        return (Self.floats(maskArray, count: frames * bands), Self.floats(coefArray, count: order * frames * bins * 2))
    }

    private static func floats(_ array: MLMultiArray, count: Int) -> [Float] {
        var output = [Float](repeating: 0, count: count)
        if array.dataType == .float16 {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<count { output[i] = Float(ptr[i]) }
        } else {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            output.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: ptr, count: count) }
        }
        return output
    }
}

enum ModelFetchError: Error { case missing }

enum ModelFetch {
    static func directory(named name: String, files: [String], base: String) async throws -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MimikaModels/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in files {
            let destination = root.appendingPathComponent(file)
            if isUsable(destination, file: file) { continue }
            try? FileManager.default.removeItem(at: destination)
            print("[Mimika] downloading \(file)")
            guard let remote = URL(string: base + file) else { throw ModelFetchError.missing }
            try await download(remote, to: destination)
            guard isUsable(destination, file: file) else {
                print("[Mimika] \(file) is not a usable model file")
                try? FileManager.default.removeItem(at: destination)
                throw ModelFetchError.missing
            }
        }
        return root
    }

    private static func isUsable(_ url: URL, file: String) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        if file.hasSuffix(".npz") { return data.count > 10_000 && data.starts(with: [0x50, 0x4b, 0x03, 0x04]) }
        if file.hasSuffix(".mil") { return data.count > 1_000 && data.prefix(7) == Data("program".utf8) }
        if file.hasSuffix("weight.bin") { return data.count > 500_000 }
        return data.count > 16
    }

    /// Follows the Hugging Face redirect itself. A 302 must never be saved as the model.
    private static func download(_ start: URL, to destination: URL) async throws {
        var current = start
        for _ in 0..<6 {
            var request = URLRequest(url: current)
            request.setValue("Mimika/1", forHTTPHeaderField: "User-Agent")
            let (temp, response) = try await URLSession.shared.download(for: request)
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            if let location = http?.value(forHTTPHeaderField: "Location"),
               (300...399).contains(code),
               let next = URL(string: location, relativeTo: current)?.absoluteURL {
                try? FileManager.default.removeItem(at: temp)
                current = next
                continue
            }
            guard code == 200 else {
                print("[Mimika] download \(code) \(current.host ?? "")\(current.path)")
                try? FileManager.default.removeItem(at: temp)
                throw ModelFetchError.missing
            }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temp, to: destination)
            return
        }
        throw ModelFetchError.missing
    }
}

enum AudioIO {
    static func samples(url: URL, rate: Double) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ModelFetchError.missing
        }
        try file.read(into: buffer)
        guard let converted = convert(buffer, to: rate) else { throw ModelFetchError.missing }
        let count = Int(converted.frameLength)
        guard count > 0, let channel = converted.floatChannelData?[0] else { throw ModelFetchError.missing }
        return Array(UnsafeBufferPointer(start: channel, count: count))
    }

    static func writeWav(_ samples: [Float], rate: Double) throws -> URL {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw ModelFetchError.missing
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-audio-\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, to rate: Double) -> AVAudioPCMBuffer? {
        guard let destination = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: buffer.format, to: destination) else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * rate / buffer.format.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity) else { return nil }
        var used = false
        var failed = false
        converter.convert(to: output, error: nil) { _, status in
            if used {
                status.pointee = .noDataNow
                return nil
            }
            used = true
            status.pointee = .haveData
            return buffer
        }
        if failed || output.frameLength == 0 { return nil }
        return output
    }
}

/// Minimal uncompressed float32 npz reader. Adapted from soniqo/speech-swift (Apache-2.0).
enum Npz {
    static func read(_ url: URL) throws -> [String: [Float]] {
        let data = try Data(contentsOf: url)
        var result: [String: [Float]] = [:]
        var offset = 0
        while offset + 30 <= data.count {
            guard data[offset] == 0x50, data[offset + 1] == 0x4b, data[offset + 2] == 0x03, data[offset + 3] == 0x04 else { break }
            let nameLen = Int(uint16(data, offset + 26))
            let extraLen = Int(uint16(data, offset + 28))
            var compressed = Int(uint32(data, offset + 18))
            var stored = Int(uint32(data, offset + 22))
            let nameStart = offset + 30
            guard nameStart + nameLen + extraLen <= data.count else { break }
            let extraStart = nameStart + nameLen
            if compressed == 0xFFFF_FFFF || stored == 0xFFFF_FFFF {
                var cursor = extraStart
                let extraEnd = extraStart + extraLen
                while cursor + 4 <= extraEnd {
                    let kind = Int(uint16(data, cursor))
                    let block = Int(uint16(data, cursor + 2))
                    cursor += 4
                    guard cursor + block <= extraEnd else { break }
                    if kind == 1 {
                        var local = cursor
                        if stored == 0xFFFF_FFFF, local + 8 <= cursor + block {
                            stored = Int(uint64(data, local))
                            local += 8
                        }
                        if compressed == 0xFFFF_FFFF, local + 8 <= cursor + block {
                            compressed = Int(uint64(data, local))
                        }
                    }
                    cursor += block
                }
            }
            var name = String(data: data[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            if name.hasSuffix(".npy") { name.removeLast(4) }
            let dataStart = extraStart + extraLen
            let size = compressed == 0xFFFF_FFFF ? stored : compressed
            guard size > 0, size < 20_000_000, dataStart + size <= data.count else { break }
            if let values = npy(data, at: dataStart, size: size) { result[name] = values }
            offset = dataStart + size
        }
        return result
    }

    private static func npy(_ data: Data, at offset: Int, size: Int) -> [Float]? {
        guard size > 10, offset + size <= data.count, data[offset] == 0x93, data[offset + 1] == 0x4E else { return nil }
        let major = data[offset + 6]
        let headerLen: Int
        let headerSize: Int
        if major == 1 {
            headerLen = Int(uint16(data, offset + 8))
            headerSize = 10
        } else if major == 2 || major == 3 {
            headerLen = Int(uint32(data, offset + 8))
            headerSize = 12
        } else {
            return nil
        }
        let floatStart = offset + headerSize + headerLen
        let count = (size - headerSize - headerLen) / 4
        guard count > 0, floatStart + count * 4 <= data.count else { return nil }
        let header = String(data: data[(offset + headerSize)..<floatStart], encoding: .ascii) ?? ""
        var values = [Float](repeating: 0, count: count)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0, from: floatStart..<(floatStart + count * 4)) }
        guard header.contains("fortran_order': True") || header.contains("fortran_order\": True"),
              let shape = shape(in: header), shape.count == 2, shape[0] * shape[1] == count else {
            return values
        }
        var row = [Float](repeating: 0, count: count)
        let rows = shape[0]
        let cols = shape[1]
        for r in 0..<rows {
            for c in 0..<cols {
                row[r * cols + c] = values[c * rows + r]
            }
        }
        return row
    }

    private static func shape(in header: String) -> [Int]? {
        guard let key = header.range(of: "shape"),
              let open = header[key.upperBound...].firstIndex(of: "("),
              let close = header[open...].firstIndex(of: ")") else { return nil }
        return header[header.index(after: open)..<close]
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    private static func uint16(_ data: Data, _ offset: Int) -> UInt16 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }
    }

    private static func uint64(_ data: Data, _ offset: Int) -> UInt64 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
    }

    private static func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }
}
