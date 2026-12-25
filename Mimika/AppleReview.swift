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

    /// Rewrites each line so it keeps the surrounding meaning and fits the
    /// time that person actually speaks. Without the on-device model, the
    /// line is only shortened to the time limit.
    static func fixTranslations(_ lines: [TranslationLine]) async -> [Int: String] {
        let ordered = lines.sorted { $0.id < $1.id }.filter { !$0.translation.isEmpty && !$0.source.isEmpty }
        guard !ordered.isEmpty else { return [:] }
        var result: [Int: String] = [:]
        for line in ordered {
            let fitted = trimToTime(line.translation, seconds: line.seconds)
            if fitted != line.translation { result[line.id] = fitted }
        }
        guard isReady else { return result }
        var start = 0
        while start < ordered.count {
            let end = min(ordered.count, start + 5)
            let batch = Array(ordered[start..<end])
            let before = start > 0 ? ordered[start - 1] : nil
            let after = end < ordered.count ? ordered[end] : nil
            if let rewritten = await rewrite(batch, before: before, after: after) {
                for (id, text) in rewritten {
                    guard let line = batch.first(where: { $0.id == id }) else { continue }
                    let fitted = trimToTime(text, seconds: line.seconds)
                    let words = wordCount(fitted)
                    let floor = max(2, Int((max(0.8, line.seconds) * 1.1).rounded()))
                    if words < floor, wordCount(result[id] ?? line.translation) >= floor { continue }
                    guard words >= 1, fitted.count >= 2 else { continue }
                    result[id] = fitted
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
            body.append("AVANT (\(before.to)): \(before.translation.prefix(180))")
        }
        for line in batch {
            let budget = wordBudget(line.seconds)
            body.append("""
            ID \(line.id) | \(String(format: "%.1f", line.seconds))s | \(budget) mots maximum
            SOURCE \(line.from): \(line.source.prefix(320))
            ACTUEL \(line.to): \(line.translation.prefix(320))
            """)
        }
        if let after {
            body.append("APRES (\(after.from)): \(after.source.prefix(180))")
        }
        let prompt = """
        Tu réécris un doublage. Langue à écrire: \(target).
        Pour chaque ID, écris une phrase complète qui garde le sens de SOURCE.
        Sers-toi de AVANT et APRES pour les pronoms, le sujet et ce dont on parle.
        N'ajoute aucun fait. Reste sous le nombre de mots maximum: c'est le temps où la personne parle.
        Si ACTUEL est déjà juste et assez court, recopie-le.
        Une seule ligne par ID, rien d'autre:
        ID 4 phrase réécrite
        \(body.joined(separator: "\n"))
        """
        guard let answer = await ask(prompt) else { return nil }
        var found: [Int: String] = [:]
        for raw in answer.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard let match = line.range(of: #"^ID\s+(\d+)\s+(?:FIX\s+|OK\s+)?"#, options: .regularExpression) else { continue }
            let head = String(line[match])
            guard let id = Int(head.filter(\.isNumber)) else { continue }
            var text = String(line[match.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.uppercased() == "OK" || text.isEmpty { continue }
            if text.hasPrefix("\""), text.hasSuffix("\""), text.count > 2 {
                text = String(text.dropFirst().dropLast())
            }
            found[id] = text
        }
        return found.isEmpty ? nil : found
    }

    static func trimToTime(_ text: String, seconds: Double) -> String {
        let budget = wordBudget(seconds)
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > budget else { return text }
        let cut = words.prefix(budget).joined(separator: " ")
        if let mark = cut.lastIndex(where: { ".!?…".contains($0) }),
           cut.distance(from: cut.startIndex, to: mark) > 12 {
            return String(cut[...mark]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cut
    }

    private static func wordBudget(_ seconds: Double) -> Int {
        max(4, Int((max(0.8, seconds) * 3.4).rounded()))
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
