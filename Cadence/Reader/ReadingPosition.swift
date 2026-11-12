import Foundation

/// Pure rules for where the reader is: keeping a saved word index inside its chapter, and turning
/// a position into the book-level fraction shown on the shelf. One home, so the reader and the
/// library cannot disagree.
enum ReadingPosition {
    /// `index` forced into `0...wordCount-1`; 0 when the chapter has no words.
    static func clampedWordIndex(_ index: Int, wordCount: Int) -> Int {
        guard wordCount > 0 else { return 0 }
        return min(max(index, 0), wordCount - 1)
    }

    /// Fraction of the whole book read, 0...1. The last word of the last chapter is exactly 1.
    static func fraction(chapterIndex: Int, chapterCount: Int, wordIndex: Int, wordCount: Int) -> Double {
        guard chapterCount > 0 else { return 0 }
        let perChapter = 1.0 / Double(chapterCount)
        let within: Double
        if wordCount > 1 {
            within = Double(clampedWordIndex(wordIndex, wordCount: wordCount)) / Double(wordCount - 1)
        } else if wordCount == 1, chapterIndex >= chapterCount - 1 {
            within = 1      // the only word of the last chapter IS the last word of the book
        } else {
            within = 0
        }
        return min(1, max(0, perChapter * (Double(chapterIndex) + within)))
    }
}


/// Where in a paragraph the top of the screen sits, as a word, and back. A paragraph is one tall
/// `Text`, so a place inside it is a fraction of its height; the fraction is taken as the fraction of
/// its characters (lines are roughly even), which is the same map in both directions, so a word saved
/// from the scroll offset is restored to the same offset. One home for the rule, used to save (offset to
/// word) and to restore (word to offset).
enum ScrollPlace {
    /// Offset of the token's first character as a fraction of the paragraph's characters, 0..<1.
    /// 0 when the token is not in the paragraph or the paragraph is empty.
    static func fraction(ofWord id: Int, text: String, tokens: [WordToken]) -> Double {
        let total = text.count
        guard total > 0, let token = tokens.first(where: { $0.id == id }) else { return 0 }
        return Double(text.distance(from: text.startIndex, to: token.range.lowerBound)) / Double(total)
    }

    /// The word at `fraction` of the paragraph: the last token starting at or before that character.
    /// Nil only when the paragraph has no tokens.
    static func word(atFraction fraction: Double, text: String, tokens: [WordToken]) -> Int? {
        guard !tokens.isEmpty else { return nil }
        let target = min(max(fraction, 0), 1) * Double(text.count) + 0.5   // +0.5: a token boundary survives the round trip
        var lo = 0, hi = tokens.count - 1, found = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let start = Double(text.distance(from: text.startIndex, to: tokens[mid].range.lowerBound))
            if start <= target { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return tokens[found].id
    }
}
