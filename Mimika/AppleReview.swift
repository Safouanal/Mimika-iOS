import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device Apple Intelligence checks. The model never hears the audio:
/// it judges the voice scores, the translation, the person count and the timing
/// we already measured. If Apple Intelligence is off, every check is skipped.
@MainActor
enum AppleReview {
    struct TranslationLine: Sendable {
        var id: Int
        var source: String
        var translation: String
        var from: String
        var to: String
    }

    struct SyncLine: Sendable {
        var id: Int
        var original: Double
        var dubbed: Double
        var shift: Double
    }

    struct VoiceDecision: Sendable {
        var used: Bool
        var count: Int?
        var merges: [(String, String)]
    }

    static var isReady: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    static func reviewVoices(people: [(id: String, seconds: Double, passages: Int, excerpt: String)], pairs: [(String, String, Float)]) async -> VoiceDecision {
        guard !people.isEmpty else { return VoiceDecision(used: false, count: nil, merges: []) }
        var lines = people.map { person in
            "\(person.id): \(String(format: "%.1f", person.seconds))s, \(person.passages) passages. « \(person.excerpt.prefix(140)) »"
        }
        if pairs.isEmpty {
            lines.append("Aucune mesure de similarité.")
        } else {
            for pair in pairs.prefix(12) {
                lines.append("Similarité voix \(pair.0) et \(pair.1): \(String(format: "%.2f", pair.2))")
            }
        }
        let prompt = """
        Tu contrôles un doublage. Une similarité proche de 1 veut dire la même voix. Deux hommes, ou deux femmes, restent deux personnes tant que la similarité est sous 0.78. MERGE seulement à partir de 0.78, quand c’est vraiment la même personne qui revient.
        \(lines.joined(separator: "\n"))
        Réponds uniquement des lignes comme:
        PEOPLE 3
        MERGE 1 3
        S'il ne faut rien fusionner, écris seulement PEOPLE et le nombre.
        """
        guard let answer = await ask(prompt) else { return VoiceDecision(used: false, count: nil, merges: []) }
        return VoiceDecision(used: true, count: firstNumber(after: "PEOPLE", in: answer), merges: mergePairs(in: answer))
    }

    static func fixTranslations(_ lines: [TranslationLine]) async -> [Int: String] {
        let sample = lines.prefix(8).filter { !$0.translation.isEmpty && !$0.source.isEmpty }
        guard !sample.isEmpty else { return [:] }
        let body = sample.map { line in
            "ID \(line.id)\nSOURCE \(line.from): \(line.source.prefix(280))\nTRANSLATION \(line.to): \(line.translation.prefix(280))"
        }.joined(separator: "\n")
        let prompt = """
        Tu vérifies un doublage. Si une traduction oublie une phrase, change le sens, ou reste dans la langue source, corrige-la dans la langue cible. Sinon laisse-la.
        \(body)
        Une ligne par ID, exactement sous cette forme:
        ID 0 OK
        ID 1 FIX texte corrigé
        """
        guard let answer = await ask(prompt) else { return [:] }
        var fixes: [Int: String] = [:]
        for raw in answer.split(separator: "\n") {
            let line = String(raw)
            guard let idRange = line.range(of: #"ID\s+\d+"#, options: .regularExpression),
                  let id = Int(line[idRange].filter(\.isNumber)) else { continue }
            guard let fixRange = line.range(of: #"FIX\s+"#, options: .regularExpression) else { continue }
            let text = String(line[fixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 8 else { continue }
            fixes[id] = text
        }
        return fixes
    }

    static func resetSync(_ lines: [SyncLine]) async -> Set<Int> {
        guard !lines.isEmpty else { return [] }
        let body = lines.prefix(16).map { line in
            "ID \(line.id) original \(String(format: "%.2f", line.original))s nouvelle \(String(format: "%.2f", line.dubbed))s decalage \(String(format: "%.2f", line.shift))s"
        }.joined(separator: "\n")
        let prompt = """
        Tu vérifies le calage d'un doublage. Remets au début d'origine seulement une ligne dont le décalage dépasse 0.35s, ou dont la durée nouvelle est inférieure à 70% ou supérieure à 140% de l'originale. Ne coupe jamais le texte.
        \(body)
        Réponds NONE, ou une seule ligne RESET suivie des ID concernés.
        RESET 2 5
        """
        guard let answer = await ask(prompt) else { return [] }
        if answer.uppercased().contains("NONE"), !answer.uppercased().contains("RESET") { return [] }
        guard let range = answer.range(of: "RESET", options: .caseInsensitive) else { return [] }
        let tail = answer[range.upperBound...]
        let ids = tail.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return Set(ids)
    }

    private static func ask(_ prompt: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            guard case .available = SystemLanguageModel.default.availability else { return nil }
            let session = LanguageModelSession()
            do {
                let response = try await session.respond(to: prompt)
                return response.content
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    private static func firstNumber(after word: String, in text: String) -> Int? {
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.uppercased().contains(word) else { continue }
            if let number = line.split(whereSeparator: { !$0.isNumber }).compactMap({ Int($0) }).first {
                return number
            }
        }
        return nil
    }

    private static func mergePairs(in text: String) -> [(String, String)] {
        var pairs: [(String, String)] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.uppercased().contains("MERGE") else { continue }
            let numbers = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard numbers.count >= 2 else { continue }
            let left = String(numbers[0])
            let right = String(numbers[1])
            guard left != right else { continue }
            pairs.append((left, right))
        }
        return pairs
    }
}
