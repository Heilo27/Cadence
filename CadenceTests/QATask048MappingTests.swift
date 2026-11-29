import Testing
import Foundation
@testable import Cadence

private func chapter(_ id: String, _ words: [String]) -> ChapterWords {
    ChapterWords(sourceID: id, words: words)
}

private typealias Pos = PositionMigration.Position

struct QATask048MappingTests {

    @Test func aRemovedWordAtTheSavedPlaceLandsOnTheWordBeforeIt() {
        let kept = (0..<14).map { "w\($0)" }
        var legacyWords = kept
        legacyWords.insert("junk", at: 4)
        let moved = PositionMigration.map(
            Pos(chapter: 0, word: 4),
            legacy: [chapter("c", legacyWords)],
            new: [chapter("c", kept)]
        )
        #expect(moved == Pos(chapter: 0, word: 3))
    }

    @Test func aRepeatedPhraseIsResolvedByTheLengthShiftNotByTheOldIndex() {
        let phrase = (0..<8).map { "p\($0)" }
        let front = (0..<20).map { "junk\($0)" }
        var tail: [String] = []
        tail += (0..<10).map { "a\($0)" }
        tail += phrase
        tail += (0..<12).map { "b\($0)" }
        tail += phrase
        tail += (0..<6).map { "c\($0)" }
        let moved = PositionMigration.map(
            Pos(chapter: 0, word: 30),
            legacy: [chapter("c", front + tail)],
            new: [chapter("c", tail)]
        )
        #expect(moved == Pos(chapter: 0, word: 10))
    }

    @Test func aSavedWordPastTheEndOfAnUnchangedChapterIsClampedToTheLastWord() {
        let words = (0..<5).map { "w\($0)" }
        let moved = PositionMigration.map(
            Pos(chapter: 0, word: 99),
            legacy: [chapter("c", words)],
            new: [chapter("c", words)]
        )
        #expect(moved == Pos(chapter: 0, word: 4))
    }

    @Test func aNegativeSavedWordIsClampedToTheFirstWord() {
        let words = (0..<5).map { "w\($0)" }
        let moved = PositionMigration.map(
            Pos(chapter: 0, word: -3),
            legacy: [chapter("c", words)],
            new: [chapter("c", words)]
        )
        #expect(moved == Pos(chapter: 0, word: 0))
    }

    @Test func whenNoWordSurvivesTheSavedPlaceShiftsByTheLengthChange() {
        let legacyWords = (0..<10).map { "old\($0)" }
        let newWords = (0..<12).map { "new\($0)" }
        let moved = PositionMigration.map(
            Pos(chapter: 0, word: 5),
            legacy: [chapter("c", legacyWords)],
            new: [chapter("c", newWords)]
        )
        #expect(moved == Pos(chapter: 0, word: 7))
    }
}
