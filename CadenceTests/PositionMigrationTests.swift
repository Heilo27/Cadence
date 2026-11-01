import Testing
import Foundation
import SwiftData
@testable import Cadence

/// TASK-007 AC7: a reader's saved place survives the extraction fixes.

private func chapter(_ id: String, _ text: String) -> ChapterWords {
    ChapterWords(sourceID: id, words: text.split(separator: " ").map(String.init))
}

private typealias Pos = PositionMigration.Position

struct PositionMappingTests {

    @Test func identicalTextKeepsPositionExactly() {
        let book = [chapter("a", "one two three four"), chapter("b", "five six seven")]
        #expect(PositionMigration.map(Pos(chapter: 1, word: 2), legacy: book, new: book) == Pos(chapter: 1, word: 2))
        #expect(PositionMigration.map(Pos(chapter: 0, word: 0), legacy: book, new: book) == Pos(chapter: 0, word: 0))
    }

    /// Leaked CSS words at the top of a chapter are gone from the new text: the saved word is the same
    /// WORD, now earlier.
    @Test func junkRemovedBeforeThePositionShiftsItBack() {
        let junk = (0..<12).map { "css\($0)" }.joined(separator: " ")
        let prose = "The quick brown fox jumps over the lazy dog while the sun sets slowly behind distant hills tonight"
        let legacy = [chapter("c1", junk + " " + prose)]
        let new = [chapter("c1", prose)]
        let wordInLegacy = 12 + 9 // "while"
        let moved = PositionMigration.map(Pos(chapter: 0, word: wordInLegacy), legacy: legacy, new: new)
        #expect(moved == Pos(chapter: 0, word: 9))
        #expect(new[0].words[moved.word] == "while")
    }

    /// Text added before the position (a `<br>` change does not add words, but restored content does).
    @Test func textAddedBeforeThePositionShiftsItForward() {
        let prose = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi"
        let legacy = [chapter("c1", prose)]
        let new = [chapter("c1", "intro one two three " + prose)]
        let moved = PositionMigration.map(Pos(chapter: 0, word: 6), legacy: legacy, new: new) // "eta"
        #expect(new[0].words[moved.word] == "eta")
    }

    /// An auxiliary (linear="no") item that the old parser counted is gone: later chapters move up.
    @Test func skippedSpineItemShiftsLaterChapters() {
        let legacy = [chapter("a", "a1 a2 a3"), chapter("note", "n1 n2"), chapter("b", "b1 b2 b3 b4")]
        let new = [chapter("a", "a1 a2 a3"), chapter("b", "b1 b2 b3 b4")]
        #expect(PositionMigration.map(Pos(chapter: 2, word: 3), legacy: legacy, new: new) == Pos(chapter: 1, word: 3))
        // Standing in the removed item itself: start of the next surviving chapter.
        #expect(PositionMigration.map(Pos(chapter: 1, word: 1), legacy: legacy, new: new) == Pos(chapter: 1, word: 0))
    }

    /// A chapter the old parser dropped (broken href) is restored: later chapters move down.
    @Test func restoredChapterShiftsLaterChapters() {
        let legacy = [chapter("a", "a1 a2"), chapter("c", "c1 c2 c3")]
        let new = [chapter("a", "a1 a2"), chapter("b", "b1 b2"), chapter("c", "c1 c2 c3")]
        #expect(PositionMigration.map(Pos(chapter: 1, word: 2), legacy: legacy, new: new) == Pos(chapter: 2, word: 2))
    }

    @Test func removedLastChapterFallsBackToTheLastChapter() {
        let legacy = [chapter("a", "a1 a2"), chapter("note", "n1 n2")]
        let new = [chapter("a", "a1 a2")]
        #expect(PositionMigration.map(Pos(chapter: 1, word: 1), legacy: legacy, new: new) == Pos(chapter: 0, word: 0))
    }

    @Test func repeatedSpineItemPairsByOccurrence() {
        let legacy = [chapter("x", "p q"), chapter("y", "r s"), chapter("x", "p q")]
        let new = [chapter("x", "p q"), chapter("y", "r s"), chapter("x", "p q")]
        #expect(PositionMigration.map(Pos(chapter: 2, word: 1), legacy: legacy, new: new) == Pos(chapter: 2, word: 1))
    }

    @Test func positionNeverValidIsLeftAlone() {
        let book = [chapter("a", "one two")]
        #expect(PositionMigration.map(Pos(chapter: 9, word: 4), legacy: book, new: book) == Pos(chapter: 9, word: 4))
    }

    /// Case, punctuation and entity style must not break the match.
    @Test func matchingIgnoresCaseAndPunctuation() {
        let legacy = [chapter("a", "junk1 junk2 junk3 Don't STOP, believing -- ever")]
        let new = [chapter("a", "don't stop believing ever")]
        let moved = PositionMigration.map(Pos(chapter: 0, word: 4), legacy: legacy, new: new)
        #expect(moved == Pos(chapter: 0, word: 1))
    }

    @Test func positionAlwaysLandsInRange() {
        let legacy = [chapter("a", String(repeating: "w ", count: 50))]
        let new = [chapter("a", "only three words")]
        let moved = PositionMigration.map(Pos(chapter: 0, word: 49), legacy: legacy, new: new)
        #expect((0..<3).contains(moved.word))
    }
}

struct PositionMarkerTests {
    private func marker() -> PositionMigration.Marker {
        let suite = "marker-\(UUID().uuidString)"
        return PositionMigration.Marker(defaults: UserDefaults(suiteName: suite)!)
    }

    @Test func beforeAnyStampEveryBookIsOld() {
        let m = marker()
        #expect(m.needsMigration(bookID: UUID(), addedAt: .now))
    }

    @Test func onlyBooksAddedBeforeTheStampNeedMigration() {
        let m = marker()
        let stamp = Date(timeIntervalSince1970: 1_000_000)
        m.stampIfNeeded(now: stamp)
        #expect(m.needsMigration(bookID: UUID(), addedAt: stamp.addingTimeInterval(-60)))
        #expect(!m.needsMigration(bookID: UUID(), addedAt: stamp.addingTimeInterval(60)))
    }

    @Test func stampIsWrittenOnce() {
        let m = marker()
        m.stampIfNeeded(now: Date(timeIntervalSince1970: 1_000))
        m.stampIfNeeded(now: Date(timeIntervalSince1970: 9_000))
        #expect(m.needsMigration(bookID: UUID(), addedAt: Date(timeIntervalSince1970: 5_000)) == false)
        #expect(m.needsMigration(bookID: UUID(), addedAt: Date(timeIntervalSince1970: 500)))
    }

    @Test func aMigratedBookIsNeverMigratedTwice() {
        let m = marker()
        m.stampIfNeeded(now: Date(timeIntervalSince1970: 1_000_000))
        let id = UUID()
        let old = Date(timeIntervalSince1970: 10)
        #expect(m.needsMigration(bookID: id, addedAt: old))
        m.markMigrated(bookID: id)
        #expect(!m.needsMigration(bookID: id, addedAt: old))
        #expect(m.needsMigration(bookID: UUID(), addedAt: old))
    }
}

@MainActor
struct PositionMigrationApplyTests {
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return ModelContext(container)
    }

    @Test func progressAndEveryBookmarkAreMovedAndTheBookIsMarked() throws {
        let context = try makeContext()
        let book = Book(title: "T", author: "A", storedFilename: "x.epub")
        context.insert(book)
        let progress = ReadingProgress(book: book, chapterIndex: 2, wordIndex: 3)
        book.progress = progress
        context.insert(progress)
        let mark1 = Bookmark(book: book, chapterIndex: 0, wordIndex: 2, label: "one")
        let mark2 = Bookmark(book: book, chapterIndex: 2, wordIndex: 0, label: "two")
        book.bookmarks = [mark1, mark2]
        context.insert(mark1); context.insert(mark2)

        let legacy = [chapter("a", "j1 j2 a1 a2 a3"), chapter("note", "n1"), chapter("b", "b1 b2 b3 b4")]
        let new = [chapter("a", "a1 a2 a3"), chapter("b", "b1 b2 b3 b4")]
        let suite = PositionMigration.Marker(defaults: UserDefaults(suiteName: "apply-\(UUID().uuidString)")!)

        let result = PositionMigration.migrate(book: book, legacy: legacy, new: new, context: context, marker: suite)
        let position = try #require(try result.get())

        #expect(position == Pos(chapter: 1, word: 3))
        #expect(progress.chapterIndex == 1 && progress.wordIndex == 3)
        #expect(mark1.chapterIndex == 0 && mark1.wordIndex == 0) // "a1" was legacy word 2, now word 0
        #expect(mark2.chapterIndex == 1 && mark2.wordIndex == 0)
        #expect(!suite.needsMigration(bookID: book.id, addedAt: .distantPast))
    }

    @Test func aBookWithNothingSavedMigratesToNil() throws {
        let context = try makeContext()
        let book = Book(title: "T", author: "A", storedFilename: "x.epub")
        context.insert(book)
        let suite = PositionMigration.Marker(defaults: UserDefaults(suiteName: "apply-\(UUID().uuidString)")!)
        let result = PositionMigration.migrate(book: book, legacy: [], new: [chapter("a", "x")], context: context, marker: suite)
        #expect(try result.get() == nil)
    }
}

/// End to end on a real archive: the old extractor and the new one disagree on a book with a
/// multi-line style block, and a saved place still lands on the same word.
struct PositionMigrationEndToEndTests {
    private func write(_ epub: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("book.epub")
        try epub.write(to: url)
        return url
    }

    @Test func legacyAndNewExtractionDifferButThePlaceFollowsTheWord() throws {
        let style = "<style>\n  p { color: red; }\n  em { margin: 0 }\n</style>"
        let prose = (0..<60).map { "word\($0)" }.joined(separator: " ")
        let epub = EPUBFixture.epub(
            manifest: """
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>\
            <item id="aux" href="aux.xhtml" media-type="application/xhtml+xml"/>\
            <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
            """,
            spine: #"<itemref idref="c1"/><itemref idref="aux" linear="no"/><itemref idref="c2"/>"#,
            files: [
                ("c1.xhtml", EPUBFixture.xhtml("<p>\(prose)</p>", head: style)),
                ("aux.xhtml", EPUBFixture.xhtml("<p>Footnote text here.</p>")),
                ("c2.xhtml", EPUBFixture.xhtml("<h1>Two</h1><p>second chapter words live here</p>"))
            ])
        let url = try write(epub)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let legacy = LegacyExtraction.chapters(url: url)
        let doc = try EPUBParser.parse(url: url)
        let new = doc.chapters.map(ChapterWords.init)

        #expect(legacy.count == 3)       // old: c1, the linear="no" item, c2
        #expect(new.count == 2)          // new: c1, c2
        #expect(legacy[0].words.count > new[0].words.count) // the style block leaked before

        // Every word of the old chapter 1 that still exists lands on itself.
        let target = try #require(legacy[0].words.firstIndex(of: "word40"))
        let moved = PositionMigration.map(Pos(chapter: 0, word: target), legacy: legacy, new: new)
        #expect(new[moved.chapter].words[moved.word] == "word40")

        // And the old chapter 3 is now chapter 2.
        #expect(PositionMigration.map(Pos(chapter: 2, word: 1), legacy: legacy, new: new).chapter == 1)
    }

    /// The seven real books, read-only. Sampled saved positions in every old chapter must land on the
    /// same word of the new text wherever that word still exists. Skipped where the files are absent.
    @Test func realBooksKeepTheirPlace() throws {
        // The simulator's NSHomeDirectory is its own container; the Mac's home is SIMULATOR_HOST_HOME.
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSHomeDirectory()
        let dir = URL(fileURLWithPath: home)
            .appendingPathComponent("Documents/Development/Playwrite/the-second-time/final/epub")
        let books = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "epub" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !books.isEmpty else { return }
        #expect(books.count == 7, "expected the seven real books, found \(books.count)")

        var report: [String] = []
        for url in books {
            let legacy = LegacyExtraction.chapters(url: url)
            let doc = try EPUBParser.parse(url: url)
            let new = doc.chapters.map(ChapterWords.init)
            let newSources = Set(new.map(\.sourceID))
            let mapper = PositionMigration.Mapper(legacy: legacy, new: new)
            var checked = 0, same = 0, leakedPrefix = 0, droppedChapter = 0, wrong = 0
            for (c, chapter) in legacy.enumerated() {
                for w in stride(from: 0, to: chapter.words.count, by: 37) {
                    let moved = mapper.map(Pos(chapter: c, word: w))
                    checked += 1
                    let before = PositionMigration.normalize(chapter.words[w])
                    let landed = new.indices.contains(moved.chapter) && new[moved.chapter].words.indices.contains(moved.word)
                    if landed, PositionMigration.normalize(new[moved.chapter].words[moved.word]) == before {
                        same += 1
                    } else if !newSources.contains(chapter.sourceID) {
                        droppedChapter += 1   // the fix removed this whole spine item (linear="no" / cover page)
                    } else if landed, new[moved.chapter].sourceID == chapter.sourceID, w < 25 {
                        leakedPrefix += 1     // a word of the leaked <title> at the top: the place is the chapter start
                    } else {
                        wrong += 1
                    }
                }
            }
            report.append("\(url.lastPathComponent): legacy \(legacy.count) ch / \(legacy.reduce(0) { $0 + $1.words.count }) words, new \(new.count) ch / \(new.reduce(0) { $0 + $1.words.count }) words, sampled \(checked), same word \(same), leaked-title word -> chapter start \(leakedPrefix), dropped spine item \(droppedChapter), WRONG \(wrong)")
            #expect(checked > 0)
            // Every sampled place either lands on the same word, or sat on a word the fix removed
            // (and then lands in the same chapter). Anything else is a lost place.
            #expect(wrong == 0, "\(url.lastPathComponent): \(wrong)/\(checked) saved places moved to the wrong spot")
        }
        print("PM-REALBOOKS\n" + report.joined(separator: "\n"))
    }
}
