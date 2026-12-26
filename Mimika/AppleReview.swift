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

    /// Kept off on purpose. The last pass wrote the model's notes ("| 0.8s | 4")
    /// into the spoken lines and cut sentences short. The dubbed voice must
    /// stay the full translation, with nothing removed and nothing added.
    static func fixTranslations(_ lines: [TranslationLine]) async -> [Int: String] {
        _ = lines
        return [:]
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

    /// A second translation, from Apple Intelligence, independent of the Translation framework.
    /// Returns nil when that model is off, refuses, or answers with notes instead of speech.
    static func secondTranslation(source: String, from: String, to: String) async -> String? {
        let spoken = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spoken.count >= 2 else { return nil }
        let prompt = """
        Translate this spoken line from \(from) into \(to).
        Reply with only the words a person would say. No quotes, no notes, no labels.
        \(spoken)
        """
        guard let answer = await ask(prompt) else { return nil }
        let clean = spokenOnly(answer)
        guard fits(clean, near: spoken) else { return nil }
        return clean
    }

    /// Keeps one of the lines. Never writes a new sentence.
    static func prefer(source: String, apple: String, others: [String], seconds: Double) async -> (text: String, keptApple: Bool) {
        var lines = [apple]
        for other in others where !other.isEmpty && !lines.contains(where: { alike($0, other) }) && fits(other, near: source) {
            lines.append(other)
        }
        guard lines.count > 1 else { return (apple, true) }
        let letters = ["A", "B", "C", "D"]
        var prompt = """
        Choose the line a person would actually say.
        Reject a word-for-word calque when another line keeps the same facts and is grammatical.
        Reply with only one letter.
        Source: \(source)
        """
        for (index, line) in lines.enumerated() where index < letters.count {
            prompt += "\n\(letters[index]): \(line)"
        }
        if let answer = await ask(prompt) {
            let clean = spokenOnly(answer).uppercased()
            for (index, line) in lines.enumerated() where index < letters.count {
                let letter = letters[index]
                if clean == letter || clean.hasPrefix(letter + " ") || clean.hasPrefix(letter + ".") || clean.hasPrefix(letter + ":") {
                    return (line, index == 0)
                }
            }
        }
        let expected = max(3, seconds * 2.3)
        func distance(_ text: String, appleBias: Bool) -> Double {
            abs(Double(words(text)) - expected) + (appleBias ? 0 : 0.5)
        }
        var best = lines[0]
        var bestDistance = distance(best, appleBias: true)
        for line in lines.dropFirst() {
            let value = distance(line, appleBias: false)
            if value < bestDistance {
                best = line
                bestDistance = value
            }
        }
        return (best, best == lines[0])
    }

    /// Fixes a clumsy translation without dropping what was said.
    /// The original line is kept if the model is off or the rewrite is shorter.
    static func naturalize(source: String, line: String, to: String) async -> String {
        let spoken = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spoken.count >= 8 else { return line }
        let prompt = """
        Rewrite this \(to) dubbing line as normal spoken \(to).
        Fix grammar. Do not translate word for word.
        "rent it out very expensive" is wrong; say "rent it out for a lot of money".
        "it's not for me" is wrong when the person means it is not their fault; say "it's not my fault".
        Keep every fact. Do not add facts. Do not explain.
        Reply with only the spoken line.
        Meaning: \(source)
        Line: \(spoken)
        """
        guard let answer = await ask(prompt) else { return polish(source: source, line: line) }
        let clean = spokenOnly(answer)
        guard words(clean) >= max(2, Int(Double(words(spoken)) * 0.6)) else { return polish(source: source, line: line) }
        guard fits(clean, near: spoken) else { return polish(source: source, line: line) }
        return polish(source: source, line: clean)
    }

    /// Repairs the French calques every on-device engine keeps choosing.
    private static func polish(source: String, line: String) -> String {
        var text = line
        let folded = source.folding(options: .diacriticInsensitive, locale: Locale(identifier: "fr")).lowercased()
        if folded.contains("cher"),
           let regex = try? NSRegularExpression(pattern: #"(?i)\brent(?:\s+it(?:\s+out)?)?\s+very,?\s+very\s+expensive\b"#) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "rent it out for a lot of money")
        }
        if folded.contains("pas pour moi") {
            text = text.replacingOccurrences(of: "it's not for me", with: "it's not my fault", options: .caseInsensitive)
            text = text.replacingOccurrences(of: "it is not for me", with: "it's not my fault", options: .caseInsensitive)
        }
        return text
    }

    private static func spokenOnly(_ answer: String) -> String {
        let banned = ["PEOPLE", "MERGE", "RESET", "NONE", "ID "]
        for raw in answer.split(separator: "\n") {
            var line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.contains("|") else { continue }
            let upper = line.uppercased()
            if banned.contains(where: { upper.contains($0) }) { continue }
            if line.hasPrefix("\"") || line.hasPrefix("«") { line.removeFirst() }
            if line.hasSuffix("\"") || line.hasSuffix("»") { line.removeLast() }
            return line.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private static func fits(_ line: String, near source: String) -> Bool {
        let count = words(line)
        let original = words(source)
        guard count >= 1, !line.contains("|") else { return false }
        if original >= 6, count < max(2, original / 3) { return false }
        if original >= 4, count > original * 3 { return false }
        return true
    }

    private static func words(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    private static func alike(_ left: String, _ right: String) -> Bool {
        let a = tokens(left)
        let b = tokens(right)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let shared = a.intersection(b).count
        return Double(shared) / Double(max(a.count, b.count)) > 0.82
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
                print("[Mimika] apple rewrite refused: \(error.localizedDescription)")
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
