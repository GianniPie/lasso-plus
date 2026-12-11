import Foundation

/// How a text in a non-Latin script is pronounced, written in Latin letters: pinyin with tones for
/// Chinese, romaji for Japanese, and the standard transliteration for Korean, Thai, Russian, Arabic,
/// Greek and the rest. Shown under the text in the translation's side-by-side view.
///
/// Uses the system's own transliteration (ICU's Any-Latin) and, for Japanese, the tokenizer's reading of
/// each word, since a kanji read on its own would come out as Chinese pinyin.
enum Romanization {
    /// The pronunciation of `text`, or nil when it is already in Latin letters (or nothing changes).
    /// `language` is the text's language when known; Japanese is also recognised by its kana.
    static func latin(_ text: String, language: Locale.Language?) -> String? {
        guard needsRomanization(text) else { return nil }
        let isJapanese = (language.map { TranslationPlan.base($0) == "ja" } ?? false) || containsKana(text)
        let result = isJapanese ? japanese(text) : text.applyingTransform(.toLatin, reverse: false)
        guard let result else { return nil }
        let trimmed = result.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !trimmed.isEmpty, trimmed != text else { return nil }
        return trimmed
    }

    /// Whether the text has letters outside the Latin script (punctuation and digits don't count).
    static func needsRomanization(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic && !isLatin($0) }
    }

    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0000...0x024F,      // Basic Latin through Latin Extended-B
             0x1E00...0x1EFF,      // Latin Extended Additional (Vietnamese)
             0x2C60...0x2C7F, 0xA720...0xA7FF, 0xFF21...0xFF5A:   // more Latin, full-width Latin
            return true
        default:
            return false
        }
    }

    private static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    /// Romaji, word by word, from the tokenizer's Latin transcription of each Japanese word.
    private static func japanese(_ text: String) -> String? {
        let string = text as CFString
        let range = CFRange(location: 0, length: CFStringGetLength(string))
        guard let tokenizer = CFStringTokenizerCreate(nil, string, range, kCFStringTokenizerUnitWord,
                                                      Locale(identifier: "ja") as CFLocale) else {
            return text.applyingTransform(.toLatin, reverse: false)
        }
        var words: [String] = []
        var token = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while !token.isEmpty {
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String {
                words.append(latin)
            } else {
                let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                let word = (text as NSString).substring(with: NSRange(location: r.location, length: r.length))
                words.append(word.applyingTransform(.toLatin, reverse: false) ?? word)
            }
            token = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}
