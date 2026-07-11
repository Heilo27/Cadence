import Testing
import Foundation
@testable import Cadence

struct HTMLTextTests {
    @Test func stripsTagsAndKeepsWords() {
        let html = "<p>Hello <b>brave</b> world</p>"
        let text = HTMLText.extract(from: html)
        #expect(text.contains("Hello"))
        #expect(text.contains("brave"))
        #expect(text.contains("world"))
        #expect(!text.contains("<"))
    }

    @Test func dropsScriptAndStyle() {
        let html = "<style>.a{color:red}</style><p>Body</p><script>evil()</script>"
        let text = HTMLText.extract(from: html)
        #expect(text.contains("Body"))
        #expect(!text.contains("color"))
        #expect(!text.contains("evil"))
    }

    @Test func decodesEntities() {
        let html = "<p>Tom &amp; Jerry &mdash; &#39;fun&#39;</p>"
        let text = HTMLText.extract(from: html)
        #expect(text.contains("Tom & Jerry"))
        #expect(text.contains("—"))
        #expect(text.contains("'fun'"))
    }

    @Test func createsParagraphBreaks() {
        let html = "<p>First para</p><p>Second para</p>"
        let text = HTMLText.extract(from: html)
        #expect(text.contains("\n\n"))
    }
}

struct TokenizerTests {
    @Test func tokenizesWordsWithRanges() {
        let text = "One two three."
        let tokens = Tokenizer.tokenize(text)
        #expect(tokens.count == 3)
        #expect(tokens[0].text == "One")
        #expect(tokens[1].text == "two")
        #expect(tokens[2].text == "three")
        // Ranges must actually index the source text.
        for token in tokens {
            #expect(String(text[token.range]) == token.text)
        }
    }

    @Test func tokenIdsAreSequential() {
        let tokens = Tokenizer.tokenize("a b c d e")
        #expect(tokens.map(\.id) == [0, 1, 2, 3, 4])
    }

    @Test func handlesEmptyString() {
        #expect(Tokenizer.tokenize("").isEmpty)
    }
}

struct SentenceChunkerTests {
    @Test func sentencesTrackTokenIndex() {
        let text = "First sentence here. Second one now."
        let tokens = Tokenizer.tokenize(text)
        let sents = SentenceChunker.sentences(text: text, tokens: tokens, from: 0)
        #expect(sents.count == 2)
        #expect(sents[0].firstTokenIndex == 0)
        #expect(sents[0].tokenCount == 3)   // First sentence here
        // Next sentence starts after 3 tokens.
        #expect(sents[1].firstTokenIndex == 3)
        #expect(sents[1].tokenCount == 3)   // Second one now
    }

    @Test func sentencesRespectStartOffset() {
        let text = "Alpha beta. Gamma delta. Epsilon zeta."
        let tokens = Tokenizer.tokenize(text)
        // Start from token 2 (Gamma) — should skip the first sentence.
        let sents = SentenceChunker.sentences(text: text, tokens: tokens, from: 2)
        #expect(sents.first?.firstTokenIndex == 2)
        #expect(sents.first?.text.contains("Gamma") == true)
    }
}
