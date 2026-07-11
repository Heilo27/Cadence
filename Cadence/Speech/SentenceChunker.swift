import Foundation

/// One sentence of a chapter, ready to be enriched and spoken independently,
/// with enough position info to map its spoken word-ranges back to global
/// chapter token indices (for highlighting).
struct Sentence: Equatable {
    /// The sentence's plain text (as written in the chapter).
    let text: String
    /// Global token index of this sentence's first word within the chapter.
    let firstTokenIndex: Int
    /// Number of word tokens in this sentence.
    let tokenCount: Int
}

/// Splits chapter text into sentences for streaming speech, tracking each
/// sentence's starting token index so word highlights map back to the right
/// position in the chapter even when sentences are spoken as separate utterances.
enum SentenceChunker {
    /// Sentences starting at `startTokenIndex` through the end of the chapter.
    static func sentences(text: String, tokens: [WordToken], from startTokenIndex: Int) -> [Sentence] {
        guard startTokenIndex >= 0, startTokenIndex < tokens.count else { return [] }
        let startOffset = tokens[startTokenIndex].range.lowerBound
        let slice = String(text[startOffset...])

        var result: [Sentence] = []
        var tokenCursor = startTokenIndex
        slice.enumerateSubstrings(in: slice.startIndex..<slice.endIndex,
                                  options: [.bySentences, .localized]) { sentence, _, _, _ in
            guard let sentence,
                  !sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            let count = Tokenizer.tokenize(sentence).count
            guard count > 0 else { return }
            result.append(Sentence(text: sentence, firstTokenIndex: tokenCursor, tokenCount: count))
            tokenCursor += count
        }
        return result
    }
}
