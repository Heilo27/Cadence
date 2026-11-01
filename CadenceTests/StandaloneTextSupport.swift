import Foundation
@testable import Cadence

// Test-only conveniences for text that is NOT a fragment of a chapter: a hand-written sentence or
// SSML string. Its words are what the tokenizer finds in that text as a whole, which is exactly
// what a one-sentence chapter's words would be. Production code has no such shortcut: a Sentence,
// an SSMLOffsetMap and an UtteranceContext all require the chapter's words, and nothing in the app
// tokenizes a fragment (see WordLayout). Tests that check chapter fragments must pass real spans.

extension Sentence {
    /// A sentence whose text is a whole standalone text.
    init(text: String, firstTokenIndex: Int, tokenCount: Int, pauseAfter: PauseShaper.Boundary = .sentence) {
        self.init(text: text, firstTokenIndex: firstTokenIndex, tokenCount: tokenCount,
                  pauseAfter: pauseAfter, wordSpans: WordLayout.retokenized(text).spans)
    }
}

extension SSMLOffsetMap {
    /// A map over hand-written SSML: the words of its text content.
    init(source: String) {
        self.init(source: source, words: .retokenized(Self.textContent(of: source)))
    }
}

extension AppleSpeechEngine.UtteranceContext {
    /// A context over hand-written text: the words of the SSML text content when there is SSML,
    /// else of `strippedText`.
    convenience init(baseTokenIndex: Int, strippedText: String, isLast: Bool, remap: [Int]? = nil,
         endsSentence: Bool = true, ssmlSource: String? = nil) {
        let basis = ssmlSource.map { SSMLOffsetMap.textContent(of: $0) } ?? strippedText
        self.init(baseTokenIndex: baseTokenIndex, strippedText: strippedText, isLast: isLast, remap: remap,
                  endsSentence: endsSentence, ssmlSource: ssmlSource, words: .retokenized(basis))
    }
}
