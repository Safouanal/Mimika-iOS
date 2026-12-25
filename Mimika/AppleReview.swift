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
        var seconds: Double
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

    /// Rewrites a line only to restore context. It never shortens the text:
    /// cutting words was leaving silence and dropping what was said.
    static func fixTranslations(_ lines: [TranslationLine]) async -> [Int: String] {
        let ordered = lines.sorted { $0.id < $1.id }.filter { !$0.translation.isEmpty && !$0.source.isEmpty }
        guard !ordered.isEmpty, isReady else { return [:] }
        var result: [Int: String] = [:]
        var start = 0
        while start < ordered.count {
            let end = min(ordered.count, start + 5)
            let batch = Array(ordered[start..<end])
            let before = start > 0 ? ordered[start - 1] : nil
            let after = end < ordered.count ? ordered[end] : nil
            if let rewritten = await rewrite(batch, before: before, after: after) {
                for (id, text) in rewritten {
                    guard let line = batch.first(where: { $0.id == id }) else { continue }
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard spokenTextIsReal(cleaned) else { continue }
                    guard wordCount(cleaned) + 1 >= wordCount(line.translation) else { continue }
                    result[id] = cleaned
                }
            }
            start = end
        }
        return result
    }

    private static func rewrite(_ batch: [TranslationLine], before: TranslationLine?, after: TranslationLine?) async -> [Int: String]? {
        guard let target = batch.first?.to else { return nil }
        var body: [String] = []
        if let before {
            body.append("Contexte précédent: \(before.translation.prefix(180))")
        }
        for line in batch {
            body.append("""
            Ligne \(line.id). Durée \(String(format: "%.1f", line.seconds)) secondes.
            Texte source: \(line.source.prefix(320))
            Texte traduit: \(line.translation.prefix(320))
            """)
        }
        if let after {
            body.append("Contexte suivant: \(after.source.prefix(180))")
        }
        let prompt = """
        Tu réécris un doublage. Langue à écrire: \(target).
        Pour chaque ligne, garde tout le texte traduit. N'enlève aucun mot, aucun nom, aucune fin de phrase.
        Le contexte sert seulement à éclaircir un pronom. N'ajoute rien. Ne résume pas.
        Si le texte traduit est déjà complet, recopie-le tel quel.
        Réponds uniquement sous cette forme, une ligne par numéro:
        =4= phrase complète recopiée
        \(body.joined(separator: "\n"))
        """
        guard let answer = await ask(prompt) else { return nil }
        var found: [Int: String] = [:]
        for raw in answer.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard let match = line.range(of: #"^=(\d+)=\s*"#, options: .regularExpression) else { continue }
            let head = String(line[match])
            guard let id = Int(head.filter(\.isNumber)) else { continue }
            var text = String(line[match.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("\""), text.hasSuffix("\""), text.count > 2 {
                text = String(text.dropFirst().dropLast())
            }
            guard spokenTextIsReal(text) else { continue }
            found[id] = text
        }
        return found.isEmpty ? nil : found
    }

    /// The model sometimes echoes its own instructions. That must never be spoken.
    private static func spokenTextIsReal(_ text: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2 else { return false }
        let upper = cleaned.uppercased()
        if cleaned.contains("|") || cleaned.contains("=") { return false }
        let banned = ["SOURCE", "ACTUEL", "AVANT", "APRES", "MOTS", "DE PAROLE", "TEXTE TRADUIT", "TEXTE SOURCE"]
        if banned.contains(where: { upper.contains($0) }) { return false }
        if cleaned.range(of: #"\d+[.,]\d+\s*s\b"#, options: .regularExpression) != nil { return false }
        let letters = cleaned.filter { $0.isLetter }
        return letters.count >= 2
    }

    private static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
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
