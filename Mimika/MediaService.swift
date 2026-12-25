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
        for clip in clips.sorted(by: { $0.start < $1.start }) {
            let speech = AVURLAsset(url: clip.audio)
            guard let speechTrack = try await speech.loadTracks(withMediaType: .audio).first else { continue }
            let speechDuration = try await speech.load(.duration)
            let at = CMTime(seconds: max(0, clip.start), preferredTimescale: 600)
            let room = CMTimeSubtract(duration, at)
            guard CMTimeCompare(room, CMTime(seconds: 0.05, preferredTimescale: 600)) > 0,
                  CMTimeCompare(speechDuration, .zero) > 0 else { continue }
            let inserted = CMTimeMinimum(speechDuration, room)
            try voice.insertTimeRange(CMTimeRange(start: .zero, duration: inserted), of: speechTrack, at: at)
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

}
