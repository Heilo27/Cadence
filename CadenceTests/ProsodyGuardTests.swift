import Testing
@testable import Cadence

/// The safety-critical tests. These prove the enricher can never let the
/// on-device model change an author's words: any reword, addition, or deletion
/// must fail verification, and only pure allowed-markup insertion may pass.
struct ProsodyGuardTests {

    // MARK: Valid annotations (must PASS)

    @Test func acceptsUntouchedText() {
        let s = "The quick brown fox jumps over the lazy dog."
        #expect(ProsodyGuard.isValidAnnotation(original: s, enriched: s))
    }

    @Test func acceptsInsertedBreak() {
        let original = "He paused, then spoke."
        let enriched = "He paused, <break time=\"300ms\"/> then spoke."
        #expect(ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func acceptsEmphasisWrapping() {
        let original = "This was never going to work."
        let enriched = "This was <emphasis level=\"moderate\">never</emphasis> going to work."
        #expect(ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func acceptsProsodyAndBreakTogether() {
        let original = "The door creaked open. Nothing moved."
        let enriched = "<prosody rate=\"95%\">The door creaked open.</prosody> " +
                       "<break time=\"500ms\"/> Nothing moved."
        #expect(ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    // MARK: Invalid — word tampering (must FAIL)

    @Test func rejectsAddedWord() {
        let original = "The cat sat."
        let enriched = "The big cat sat."   // model invented "big"
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func rejectsDroppedWord() {
        let original = "The cat sat quietly."
        let enriched = "The cat sat."       // dropped "quietly"
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func rejectsRewordedText() {
        let original = "She was furious."
        let enriched = "She was <emphasis>angry</emphasis>."  // swapped a word
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func rejectsReorderedWords() {
        let original = "Alice met Bob."
        let enriched = "Bob met Alice."
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func rejectsWholesaleHallucination() {
        let original = "Chapter one. The beginning."
        let enriched = "As an AI language model, here is the text you requested."
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    // MARK: Invalid — disallowed markup (must FAIL)

    @Test func rejectsDisallowedTag() {
        let original = "Hello there."
        let enriched = "Hello <script>alert(1)</script> there."
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func rejectsLinkInjection() {
        let original = "Buy the book."
        let enriched = "Buy the <a href=\"http://evil\">book</a>."
        #expect(!ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    // MARK: safeText fallback behavior

    @Test func safeTextReturnsEnrichedWhenValid() {
        let original = "Wait for me."
        let enriched = "Wait <break time=\"200ms\"/> for me."
        let result = ProsodyGuard.safeText(original: original, enriched: enriched)
        #expect(result.enriched)
        #expect(result.text == enriched)
    }

    @Test func safeTextFallsBackWhenInvalid() {
        let original = "Wait for me."
        let enriched = "Hold on for me."      // reworded
        let result = ProsodyGuard.safeText(original: original, enriched: enriched)
        #expect(!result.enriched)
        #expect(result.text == original)      // author's words preserved
    }

    @Test func safeTextFallsBackWhenNil() {
        let original = "Nothing came back."
        let result = ProsodyGuard.safeText(original: original, enriched: nil)
        #expect(!result.enriched)
        #expect(result.text == original)
    }

    // MARK: Robustness

    @Test func punctuationAdjacentMarkupStillValid() {
        let original = "Stop! Right now."
        let enriched = "Stop! <break time=\"400ms\"/> Right now."
        #expect(ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }

    @Test func handlesContractionsAndQuotes() {
        let original = "\u{201C}Don\u{2019}t,\u{201D} she said."
        let enriched = "\u{201C}<emphasis>Don\u{2019}t</emphasis>,\u{201D} she said."
        #expect(ProsodyGuard.isValidAnnotation(original: original, enriched: enriched))
    }
}
