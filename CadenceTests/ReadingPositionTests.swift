import Testing
import Foundation
import SwiftData
@testable import Cadence

struct ReadingPositionTests {
    @Test func clampKeepsTheIndexInsideTheChapter() {
        #expect(ReadingPosition.clampedWordIndex(5, wordCount: 10) == 5)
        #expect(ReadingPosition.clampedWordIndex(10, wordCount: 10) == 9)
        #expect(ReadingPosition.clampedWordIndex(9_999, wordCount: 10) == 9)
        #expect(ReadingPosition.clampedWordIndex(-3, wordCount: 10) == 0)
        #expect(ReadingPosition.clampedWordIndex(4, wordCount: 0) == 0)
        #expect(ReadingPosition.clampedWordIndex(4, wordCount: -1) == 0)
    }

    @Test func aFinishedBookIsExactlyOneHundredPercent() {
        #expect(ReadingPosition.fraction(chapterIndex: 9, chapterCount: 10, wordIndex: 499, wordCount: 500) == 1.0)
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 1, wordIndex: 41, wordCount: 42) == 1.0)
    }

    @Test func startOfBookIsZeroAndMidBookIsProportional() {
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 4, wordIndex: 0, wordCount: 100) == 0)
        #expect(ReadingPosition.fraction(chapterIndex: 2, chapterCount: 4, wordIndex: 0, wordCount: 100) == 0.5)
        let mid = ReadingPosition.fraction(chapterIndex: 1, chapterCount: 4, wordIndex: 99, wordCount: 100)
        #expect(abs(mid - 0.5) < 1e-9)   // last word of chapter 2 of 4 == start of chapter 3
    }

    @Test func degenerateInputsStayInRange() {
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 0, wordIndex: 0, wordCount: 0) == 0)
        #expect(ReadingPosition.fraction(chapterIndex: 3, chapterCount: 3, wordIndex: 99, wordCount: 5) == 1.0)
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 3, wordIndex: -1, wordCount: 0) == 0)
        #expect(ReadingPosition.fraction(chapterIndex: 1, chapterCount: 3, wordIndex: 0, wordCount: 1) == 1.0 / 3.0)
    }

    /// Worf (TASK-008): a book whose last chapter is a single word never reached 100%.
    @Test func aOneWordLastChapterFinishesTheBook() {
        #expect(ReadingPosition.fraction(chapterIndex: 2, chapterCount: 3, wordIndex: 0, wordCount: 1) == 1.0)
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 1, wordIndex: 0, wordCount: 1) == 1.0)
        // A one-word chapter in the middle still counts as the start of its slice.
        #expect(ReadingPosition.fraction(chapterIndex: 1, chapterCount: 3, wordIndex: 0, wordCount: 1) == 1.0 / 3.0)
    }

    /// W8: scrolling with narration stopped saves a position, so closing the book keeps the place.
    @MainActor @Test func scrollingWhileStoppedSavesTheReadersPlace() async throws {
        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let body = (1...40).map { "word\($0)" }.joined(separator: " ")
        let name = "scroll-\(UUID().uuidString).epub"
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let file = URL.booksDirectory.appendingPathComponent(name)
        try TestEPUBBuilder.epub(title: "Scroll", body: body).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let book = Book(title: "Scroll", author: "A", storedFilename: name)
        context.insert(book)
        let session = ReadingSession(book: book, context: context, library: LibraryStore(), appleEngine: QuietAudio.appleEngine())
        await session.load()
        let words = try #require(session.currentChapter?.words.count)
        #expect(words > 20)

        session.noteSilentScroll(toWord: 12)
        #expect(session.highlightedTokenIndex == 12)
        #expect(book.progress?.wordIndex == 12, "a silent scroll must save the position")
        #expect(!context.hasChanges, "the position must be saved, not left pending")

        session.noteSilentScroll(toWord: 100_000)
        #expect(book.progress?.wordIndex == words - 1, "a position past the end is clamped to the last word")
    }
}
