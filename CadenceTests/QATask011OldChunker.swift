// QA TASK-011 baseline: the 771206c SentenceChunker, verbatim apart from names (Old*) and access, to compare against the fixed one.
// Old re-tokenizes each fragment; that is the behaviour under test, so it is kept as is.
import Foundation
@testable import Cadence

/// One sentence of a chapter, ready to be enriched and spoken independently,
/// with enough position info to map its spoken word-ranges back to global
/// chapter token indices (for highlighting).
struct OldSentence: Equatable {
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
enum OldSentenceChunker {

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
    static func sentences(text: String, tokens: [WordToken], from startTokenIndex: Int) -> [OldSentence] {
        guard startTokenIndex >= 0, startTokenIndex < tokens.count else { return [] }
        let startOffset = openerStart(before: tokens[startTokenIndex].range.lowerBound, in: text)
        let slice = String(text[startOffset...])

        var fragments: [(text: String, count: Int)] = []
        // Whitespace (or punctuation-only) fragments skipped since the last real one;
        // they can hold the newline that makes the next break a paragraph break.
        var skipped = ""
        slice.enumerateSubstrings(in: slice.startIndex..<slice.endIndex,
                                  options: [.bySentences, .localized]) { fragment, _, _, _ in
            guard let fragment else { return }
            for sentence in splitMissed(fragment) {
                let count = sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? 0 : Tokenizer.tokenize(sentence).count
                guard count > 0 else { skipped += sentence; continue }
                if let last = fragments.last, shouldMerge(previous: last.text + skipped, next: sentence) {
                    fragments[fragments.count - 1] = (last.text + skipped + sentence, last.count + count)
                } else {
                    // A lone mark with no words ("“", "(", ")") is spoken text, so it travels
                    // with a sentence: a closer with the one before, an opener with the next.
                    var next = sentence
                    if hasMarks(skipped) {
                        if startsWithCloser(skipped), let last = fragments.last {
                            fragments[fragments.count - 1] = (last.text + skipped, last.count)
                        } else {
                            next = skipped + sentence
                        }
                    }
                    fragments.append((next, count))
                }
                skipped = ""
            }
        }
        // Marks left over at the very end of the text close the last sentence.
        if hasMarks(skipped), let last = fragments.last {
            fragments[fragments.count - 1] = (last.text + skipped, last.count)
        }

        var result: [OldSentence] = []
        var tokenCursor = startTokenIndex
        for f in fragments {
            let lastTok = tokenCursor + f.count - 1
            let nextTok = tokenCursor + f.count
            let gap: Substring? = (lastTok < tokens.count && nextTok < tokens.count)
                ? text[tokens[lastTok].range.upperBound..<tokens[nextTok].range.lowerBound] : nil
            result.append(OldSentence(text: f.text, firstTokenIndex: tokenCursor, tokenCount: f.count,
                                   pauseAfter: boundary(after: f.text, gap: gap)))
            tokenCursor += f.count
        }
        return result
    }

    // MARK: Lone marks

    /// Where the slice starts: the start token, plus any opening marks glued to its front
    /// (`“Come`, `(See`). The tokenizer only sees words, so without this a chunk that opens
    /// on a quote loses it and the closing quote reads as stray.
    static func openerStart(before start: String.Index, in text: String) -> String.Index {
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
    static func hasMarks(_ s: String) -> Bool {
        s.contains(where: { SentenceBoundary.openers.contains($0) || SentenceBoundary.closers.contains($0) })
    }

    static func startsWithCloser(_ s: String) -> Bool {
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

    /// `.bySentences` fragment, cut again where it kept two real sentences together.
    static func splitMissed(_ fragment: String) -> [String] {
        let points = SentenceBoundary.missedSplitPoints(in: fragment)
        guard !points.isEmpty else { return [fragment] }
        var out: [String] = []
        var start = fragment.startIndex
        for p in points { out.append(String(fragment[start..<p])); start = p }
        out.append(String(fragment[start...]))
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

    static let terminals: Set<Character> = [".", "!", "?", "\u{2026}"]

    static func endsWithTerminalPunctuation(_ s: String) -> Bool {
        var t = Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
        while let l = t.last, SentenceBoundary.closers.contains(l) { t = t.dropLast() }
        guard let l = t.last else { return false }
        return terminals.contains(l)
    }
}
