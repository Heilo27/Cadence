import Testing
import Foundation
@testable import Cadence

/// Guards the reader's text fidelity: punctuation must survive extraction, scene
/// breaks (dinkus) must be preserved and rendered but never spoken, and the
/// on-screen paragraph slices must keep their leading/trailing punctuation.
///
/// Regression cover for "still missing some punctuation, and no scene break
/// dinkus" — the paragraph builder used to slice text at word-token edges, which
/// clipped each paragraph's opening quote and closing period/quote, and the
/// dinkus (not a "word") was dropped entirely.
@Suite struct ReaderTextFidelityTests {

    // MARK: Scene-break extraction

    @Test func dinkusImageBecomesSceneBreak() {
        let html = """
        <p>Chapter one ends here.</p>
        <p class="dinkus"><img src="../images/dinkus.png" alt="* * *"/></p>
        <p>A new scene begins.</p>
        """
        let text = HTMLText.extract(from: html)
        #expect(text.contains(HTMLText.sceneBreak), "dinkus image should become ⁂")
        // It stands alone on its own line, not glued to neighbouring prose.
        #expect(text.contains("\n\(HTMLText.sceneBreak)\n") ||
                text.contains("\n\n\(HTMLText.sceneBreak)\n\n"))
    }

    @Test func horizontalRuleBecomesSceneBreak() {
        let text = HTMLText.extract(from: "<p>Before.</p><hr/><p>After.</p>")
        #expect(text.contains(HTMLText.sceneBreak))
    }

    @Test func asteriskAltImageBecomesSceneBreak() {
        let text = HTMLText.extract(from: #"<p>Before.</p><p><img alt="* * *"/></p><p>After.</p>"#)
        #expect(text.contains(HTMLText.sceneBreak))
    }

    // MARK: Punctuation fidelity

    @Test func pagebreakClassedParagraphsAreProseNotSceneBreaks() {
        // Calibre editions class every body paragraph "pagebreak".
        let text = HTMLText.extract(from: "<p class=\"pagebreak\">Harry managed not to shout out.</p><p class=\"pagebreak calibre1\">Dobby wept.</p>")
        #expect(!text.contains(HTMLText.sceneBreak))
        #expect(text.contains("Harry managed not to shout out."))
        #expect(text.contains("Dobby wept."))
    }

    @Test func breakClassedProseKeepsTextAfterSceneBreak() {
        // Calibre's "break" class is the first paragraph of a new scene.
        let text = HTMLText.extract(from: "<p class=\"pagebreak\">End of scene.</p><p class=\"break\">Three days later, nothing.</p>")
        #expect(text.contains("Three days later, nothing."))
        let breakAt = text.range(of: HTMLText.sceneBreak)
        let proseAt = text.range(of: "Three days later")
        #expect(breakAt != nil && proseAt != nil && breakAt!.lowerBound < proseAt!.lowerBound)
    }

    @Test func emptySeparatorParagraphBecomesSceneBreak() {
        let text = HTMLText.extract(from: "<p>A.</p><p class=\"dinkus\">* * *</p><p>B.</p>")
        #expect(text.contains(HTMLText.sceneBreak))
        #expect(!text.contains("* * *"))
    }

    @Test func extractionPreservesTerminalPunctuation() {
        let html = #"<p>"Hello," she said. Was it real? Yes — truly!</p>"#
        let text = HTMLText.extract(from: html)
        for mark in ["\"", ",", ".", "?", "—", "!"] {
            #expect(text.contains(mark), "lost \(mark) in extraction")
        }
    }

    @Test func extractionPreservesWrappingQuotes() {
        // Opening and closing quotes wrap the whole paragraph — the exact marks a
        // token-edge slice used to clip.
        let text = HTMLText.extract(from: #"<p>&quot;An entire quoted line.&quot;</p>"#)
        #expect(text.hasPrefix("\""))
        #expect(text.contains("line.\"") || text.hasSuffix("\""))
    }

    // MARK: Dinkus is never spoken

    @Test func sceneBreakProducesNoSpokenSentence() {
        // A chapter whose middle is a lone dinkus: the chunker must not emit it as
        // a spoken sentence (it has no word tokens).
        let text = "First sentence here. \n\n\(HTMLText.sceneBreak)\n\n Second sentence here."
        let tokens = Tokenizer.tokenize(text)
        let sentences = SentenceChunker.sentences(text: text, tokens: tokens, from: 0)
        #expect(!sentences.contains { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == HTMLText.sceneBreak },
                "dinkus must never be handed to the speech engine as a sentence")
        // Both real sentences still make it through.
        #expect(sentences.count == 2)
    }

    @Test func dinkusIsNotAWordToken() {
        // The premise the render path relies on: ⁂ is not a "word", so paragraphs
        // must be built from text, not from the token stream.
        let tokens = Tokenizer.tokenize("Alpha.\n\n\(HTMLText.sceneBreak)\n\nBeta.")
        #expect(!tokens.contains { $0.text == HTMLText.sceneBreak })
        #expect(tokens.map(\.text) == ["Alpha", "Beta"])
    }
}
