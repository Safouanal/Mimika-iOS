import Foundation

/// OpenVoice needs the ONNX Runtime. Microsoft's iOS package no longer exists,
/// so this pass stays off and the PocketTTS take is kept.
actor OpenVoice {
    static let shared = OpenVoice()

    func color(_ speech: URL, like reference: URL) async -> URL? {
        _ = speech
        _ = reference
        return nil
    }
}
