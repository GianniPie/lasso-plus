import Testing
import Foundation
@testable import Lasso

/// Google Cloud Translation as an engine, and the rule that a block never flashes back to its original.
struct TranslationEngineTests {

    private func block(_ text: String) -> TextBlock {
        TextBlock(id: UUID(), lineIDs: [], text: text, frame: .zero, language: nil)
    }

    // MARK: Language codes

    @Test func googleCodes() {
        #expect(GoogleTranslate.code(for: Locale.Language(identifier: "it")) == "it")
        #expect(GoogleTranslate.code(for: Locale.Language(identifier: "en-US")) == "en")
        #expect(GoogleTranslate.code(for: Locale.Language(identifier: "zh-Hant")) == "zh-TW")
        #expect(GoogleTranslate.code(for: Locale.Language(identifier: "zh-Hans")) == "zh-CN")
        #expect(GoogleTranslate.code(for: Locale.Language(identifier: "fil")) == "tl")
        #expect(GoogleTranslate.code(for: Locale.Language(identifier: "th")) == "th")
    }

    // MARK: Batching

    @Test func identicalTextsAreSentOnce() {
        let a = block("Hello"), b = block("World"), c = block("Hello")
        let batches = GoogleTranslate.plan([a, b, c])
        #expect(batches.count == 1)
        #expect(batches[0].map(\.text) == ["Hello", "World"])
        #expect(batches[0][0].ids == [a.id, c.id])
    }

    @Test func batchesRespectSegmentAndCharacterLimits() {
        let blocks = (0..<7).map { block("text \($0)") }
        #expect(GoogleTranslate.plan(blocks, maxSegments: 3).map(\.count) == [3, 3, 1])

        let long = [block(String(repeating: "a", count: 40)), block(String(repeating: "b", count: 40)),
                    block(String(repeating: "c", count: 100))]
        // 40 + 40 fit in 90; the 100-character text is longer than the limit and goes alone.
        #expect(GoogleTranslate.plan(long, maxCharacters: 90).map(\.count) == [2, 1])
    }

    // MARK: Wire format

    @Test func requestBodyAsksForPlainText() throws {
        let data = GoogleTranslate.body(texts: ["Hi", "there"], target: "it", source: nil)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["q"] as? [String] == ["Hi", "there"])
        #expect(object["target"] as? String == "it")
        #expect(object["format"] as? String == "text")
        #expect(object["source"] == nil)

        let withSource = GoogleTranslate.body(texts: ["Hi"], target: "it", source: "en")
        let sourced = try #require(try JSONSerialization.jsonObject(with: withSource) as? [String: Any])
        #expect(sourced["source"] as? String == "en")
    }

    @Test func requestCarriesTheKeyInAHeader() {
        let request = GoogleTranslate.request(texts: ["Hi"], target: "it", source: nil, apiKey: "KEY")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Goog-Api-Key") == "KEY")
        #expect(request.url?.query == nil)   // never in the URL
    }

    @Test func parsesTranslationsInOrder() throws {
        let json = #"{"data":{"translations":[{"translatedText":"Ciao","detectedSourceLanguage":"en"},{"translatedText":"mondo"}]}}"#
        let texts = try GoogleTranslate.parse(Data(json.utf8), status: 200, expected: 2)
        #expect(texts == ["Ciao", "mondo"])
    }

    @Test func surfacesGooglesErrorMessage() {
        let json = #"{"error":{"code":403,"message":"Cloud Translation API has not been used in project 123 before or it is disabled."}}"#
        #expect(throws: GoogleTranslate.Failure.http(status: 403, message: "Cloud Translation API has not been used in project 123 before or it is disabled.")) {
            try GoogleTranslate.parse(Data(json.utf8), status: 403, expected: 1)
        }
    }

    @Test func rejectsAShortAnswer() {
        let json = #"{"data":{"translations":[{"translatedText":"Ciao"}]}}"#
        #expect(throws: GoogleTranslate.Failure.countMismatch(expected: 2, got: 1)) {
            try GoogleTranslate.parse(Data(json.utf8), status: 200, expected: 2)
        }
    }

    // MARK: Translator

    /// Collects what the translator applies, from any task.
    private actor Applied {
        var texts: [UUID: String] = [:]
        func set(_ ids: [UUID], _ text: String) { for id in ids { texts[id] = text } }
    }

    /// A fake Google: "translates" by upper-casing, after checking the request.
    private static let fakeGoogle = GoogleTranslator { request in
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let texts = body?["q"] as? [String] ?? []
        let translations = texts.map { ["translatedText": $0.uppercased()] }
        let data = try JSONSerialization.data(withJSONObject: ["data": ["translations": translations]])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }

    @Test func translatorAppliesEveryBlockIncludingDuplicates() async throws {
        let a = block("hello"), b = block("world"), c = block("hello")
        let applied = Applied()
        try await Self.fakeGoogle.translate([a, b, c], target: "it", source: nil, apiKey: "KEY") { ids, text in
            await applied.set(ids, text)
        }
        let texts = await applied.texts
        #expect(texts == [a.id: "HELLO", b.id: "WORLD", c.id: "HELLO"])
    }

    @Test func translatorNeedsAKey() async {
        await #expect(throws: GoogleTranslate.Failure.noKey) {
            try await Self.fakeGoogle.translate([block("hi")], target: "it", source: nil, apiKey: "") { _, _ in }
        }
    }

    @Test func translatorPassesGoogleErrorsOn() async {
        let failing = GoogleTranslator { request in
            let data = Data(#"{"error":{"code":400,"message":"API key not valid."}}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: GoogleTranslate.Failure.http(status: 400, message: "API key not valid.")) {
            try await failing.translate([block("hi")], target: "it", source: nil, apiKey: "BAD") { _, _ in }
        }
    }

    // MARK: What a block shows

    @Test func bestEngineWins() {
        #expect(TranslationDisplay.text(original: "Hello", layers: ["Salve", "Ciao", nil]) == "Salve")
        #expect(TranslationDisplay.text(original: "Hello", layers: [nil, "Ciao", "Buongiorno"]) == "Ciao")
        #expect(TranslationDisplay.text(original: "Hello", layers: [nil, nil, nil]) == nil)
    }

    @Test func emptyResultsAreSkipped() {
        #expect(TranslationDisplay.text(original: "Hello", layers: ["  ", nil, "Ciao"]) == "Ciao")
    }

    /// The flash this fixes: a later engine that only repeats the original must not replace the
    /// translation already on screen.
    @Test func anEchoOfTheOriginalNeverReplacesATranslation() {
        #expect(TranslationDisplay.text(original: "Good morning", layers: ["good  morning", nil, "Buongiorno"]) == "Buongiorno")
        // With nothing better, a result equal to the original is still shown (a name, "OK").
        #expect(TranslationDisplay.text(original: "OK", layers: ["OK", nil, nil]) == "OK")
    }

    @Test func engineSettingDefaultsToApple() {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: TranslationEngine.key)
        defer { defaults.set(saved, forKey: TranslationEngine.key) }
        defaults.removeObject(forKey: TranslationEngine.key)
        #expect(TranslationEngine.current == .apple)
        defaults.set("google", forKey: TranslationEngine.key)
        #expect(TranslationEngine.current == .google)
    }
}

/// The pronunciation line in the side-by-side view.
struct RomanizationTests {
    @Test func chineseBecomesPinyinWithTones() {
        let pinyin = Romanization.latin("你好", language: Locale.Language(identifier: "zh-Hans"))
        #expect(pinyin == "nǐ hǎo")
    }

    @Test func japaneseBecomesRomaji() throws {
        let romaji = try #require(Romanization.latin("ありがとう", language: Locale.Language(identifier: "ja")))
        #expect(romaji.lowercased().contains("arigatou") || romaji.lowercased().contains("arigatō"))
    }

    @Test func otherScriptsAreTransliterated() {
        #expect(Romanization.latin("привет", language: nil) == "privet")
        #expect(Romanization.latin("안녕", language: nil) != nil)
        #expect(Romanization.latin("สวัสดี", language: nil) != nil)
    }

    @Test func latinTextGetsNone() {
        #expect(Romanization.latin("Hello, world! 123", language: nil) == nil)
        #expect(Romanization.latin("Xin chào Việt Nam", language: nil) == nil)
        #expect(Romanization.latin("—, 1.5 %", language: nil) == nil)
    }
}
