import Foundation
import SwiftData

/// Where the reader is in a book, plus the per-book presentation preferences.
/// This is autosaved on every meaningful change (page turn, word spoken past a
/// threshold, setting tweak) so the user never loses their place.
@Model
final class ReadingProgress {
    var book: Book?

    /// Index into the spine (which chapter).
    var chapterIndex: Int

    /// Index of the word within the chapter the reader/voice last reached.
    /// This is what lets us resume mid-sentence and restore the highlight.
    var wordIndex: Int

    /// Fractional progress 0...1 through the whole book, cached for the library
    /// shelf and progress bars without recomputing.
    var fractionComplete: Double

    var updatedAt: Date

    // MARK: Per-book presentation (falls back to global defaults when unset)

    /// Preferred speaking rate multiplier for this book (1.0 == normal).
    var speechRate: Double

    /// "male" / "female" — resolved to a concrete voice by the speech engine.
    var voiceGender: String

    /// Whether the HD neural voice is enabled for this book.
    var usesHDVoice: Bool

    init(
        book: Book? = nil,
        chapterIndex: Int = 0,
        wordIndex: Int = 0,
        fractionComplete: Double = 0,
        speechRate: Double = 1.0,
        voiceGender: String = "female",
        usesHDVoice: Bool = false
    ) {
        self.book = book
        self.chapterIndex = chapterIndex
        self.wordIndex = wordIndex
        self.fractionComplete = fractionComplete
        self.updatedAt = .now
        self.speechRate = speechRate
        self.voiceGender = voiceGender
        self.usesHDVoice = usesHDVoice
    }
}

@Model
final class Bookmark {
    var book: Book?
    var chapterIndex: Int
    var wordIndex: Int
    var label: String
    var createdAt: Date

    init(book: Book? = nil, chapterIndex: Int, wordIndex: Int, label: String) {
        self.book = book
        self.chapterIndex = chapterIndex
        self.wordIndex = wordIndex
        self.label = label
        self.createdAt = .now
    }
}
