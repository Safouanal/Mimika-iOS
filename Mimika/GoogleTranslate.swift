import Foundation
import MLKitTranslate

/// On-device Google translation. The spoken line stays on the phone.
/// One translator is kept per language pair so the model is not reloaded every line.
@MainActor
enum GoogleTranslate {
    private static var cachedKey = ""
    private static var cached: Translator?

    static func line(_ text: String, from: String, to: String) async -> String? {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spoken.count >= 2, let source = language(from), let target = language(to), source != target else { return nil }
        let key = "\(from.lowercased())->\(to.lowercased())"
        let translator: Translator
        if cachedKey == key, let cached {
            translator = cached
        } else {
            let created = Translator.translator(options: TranslatorOptions(sourceLanguage: source, targetLanguage: target))
            let ready = await withCheckedContinuation { continuation in
                created.downloadModelIfNeeded { error in
                    continuation.resume(returning: error == nil)
                }
            }
            guard ready else { return nil }
            cachedKey = key
            cached = created
            translator = created
        }
        let translated = await withCheckedContinuation { continuation in
            translator.translate(spoken) { result, error in
                continuation.resume(returning: error == nil ? result : nil)
            }
        }
        let clean = translated?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !clean.isEmpty else { return nil }
        return clean
    }

    private static func language(_ name: String) -> TranslateLanguage? {
        switch name.lowercased() {
        case "fr", "french", "français": .french
        case "en", "english", "anglais": .english
        case "de", "german", "deutsch", "allemand": .german
        case "es", "spanish", "español", "espagnol": .spanish
        case "it", "italian", "italiano", "italien": .italian
        default: nil
        }
    }
}
