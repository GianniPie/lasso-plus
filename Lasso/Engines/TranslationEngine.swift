import Foundation

/// Which engine translates the in-place overlay.
///
/// - `apple`: Apple's Translation framework, on-device (the original behaviour, and the default).
/// - `google`: Google Cloud Translation with the user's own API key: the engine behind Google
///   Translate, a dedicated translation model that answers a whole screen in a fraction of a second.
/// - `model`: the user's language model only (the "Better translation" pass becomes the translation).
///
/// Whatever the engine, Apple's on-device translation can still be painted first as a quick preview
/// (`AppleQuickPreview`), and the AI pass can still improve the result (`LLMTranslation.Mode`).
enum TranslationEngine: String, CaseIterable, Identifiable, Sendable {
    case apple, google, model

    static let key = "translation.engine"

    static var current: TranslationEngine {
        TranslationEngine(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .apple
    }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .apple: "Apple (on device)"
        case .google: "Google Translate"
        case .model: "AI model"
        }
    }

    /// The name on the overlay's language bar.
    var shortLabel: String {
        switch self {
        case .apple: "On-device"
        case .google: "Google"
        case .model: "AI"
        }
    }
}

/// Apple's on-device translation painted first, then replaced by the chosen engine's. Off by default,
/// and only used with Google or the AI model as the engine. It only runs for language pairs already
/// downloaded on this Mac, so it never brings up macOS's download prompt.
enum AppleQuickPreview {
    static let key = "translation.applePreview"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

/// What the overlay shows for a block, given each engine's result, best first (AI, Google, Apple).
enum TranslationDisplay {
    /// The first non-empty result. A result that only gives back the original text (a model echoing
    /// its input) never replaces a real translation another engine already produced: the block keeps
    /// showing that translation instead of flashing back to the original.
    static func text(original: String, layers: [String?]) -> String? {
        let filled = layers.compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let best = filled.first else { return nil }
        let source = normalized(original)
        if normalized(best) == source,
           let translated = filled.dropFirst().first(where: { normalized($0) != source }) {
            return translated
        }
        return best
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

// MARK: - Google Cloud Translation

/// Google Cloud Translation, Basic edition (v2): the same engine as Google Translate, called with the
/// user's own API key (Keychain account `keychainAccount`). Plain text in, plain text out
/// (`format: text`, so no HTML entities come back).
enum GoogleTranslate {
    static let keychainAccount = "googleTranslate.apiKey"
    static let endpoint = URL(string: "https://translation.googleapis.com/language/translate/v2")!

    /// Google allows 128 segments per request and recommends keeping a request to a few thousand
    /// characters; smaller requests also come back sooner, so the first plates paint sooner.
    static let maxSegments = 100
    static let maxCharacters = 5_000
    /// Requests in flight at once for a large selection.
    static let maxConcurrentRequests = 4

    static var apiKey: String { Keychain.get(keychainAccount) ?? "" }

    /// Google's code for a language. Chinese needs its script ("zh-TW" / "zh-CN"); Filipino and Hebrew
    /// go by their older codes in v2.
    static func code(for language: Locale.Language) -> String {
        let base = TranslationPlan.base(language)
        switch base {
        case "zh":
            let script = language.script?.identifier
                ?? Locale.Language(identifier: language.maximalIdentifier).script?.identifier
            return script == "Hant" ? "zh-TW" : "zh-CN"
        case "fil": return "tl"
        case "he": return "iw"
        case "nb", "nn": return "no"
        default: return base
        }
    }

    /// One text to translate and every block that shares it (identical texts are sent once).
    struct Request: Equatable, Sendable {
        let text: String
        let ids: [UUID]
    }

    /// Requests in first-seen order, split into batches of at most `maxSegments` texts and
    /// `maxCharacters` characters (a single longer text goes alone).
    static func plan(_ blocks: [TextBlock], maxSegments: Int = maxSegments,
                     maxCharacters: Int = maxCharacters) -> [[Request]] {
        var ids: [String: [UUID]] = [:]
        var order: [String] = []
        for block in blocks {
            if ids[block.text] == nil { order.append(block.text) }
            ids[block.text, default: []].append(block.id)
        }
        var batches: [[Request]] = []
        var current: [Request] = []
        var size = 0
        for text in order {
            if !current.isEmpty, current.count >= maxSegments || size + text.count > maxCharacters {
                batches.append(current)
                current = []
                size = 0
            }
            current.append(Request(text: text, ids: ids[text] ?? []))
            size += text.count
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    static func body(texts: [String], target: String, source: String?) -> Data {
        var object: [String: Any] = ["q": texts, "target": target, "format": "text"]
        if let source { object["source"] = source }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func request(texts: [String], target: String, source: String?, apiKey: String) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        request.httpBody = body(texts: texts, target: target, source: source)
        return request
    }

    enum Failure: LocalizedError, Equatable {
        case noKey
        case localOnly
        case http(status: Int, message: String)
        case malformed
        case countMismatch(expected: Int, got: Int)

        var errorDescription: String? {
            switch self {
            case .noKey:
                "Add your Google Cloud API key in Settings ▸ General ▸ Translation."
            case .localOnly:
                "Local-only mode is on, so nothing is sent to Google."
            case .http(let status, let message):
                message.isEmpty ? "Google Translate answered HTTP \(status)." : "Google Translate: \(message)"
            case .malformed:
                "Google Translate sent an answer Lasso couldn't read."
            case .countMismatch(let expected, let got):
                "Google Translate returned \(got) translations for \(expected) texts."
            }
        }
    }

    /// The translations, in the order the texts were sent.
    static func parse(_ data: Data, status: Int, expected: Int) throws -> [String] {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status) else {
            let error = object?["error"] as? [String: Any]
            throw Failure.http(status: status, message: (error?["message"] as? String) ?? "")
        }
        guard let payload = object?["data"] as? [String: Any],
              let translations = payload["translations"] as? [[String: Any]] else { throw Failure.malformed }
        let texts = translations.map { ($0["translatedText"] as? String) ?? "" }
        guard texts.count == expected else { throw Failure.countMismatch(expected: expected, got: texts.count) }
        return texts
    }
}

/// Runs Google translation over blocks. The transport is injected so tests never reach the network.
struct GoogleTranslator: Sendable {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    let send: Send

    static let live = GoogleTranslator { request in
        try await URLSession.shared.data(for: request)
    }

    /// Translate `blocks` into `target` (a Google code), calling `apply` with every block id that
    /// shares a translation as each request comes back. `source` nil lets Google detect the language
    /// of each text. Throws the first failed request's error; whatever arrived before it was applied.
    func translate(_ blocks: [TextBlock], target: String, source: String?, apiKey: String,
                   apply: @escaping @Sendable ([UUID], String) async -> Void) async throws {
        guard !apiKey.isEmpty else { throw GoogleTranslate.Failure.noKey }
        let batches = GoogleTranslate.plan(blocks)
        guard !batches.isEmpty else { return }
        let send = self.send
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            func addNext() {
                guard next < batches.count else { return }
                let batch = batches[next]
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    let request = GoogleTranslate.request(texts: batch.map(\.text), target: target,
                                                          source: source, apiKey: apiKey)
                    let (data, response) = try await send(request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let texts = try GoogleTranslate.parse(data, status: status, expected: batch.count)
                    for (request, text) in zip(batch, texts) {
                        try Task.checkCancellation()
                        await apply(request.ids, text)
                    }
                }
            }
            for _ in 0..<min(GoogleTranslate.maxConcurrentRequests, batches.count) { addNext() }
            while try await group.next() != nil { addNext() }
        }
    }
}
