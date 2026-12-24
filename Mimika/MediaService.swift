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
        case .unreadable: "Cette vidéo ne peut pas être lue."
        case .noDuration: "La durée de cette vidéo n’est pas lisible."
        case .noAudio: "Aucune piste audio n’a été trouvée."
        case .exportFailed: "L’extraction audio a échoué."
        case .tooLarge: "Le fichier dépasse 2 Go. Choisissez un extrait plus court."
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

    static func mix(video: URL, clips: [(start: Double, audio: URL)]) async throws -> URL {
        let asset = AVURLAsset(url: video)
        let composition = AVMutableComposition()
        let duration = try await asset.load(.duration)
        guard let videoSource = try await asset.loadTracks(withMediaType: .video).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaError.exportFailed
        }
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: videoSource, at: .zero)
        videoTrack.preferredTransform = try await videoSource.load(.preferredTransform)

        if let audioSource = try await asset.loadTracks(withMediaType: .audio).first,
           let original = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try original.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: audioSource, at: .zero)
        }
        if let voice = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            for clip in clips {
                let speech = AVURLAsset(url: clip.audio)
                guard let speechTrack = try await speech.loadTracks(withMediaType: .audio).first else { continue }
                let speechDuration = try await speech.load(.duration)
                let at = CMTime(seconds: max(0, clip.start), preferredTimescale: 600)
                try? voice.insertTimeRange(CMTimeRange(start: .zero, duration: speechDuration), of: speechTrack, at: at)
            }
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-dub-\(UUID().uuidString).mp4")
        let presets = [AVAssetExportPresetHighestQuality, AVAssetExportPreset1280x720, AVAssetExportPresetMediumQuality]
        var lastError = "L’export de la vidéo doublée a échoué."
        for preset in presets {
            guard let session = AVAssetExportSession(asset: composition, presetName: preset) else { continue }
            let tracks = composition.tracks(withMediaType: .audio)
            if let original = tracks.first, tracks.count > 1 {
                let parameters = AVMutableAudioMixInputParameters(track: original)
                parameters.setVolume(0.15, at: .zero)
                let mix = AVMutableAudioMix()
                mix.inputParameters = [parameters]
                session.audioMix = mix
            }
            do {
                try await session.export(to: output, as: .mp4)
                return output
            } catch {
                lastError = error.localizedDescription
            }
        }
        throw MediaError.message(lastError)
    }
}
