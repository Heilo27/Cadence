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
    /// UTF-16 span inside `text` of each of the chapter's words this sentence holds (so
    /// `tokenCount` of them). Taken from `chapter.words`, never from re-tokenizing `text`.
    /// Empty only for a sentence built by hand.
    var wordSpans: [Range<Int>] = []

    /// The chapter's words inside this sentence. A hand-built sentence (no spans) is
    /// tokenized on its own, which is only right for text that is not a chapter fragment.
    var layout: WordLayout {
        wordSpans.count == tokenCount ? WordLayout(text: text, spans: wordSpans) : .retokenized(text)
    }

    /// The spans are derived from the text and the chapter, so they do not take part.
    static func == (a: Sentence, b: Sentence) -> Bool {
        a.text == b.text && a.firstTokenIndex == b.firstTokenIndex
            && a.tokenCount == b.tokenCount && a.pauseAfter == b.pauseAfter
    }
}

/// Splits chapter text into sentences for streaming speech, tracking each
/// sentence's starting token index so word highlights map back to the right
/// position in the chapter even when sentences are spoken as separate utterances.
enum SentenceChunker {

    /// Sentences starting at `startTokenIndex` through the end of the chapter.
    ///
    /// `.bySentences` over-splits in two ways that each add a false sentence-end
    /// pause mid-sentence, so those fragments are merged back:
    ///  - after an abbreviation period (`SentenceBoundary`: "Mr." | "Smith left.",
    ///    "J." | "K. Rowling", `"See Mr."` | `Harry`),
    ///  - before a lowercase continuation (`"Where?"` | `she asked.`).
    /// It also under-splits ("So did I. He left."), so fragments are cut again where
    /// `SentenceBoundary.missedSplitPoints` says a real sentence ends.
    /// Fragments are never merged across a blank line (paragraph, heading, dinkus),
    /// including one that `.bySentences` reports as its own whitespace-only fragment.
    ///
    /// Words are counted from `tokens` (the chapter's own), never by tokenizing a fragment:
    /// a fragment owns the chapter words that start inside it, and `wordSpans` records where.
    static func sentences(text: String, tokens: [WordToken], from startTokenIndex: Int) -> [Sentence] {
        guard startTokenIndex >= 0, startTokenIndex < tokens.count else { return [] }
        let startOffset = openerStart(before: tokens[startTokenIndex].range.lowerBound, in: text)
        let slice = String(text[startOffset...])

        // Chapter words not yet given to a fragment, positioned in UTF-16 units of `slice`.
        var tokenOffsets = UTF16Offsets(text, from: startOffset)
        var nextToken = startTokenIndex
        /// Spans (relative to `lo`) of the unclaimed words that start before `hi`.
        func claimWords(from lo: Int, to hi: Int) -> [Range<Int>] {
            var spans: [Range<Int>] = []
            while nextToken < tokens.count {
                let start = tokenOffsets.offset(of: tokens[nextToken].range.lowerBound)
                guard start < hi else { break }
                let end = tokenOffsets.offset(of: tokens[nextToken].range.upperBound)
                let from = max(start - lo, 0)
                spans.append(from..<max(min(end, hi) - lo, from))
                nextToken += 1
            }
            return spans
        }

        var fragments: [(text: String, spans: [Range<Int>])] = []
        // Whitespace (or punctuation-only) fragments skipped since the last real one;
        // they can hold the newline that makes the next break a paragraph break.
        var skipped = ""
        var sliceOffsets = UTF16Offsets(slice, from: slice.startIndex)
        slice.enumerateSubstrings(in: slice.startIndex..<slice.endIndex,
                                  options: [.bySentences, .localized]) { fragment, fragmentRange, _, _ in
            guard let fragment else { return }
            let fragmentStart = sliceOffsets.offset(of: fragmentRange.lowerBound)
            for (sentence, inFragment) in splitMissed(fragment) {
                let lo = fragmentStart + inFragment
                let spans = sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? [] : claimWords(from: lo, to: lo + sentence.utf16.count)
                guard !spans.isEmpty else { skipped += sentence; continue }
                if let last = fragments.last, shouldMerge(previous: last.text + skipped, next: sentence) {
                    let shift = (last.text + skipped).utf16.count
                    fragments[fragments.count - 1] = (last.text + skipped + sentence,
                                                      last.spans + spans.map { ($0.lowerBound + shift)..<($0.upperBound + shift) })
                } else {
                    // A lone mark with no words ("“", "(", ")") is spoken text, so it travels
                    // with a sentence: a closer with the one before, an opener with the next.
                    var next = sentence
                    var nextSpans = spans
                    if hasMarks(skipped) {
                        if startsWithCloser(skipped), let last = fragments.last {
                            fragments[fragments.count - 1] = (last.text + skipped, last.spans)
                        } else {
                            next = skipped + sentence
                            let shift = skipped.utf16.count
                            nextSpans = spans.map { ($0.lowerBound + shift)..<($0.upperBound + shift) }
                        }
                    }
                    fragments.append((next, nextSpans))
                }
                skipped = ""
            }
        }
        // Marks left over at the very end of the text close the last sentence.
        if hasMarks(skipped), let last = fragments.last {
            fragments[fragments.count - 1] = (last.text + skipped, last.spans)
        }

        var result: [Sentence] = []
        var tokenCursor = startTokenIndex
        for f in fragments {
            let count = f.spans.count
            let lastTok = tokenCursor + count - 1
            let nextTok = tokenCursor + count
            let gap: Substring? = (lastTok < tokens.count && nextTok < tokens.count)
                ? text[tokens[lastTok].range.upperBound..<tokens[nextTok].range.lowerBound] : nil
            result.append(Sentence(text: f.text, firstTokenIndex: tokenCursor, tokenCount: count,
                                   pauseAfter: boundary(after: f.text, gap: gap), wordSpans: f.spans))
            tokenCursor += count
        }
        return result
    }

    /// UTF-16 offsets of increasing string positions, measured from where it starts. Moving
    /// forward costs only the step, so a pass over a chapter stays linear.
    private struct UTF16Offsets {
        private let units: String.UTF16View
        private var index: String.Index
        private var position = 0
        init(_ string: String, from start: String.Index) {
            units = string.utf16
            index = start
        }
        mutating func offset(of target: String.Index) -> Int {
            position += units.distance(from: index, to: target)
            index = target
            return position
        }
    }

    // MARK: Lone marks

    /// Where the slice starts: the start token, plus any opening marks glued to its front
    /// (`“Come`, `(See`). The tokenizer only sees words, so without this a chunk that opens
    /// on a quote loses it and the closing quote reads as stray.
    private static func openerStart(before start: String.Index, in text: String) -> String.Index {
        var i = start
        while i > text.startIndex {
            let prev = text.index(before: i)
            guard SentenceBoundary.openers.contains(text[prev]) else { break }
            i = prev
        }
        // Only when the marks stand at the front of a word, not inside one ("rock'n'roll"). Space,
        // a dash or other punctuation before them ("said\u{2014}\"Go") is a front.
        if i < start, i > text.startIndex {
            let before = text[text.index(before: i)]
            if before.isLetter || before.isNumber { return start }
        }
        return i
    }

    /// True when the skipped text holds a quote or bracket mark. Anything else that has no
    /// words (a scene-break glyph, a rule) is not spoken and stays dropped.
    private static func hasMarks(_ s: String) -> Bool {
        s.contains(where: { SentenceBoundary.openers.contains($0) || SentenceBoundary.closers.contains($0) })
    }

    private static func startsWithCloser(_ s: String) -> Bool {
        s.first(where: { !$0.isWhitespace }).map(SentenceBoundary.closers.contains) ?? false
    }

    // MARK: Merge rules

    static func shouldMerge(previous: String, next: String) -> Bool {
        // A blank line between them (paragraph, heading, dinkus) is a real boundary.
        // A lone newline is just source hard-wrapping inside a paragraph.
        let joint = String(previous.reversed().prefix(while: { $0.isWhitespace })) + next.prefix(while: { $0.isWhitespace })
        if SentenceBoundary.hasBlankLine(joint) { return false }

        let lastWord = previous.split(whereSeparator: { $0.isWhitespace }).last.map(String.init)
        if lastWord == HTMLText.sceneBreak { return false }
        if SentenceBoundary.startsLowercase(next) { return true }

        guard let lastWord else { return false }
        let nextWord = next.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return SentenceBoundary.periodContinues(word: lastWord, next: nextWord)
    }

    /// `.bySentences` fragment, cut again where it kept two real sentences together. Each cut
    /// piece comes with its UTF-16 offset inside the fragment.
    private static func splitMissed(_ fragment: String) -> [(text: String, offset: Int)] {
        let points = SentenceBoundary.missedSplitPoints(in: fragment)
        guard !points.isEmpty else { return [(fragment, 0)] }
        var out: [(String, Int)] = []
        var start = fragment.startIndex
        for p in points {
            out.append((String(fragment[start..<p]), fragment.utf16.distance(from: fragment.startIndex, to: start)))
            start = p
        }
        out.append((String(fragment[start...]), fragment.utf16.distance(from: fragment.startIndex, to: start)))
        return out
    }

    // MARK: Boundaries

    /// Classify what follows a sentence from the text between it and the next
    /// token (nil gap = last sentence of the chapter).
    static func boundary(after sentence: String, gap: Substring?) -> PauseShaper.Boundary {
        if let gap {
            if gap.contains(HTMLText.sceneBreak) { return .scene }
            if SentenceBoundary.hasBlankLine(gap) { return .paragraph }
        }
        return endsWithTerminalPunctuation(sentence) ? .sentence : .none
    }

    private static let terminals: Set<Character> = [".", "!", "?", "\u{2026}"]

    static func endsWithTerminalPunctuation(_ s: String) -> Bool {
        var t = Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
        while let l = t.last, SentenceBoundary.closers.contains(l) { t = t.dropLast() }
        guard let l = t.last else { return false }
        return terminals.contains(l)
    }
}
