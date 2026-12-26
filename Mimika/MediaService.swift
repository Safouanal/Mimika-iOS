import Accelerate
import AVFoundation
import CoreGraphics
import Foundation
import Vision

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

    static func join(urls: [URL]) async throws -> URL {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaError.exportFailed
        }
        var cursor = CMTime.zero
        for url in urls {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let duration = try await asset.load(.duration)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: cursor)
            cursor = CMTimeAdd(cursor, duration)
        }
        guard cursor.seconds > 0.4 else { throw MediaError.exportFailed }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-voice-\(UUID().uuidString).m4a")
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw MediaError.exportFailed
        }
        try await session.export(to: output, as: .m4a)
        return output
    }

    /// PocketTTS fills a short clip with silence. Repeat the real voice instead.
    static func repeatUntil(url: URL, seconds: Double) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard duration.isFinite, duration > 0.4, duration < seconds else { return url }
        let copies = min(6, Int(ceil(seconds / duration)))
        guard copies > 1 else { return url }
        return try await join(urls: Array(repeating: url, count: copies))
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
        var cursor = CMTime.zero
        for clip in clips.sorted(by: { $0.start < $1.start }) {
            let speech = AVURLAsset(url: clip.audio)
            var speechDuration = try await speech.load(.duration)
            var speechURL = clip.audio
            var at = CMTime(seconds: max(0, clip.start), preferredTimescale: 600)
            if CMTimeCompare(at, cursor) < 0 { at = cursor }
            let room = CMTimeSubtract(duration, at)
            guard CMTimeCompare(room, CMTime(seconds: 0.05, preferredTimescale: 600)) > 0,
                  CMTimeCompare(speechDuration, .zero) > 0 else { continue }
            if speechDuration.seconds > room.seconds + 0.05 {
                let fitted = try await fit(audio: speechURL, duration: room.seconds)
                speechURL = fitted
                speechDuration = try await AVURLAsset(url: fitted).load(.duration)
            }
            let played = AVURLAsset(url: speechURL)
            guard let playedTrack = try await played.loadTracks(withMediaType: .audio).first else { continue }
            let inserted = CMTimeMinimum(speechDuration, room)
            try voice.insertTimeRange(CMTimeRange(start: .zero, duration: inserted), of: playedTrack, at: at)
            cursor = CMTimeAdd(at, inserted)
        }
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
        rate = min(1.15, max(0.90, rate))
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

    /// How far the clone sits from the reference, in cents. Positive means sharper.
    static func centsOff(_ take: URL, from reference: URL) -> Float? {
        guard let takeAudio = try? readSamples(url: take, from: 0, to: 12),
              let referenceAudio = try? readSamples(url: reference, from: 0, to: 10),
              let takePitch = medianFrequency(takeAudio.values, rate: takeAudio.rate),
              let referencePitch = medianFrequency(referenceAudio.values, rate: referenceAudio.rate),
              takePitch > 60, referencePitch > 60 else {
            return nil
        }
        let takeFixed = unwrap(takePitch, toward: referencePitch)
        return Float(1200 * log2(takeFixed / referencePitch))
    }

    /// Absolute cents between two fundamentals. An octave is not folded away:
    /// 200 Hz and 110 Hz are different people, not the same note.
    static func pitchGap(_ left: Double, _ right: Double) -> Double {
        guard left > 60, right > 60 else { return 1_000 }
        return abs(1200 * log2(left / right))
    }

    static func pitchHz(of url: URL) -> Double? {
        guard let audio = try? readSamples(url: url, from: 0, to: 3.5) else { return nil }
        return medianFrequency(audio.values, rate: audio.rate)
    }

    /// Only a real octave. 200 Hz against 110 Hz (ratio 1.8) stays put.
    private static func unwrap(_ pitch: Double, toward reference: Double) -> Double {
        var value = pitch
        if value > reference * 1.9 { value /= 2 }
        if value < reference / 1.9 { value *= 2 }
        return value
    }

    /// Brings the cloned voice back to the original pitch. The clone often
    /// drifts up, so a male voice comes out sounding female.
    static func matchPitch(of take: URL, to reference: URL) -> URL {
        guard let takeAudio = try? readSamples(url: take, from: 0, to: 12),
              let referenceAudio = try? readSamples(url: reference, from: 0, to: 10),
              let takePitch = medianFrequency(takeAudio.values, rate: takeAudio.rate),
              let referencePitch = medianFrequency(referenceAudio.values, rate: referenceAudio.rate),
              takePitch > 60, referencePitch > 60 else {
            return take
        }
        let takeFixed = unwrap(takePitch, toward: referencePitch)
        let cents = 1200 * log2(referencePitch / takeFixed)
        if abs(cents) > 1000 {
            print(String(format: "[Mimika] pitch left alone, %.0f Hz vs %.0f Hz", takeFixed, referencePitch))
            return take
        }
        guard abs(cents) >= 45 else { return take }
        let shift = Float(cents)
        print(String(format: "[Mimika] pitch %.0f Hz -> %.0f Hz (%+.0f cents)", takeFixed, referencePitch, shift))
        return (try? shiftPitch(audio: take, cents: shift)) ?? take
    }

    /// YIN cumulative mean normalized difference. The first dip under the
    /// threshold is the fundamental; an autocorrelation peak locks onto a harmonic.
    private static func medianFrequency(_ samples: [Float], rate: Double) -> Double? {
        guard rate > 1000, samples.count > Int(rate * 0.25) else { return nil }
        let target = 16_000.0
        let audio: [Float]
        let usedRate: Double
        if abs(rate - target) > 50 {
            audio = resample(samples, from: rate, to: target)
            usedRate = target
        } else {
            audio = samples
            usedRate = rate
        }
        guard audio.count > Int(usedRate * 0.25) else { return nil }
        let cap = Int(usedRate * 3.2)
        let scanned: [Float]
        if audio.count > cap {
            let begin = max(0, (audio.count - cap) / 2)
            scanned = Array(audio[begin..<min(audio.count, begin + cap)])
        } else {
            scanned = audio
        }
        let minLag = max(2, Int(usedRate / 400))
        let maxLag = min(scanned.count / 2, Int(usedRate / 70))
        let window = min(scanned.count, maxLag + Int(usedRate * 0.03))
        guard maxLag > minLag + 4, window > maxLag + 2 else { return nil }
        let hop = max(1, Int(usedRate * 0.02))
        var pitches: [Double] = []
        var start = 0
        while start + window <= scanned.count {
            var energy: Float = 0
            for index in 0..<window {
                let sample = scanned[start + index]
                energy += sample * sample
            }
            energy /= Float(window)
            if energy > 0.0008 {
                var diff = [Float](repeating: 0, count: maxLag + 1)
                var tau = 1
                while tau <= maxLag {
                    var sum: Float = 0
                    var index = 0
                    let limit = window - tau
                    while index < limit {
                        let delta = scanned[start + index] - scanned[start + index + tau]
                        sum += delta * delta
                        index += 2
                    }
                    diff[tau] = sum
                    tau += 1
                }
                var cmndf = [Float](repeating: 1, count: maxLag + 1)
                var running: Float = 0
                tau = 1
                while tau <= maxLag {
                    running += diff[tau]
                    cmndf[tau] = running > 1e-8 ? diff[tau] * Float(tau) / running : 1
                    tau += 1
                }
                tau = minLag
                var chosen: Int?
                while tau < maxLag {
                    if cmndf[tau] < 0.20 {
                        var dip = tau
                        while dip + 1 < maxLag, cmndf[dip + 1] < cmndf[dip] {
                            dip += 1
                        }
                        chosen = dip
                        break
                    }
                    tau += 1
                }
                if let chosenLag = chosen {
                    var best = chosenLag
                    let octave = best * 2
                    if octave <= maxLag {
                        var dip = max(best + 1, octave - 3)
                        if dip < maxLag {
                            while dip + 1 < maxLag, cmndf[dip + 1] < cmndf[dip] {
                                dip += 1
                            }
                            if cmndf[dip] + 0.02 < cmndf[best] {
                                best = dip
                            }
                        }
                    }
                    var period = Double(best)
                    let previous = Double(cmndf[best - 1])
                    let current = Double(cmndf[best])
                    let next = Double(cmndf[best + 1])
                    let denom = previous - 2 * current + next
                    if abs(denom) > 1e-8 {
                        let delta = 0.5 * (previous - next) / denom
                        if delta > -1, delta < 1 { period += delta }
                    }
                    if period > 1 { pitches.append(usedRate / period) }
                }
            }
            start += hop
        }
        guard pitches.count >= 4 else { return nil }
        pitches.sort()
        return pitches[pitches.count / 2]
    }

    private static func shiftPitch(audio: URL, cents: Float) throws -> URL {
        let input = try AVAudioFile(forReading: audio)
        let format = input.processingFormat
        guard input.length > 0 else { return audio }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        pitch.pitch = cents
        pitch.rate = 1
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        let maxFrames: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        try engine.start()
        player.scheduleFile(input, at: nil)
        player.play()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-pitch-\(UUID().uuidString).caf")
        let out = try AVAudioFile(forWriting: output, settings: format.settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            return audio
        }
        let expected = input.length + AVAudioFramePosition(format.sampleRate * 0.2)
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
            case .insufficientDataFromInputNode, .cannotDoInCurrentContext, .error:
                stalled += 1
                if stalled > 4 {
                    player.stop()
                    engine.stop()
                    return wrote ? output : audio
                }
            @unknown default:
                stalled += 1
                if stalled > 4 { break }
            }
        }
        player.stop()
        engine.stop()
        return wrote ? output : audio
    }

    /// One pace for the whole dub. Each line may drift a little with the
    /// original timing, but never more than 3% away from the line before it,
    /// and never outside a narrow natural band.
    static func smoothPace(_ items: [(url: URL, window: Double)]) async -> [URL] {
        await Task.detached(priority: .userInitiated) {
            var raw: [Float] = []
            var lengths: [Double] = []
            for item in items {
                guard let file = try? AVAudioFile(forReading: item.url) else {
                    raw.append(1)
                    lengths.append(0)
                    continue
                }
                let seconds = Double(file.length) / file.processingFormat.sampleRate
                lengths.append(seconds)
                guard seconds > 0.25, item.window > 0.25 else {
                    raw.append(1)
                    continue
                }
                raw.append(min(1.10, max(0.93, Float(seconds / item.window))))
            }
            var previous: Float = 1
            var urls: [URL] = []
            for index in items.indices {
                let step = min(0.03, max(-0.03, raw[index] - previous))
                let rate = previous + step
                previous = rate
                guard abs(rate - 1) >= 0.025, lengths[index] > 0.25 else {
                    urls.append(items[index].url)
                    continue
                }
                let target = lengths[index] / Double(rate)
                urls.append((try? renderFit(audio: items[index].url, duration: target)) ?? items[index].url)
            }
            return urls
        }.value
    }

    /// Places the new take on the original mouth movement. Speed is chosen
    /// once for the whole conversation, so this only lines up the start.
    /// Mouths may slide a line by at most 0.40s, and never onto the next sentence.
    static func alignTake(original: URL, windowStart: Double, windowEnd: Double, take: URL, mouthAt: Double? = nil, mouths: [(time: Double, open: Float)] = []) async -> (url: URL, start: Double) {
        let fallback = (url: take, start: max(0, windowStart))
        let aligned = try? await Task.detached(priority: .userInitiated) {
            try Self.alignTakeSync(original: original, windowStart: windowStart, windowEnd: windowEnd, take: take, mouthAt: mouthAt, mouths: mouths)
        }.value
        return aligned ?? fallback
    }

    private static func alignTakeSync(original: URL, windowStart: Double, windowEnd: Double, take: URL, mouthAt: Double?, mouths: [(time: Double, open: Float)]) throws -> (url: URL, start: Double) {
        let originalSamples = try readSamples(url: original, from: windowStart, to: windowEnd)
        let takeSamples = try readSamples(url: take, from: 0, to: nil)
        guard originalSamples.values.count > 800, takeSamples.values.count > 800 else {
            return (take, max(0, windowStart))
        }
        let originalSpeech = speechBounds(originalSamples.values, rate: originalSamples.rate)
        let takeSpeech = speechBounds(takeSamples.values, rate: takeSamples.rate)
        let lead = takeSpeech.start
        let onset = windowStart + originalSpeech.start
        var start = max(0, onset - lead)
        let nudge = envelopeLag(
            reference: originalSamples.values,
            referenceRate: originalSamples.rate,
            referenceOrigin: windowStart,
            take: try readSamples(url: take, from: 0, to: nil),
            placedAt: start
        )
        start = max(0, start + nudge)
        let span = max(0, windowEnd - windowStart)
        let limit = min(0.40, max(0.16, span * 0.35))
        let spokenAt = start + lead
        let correlated = mouthLag(mouths: mouths, take: takeSamples.values, rate: takeSamples.rate, placedAt: start, limit: limit)
        var delta = 0.0
        if abs(correlated) >= 0.02 {
            delta = min(limit, max(-limit, correlated))
        } else if let mouth = mouthAt {
            delta = min(limit, max(-limit, mouth - spokenAt))
        }
        if abs(delta) >= 0.02 {
            let moved = max(0, start + delta)
            if abs(moved - windowStart) <= 0.42 {
                start = moved
            } else if abs(start - windowStart) < 0.42 {
                start = max(0, windowStart + (moved >= windowStart ? 0.42 : -0.42))
            }
        }
        return (take, start)
    }

    private static func readSamples(url: URL, from: Double, to: Double?) throws -> (values: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate > 0, file.length > 0 else { return ([], rate) }
        let startFrame = AVAudioFramePosition(max(0, from) * rate)
        let endFrame = AVAudioFramePosition((to ?? Double(file.length) / rate) * rate)
        let last = min(file.length, max(startFrame, endFrame))
        let count = AVAudioFrameCount(max(0, last - startFrame))
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            return ([], rate)
        }
        file.framePosition = startFrame
        try file.read(into: buffer, frameCount: count)
        guard let channels = buffer.floatChannelData else { return ([], rate) }
        let frames = Int(buffer.frameLength)
        let channelCount = max(1, Int(format.channelCount))
        var mono = [Float](repeating: 0, count: frames)
        for channel in 0..<channelCount {
            let data = channels[channel]
            for index in 0..<frames { mono[index] += data[index] }
        }
        if channelCount > 1 {
            let scale = 1 / Float(channelCount)
            for index in mono.indices { mono[index] *= scale }
        }
        return (mono, rate)
    }

    private static func speechBounds(_ samples: [Float], rate: Double) -> (start: Double, end: Double) {
        let duration = Double(samples.count) / max(rate, 1)
        let hop = max(1, Int(rate * 0.02))
        var energy: [Float] = []
        var index = 0
        while index + hop <= samples.count {
            var sum: Float = 0
            for offset in 0..<hop {
                let sample = samples[index + offset]
                sum += sample * sample
            }
            energy.append((sum / Float(hop)).squareRoot())
            index += hop
        }
        guard energy.count > 4 else { return (0, duration) }
        let quiet = energy.sorted()[energy.count / 5]
        var gate = max(0.006, quiet * 3)
        var active = energy.enumerated().filter { $0.element >= gate }.map(\.offset)
        if active.count < max(2, energy.count / 8) {
            gate = max(0.004, quiet * 1.6)
            active = energy.enumerated().filter { $0.element >= gate }.map(\.offset)
        }
        guard let first = active.first, let last = active.last else { return (0, duration) }
        return (Double(first) * 0.02, min(duration, Double(last + 1) * 0.02))
    }

    private static func excerpt(_ samples: [Float], rate: Double, from: Double, to: Double) throws -> URL {
        let start = max(0, min(samples.count, Int(from * rate)))
        let end = max(start + 1, min(samples.count, Int(to * rate)))
        return try writeMono(Array(samples[start..<end]), rate: rate)
    }

    private static func writeMono(_ samples: [Float], rate: Double) throws -> URL {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
            throw MediaError.exportFailed
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-align-\(UUID().uuidString).caf")
        let file = try AVAudioFile(forWriting: output, settings: format.settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.floatChannelData?[0] else {
            throw MediaError.exportFailed
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for index in samples.indices { destination[index] = samples[index] }
        try file.write(from: buffer)
        return output
    }

    /// Returns how many seconds to move the take so its loudness matches the original voice.
    private static func envelopeLag(reference: [Float], referenceRate: Double, referenceOrigin: Double, take: (values: [Float], rate: Double), placedAt: Double) -> Double {
        let referenceEnvelope = envelope(reference, rate: referenceRate)
        let takeEnvelope = envelope(take.values, rate: take.rate)
        guard referenceEnvelope.count > 6, takeEnvelope.count > 6 else { return 0 }
        let offset = Int(((placedAt - referenceOrigin) / 0.02).rounded())
        var bestShift = 0
        var bestScore: Float = -.greatestFiniteMagnitude
        var zeroScore: Float = 0
        for shift in -8...8 {
            var score: Float = 0
            var count = 0
            for index in 0..<takeEnvelope.count {
                let other = index + offset + shift
                guard other >= 0, other < referenceEnvelope.count else { continue }
                score += takeEnvelope[index] * referenceEnvelope[other]
                count += 1
            }
            guard count > 4 else { continue }
            score /= Float(count)
            if shift == 0 { zeroScore = score }
            if score > bestScore {
                bestScore = score
                bestShift = shift
            }
        }
        guard bestScore > zeroScore * 1.04 else { return 0 }
        return Double(bestShift) * 0.02
    }

    /// How far to slide the take so its loudness lines up with a mouth that is opening.
    /// Returns 0 when the picture does not agree with the voice, so the caller
    /// can fall back to the nearest lip opening instead of adding both.
    private static func mouthLag(mouths: [(time: Double, open: Float)], take: [Float], rate: Double, placedAt: Double, limit: Double) -> Double {
        guard mouths.count >= 4, limit >= 0.02 else { return 0 }
        let takeEnvelope = envelope(take, rate: rate)
        guard takeEnvelope.count > 6 else { return 0 }
        let origin = mouths.map(\.time).min() ?? 0
        let last = mouths.map(\.time).max() ?? origin
        let bins = Int(((last - origin) / 0.02).rounded(.up)) + 1
        guard bins > 6 else { return 0 }
        var series = [Float](repeating: 0, count: bins)
        for cue in mouths {
            let index = Int(((cue.time - origin) / 0.02).rounded())
            guard series.indices.contains(index) else { continue }
            series[index] = max(series[index], cue.open)
        }
        let maxShift = max(1, min(20, Int((limit / 0.02).rounded())))
        let offset = Int(((placedAt - origin) / 0.02).rounded())
        var bestShift = 0
        var bestScore: Float = -.greatestFiniteMagnitude
        var zeroScore: Float = 0
        var sawZero = false
        for shift in -maxShift...maxShift {
            var score: Float = 0
            var count = 0
            for index in 0..<takeEnvelope.count {
                let other = index + offset + shift
                guard series.indices.contains(other), series[other] > 0 else { continue }
                score += takeEnvelope[index] * series[other]
                count += 1
            }
            guard count > 4 else { continue }
            score /= Float(count)
            if shift == 0 {
                zeroScore = score
                sawZero = true
            }
            if score > bestScore {
                bestScore = score
                bestShift = shift
            }
        }
        guard bestScore > 1e-5 else { return 0 }
        if sawZero, bestScore <= zeroScore * 1.05 { return 0 }
        return Double(bestShift) * 0.02
    }

    private static func envelope(_ samples: [Float], rate: Double) -> [Float] {
        let hop = max(1, Int(rate * 0.02))
        var frames: [Float] = []
        var index = 0
        while index + hop <= samples.count {
            var sum: Float = 0
            for offset in 0..<hop {
                let sample = samples[index + offset]
                sum += sample * sample
            }
            frames.append((sum / Float(hop)).squareRoot())
            index += hop
        }
        return frames
    }

    /// Samples the whole picture. The mouth that is opening wins over the one
    /// that merely looks the most open. The first frame has no baseline, so it
    /// is not a cue. The stored value is that mouth's aperture.
    static func mouthCues(video: URL, windows: [(start: Double, end: Double)]) async -> [(time: Double, open: Float)] {
        let times = sampleTimes(windows: windows)
        guard !times.isEmpty else { return [] }
        let asset = AVURLAsset(url: video)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)
        var frames: [(time: Double, apertures: [Float])] = []
        let request = VNDetectFaceLandmarksRequest()
        for await result in generator.images(for: times) {
            guard case .success(_, let image, let actual) = result else { continue }
            guard let bitmap = rgba(image) else { continue }
            let handler = VNImageRequestHandler(cgImage: bitmap, orientation: .up, options: [:])
            guard (try? handler.perform([request])) != nil, let faces = request.results else { continue }
            let apertures = faces.compactMap { mouthAperture($0) }
            guard !apertures.isEmpty else { continue }
            frames.append((actual.seconds, apertures))
        }
        frames.sort { $0.time < $1.time }
        var cues: [(time: Double, open: Float)] = []
        guard frames.count > 1 else { return [] }
        for index in 1..<frames.count {
            let gap = frames[index].time - frames[index - 1].time
            guard gap > 0.02, gap < 0.35 else { continue }
            var unused = frames[index - 1].apertures
            var bestRise: Float = 0
            var bestOpen: Float = 0
            for open in frames[index].apertures {
                guard let match = unused.enumerated().min(by: { abs($0.element - open) < abs($1.element - open) }) else { break }
                unused.remove(at: match.offset)
                let rise = open - match.element
                if rise > bestRise {
                    bestRise = rise
                    bestOpen = open
                }
            }
            if bestRise > 0.004 {
                cues.append((frames[index].time, bestOpen))
            }
        }
        return cues
    }

    /// The lip opening nearest `time`, if one starts within 0.40s.
    static func mouthOnset(_ cues: [(time: Double, open: Float)], near time: Double) -> Double? {
        let nearby = cues.filter { abs($0.time - time) < 0.70 }.sorted { $0.time < $1.time }
        guard nearby.count >= 3 else { return nil }
        let values = nearby.map(\.open).sorted()
        let quiet = values[values.count / 3]
        let loud = values[(values.count * 3) / 4]
        guard loud - quiet > 0.012 else { return nil }
        let gate = quiet + (loud - quiet) * 0.45
        var best: Double?
        var bestDistance = 0.40
        for index in 1..<nearby.count {
            let previous = nearby[index - 1]
            let current = nearby[index]
            guard previous.open < gate, current.open >= gate else { continue }
            let distance = abs(current.time - time)
            guard distance < bestDistance else { continue }
            bestDistance = distance
            best = current.time
        }
        return best
    }

    private static func sampleTimes(windows: [(start: Double, end: Double)]) -> [CMTime] {
        let spans = windows.filter { $0.end > $0.start + 0.2 }.sorted { $0.start < $1.start }
        var merged: [(Double, Double)] = []
        for span in spans {
            if let last = merged.last, span.start <= last.1 + 0.2 {
                merged[merged.count - 1].1 = max(last.1, span.end)
            } else {
                merged.append((span.start, span.end))
            }
        }
        let total = merged.reduce(0.0) { $0 + ($1.1 - $1.0) }
        guard total > 0.2 else { return [] }
        let step = max(0.12, total / 700)
        var times: [CMTime] = []
        for span in merged {
            var cursor = span.0
            while cursor < span.1 {
                times.append(CMTime(seconds: cursor, preferredTimescale: 600))
                cursor += step
            }
        }
        return times
    }

    private static func mouthAperture(_ face: VNFaceObservation) -> Float? {
        let region = face.landmarks?.innerLips ?? face.landmarks?.outerLips
        guard let region, region.pointCount >= 4 else { return nil }
        let ys = region.normalizedPoints.map(\.y)
        guard let low = ys.min(), let high = ys.max() else { return nil }
        return Float(high - low)
    }

    /// Video frames often arrive in a layout Vision rejects. Draw them as plain RGBA first.
    private static func rgba(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 8, height > 8 else { return nil }
        let row = width * 4
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: row,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// A clean dialogue keeps its age and texture. A noisy one should be denoised first.
    static func keepsTimbre(of reference: URL) -> Bool {
        guard let audio = try? readSamples(url: reference, from: 0, to: 8) else { return true }
        let hop = max(1, Int(audio.rate * 0.02))
        var levels: [Float] = []
        var index = 0
        while index + hop <= audio.values.count {
            var sum: Float = 0
            for offset in 0..<hop {
                let sample = audio.values[index + offset]
                sum += sample * sample
            }
            levels.append((sum / Float(hop)).squareRoot())
            index += hop
        }
        guard levels.count > 8 else { return true }
        levels.sort()
        let floor = levels[levels.count / 8]
        let speech = levels[(levels.count * 3) / 4]
        return speech > 0.01 && floor < speech * 0.45
    }

    /// Paints the original voice's spectral shape onto the clone.
    /// PocketTTS keeps the words, then this puts back what separates an old
    /// woman from a young man: brightness, formants, breath.
    static func colorVoice(of take: URL, like reference: URL) -> URL {
        guard let takeAudio = try? readSamples(url: take, from: 0, to: nil),
              let referenceAudio = try? readSamples(url: reference, from: 0, to: 10),
              takeAudio.values.count > 4_000, referenceAudio.values.count > 4_000 else {
            return take
        }
        let referenceSamples = resample(referenceAudio.values, from: referenceAudio.rate, to: takeAudio.rate)
        guard let painted = VoicePaint.apply(take: takeAudio.values, reference: referenceSamples, rate: takeAudio.rate),
              let url = try? writeMono(painted, rate: takeAudio.rate) else {
            print("[Mimika] timbre paint skipped")
            return take
        }
        return url
    }

    private static func resample(_ samples: [Float], from: Double, to: Double) -> [Float] {
        guard from > 0, to > 0, abs(from - to) > 1, samples.count > 2 else { return samples }
        let count = max(2, Int(Double(samples.count) * to / from))
        var output = [Float](repeating: 0, count: count)
        let scale = Float(from / to)
        let last = samples.count - 1
        for index in 0..<count {
            let position = Float(index) * scale
            let left = min(last, Int(position))
            let right = min(last, left + 1)
            let fraction = position - Float(left)
            output[index] = samples[left] + (samples[right] - samples[left]) * fraction
        }
        return output
    }

}

/// Overlap-add filter. The clone keeps its phase (the words); only the
/// smooth spectral envelope is moved toward the reference.
private enum VoicePaint {
    static func apply(take: [Float], reference: [Float], rate: Double) -> [Float]? {
        let size = 1024
        let hop = 256
        let bins = size / 2
        guard take.count > size * 3, reference.count > size * 2 else { return nil }
        guard let setup = vDSP_create_fftsetup(vDSP_Length(10), FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        let window = hann(size)
        guard let referenceEnvelope = logEnvelope(reference, size: size, hop: hop, window: window, setup: setup),
              let takeEnvelope = logEnvelope(take, size: size, hop: hop, window: window, setup: setup) else {
            return nil
        }
        var gain = [Float](repeating: 1, count: bins)
        let nyquist = Float(rate) / 2
        for bin in 0..<bins {
            let hertz = nyquist * Float(bin) / Float(bins)
            var ratio = expf(referenceEnvelope[bin] - takeEnvelope[bin])
            if !ratio.isFinite { ratio = 1 }
            ratio = min(1.45, max(0.70, ratio))
            var mix: Float = 0.39
            if hertz < 90 { mix = 0.22 }
            if hertz > 6800 { mix = 0.20 }
            gain[bin] = 1 + mix * (ratio - 1)
        }
        gain = smooth(gain, radius: 4)
        var output = [Float](repeating: 0, count: take.count)
        var weight = [Float](repeating: 0, count: take.count)
        var start = 0
        while start + size <= take.count {
            let frame = Array(take[start..<(start + size)])
            var energy: Float = 0
            vDSP_svesq(frame, 1, &energy, vDSP_Length(size))
            let loud = (energy / Float(size)).squareRoot() > 0.008
            let local = loud ? gain : gain.map { 1 + 0.15 * ($0 - 1) }
            guard let rendered = render(frame, window: window, gain: local, setup: setup, size: size) else {
                start += hop
                continue
            }
            for index in 0..<size {
                output[start + index] += rendered[index]
                weight[start + index] += window[index]
            }
            start += hop
        }
        for index in output.indices where weight[index] > 0.001 {
            output[index] /= weight[index]
        }
        var takePower: Float = 0
        var outPower: Float = 0
        var dot: Float = 0
        let count = vDSP_Length(take.count)
        vDSP_svesq(take, 1, &takePower, count)
        vDSP_svesq(output, 1, &outPower, count)
        vDSP_dotpr(take, 1, output, 1, &dot, count)
        guard takePower > 1e-8, outPower > 1e-8 else { return nil }
        let cosine = dot / sqrtf(takePower * outPower)
        guard cosine.isFinite, cosine > 0.35 else {
            print(String(format: "[Mimika] timbre paint rejected, likeness %.2f", cosine))
            return nil
        }
        var scale = sqrtf(takePower / outPower)
        guard scale.isFinite, scale > 0.25, scale < 4 else { return nil }
        vDSP_vsmul(output, 1, &scale, &output, 1, count)
        let mean = gain.reduce(0, +) / Float(gain.count)
        print(String(format: "[Mimika] timbre painted, envelope %.2f, likeness %.2f", mean, cosine))
        return output
    }

    private static func logEnvelope(_ samples: [Float], size: Int, hop: Int, window: [Float], setup: FFTSetup) -> [Float]? {
        let bins = size / 2
        var sum = [Float](repeating: 0, count: bins)
        var used = 0
        var start = 0
        while start + size <= samples.count {
            let frame = Array(samples[start..<(start + size)])
            var energy: Float = 0
            vDSP_svesq(frame, 1, &energy, vDSP_Length(size))
            if (energy / Float(size)).squareRoot() > 0.01, let magnitudes = magnitude(frame, window: window, setup: setup, size: size) {
                for bin in 0..<bins {
                    sum[bin] += logf(magnitudes[bin] + 1e-5)
                }
                used += 1
            }
            start += hop
        }
        guard used >= 6 else { return nil }
        let scale = 1 / Float(used)
        for bin in sum.indices { sum[bin] *= scale }
        return smooth(sum, radius: 10)
    }

    private static func render(_ frame: [Float], window: [Float], gain: [Float], setup: FFTSetup, size: Int) -> [Float]? {
        var timed = [Float](repeating: 0, count: size)
        for index in 0..<size { timed[index] = frame[index] * window[index] }
        let half = size / 2
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var output = [Float](repeating: 0, count: size)
        real.withUnsafeMutableBufferPointer { realBuffer in
            imag.withUnsafeMutableBufferPointer { imagBuffer in
                guard let realBase = realBuffer.baseAddress, let imagBase = imagBuffer.baseAddress else { return }
                var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                timed.withUnsafeMutableBytes { raw in
                    let complex = raw.bindMemory(to: DSPComplex.self)
                    if let base = complex.baseAddress {
                        vDSP_ctoz(base, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(10), FFTDirection(FFT_FORWARD))
                split.realp[0] *= gain[0]
                split.imagp[0] *= gain[half - 1]
                for bin in 1..<half {
                    let amount = gain[bin]
                    split.realp[bin] *= amount
                    split.imagp[bin] *= amount
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(10), FFTDirection(FFT_INVERSE))
                var scale = 1 / Float(size * 2)
                vDSP_vsmul(split.realp, 1, &scale, split.realp, 1, vDSP_Length(half))
                vDSP_vsmul(split.imagp, 1, &scale, split.imagp, 1, vDSP_Length(half))
                output.withUnsafeMutableBytes { raw in
                    let complex = raw.bindMemory(to: DSPComplex.self)
                    if let base = complex.baseAddress {
                        vDSP_ztoc(&split, 1, base, 2, vDSP_Length(half))
                    }
                }
            }
        }
        return output
    }

    private static func magnitude(_ frame: [Float], window: [Float], setup: FFTSetup, size: Int) -> [Float]? {
        guard let rendered = rawMagnitudes(frame, window: window, setup: setup, size: size) else { return nil }
        return rendered
    }

    private static func rawMagnitudes(_ frame: [Float], window: [Float], setup: FFTSetup, size: Int) -> [Float]? {
        var timed = [Float](repeating: 0, count: size)
        for index in 0..<size { timed[index] = frame[index] * window[index] }
        let half = size / 2
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var magnitudes = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realBuffer in
            imag.withUnsafeMutableBufferPointer { imagBuffer in
                guard let realBase = realBuffer.baseAddress, let imagBase = imagBuffer.baseAddress else { return }
                var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                timed.withUnsafeMutableBytes { raw in
                    let complex = raw.bindMemory(to: DSPComplex.self)
                    if let base = complex.baseAddress {
                        vDSP_ctoz(base, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(10), FFTDirection(FFT_FORWARD))
                magnitudes[0] = abs(split.realp[0])
                for bin in 1..<half {
                    let re = split.realp[bin]
                    let im = split.imagp[bin]
                    magnitudes[bin] = (re * re + im * im).squareRoot()
                }
            }
        }
        return magnitudes
    }

    private static func hann(_ size: Int) -> [Float] {
        var window = [Float](repeating: 0, count: size)
        for index in 0..<size {
            window[index] = 0.5 - 0.5 * cos(2 * Float.pi * Float(index) / Float(size))
        }
        return window
    }

    private static func smooth(_ values: [Float], radius: Int) -> [Float] {
        guard radius > 0, values.count > radius * 2 else { return values }
        var output = values
        for index in values.indices {
            let start = max(0, index - radius)
            let end = min(values.count - 1, index + radius)
            var sum: Float = 0
            for cursor in start...end { sum += values[cursor] }
            output[index] = sum / Float(end - start + 1)
        }
        return output
    }
}
