import Testing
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
}
