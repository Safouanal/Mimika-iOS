import Accelerate
import Foundation
import OnnxRuntimeBindings

/// OpenVoice V2 tone-color converter. PocketTTS still speaks the line.
/// This pass only moves that speech toward the reference voice.
actor OpenVoice {
    static let shared = OpenVoice()

    private let rate = 22_050
    private let fft = 1024
    private let hop = 256
    private let bins = 513
    private var env: ORTEnv?
    private var encoder: ORTSession?
    private var converter: ORTSession?
    private var voices: [String: [Float]] = [:]
    private var failed = false

    func color(_ speech: URL, like reference: URL) async -> URL? {
        if failed { return nil }
        do {
            try await prepare()
            let target = try await embedding(for: reference)
            let samples = try AudioIO.samples(url: speech, rate: Double(rate))
            guard samples.count > fft else { return nil }
            let colored = try convert(samples, toward: target)
            let peak = colored.map { abs($0) }.max() ?? 0
            guard peak > 0.01, peak < 4 else {
                print("[Mimika] OpenVoice output was unusable, the original take is kept")
                return nil
            }
            print("[Mimika] OpenVoice recolored the line")
            return try AudioIO.writeWav(colored, rate: Double(rate))
        } catch {
            failed = true
            print("[Mimika] OpenVoice skipped: \(error)")
            return nil
        }
    }

    private func prepare() async throws {
        if encoder != nil { return }
        let folder = try await ModelFetch.directory(
            named: "openvoice-v2",
            files: ["tone_ref_encoder_q8.onnx", "tone_converter_q8.onnx"],
            base: "https://huggingface.co/Q-P1NG/openvoice-v2-onnx/resolve/main/"
        )
        let environment = try ORTEnv(loggingLevel: .warning)
        let options = try ORTSessionOptions()
        env = environment
        encoder = try ORTSession(env: environment, modelPath: folder.appendingPathComponent("tone_ref_encoder_q8.onnx").path, sessionOptions: options)
        converter = try ORTSession(env: environment, modelPath: folder.appendingPathComponent("tone_converter_q8.onnx").path, sessionOptions: options)
    }

    private func embedding(for reference: URL) async throws -> [Float] {
        if let cached = voices[reference.path] { return cached }
        let samples = try AudioIO.samples(url: reference, rate: Double(rate))
        let usable = Array(samples.prefix(rate * 10))
        let spec = magnitude(usable)
        let vector = try runEncoder(spec.timeMajor, frames: spec.frames)
        voices[reference.path] = vector
        return vector
    }

    private func convert(_ samples: [Float], toward target: [Float]) throws -> [Float] {
        let chunk = rate * 8
        if samples.count <= chunk {
            return try convertChunk(samples, toward: target)
        }
        var output: [Float] = []
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + chunk)
            let piece = try convertChunk(Array(samples[start..<end]), toward: target)
            if output.isEmpty {
                output = piece
            } else {
                let overlap = min(hop, output.count, piece.count)
                for i in 0..<overlap {
                    let mix = Float(i) / Float(overlap)
                    output[output.count - overlap + i] = output[output.count - overlap + i] * (1 - mix) + piece[i] * mix
                }
                if piece.count > overlap { output.append(contentsOf: piece[overlap...]) }
            }
            if end == samples.count { break }
            start = end - hop
        }
        return output
    }

    private func convertChunk(_ samples: [Float], toward target: [Float]) throws -> [Float] {
        let spec = magnitude(samples)
        guard spec.frames > 2, let converter else { throw ModelFetchError.missing }
        let source = try runEncoder(spec.timeMajor, frames: spec.frames)
        let specValue = try tensor(spec.freqMajor, shape: [1, bins as NSNumber, spec.frames as NSNumber])
        let length = try intTensor([Int64(spec.frames)])
        let sourceValue = try tensor(source, shape: [1, 256, 1])
        let targetValue = try tensor(target, shape: [1, 256, 1])
        let outputs = try converter.run(
            withInputs: [
                "spec": specValue,
                "spec_lengths": length,
                "src_g": sourceValue,
                "tgt_g": targetValue
            ],
            outputNames: ["audio"],
            runOptions: nil
        )
        guard let audio = outputs["audio"], let data = try audio.tensorData() else { throw ModelFetchError.missing }
        let count = data.count / MemoryLayout<Float>.size
        var values = [Float](repeating: 0, count: count)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return values
    }

    private func runEncoder(_ timeMajor: [Float], frames: Int) throws -> [Float] {
        guard let encoder else { throw ModelFetchError.missing }
        let spec = try tensor(timeMajor, shape: [1, frames as NSNumber, bins as NSNumber])
        let outputs = try encoder.run(withInputs: ["spec": spec], outputNames: ["tone_embedding"], runOptions: nil)
        guard let value = outputs["tone_embedding"], let data = try value.tensorData() else { throw ModelFetchError.missing }
        var vector = [Float](repeating: 0, count: 256)
        let count = min(256, data.count / MemoryLayout<Float>.size)
        _ = vector.withUnsafeMutableBytes { data.copyBytes(to: $0, count: count * MemoryLayout<Float>.size) }
        return vector
    }

    private func tensor(_ values: [Float], shape: [NSNumber]) throws -> ORTValue {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return try ORTValue(tensorData: NSMutableData(data: data), elementType: .float, shape: shape)
    }

    private func intTensor(_ values: [Int64]) throws -> ORTValue {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return try ORTValue(tensorData: NSMutableData(data: data), elementType: .int64, shape: [values.count as NSNumber])
    }

    /// Linear magnitude spectrogram, Hann window, n_fft 1024, hop 256, 22050 Hz.
    private func magnitude(_ samples: [Float]) -> (frames: Int, timeMajor: [Float], freqMajor: [Float]) {
        let pad = (fft - hop) / 2
        let padded = reflect(samples, pad)
        let frames = max(0, 1 + (padded.count - fft) / hop)
        guard frames > 0, let setup = vDSP_create_fftsetup(vDSP_Length(log2(Double(fft))), FFT_RADIX2) else {
            return (0, [], [])
        }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: fft)
        vDSP_hann_window(&window, vDSP_Length(fft), Int32(vDSP_HANN_NORM))
        var timeMajor = [Float](repeating: 0, count: frames * bins)
        var freqMajor = [Float](repeating: 0, count: bins * frames)
        for frame in 0..<frames {
            var slice = Array(padded[(frame * hop)..<(frame * hop + fft)])
            vDSP_vmul(slice, 1, window, 1, &slice, 1, vDSP_Length(fft))
            var real = [Float](repeating: 0, count: fft / 2)
            var imag = [Float](repeating: 0, count: fft / 2)
            real.withUnsafeMutableBufferPointer { realPtr in
                imag.withUnsafeMutableBufferPointer { imagPtr in
                    var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                    slice.withUnsafeBufferPointer { source in
                        source.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fft / 2) { complex in
                            vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(fft / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Double(fft))), FFT_FORWARD)
                    var column = [Float](repeating: 0, count: bins)
                    column[0] = abs(split.realp[0])
                    column[bins - 1] = abs(split.imagp[0])
                    for bin in 1..<(fft / 2) {
                        let re = split.realp[bin] * 0.5
                        let im = split.imagp[bin] * 0.5
                        column[bin] = sqrt(re * re + im * im + 1e-6)
                    }
                    for bin in 0..<bins {
                        timeMajor[frame * bins + bin] = column[bin]
                        freqMajor[bin * frames + frame] = column[bin]
                    }
                }
            }
        }
        return (frames, timeMajor, freqMajor)
    }

    private func reflect(_ samples: [Float], _ pad: Int) -> [Float] {
        guard pad > 0, samples.count > 1 else { return samples }
        var output = [Float]()
        output.reserveCapacity(samples.count + pad * 2)
        for i in stride(from: pad, to: 0, by: -1) {
            let index = min(i, samples.count - 1)
            output.append(samples[index])
        }
        output.append(contentsOf: samples)
        for i in 1...pad {
            let index = max(0, samples.count - 1 - i)
            output.append(samples[index])
        }
        return output
    }
}
