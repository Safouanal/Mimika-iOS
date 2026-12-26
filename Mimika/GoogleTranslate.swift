import Foundation
import MLKitTranslate

/// On-device Google translation. The spoken line stays on the phone.
/// The language model is downloaded once, then reused.
enum GoogleTranslate {
    static func line(_ text: String, from: String, to: String) async -> String? {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spoken.count >= 2, let source = language(from), let target = language(to), source != target else { return nil }
        let translator = Translator.translator(options: TranslatorOptions(sourceLanguage: source, targetLanguage: target))
        let ready = await withCheckedContinuation { continuation in
            translator.downloadModelIfNeeded { error in
                continuation.resume(returning: error == nil)
            }
        }
        guard ready else { return nil }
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
