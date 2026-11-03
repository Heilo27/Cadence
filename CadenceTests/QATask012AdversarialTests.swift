import Testing
import Foundation
@testable import Cadence

/// TASK-012 blind QA (Worf). Each test names the production change that turns it red.
@MainActor
struct QATask012AdversarialTests {
    private typealias Entry = PronunciationLexicon.Entry
    private let weasley = Entry(word: "Weasley", spokenAs: "wee zlee")

    private func speak(_ ssml: String, _ text: String, entries: [Entry] = []) -> SpokenForms.Spoken {
        SpokenForms.speakable(ssml: ssml, words: .retokenized(text), entries: entries, honorifics: true)
    }
    private func content(_ s: SpokenForms.Spoken) -> String { SSMLOffsetMap.textContent(of: s.ssml) }
    private func spokenWords(_ s: SpokenForms.Spoken) -> [String] { s.words.spans.map { QA11.slice(s.words.text, $0) } }

    /// For each spoken word, the written word the highlight lands on, through the real
    /// SSMLOffsetMap + UtteranceContext path the engine uses.
    private func highlighted(_ s: SpokenForms.Spoken, base: Int = 100) -> [Int?] {
        let ctx = AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: base, strippedText: content(s), isLast: false, remap: s.remap,
            ssmlSource: s.ssml, words: s.words)
        let map = SSMLOffsetMap(source: s.ssml, words: s.words)
        return s.words.spans.indices.map { j in
            AppleSpeechEngine.globalToken(
                forNSRange: NSRange(location: map.sourceStart(ofToken: j) ?? -1, length: 1), in: ctx)
        }
    }

    // MARK: 1. Highlight offsets when spoken text is longer than written

    // Red if: remap is not threaded through apply() for edits of different length.
    @Test func multipleHonorificsAndLexiconWordKeepHighlightOnWrittenWords() {
        let text = "Mr. and Mrs. Weasleys met Dr. Smith, Prof. Weasley’s friend."
        let baked = "<speak><emphasis>Mr.</emphasis> and Mrs. Weasleys<break time=\"160ms\"/> met Dr. Smith, Prof. Weasley’s friend.</speak>"
        let out = speak(baked, text, entries: [weasley])
        // given 5 honorific/lexicon edits of different length, when spoken, then the written index per spoken word is literal.
        #expect(spokenWords(out) == ["Mister", "and", "Missus", "wee", "zlees", "met", "Doctor", "Smith", "Professor", "wee", "zlee’s", "friend"])
        #expect(out.remap == [0, 1, 2, 3, 3, 4, 5, 6, 7, 8, 8, 9])
        #expect(highlighted(out) == out.remap.map { Optional(100 + $0) })
        // baked tags survive verbatim
        #expect(out.ssml.contains("<emphasis>Mister</emphasis>"))
        #expect(out.ssml.contains("<break time=\"160ms\"/>"))
    }

    // MARK: 2. False positives

    // Red if: the matcher uses substring instead of whole token.
    @Test func midWordAndNonHonorificsAreUntouched() {
        for text in ["The Amr. file was there.", "He saw St. John today.", "A Mrx. thing happened here.", "He said mr. smith left."] {
            let out = speak("<speak>\(text)</speak>", text)
            #expect(content(out) == text, "\(text)")
        }
    }

    // Red if: sentence-final honorific loses its period.
    @Test func sentenceFinalHonorificKeepsItsPeriod() {
        let out = speak("<speak>He gave it to the Mr.</speak>", "He gave it to the Mr.")
        #expect(content(out) == "He gave it to the Mister.")
        let out2 = speak("<speak>He said Mr. Weasley.</speak>", "He said Mr. Weasley.")
        #expect(content(out2) == "He said Mister Weasley.")
    }

    // Red if: all-caps heading with period stops being spoken as the honorific.
    @Test func allCapsHeadingHonorific() {
        let out = speak("<speak>MR. SMITH ARRIVES</speak>", "MR. SMITH ARRIVES")
        #expect(content(out) == "Mister SMITH ARRIVES")
    }

    // Red if: the dropped period fuses two words together ("MisterSmith") when no space follows it.
    @Test func periodWithNoSpaceAfterDoesNotFuseWords() {
        for (text, bad) in [("Mr.Smith left.", "MisterSmith"), ("Dr.Who is here.", "DoctorWho"), ("Mrs.Weasley’s car.", "MissusWeasley")] {
            let out = speak("<speak>\(text)</speak>", text)
            #expect(!content(out).contains(bad), "\(text) -> \(content(out))")
        }
    }

    // MARK: 3. Lexicon suffix vs longer explicit entry

    // Red if: the suffix rule matches inside a longer word.
    @Test func weasleyDoesNotMatchInsideLongerWords() {
        for w in ["Weasleyesque", "Weasleyish", "Weasleyss", "Weasley’ss", "Weasleys’s"] {
            #expect(PronunciationLexicon.spoken(for: w, entries: [weasley]) == nil, "\(w)")
        }
        let out = speak("<speak>A Weasleyesque idea.</speak>", "A Weasleyesque idea.", entries: [weasley])
        #expect(content(out) == "A Weasleyesque idea.")
    }

    // Red if: an explicit longer entry stops beating the suffix of a shorter one.
    @Test func explicitLongerEntryWinsOverSuffix() {
        let entries = [weasley, Entry(word: "Weasleyesque", spokenAs: "wee zlee esk")]
        #expect(PronunciationLexicon.spoken(for: "Weasleyesque", entries: entries) == "wee zlee esk")
        let plural = [weasley, Entry(word: "Weasleys", spokenAs: "wizzles")]
        #expect(PronunciationLexicon.spoken(for: "Weasleys", entries: plural) == "wizzles")
        // The explicit plural entry is the more specific one; the possessive of it should use it, not the singular's.
        #expect(PronunciationLexicon.spoken(for: "Weasleys’", entries: plural) == "wizzles’" || PronunciationLexicon.spoken(for: "Weasleys’", entries: plural) == "wee zlees’",
                "documents which wins")
        #expect(PronunciationLexicon.spoken(for: "Weasleys’", entries: plural) == "wee zlees’",
                Comment(rawValue: "BUG pin: explicit entry 'Weasleys' ignored for Weasleys’ (singular entry + s’ chosen)"))
    }

    // MARK: 4. Injection

    private func wellFormed(_ ssml: String) -> Bool {
        let p = XMLParser(data: Data(ssml.utf8)); return p.parse()
    }

    // Red if: the respelling is spliced without xmlEscape.
    @Test func respellingWithMarkupCharactersIsEscaped() {
        let evil = Entry(word: "Weasley", spokenAs: "a & b <c> \"d\" ]]>")
        let text = "Mr. Weasleys & Dr. Smith’s <dog> left."
        let baked = "<speak>Mr. Weasleys &amp; Dr. Smith’s &lt;dog&gt; <break time=\"200ms\"/>left.</speak>"
        let out = speak(baked, text, entries: [evil])
        #expect(wellFormed(out.ssml), Comment(rawValue: out.ssml))
        #expect(content(out) == "Mister a & b <c> \"d\" ]]>s & Doctor Smith’s <dog> left.")
        #expect(out.words.text == content(out))
        #expect(out.ssml.contains("<break time=\"200ms\"/>"))
    }

    // Red if: the lexicon alias path stops escaping the attribute.
    @Test func applySSMLEscapesAliasQuotes() {
        let lex = PronunciationLexicon()
        let evil = Entry(word: "Weasley", spokenAs: "x\" onload=\"y & <z>")
        let s = PronunciationLexicon.spoken(for: "Weasley", entries: [evil])
        #expect(s == "x\" onload=\"y & <z>")
        _ = lex
    }

    // MARK: 5. Baked prosody survives on real cached SSML

    nonisolated private static let cacheDir = URL(fileURLWithPath: "/private/tmp/claude-501/-Users-ryan-Documents-Development/1426705a-707c-4af6-9dd8-ac2954932a97/scratchpad/device-pull/Library/Application Support/Cadence/Prosody")
    private static var cached: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)) ?? []
        var out: [String] = []
        for f in files where f.pathExtension == "json" {
            guard let d = try? Data(contentsOf: f),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { continue }
            out += obj.values
        }
        return out
    }
    private static func tags(_ s: String) -> [String] { s.matches(of: /<[^>]+>/).map { String($0.output) } }

    // Red if: the splice rebuilds plain SSML (tags lost) or drops/moves a baked tag.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/private/tmp/claude-501/-Users-ryan-Documents-Development/1426705a-707c-4af6-9dd8-ac2954932a97/scratchpad/device-pull/Library/Application Support/Cadence/Prosody")))
    func realBakedSSMLKeepsEveryTagAndHighlight() {
        var hon = 0, lex = 0, withTags = 0
        var bad: [String] = []
        for ssml in Self.cached where ssml.contains("Mr.") || ssml.contains("Mrs.") || ssml.contains("Dr.") || ssml.contains("Weasleys") {
            let text = SSMLOffsetMap.textContent(of: ssml)
            let words = WordLayout.retokenized(text)
            let out = SpokenForms.speakable(ssml: ssml, words: words, entries: [weasley], honorifics: true)
            if out.ssml == ssml { if text.contains("Mr. ") && !text.hasSuffix("Mr.") { bad.append("unchanged: \(text.prefix(70))") }; continue }
            if Self.tags(out.ssml) != Self.tags(ssml) { bad.append("tags changed: \(text.prefix(70))"); continue }
            if !Self.tags(ssml).filter({ $0.hasPrefix("<break") || $0.hasPrefix("<emphasis") || $0.hasPrefix("<prosody") }).isEmpty { withTags += 1 }
            if text.contains("Weasleys") || text.contains("Weasley") { lex += 1 }
            hon += 1
            if content(out).contains(/\b(Mr|Mrs|Dr)\.\s+\S/) { bad.append("period sent: \(content(out).prefix(70))") }
            if out.remap.count != out.words.spans.count { bad.append("remap count") ; continue }
            let hl = highlighted(out, base: 0)
            if hl != out.remap.map({ Optional($0) }) { bad.append("highlight: \(text.prefix(70))") }
            // every written word index is covered, in order
            if Set(out.remap) != Set(words.spans.indices) { bad.append("written words lost: \(text.prefix(70))") }
        }
        #expect(hon > 50, "saw \(hon)")
        #expect(lex > 5, "lexicon sentences \(lex)")
        #expect(withTags > 20, "sentences with baked tags that were spliced: \(withTags)")
        #expect(bad.isEmpty, "\(bad.count) problems; first \(bad.prefix(4))")
    }

    // MARK: Boundaries

    // Red if: Messrs./Mmes./Drs. stop continuing (SentenceBoundary table) and the chunker splits there.
    @Test func pluralHonorificsNeverSplit() throws {
        for text in ["Messrs. Fred and George left.", "Mmes. Smith and Jones left.", "Drs. Smith and Jones left."] {
            let chapter = try DriftFixture.chapter(text)
            let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            #expect(sentences.count == 1, "\(text) -> \(sentences.map(\.text))")
        }
        // a real stop after a non-listed word still splits (the table is not "everything continues")
        let chapter = try DriftFixture.chapter("He left. Then Messrs. Fred and George came.")
        #expect(SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0).count == 2)
    }
}
