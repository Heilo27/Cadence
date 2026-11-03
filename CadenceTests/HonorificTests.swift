import Testing
import Foundation
@testable import Cadence

/// TASK-012. Ryan, on device: "some of the Mr. still pause on the period ... weasley is pronounced
/// correctly, but weasleys isnt". Honorifics are spoken as words (the period never reaches the
/// voice), from one table; the pronunciation lexicon covers the suffixed forms of a name.
@MainActor
struct HonorificTests {

    // MARK: The one table

    @Test func tableSpeaksEveryHonorificAsAWord() {
        let table: [(String, String)] = [
            ("Mr", "Mister"), ("Mrs", "Missus"), ("Ms", "Miz"), ("Dr", "Doctor"),
            ("Prof", "Professor"), ("Messrs", "Messieurs"), ("Drs", "Doctors"), ("Mmes", "Mesdames"),
        ]
        for (written, spoken) in table {
            #expect(Honorifics.spokenForm(of: written, periodFollows: true) == spoken, "\(written).")
            #expect(Honorifics.spokenForm(of: written, periodFollows: false) == spoken, "\(written) (no period)")
            #expect(Honorifics.spokenForm(of: written.uppercased(), periodFollows: true) == spoken, "\(written.uppercased()).")
        }
        #expect(Honorifics.spokenForm(of: "St", periodFollows: true) == nil, "St. is Saint or Street")
        #expect(Honorifics.spokenForm(of: "Mister", periodFollows: false) == nil)
    }

    @Test func caseVariantsOnlyMatchWhereTheyCannotBeAnotherWord() {
        #expect(Honorifics.spokenForm(of: "MR", periodFollows: false) == "Mister")
        #expect(Honorifics.spokenForm(of: "MRS", periodFollows: false) == "Missus")
        // "MS" and "DR" with no period are an initialism, a file type, a disease: never an honorific.
        #expect(Honorifics.spokenForm(of: "MS", periodFollows: false) == nil)
        #expect(Honorifics.spokenForm(of: "DR", periodFollows: false) == nil)
        // "DRS" (a racing system) is not an honorific without a period; "MMES." is.
        #expect(Honorifics.spokenForm(of: "DRS", periodFollows: false) == nil)
        #expect(Honorifics.spokenForm(of: "MMES", periodFollows: true) == "Mesdames")
        // "5 ms. later" is milliseconds, not Miz.
        #expect(Honorifics.spokenForm(of: "ms", periodFollows: true) == nil)
        #expect(Honorifics.spokenForm(of: "dr", periodFollows: false) == nil)
    }

    // MARK: After the guard, on top of the baked SSML

    private func speak(_ ssml: String, _ text: String, entries: [PronunciationLexicon.Entry] = [],
                       honorifics: Bool = true) -> SpokenForms.Spoken {
        SpokenForms.speakable(ssml: ssml, words: .retokenized(text), entries: entries, honorifics: honorifics)
    }

    @Test func honorificBecomesAWordAndKeepsTheBakedTags() {
        let text = "\u{201C}Hello,\u{201D} said Mr. Weasley and left."
        let baked = "<speak>\u{201C}Hello,\u{201D} said <emphasis>Mr.</emphasis> Weasley<break time=\"200ms\"/> and left.</speak>"
        let out = speak(baked, text)
        #expect(out.ssml == "<speak>\u{201C}Hello,\u{201D} said <emphasis>Mister</emphasis> Weasley<break time=\"200ms\"/> and left.</speak>")
        let content = SSMLOffsetMap.textContent(of: out.ssml)
        #expect(!content.contains("Mr"))
        #expect(out.words.text == content)
    }

    @Test func aPeriodOutsideTheTagIsDroppedToo() {
        let out = speak("<speak>He met <emphasis>Mrs</emphasis>. Weasley today.</speak>", "He met Mrs. Weasley today.")
        #expect(out.ssml == "<speak>He met <emphasis>Missus</emphasis> Weasley today.</speak>")
    }

    @Test func everyHonorificInOneSentenceIsSpoken() {
        let text = "Mr. and Mrs. Weasley, Dr. Smith, Prof. Snape, Ms. Jones and Messrs. Fred and George."
        let out = speak("<speak>\(text)</speak>", text)
        #expect(out.ssml == "<speak>Mister and Missus Weasley, Doctor Smith, Professor Snape, Miz Jones and Messieurs Fred and George.</speak>")
    }

    @Test func aHonorificWithNoPeriodIsSpokenToo() {
        let out = speak("<speak>Then Mr Weasley and Mrs \u{201C}Weasley\u{201D} came.</speak>", "Then Mr Weasley and Mrs \u{201C}Weasley\u{201D} came.")
        #expect(out.ssml == "<speak>Then Mister Weasley and Missus \u{201C}Weasley\u{201D} came.</speak>")
    }

    @Test func aHonorificAtTheEndOfTheSentenceKeepsItsPeriod() {
        // Nothing follows in this sentence: the period may be the sentence end.
        let out = speak("<speak>She said Dr.</speak>", "She said Dr.")
        #expect(out.ssml == "<speak>She said Doctor.</speak>")
    }

    @Test func noHonorificMeansNoChange() {
        let ssml = "<speak>He met <emphasis>Weasley</emphasis> at noon.</speak>"
        let out = speak(ssml, "He met Weasley at noon.")
        #expect(out.ssml == ssml)
        #expect(out.words == .retokenized("He met Weasley at noon."))
        #expect(out.remap == [0, 1, 2, 3, 4])
    }

    @Test func honorificsCanBeLeftAlone() {
        let ssml = "<speak>He met Mr. Weasley.</speak>"
        #expect(speak(ssml, "He met Mr. Weasley.", honorifics: false).ssml == ssml)
    }

    @Test func speakerNeverGuessesWhenTheWordsDoNotLineUp() {
        // SSML text that drifted from its sentence: untouched rather than spliced at a guess.
        let ssml = "<speak>Something else entirely.</speak>"
        #expect(speak(ssml, "He met Mr. Weasley.").ssml == ssml)
    }

    @Test func aTagInsideTheWordIsNeverSplicedThrough() {
        let ssml = "<speak>He met M<emphasis>r.</emphasis> Weasley.</speak>"
        #expect(speak(ssml, "He met Mr. Weasley.").ssml == ssml)
    }

    @Test func honorificSurvivesAnEscapedBaseText() {
        let text = "Mr. Black & Mrs. White <laughed>."
        let baked = ProsodyBaker.wrap(text)
        let out = speak(baked, text)
        #expect(out.ssml.contains("Mister Black &amp; Missus White &lt;laughed&gt;"))
        #expect(!SSMLOffsetMap.textContent(of: out.ssml).contains("Mr"))
    }

    @Test func honorificSentenceStillGuardsAsTheBakedOne() {
        // The splice runs after the guard and changes only the words it speaks: the tags of the baked
        // SSML are the same tags, in the same order.
        let text = "Well, Mr. Weasley, you may go."
        let baked = "<speak>Well<break time=\"150ms\"/>, <emphasis>Mr.</emphasis> Weasley<break time=\"150ms\"/>, you may go.</speak>"
        let out = speak(baked, text)
        func tags(_ s: String) -> [String] { s.matches(of: /<[^>]+>/).map { String($0.output) } }
        #expect(tags(out.ssml) == tags(baked))
    }

    // MARK: The highlight stays on the written word

    @Test func highlightStaysOnTheWrittenToken() {
        let text = "He met Mr. Weasley at noon."
        let baked = "<speak>He met <emphasis>Mr.</emphasis> Weasley at noon.</speak>"
        let out = speak(baked, text)
        let ctx = AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: 100, strippedText: SSMLOffsetMap.textContent(of: out.ssml), isLast: false,
            remap: out.remap, ssmlSource: out.ssml, words: out.words)
        let ns = out.ssml as NSString
        let written = ["He", "met", "Mr", "Weasley", "at", "noon"]
        let spoken = ["He", "met", "Mister", "Weasley", "at", "noon"]
        for (k, word) in spoken.enumerated() {
            let range = ns.range(of: word)
            #expect(AppleSpeechEngine.globalToken(forNSRange: NSRange(location: range.location, length: 1), in: ctx) == 100 + k,
                    "\(word) should highlight \(written[k])")
        }
    }

    @Test func multiWordRespellingHighlightsTheOneWrittenWord() {
        let entries = [PronunciationLexicon.Entry(word: "Weasley", spokenAs: "wee zlee")]
        let text = "I met Weasley today."
        let out = speak("<speak>I met <emphasis>Weasley</emphasis> today.</speak>", text, entries: entries)
        #expect(out.ssml == "<speak>I met <emphasis>wee zlee</emphasis> today.</speak>")
        #expect(out.remap == [0, 1, 2, 2, 3])
        let ctx = AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: 7, strippedText: SSMLOffsetMap.textContent(of: out.ssml), isLast: false,
            remap: out.remap, ssmlSource: out.ssml, words: out.words)
        let ns = out.ssml as NSString
        for (word, written) in [("wee", 9), ("zlee", 9), ("today", 10), ("met", 8)] {
            let r = ns.range(of: word)
            #expect(AppleSpeechEngine.globalToken(forNSRange: NSRange(location: r.location, length: 1), in: ctx) == written, "\(word)")
        }
    }

    // MARK: A lexicon hit keeps its prosody

    @Test func lexiconSpliceKeepsTheBakedProsody() {
        // The old lexicon path rebuilt the sentence as plain `wrap(text)`, dropping every baked tag.
        let entries = [PronunciationLexicon.Entry(word: "Hermione", spokenAs: "her my oh nee")]
        let baked = "<speak>\u{201C}Look<break time=\"200ms\"/>,\u{201D} said <emphasis>Hermione</emphasis> quietly.</speak>"
        let out = speak(baked, "\u{201C}Look,\u{201D} said Hermione quietly.", entries: entries)
        #expect(out.ssml == "<speak>\u{201C}Look<break time=\"200ms\"/>,\u{201D} said <emphasis>her my oh nee</emphasis> quietly.</speak>")
    }

    @Test func lexiconAndHonorificTogether() {
        let entries = [PronunciationLexicon.Entry(word: "Weasley", spokenAs: "wee zlee")]
        let text = "Mr. Weasleys’ house."
        let out = speak("<speak>Mr. Weasleys’ house.</speak>", text, entries: entries)
        #expect(out.ssml == "<speak>Mister wee zlees’ house.</speak>")
    }

    // MARK: Messrs. Mmes. Drs. never split

    @Test func pluralHonorificsDoNotSplit() {
        for title in ["Messrs.", "Mmes.", "Drs."] {
            let text = "He met \(title) Weasley at noon. It was fine."
            let s = SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: 0)
            #expect(s.count == 2, "\(title) split the sentence")
            #expect(s.first?.text.contains("\(title) Weasley") == true)
        }
    }

    @Test func pluralHonorificsAreSpokenAsWordsWithoutTheirPeriod() {
        let out = speak("<speak>Drs. Smith and Mmes. Jones met.</speak>", "Drs. Smith and Mmes. Jones met.")
        #expect(out.ssml == "<speak>Doctors Smith and Mesdames Jones met.</speak>")
    }

    // MARK: A pronunciation entry can override an honorific (all of them: it cannot tell Dr. from Drive)

    @Test func aLexiconEntryForAnHonorificReplacesEveryUseOfIt() {
        let entries = [PronunciationLexicon.Entry(word: "Dr", spokenAs: "Drive")]
        let r = SpokenForms.plain(layout: .retokenized("Dr. Smith lives on Elm Dr. today."), entries: entries, honorifics: true)
        // The entry wins over "Doctor" everywhere, and its period is kept (only an honorific drops it).
        #expect(r.text == "Drive. Smith lives on Elm Drive. today.")
    }

    // MARK: The lexicon covers suffixed forms

    private let weasley = [PronunciationLexicon.Entry(word: "Weasley", spokenAs: "wee zlee")]

    @Test func entryCoversPluralAndPossessiveForms() {
        #expect(PronunciationLexicon.spoken(for: "Weasley", entries: weasley) == "wee zlee")
        #expect(PronunciationLexicon.spoken(for: "weasley", entries: weasley) == "wee zlee")
        #expect(PronunciationLexicon.spoken(for: "Weasleys", entries: weasley) == "wee zlees")
        #expect(PronunciationLexicon.spoken(for: "Weasley's", entries: weasley) == "wee zlee's")
        #expect(PronunciationLexicon.spoken(for: "Weasley\u{2019}s", entries: weasley) == "wee zlee\u{2019}s")
        #expect(PronunciationLexicon.spoken(for: "WEASLEYS", entries: weasley) == "wee zleeS")
    }

    @Test func entryDoesNotCoverOtherWords() {
        for word in ["Weasleyish", "Weasleyes", "Weasle", "Weasleyss", "Weasley'd", "Weasley's's", "Sweasley"] {
            #expect(PronunciationLexicon.spoken(for: word, entries: weasley) == nil, "\(word)")
        }
    }

    @Test func aLongerExplicitEntryWinsOverASuffixedShorterOne() {
        let both = weasley + [PronunciationLexicon.Entry(word: "Weasleys", spokenAs: "weez")]
        #expect(PronunciationLexicon.spoken(for: "Weasleys", entries: both) == "weez")
        #expect(PronunciationLexicon.spoken(for: "Weasley", entries: both) == "wee zlee")
        #expect(PronunciationLexicon.spoken(for: "Weasley's", entries: both) == "wee zlee's")
    }

    @Test func aLongerExplicitEntryWinsForThePossessive() {
        let both = weasley + [PronunciationLexicon.Entry(word: "Weasleys", spokenAs: "wizzles")]
        #expect(PronunciationLexicon.spoken(for: "Weasleys\u{2019}", entries: both) == "wizzles\u{2019}")
        #expect(PronunciationLexicon.spoken(for: "Weasleys'", entries: both) == "wizzles'")
        // Without the explicit entry it is still the singular entry plus s'.
        #expect(PronunciationLexicon.spoken(for: "Weasleys\u{2019}", entries: weasley) == "wee zlees\u{2019}")
        // A bare apostrophe after a word that does not end in "s" is not a suffix.
        #expect(PronunciationLexicon.spoken(for: "Weasley'", entries: weasley) == nil)
    }

    @Test func substitutionSpeaksTheSuffixedForms() {
        let (text, remap) = PronunciationLexicon.substituteForSpeech(
            entries: weasley, sentence: "The Weasleys\u{2019} house, Weasley's owl and Weasleys.")
        #expect(text == "The wee zlees\u{2019} house, wee zlee's owl and wee zlees.")
        // The, [wee zlees]->1, house, [wee zlee's]->3, owl, and, [wee zlees]->6
        #expect(remap == [0, 1, 1, 2, 3, 3, 4, 5, 6, 6])
    }

    @Test func applySSMLCoversSuffixedFormsInOnePass() {
        let lex = PronunciationLexicon()
        for e in lex.entries { lex.remove(e) }
        lex.add(word: "Weasley", spokenAs: "wee zlee")
        let out = lex.applySSML(to: "Weasleys and Weasley's and Weasleyish.")
        #expect(out == "<sub alias=\"wee zlees\">Weasleys</sub> and <sub alias=\"wee zlee's\">Weasley's</sub> and Weasleyish.")
        for e in lex.entries { lex.remove(e) }
    }

    @Test func applySSMLNeverRewritesAnAlias() {
        let lex = PronunciationLexicon()
        for e in lex.entries { lex.remove(e) }
        lex.add(word: "Sam", spokenAs: "Sam wise")
        let out = lex.applySSML(to: "Sam met Sam.")
        #expect(out == "<sub alias=\"Sam wise\">Sam</sub> met <sub alias=\"Sam wise\">Sam</sub>.")
        for e in lex.entries { lex.remove(e) }
    }

    // MARK: The HD engine speaks the same words

    @Test func hdTextUsesTheSpokenHonorific() {
        let text = "He met Mr. Weasley and Dr. Smith."
        let plain = SpokenForms.plain(layout: .retokenized(text), entries: [], honorifics: true)
        #expect(plain.text == "He met Mister Weasley and Doctor Smith.")
        #expect(plain.remap == [0, 1, 2, 3, 4, 5, 6])
        #expect(plain.spans.map { QA11.slice(plain.text, $0) } == ["He", "met", "Mister", "Weasley", "and", "Doctor", "Smith"])
        #expect(plain.spokenWords == [2: "Mister", 5: "Doctor"])
    }

    // MARK: Real books: 0 drift

    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func realSentencesKeepTheirHighlightWithHonorificsAndSuffixedNames(url: URL) throws {
        let entries = [
            PronunciationLexicon.Entry(word: "Weasley", spokenAs: "wee zlee"),
            PronunciationLexicon.Entry(word: "Harry", spokenAs: "hair ee"),
        ]
        var bad: [String] = []
        var honorifics = 0, suffixed = 0
        for chapter in try QA11.chapters(url) {
            for (i, s) in SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0).enumerated() {
                let baked = ProsodyEnricher.wrap(s.text)
                let out = SpokenForms.speakable(ssml: baked, words: s.layout, entries: entries, honorifics: true)
                let content = SSMLOffsetMap.textContent(of: out.ssml)
                guard out.words.text == content else { bad.append("\(chapter.title) s\(i) layout text != content"); continue }
                guard out.remap.count == out.words.spans.count else { bad.append("\(chapter.title) s\(i) remap count"); continue }
                let map = SSMLOffsetMap(source: out.ssml, words: out.words)
                let ctx = AppleSpeechEngine.UtteranceContext(
                    baseTokenIndex: s.firstTokenIndex, strippedText: content, isLast: false,
                    remap: out.remap, ssmlSource: out.ssml, words: out.words)
                var prev = 0
                for (j, span) in out.words.spans.enumerated() {
                    let want = out.remap[j]
                    guard want >= prev, want < s.tokenCount else { bad.append("\(chapter.title) s\(i) remap[\(j)]=\(want)"); break }
                    prev = want
                    let written = chapter.words[s.firstTokenIndex + want].text
                    let spoken = QA11.slice(content, span)
                    let lower = written.lowercased()
                    if let h = Honorifics.spoken[lower], spoken == h { honorifics += 1 }
                    else if lower != spoken.lowercased() {
                        if lower.hasPrefix("weasley") || lower == "harry" || lower.hasPrefix("harry") { suffixed += 1 }
                        else { bad.append("\(chapter.title) s\(i) spoken \(spoken.debugDescription) for written \(written.debugDescription)") ; break }
                    }
                    if spoken.hasSuffix(".") { bad.append("\(chapter.title) s\(i) spoken word keeps a period: \(spoken)"); break }
                    let g = AppleSpeechEngine.globalToken(forNSRange: NSRange(location: map.sourceStart(ofToken: j) ?? -1, length: 1), in: ctx)
                    if g != s.firstTokenIndex + want { bad.append("\(chapter.title) s\(i) word \(j): \(String(describing: g)) want \(s.firstTokenIndex + want)"); break }
                }
                // No honorific stem followed by a period survives mid-sentence.
                if content.contains(/\b(Mr|Mrs|Ms|Dr|Prof|Messrs)\.\s+\S/) {
                    bad.append("\(chapter.title) s\(i) still sends an honorific period: \(content.prefix(80))")
                }
            }
        }
        #expect(honorifics > 20, "\(url.lastPathComponent): saw \(honorifics) honorifics")
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) problems; first \(bad.prefix(3))")
        _ = suffixed
    }
}
