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
    /// What follows this sentence in the chapter (drives the pause after it).
    var pauseAfter: PauseShaper.Boundary = .sentence
}

/// Splits chapter text into sentences for streaming speech, tracking each
/// sentence's starting token index so word highlights map back to the right
/// position in the chapter even when sentences are spoken as separate utterances.
enum SentenceChunker {

    /// Abbreviations that end in a period but never end a sentence on their own
    /// ("Mr. Smith", "St. Louis"). `.bySentences` splits after them.
    static let titleAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "mt", "jr", "sr", "prof", "capt", "col", "gen",
        "lt", "sgt", "rev", "hon", "vs", "fr", "gov", "pres", "sen", "rep", "mme", "mlle",
    ]

    /// Sentences starting at `startTokenIndex` through the end of the chapter.
    ///
    /// `.bySentences` over-splits in two ways that each add a false sentence-end
    /// pause mid-sentence, so those fragments are merged back:
    ///  - after a title abbreviation ("Mr." | "Smith left."),
    ///  - before a lowercase continuation (`"Where?"` | `she asked.`).
    /// Fragments are never merged across a line break (paragraph, heading, dinkus).
    static func sentences(text: String, tokens: [WordToken], from startTokenIndex: Int) -> [Sentence] {
        guard startTokenIndex >= 0, startTokenIndex < tokens.count else { return [] }
        let startOffset = tokens[startTokenIndex].range.lowerBound
        let slice = String(text[startOffset...])

        var fragments: [(text: String, count: Int)] = []
        slice.enumerateSubstrings(in: slice.startIndex..<slice.endIndex,
                                  options: [.bySentences, .localized]) { sentence, _, _, _ in
            guard let sentence,
                  !sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            let count = Tokenizer.tokenize(sentence).count
            guard count > 0 else { return }
            if let last = fragments.last, shouldMerge(previous: last.text, next: sentence) {
                fragments[fragments.count - 1] = (last.text + sentence, last.count + count)
            } else {
                fragments.append((sentence, count))
            }
        }

        var result: [Sentence] = []
        var tokenCursor = startTokenIndex
        for f in fragments {
            let lastTok = tokenCursor + f.count - 1
            let nextTok = tokenCursor + f.count
            let gap: Substring? = (lastTok < tokens.count && nextTok < tokens.count)
                ? text[tokens[lastTok].range.upperBound..<tokens[nextTok].range.lowerBound] : nil
            result.append(Sentence(text: f.text, firstTokenIndex: tokenCursor, tokenCount: f.count,
                                   pauseAfter: boundary(after: f.text, gap: gap)))
            tokenCursor += f.count
        }
        return result
    }

    // MARK: Merge rules

    static func shouldMerge(previous: String, next: String) -> Bool {
        // A blank line between them (paragraph, heading, dinkus) is a real boundary.
        // A lone newline is just source hard-wrapping inside a paragraph.
        let joint = String(previous.reversed().prefix(while: { $0.isWhitespace })) + next.prefix(while: { $0.isWhitespace })
        if isBlankLine(joint) { return false }

        if let firstLetter = next.first(where: { !$0.isWhitespace }), firstLetter.isLowercase { return true }

        let words = previous.split(whereSeparator: { $0.isWhitespace })
        guard let lastWord = words.last, lastWord.hasSuffix(".") else { return false }
        let bare = lastWord.dropLast().trimmingCharacters(in: .punctuationCharacters).lowercased()
        return titleAbbreviations.contains(bare)
    }

    // MARK: Boundaries

    /// Classify what follows a sentence from the text between it and the next
    /// token (nil gap = last sentence of the chapter).
    static func boundary(after sentence: String, gap: Substring?) -> PauseShaper.Boundary {
        if let gap {
            if gap.contains(HTMLText.sceneBreak) { return .scene }
            if isBlankLine(gap) { return .paragraph }
        }
        return endsWithTerminalPunctuation(sentence) ? .sentence : .none
    }

    private static func isBlankLine<S: StringProtocol>(_ s: S) -> Bool {
        s.range(of: "\n[ \\t]*\n", options: .regularExpression) != nil
    }

    private static let terminals: Set<Character> = [".", "!", "?", "\u{2026}"]
    private static let closers: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]

    static func endsWithTerminalPunctuation(_ s: String) -> Bool {
        var t = Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
        while let l = t.last, closers.contains(l) { t = t.dropLast() }
        guard let l = t.last else { return false }
        return terminals.contains(l)
    }
}
