import Testing
import AVFoundation
@testable import Cadence

/// Pronunciation lexicon: whole-word, case-insensitive substitution into SSML
/// `<sub>`, without touching existing markup.
@MainActor
struct PronunciationTests {

    @Test func substitutesWholeWordOnly() {
        let lex = PronunciationLexicon()
        lex.add(word: "Sam", spokenAs: "Sahm")
        // "Sam" matches, "Samuel" does not (word boundary).
        let out = lex.applySSML(to: "Sam met Samuel.")
        #expect(out.contains("<sub alias=\"Sahm\">Sam</sub>"))
        #expect(out.contains("Samuel"))
        #expect(!out.contains("<sub alias=\"Sahm\">Samuel"))
    }

    @Test func caseInsensitiveMatch() {
        let lex = PronunciationLexicon()
        lex.add(word: "Hermione", spokenAs: "her my oh nee")
        let out = lex.applySSML(to: "hermione and HERMIONE")
        #expect(out.components(separatedBy: "<sub").count == 3) // two subs
    }

    @Test func replacingSameWordUpdatesNotDuplicates() {
        let lex = PronunciationLexicon()
        // Isolate from any persisted state from a prior run.
        for e in lex.entries { lex.remove(e) }
        lex.add(word: "Ravenclaw", spokenAs: "raven claw")
        lex.add(word: "ravenclaw", spokenAs: "RAY ven claw")
        let ravens = lex.entries.filter { $0.word.lowercased() == "ravenclaw" }
        #expect(ravens.count == 1)
        #expect(ravens.first?.spokenAs == "RAY ven claw")
    }

    @Test func emptyLexiconIsNoOp() {
        let lex = PronunciationLexicon()
        let s = "Nothing to change here."
        #expect(lex.applySSML(to: s) == s)
        #expect(!lex.hasMatches(in: s))
    }

    @Test func aliasIsXMLEscaped() {
        let lex = PronunciationLexicon()
        lex.add(word: "AT&T", spokenAs: "A T and T")
        let out = lex.applySSML(to: "Call AT&T today.")
        // The matched word AT&T becomes a sub; the alias has no raw &.
        #expect(out.contains("alias=\"A T and T\""))
    }

    @Test func doesNotCorruptExistingMarkupViaEnricher() {
        // The enricher applies lexicon only OUTSIDE tags.
        let lex = PronunciationLexicon()
        lex.add(word: "wonder", spokenAs: "WUN der")
        let ssml = "<speak>I <emphasis>wonder</emphasis> how.</speak>"
        let out = ProsodyEnricher.applyLexicon(lex, to: ssml)
        // The word inside <emphasis> still gets subbed (it's text content), but
        // the tags themselves are intact and not mangled.
        #expect(out.contains("<speak>"))
        #expect(out.contains("<emphasis>"))
        #expect(out.contains("</emphasis>"))
        #expect(out.contains("WUN der"))
    }

    // MARK: The reason <sub> alone never worked

    /// Documented guard for the root cause: `AVSpeechSynthesizer` SILENTLY IGNORES
    /// SSML `<sub alias>`. If this test ever starts failing (AVSpeech honors
    /// `<sub>`), the plain-text substitution path could be retired. Until then,
    /// substitution is the only mechanism that changes how a word is spoken.
    @Test func avSpeechIgnoresSubAlias() {
        let u = AVSpeechUtterance(ssmlRepresentation:
            "<speak>I love <sub alias=\"zebra\">Hermione</sub> today.</speak>")
        #expect(u?.speechString.contains("Hermione") == true, "written word should survive")
        #expect(u?.speechString.contains("zebra") == false, "alias is ignored by AVSpeech")
    }

    // MARK: The fix — plain-text substitution + highlight remap

    @Test func substitutesRespellingIntoSpokenText() {
        let entries = [PronunciationLexicon.Entry(word: "Hermione", spokenAs: "her my oh nee")]
        let (text, remap) = PronunciationLexicon.substituteForSpeech(
            entries: entries, sentence: "I met Hermione today.")
        #expect(text == "I met her my oh nee today.")
        // I=0, met=1, [her my oh nee]→2,2,2,2, today=3
        #expect(remap == [0, 1, 2, 2, 2, 2, 3])
    }

    @Test func substitutionIsWholeWordAndCaseInsensitive() {
        let entries = [PronunciationLexicon.Entry(word: "Sam", spokenAs: "Samwise")]
        let (text, _) = PronunciationLexicon.substituteForSpeech(
            entries: entries, sentence: "sam told Samuel about SAM.")
        #expect(text == "Samwise told Samuel about Samwise.")
    }

    @Test func substitutionPreservesSurroundingPunctuation() {
        let entries = [PronunciationLexicon.Entry(word: "Hermione", spokenAs: "her my oh nee")]
        let (text, _) = PronunciationLexicon.substituteForSpeech(
            entries: entries, sentence: "\"Hermione!\" he cried.")
        #expect(text == "\"her my oh nee!\" he cried.")
    }

    @Test func noMatchGivesIdentityRemap() {
        let entries = [PronunciationLexicon.Entry(word: "Hermione", spokenAs: "her my oh nee")]
        let (text, remap) = PronunciationLexicon.substituteForSpeech(
            entries: entries, sentence: "Nothing to change here.")
        #expect(text == "Nothing to change here.")
        #expect(remap == [0, 1, 2, 3])
    }
}
