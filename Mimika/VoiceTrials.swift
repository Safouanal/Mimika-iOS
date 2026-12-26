import Foundation

/// Moteurs gratuits, sur l’iPhone, à essayer un par un.
/// Le cloud et le payant ne sont pas dans cette liste.
enum VoiceTrial {
    enum State: String {
        case testing
        case waiting
        case out
    }

    struct Engine: Identifiable, Equatable {
        var name: String
        var weight: String
        var note: String
        var state: State
        var id: String { name }
    }

    /// Le premier essai. Les autres ne sont pas chargés.
    static let current = "Qwen3-TTS 0.6B"

    static let list: [Engine] = [
        Engine(
            name: "Qwen3-TTS 0.6B",
            weight: "1,9 Go",
            note: "En essai. Clone la voix, sans le filtre qui rend le son métallique.",
            state: .testing
        ),
        Engine(
            name: "CosyVoice3",
            weight: "1,5 Go",
            note: "En attente. Français, anglais, allemand, espagnol, italien. Demande le texte de l’extrait.",
            state: .waiting
        ),
        Engine(
            name: "MOSS-TTS-Nano",
            weight: "370 Mo",
            note: "En attente. Même taille que Pocket : le gain de naturel sera probablement petit.",
            state: .waiting
        ),
        Engine(
            name: "Chatterbox",
            weight: "1,8 Go",
            note: "En attente. Plus expressif, avec un filigrane dans l’audio.",
            state: .waiting
        ),
        Engine(
            name: "Qwen3-TTS 1.7B",
            weight: "2,4 Go",
            note: "En attente. Le plus naturel, et le plus lourd. Risque de fermer l’app.",
            state: .waiting
        ),
        Engine(
            name: "PocketTTS",
            weight: "240 Mo",
            note: "Écarté pour cet essai. C’est le moteur trop robotique.",
            state: .out
        )
    ]
}
