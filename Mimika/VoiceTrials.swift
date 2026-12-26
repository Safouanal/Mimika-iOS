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
    static let current = "CosyVoice3"

    static let list: [Engine] = [
        Engine(
            name: "Qwen3-TTS 0.6B",
            weight: "1,9 Go",
            note: "Écarté. Trop lent sur l’iPhone : 192 ms par image, environ 2,3 s de calcul par seconde de voix.",
            state: .out
        ),
        Engine(
            name: "CosyVoice3",
            weight: "1,4 Go",
            note: "En essai. La phrase est prédite, puis le vocodeur fait toute la voix. L’empreinte passe par le Neural Engine.",
            state: .testing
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
