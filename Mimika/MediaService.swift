import AVFoundation
import Foundation

enum MediaError: LocalizedError {
    case unreadable
    case noDuration
    case noAudio
    case exportFailed
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .unreadable: "Cette vidéo ne peut pas être lue."
        case .noDuration: "La durée de cette vidéo n’est pas lisible."
        case .noAudio: "Aucune piste audio n’a été trouvée."
        case .exportFailed: "L’extraction audio a échoué."
        case .tooLarge: "Le fichier dépasse 2 Go. Choisissez un extrait plus court."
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
        session.outputURL = destination
        session.outputFileType = .m4a
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                if session.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: session.error ?? MediaError.exportFailed)
                }
            }
        }
    }

    static func availableVolumeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
