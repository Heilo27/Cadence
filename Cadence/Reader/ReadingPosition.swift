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
