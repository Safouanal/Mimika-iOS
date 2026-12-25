import AVFoundation
import Foundation

enum MediaError: LocalizedError {
    case unreadable
    case noDuration
    case noAudio
    case exportFailed
    case tooLarge
    case message(String)

    var errorDescription: String? {
        switch self {
        case .unreadable: L10n.t("media.unreadable")
        case .noDuration: L10n.t("media.noDuration")
        case .noAudio: L10n.t("media.noAudio")
        case .exportFailed: L10n.t("media.exportFailed")
        case .tooLarge: L10n.t("media.tooLarge")
        case .message(let text): text
        }
    }
}

struct MediaProbe: Equatable {
    var duration: Double
    var byteCount: Int64
    var width: Int
    var height: Int
}

enum MediaService {
    static let maxBytes: Int64 = 2 * 1024 * 1024 * 1024

    static func probe(_ url: URL) async throws -> MediaProbe {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values.fileSize ?? 0)
        if size > maxBytes { throw MediaError.tooLarge }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { throw MediaError.noDuration }
        var width = 0
        var height = 0
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let box = CGRect(origin: .zero, size: size).applying(transform)
            width = Int(abs(box.width).rounded())
            height = Int(abs(box.height).rounded())
        }
        return MediaProbe(duration: seconds, byteCount: size, width: width, height: height)
    }

    static func hasAudio(_ url: URL) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        return try await !asset.loadTracks(withMediaType: .audio).isEmpty
    }

    static func extractAudio(from video: URL, to destination: URL) async throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        let asset = AVURLAsset(url: video)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw MediaError.noAudio
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw MediaError.exportFailed
        }
        do {
            try await session.export(to: destination, as: .m4a)
        } catch {
            throw MediaError.exportFailed
        }
    }

    static func availableVolumeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func slice(audio: URL, start: Double, end: Double) async throws -> URL {
        let asset = AVURLAsset(url: audio)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-slice-\(UUID().uuidString).m4a")
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw MediaError.exportFailed
        }
        let begin = max(0, start)
        let length = max(0.3, end - begin)
        session.timeRange = CMTimeRange(start: CMTime(seconds: begin, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        try await session.export(to: output, as: .m4a)
        return output
    }

    static func fit(audio: URL, duration: Double) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try Self.renderFit(audio: audio, duration: duration)
        }.value
    }

    static func mix(video: URL, clips: [(start: Double, end: Double, audio: URL)]) async throws -> URL {
        let asset = AVURLAsset(url: video)
        let composition = AVMutableComposition()
        let duration = try await asset.load(.duration)
        guard let videoSource = try await asset.loadTracks(withMediaType: .video).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaError.exportFailed
        }
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: videoSource, at: .zero)
        videoTrack.preferredTransform = try await videoSource.load(.preferredTransform)

        guard let voice = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaError.exportFailed
        }
        let seconds = max(0.1, CMTimeGetSeconds(duration))
        let bed = try await Task.detached(priority: .userInitiated) {
            try Self.timeline(clips: clips, duration: seconds)
        }.value
        let speech = AVURLAsset(url: bed)
        guard let speechTrack = try await speech.loadTracks(withMediaType: .audio).first else {
            throw MediaError.exportFailed
        }
        let speechDuration = try await speech.load(.duration)
        let placed = CMTimeMinimum(duration, speechDuration)
        try voice.insertTimeRange(CMTimeRange(start: .zero, duration: placed), of: speechTrack, at: .zero)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-dub-\(UUID().uuidString).mp4")
        let presets = [AVAssetExportPresetHighestQuality, AVAssetExportPreset1280x720, AVAssetExportPresetMediumQuality]
        var lastError = L10n.t("media.exportDub")
        for preset in presets {
            guard let session = AVAssetExportSession(asset: composition, presetName: preset) else { continue }
            let parameters = AVMutableAudioMixInputParameters(track: voice)
            parameters.setVolume(1, at: .zero)
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            session.audioMix = mix
            do {
                try await session.export(to: output, as: .mp4)
                return output
            } catch {
                lastError = error.localizedDescription
            }
        }
        throw MediaError.message(lastError)
    }

    private static func renderFit(audio: URL, duration: Double) throws -> URL {
        let input = try AVAudioFile(forReading: audio)
        let format = input.processingFormat
        let source = Double(input.length) / format.sampleRate
        guard source > 0.05, duration > 0.05, input.length > 0 else { return audio }
        var rate = Float(source / duration)
        rate = min(1.45, max(0.72, rate))
        if abs(rate - 1) < 0.05 { return audio }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        pitch.rate = rate
        pitch.pitch = 0
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        let maxFrames: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        try engine.start()
        player.scheduleFile(input, at: nil)
        player.play()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-fit-\(UUID().uuidString).caf")
        let out = try AVAudioFile(forWriting: output, settings: format.settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            return audio
        }
        let expected = AVAudioFramePosition(Double(input.length) / Double(rate)) + AVAudioFramePosition(format.sampleRate * 0.2)
        var stalled = 0
        var wrote = false
        while engine.manualRenderingSampleTime < expected {
            let remaining = expected - engine.manualRenderingSampleTime
            if remaining <= 0 { break }
            let frames = min(maxFrames, AVAudioFrameCount(remaining))
            let status = try engine.renderOffline(frames, to: buffer)
            switch status {
            case .success:
                try out.write(from: buffer)
                wrote = true
                stalled = 0
            case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                stalled += 1
                if stalled > 4 { break }
            case .error:
                player.stop()
                engine.stop()
                return audio
            @unknown default:
                stalled += 1
                if stalled > 4 { break }
            }
        }
        player.stop()
        engine.stop()
        return wrote ? output : audio
    }

    private static func timeline(clips: [(start: Double, end: Double, audio: URL)], duration: Double) throws -> URL {
        let sampleRate = 24_000.0
        let total = max(1, Int(duration * sampleRate))
        var samples = [Float](repeating: 0, count: total)
        for clip in clips {
            let incoming = try monoSamples(clip.audio, sampleRate: sampleRate)
            guard !incoming.isEmpty else { continue }
            let begin = max(0, Int(clip.start * sampleRate))
            let naturalEnd = min(total, begin + incoming.count)
            let limit = clip.end > clip.start ? min(total, Int(clip.end * sampleRate)) : naturalEnd
            if begin >= limit { continue }
            let slot = limit - begin
            let fitted = clip.end > clip.start ? stretch(incoming, to: slot) : incoming
            let count = min(fitted.count, total - begin)
            for index in 0..<count {
                let at = begin + index
                let mixed = samples[at] + fitted[index]
                samples[at] = max(-1, min(1, mixed))
            }
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw MediaError.exportFailed
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-bed-\(UUID().uuidString).caf")
        let file = try AVAudioFile(forWriting: output, settings: format.settings)
        let chunk = 24_000
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)) else {
            throw MediaError.exportFailed
        }
        var offset = 0
        while offset < samples.count {
            let count = min(chunk, samples.count - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            if let channel = buffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { source in
                    channel.update(from: source.baseAddress! + offset, count: count)
                }
            }
            try file.write(from: buffer)
            offset += count
        }
        return output
    }

    private static func stretch(_ samples: [Float], to count: Int) -> [Float] {
        guard count > 1 else { return samples.isEmpty ? [] : [samples[0]] }
        if samples.count == count { return samples }
        if samples.count < 2 { return Array(repeating: samples.first ?? 0, count: count) }
        var output = [Float](repeating: 0, count: count)
        let scale = Float(samples.count - 1) / Float(count - 1)
        for index in 0..<count {
            let position = Float(index) * scale
            let left = min(samples.count - 1, Int(position))
            let right = min(samples.count - 1, left + 1)
            let fraction = position - Float(left)
            output[index] = samples[left] * (1 - fraction) + samples[right] * fraction
        }
        return output
    }

    static func mouthOpenings(in audio: URL) async -> [(start: Double, end: Double)] {
        await Task.detached(priority: .userInitiated) {
            (try? Self.detectOpenings(in: audio)) ?? []
        }.value
    }

    static func openings(
        _ all: [(start: Double, end: Double)],
        from start: Double,
        to end: Double
    ) -> [(start: Double, end: Double)] {
        all.compactMap { item in
            let begin = max(start, item.start)
            let finish = min(end, item.end)
            return finish - begin >= 0.18 ? (start: begin, end: finish) : nil
        }
    }

    static func split(audio: URL, weights: [Double]) async throws -> [URL] {
        try await Task.detached(priority: .userInitiated) {
            let samples = try monoSamples(audio, sampleRate: 24_000)
            let total = weights.reduce(0, +)
            guard total > 0, samples.count > 8, weights.count > 1 else { throw MediaError.exportFailed }
            var urls: [URL] = []
            var cursor = 0
            for (index, weight) in weights.enumerated() {
                if cursor >= samples.count { break }
                let count = index == weights.count - 1
                    ? samples.count - cursor
                    : max(1, Int(Double(samples.count) * weight / total))
                let finish = min(samples.count, cursor + count)
                urls.append(try writeMono(Array(samples[cursor..<finish]), sampleRate: 24_000))
                cursor = finish
            }
            return urls
        }.value
    }

    private static func detectOpenings(in audio: URL) throws -> [(start: Double, end: Double)] {
        let samples = try monoSamples(audio, sampleRate: 16_000)
        let frame = 320
        guard samples.count > frame * 20 else { return [] }
        var energy: [Float] = []
        energy.reserveCapacity(samples.count / frame)
        var index = 0
        while index + frame <= samples.count {
            var sum: Float = 0
            for offset in 0..<frame {
                let sample = samples[index + offset]
                sum += sample * sample
            }
            energy.append((sum / Float(frame)).squareRoot())
            index += frame
        }
        let sorted = energy.sorted()
        let noise = sorted[max(0, sorted.count / 5)]
        let gate = max(0.006, noise * 2.4)
        var regions: [(start: Double, end: Double)] = []
        var open: Int?
        var quiet = 0
        let bridge = 10
        for (frameIndex, value) in energy.enumerated() {
            if value >= gate {
                if open == nil { open = frameIndex }
                quiet = 0
            } else if open != nil {
                quiet += 1
                if quiet > bridge {
                    let stop = frameIndex - quiet
                    if let start = open, stop - start >= 9 {
                        regions.append((Double(start) * 0.02, Double(stop) * 0.02))
                    }
                    open = nil
                    quiet = 0
                }
            }
        }
        if let start = open, energy.count - start >= 9 {
            regions.append((Double(start) * 0.02, Double(energy.count) * 0.02))
        }
        return regions
    }

    private static func writeMono(_ samples: [Float], sampleRate: Double) throws -> URL {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw MediaError.exportFailed
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-mouth-\(UUID().uuidString).caf")
        let file = try AVAudioFile(forWriting: output, settings: format.settings)
        let chunk = 24_000
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)) else {
            throw MediaError.exportFailed
        }
        var offset = 0
        while offset < samples.count {
            let count = min(chunk, samples.count - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            if let channel = buffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { source in
                    channel.update(from: source.baseAddress! + offset, count: count)
                }
            }
            try file.write(from: buffer)
            offset += count
        }
        return output
    }

    private static func monoSamples(_ url: URL, sampleRate: Double) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0,
              let dest = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: input)
        guard let converter = AVAudioConverter(from: file.processingFormat, to: dest) else { return [] }
        let ratio = sampleRate / file.processingFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: dest, frameCapacity: capacity) else { return [] }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if error != nil { return [] }
        guard let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}
