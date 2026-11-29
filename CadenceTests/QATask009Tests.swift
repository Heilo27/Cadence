import Testing
import Foundation
import SwiftData
@testable import Cadence

// TASK-009 adversarial QA (Worf). Written blind against the ticket, not against the implementer's tests.
// Expected values are literals; each test names the change that turns it red.

// MARK: - D1 / D2: sentence chunking

@MainActor
struct QATask009ChunkingTests {

    private func sentences(_ text: String, from: Int = 0) -> [Sentence] {
        SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: from)
    }
    private func chunks(_ text: String, from: Int = 0) -> [String] {
        sentences(text, from: from).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    private func weight(_ gap: String, _ before: String, _ after: String) -> Double {
        TimedToken.pauseWeight(forGap: Substring(gap), before: before, after: after)
    }

    // OC-T9-D1a. given: an opening quote (curly and straight) glued to an em dash, chunk started at the quoted word.
    // then: the opener stays with its sentence. Red if: `openerStart` goes back to "whitespace only".
    @Test(arguments: [
        ("He stopped. She said\u{2014}\u{201C}Wait,\u{201D} he replied.", 4, "\u{201C}Wait,\u{201D} he replied."),
        ("He stopped. She said\u{2014}\"Wait,\" he replied.", 4, "\"Wait,\" he replied."),
        ("He stopped. She said (\"Wait,\" he replied).", 4, "(\"Wait,\" he replied)."),
        ("He stopped. She said\u{2026}\u{201C}Wait,\u{201D} he replied.", 4, "\u{201C}Wait,\u{201D} he replied."),
    ] as [(String, Int, String)])
    func anOpenerAfterPunctuationIsKept(text: String, from: Int, expectedFirst: String) {
        #expect(chunks(text, from: from).first == expectedFirst)
    }

    // OC-T9-D1b. given: an opener-looking mark glued to a LETTER or a DIGIT (inside a word). then: it is not taken.
    // Red if: the new `before` test drops the isLetter / isNumber guard.
    @Test func aMarkGluedToALetterOrDigitIsNotAnOpener() {
        #expect(chunks("They sang rock\"n\"roll all night.", from: 3) == ["n\"roll all night."])
        #expect(chunks("They sang 5\"n\"roll all night.", from: 3) == ["n\"roll all night."])
    }

    // OC-T9-D2a. given: a digit after a period that is not an abbreviation. then: exactly two sentences, and the
    // aligner weighs the gap as a sentence end (1.5). Red if: the digit branch in `missedSplitPoints` is removed
    // (1 sentence) or the aligner stops using `isAbbreviationPeriod` (weight 0).
    @Test(arguments: [
        ("He said no. 4 men left.", ["He said no.", "4 men left."]),
        ("He left. No. 4 was best.", ["He left.", "No. 4 was best."]),
    ] as [(String, [String])])
    func aDigitAfterARealSentenceEndSplits(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    // Friday's TASK-009 decision: a period followed by a digit does not end a sentence (the 7eaa3aa default),
    // except lowercase "no.". Red if the digit branch is widened beyond "no".
    @Test(arguments: [
        "She counted them. 4 men were there.",
        "It was over. 1984 was a long way off.",
        "He said nos. 4 men left.",
        "He said art. 4 men left.",
    ])
    func anOrdinaryPeriodBeforeADigitStaysOneSentence(text: String) {
        #expect(chunks(text).count == 1)
    }

    @Test func chunkerAndAlignerAgreeOnNoFour() {
        #expect(chunks("He said no. 4 men left.").count == 2)
        #expect(weight(". ", "no", "4") == 1.5)
        // And on the capitalised form, where both must say "not a sentence end".
        #expect(chunks("He lives at No. 4 Privet Drive.").count == 1)
        #expect(weight(". ", "No", "4") == 0)
    }

    // OC-T9-D2b. given: reference abbreviations before a number. then: one sentence. Red if: an entry is
    // dropped from `continueBeforeDigit` or the capital-only guard is applied to the wrong set.
    @Test(arguments: [
        "See Fig. 4 for details.",
        "See Figs. 4 and 5 for details.",
        "He lives at No. 4 Privet Drive.",
        "See pp. 12 and 13.",
        "See p. 12 for the map.",
        "Read Vol. 3 first.",
        "Read Vols. 3 and 4 first.",
        "See Sec. 4 for the rule.",
        "Read Art. 5 of the code.",
        "Turn to ch. 4 now.",
        "Solve Eq. 7 for x.",
        "Read Pt. 2 tonight.",
        "Do Nos. 4 and 5 first.",
    ])
    func referenceAbbreviationsBeforeANumberDoNotSplit(text: String) {
        #expect(chunks(text).count == 1)
    }

    // OC-T9-D2c. Real book text: an abbreviation that is NOT on the lists, before a number, mid-sentence.
    // Before TASK-009 these were one sentence; the digit branch now cuts every one of them. Each is a
    // regression against ordinary prose (dates, dates with "ca.", numbered things).
    @Test(arguments: [
        "On Oct. 4 he left home.",
        "On Dec. 25 it snowed.",
        "It happened Sept. 11 of that year.",
        "He was born ca. 1850 in Ohio.",
        "Packed Jan. 1 and gone by noon.",
        "Take U.S. 40 west to the river.",
        "Prop. 8 passed by a narrow margin.",
        "Turn to Chap. 4 now.",
        "Do Ex. 4 for homework.",
        "It weighs approx. 5 pounds.",
    ])
    func unlistedAbbreviationsBeforeADigitStayOneSentence(text: String) {
        #expect(chunks(text).count == 1)
    }

    // OC-T9-D2d. Digits with no letter in the word: list markers and numbers stay out of the rule.
    @Test func numbersAndListMarkersAreNotCut() {
        // No letter in the word, so the new rule never applies: identical to the pre-TASK-009 result (1 chunk).
        #expect(chunks("The total was 3. 4 more came.").count == 1)
    }

    // OC-T9-D2e. Ellipsis, closers and the other abbreviations before a digit.
    @Test func ellipsisAndAlwaysContinueAbbreviationsBeforeADigit() {
        #expect(chunks("See Dr. 4 men left.").count == 1)
        #expect(chunks("He waited... 4 men left.").count == 1)
        #expect(chunks("He lives on St. 4 men left.").count == 1)
    }

    // OC-T9-D2f. Lowercase "no." before a digit is the accepted trade-off (FRD-narration NAR-1): "house no. 4"
    // splits, so that the answer "He said no. 4 men left." splits too. Expected behaviour, not a known issue.
    @Test func lowercaseNoBeforeADigitSplitsByDesign() {
        #expect(chunks("They live in house no. 4 on the hill.") == ["They live in house no.", "4 on the hill."])
    }

    // OC-T9-D2g. Empty / boundary input.
    @Test func degenerateInputsDoNotSplitOrCrash() {
        #expect(chunks("").isEmpty)
        #expect(chunks("4").count == 1)
        #expect(chunks("no. 4").count == 2)
        #expect(chunks("He said no.").count == 1)
    }

    // Rule 9: the digit rule has one home. Red if a second copy of the abbreviation lists appears in a consumer.
    @Test func theDigitRuleLivesInSentenceBoundaryOnly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for file in ["Speech/SentenceChunker.swift", "Speech/PauseShaper.swift", "Speech/HD/WordTimingAligner.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent("Cadence/\(file)"), encoding: .utf8)
            #expect(!text.contains("continueBeforeDigit"), "\(file) must ask SentenceBoundary, not carry the list")
            #expect(!text.contains("\"vol\""), "\(file) carries its own abbreviation literal")
        }
    }

    // promptVersion 8: the cache keyed by it. Red if the constant is left at 7 (stale bakes of the old chunking served).
    @Test func promptVersionIsEight() {
        #expect(ProsodyStore.promptVersion == 8)
    }
}

// MARK: - W1 / W2: import alerts and concurrent identical files

@Suite(.serialized) @MainActor
struct QATask009ImportTests {

    private func alert(_ t: String, _ m: String) -> ImportAlert { ImportAlert(title: t, message: m) }

    // OC-T9-W1a. Every pairing of locked / duplicate / failure, both orders.
    @Test func mergeTitlePrecedenceIsLockedOverDuplicateAndFailureOverAll() {
        let locked = alert(LibraryWriteAccess.readOnlyTitle, "L")
        let dup = alert(ImportAlert.duplicateTitle, "D")
        let fail = alert(ImportAlert.failureTitle, "F")
        #expect(locked.merged(with: dup).title == LibraryWriteAccess.readOnlyTitle)
        #expect(dup.merged(with: locked).title == LibraryWriteAccess.readOnlyTitle)
        #expect(locked.merged(with: fail).title == ImportAlert.failureTitle)
        #expect(fail.merged(with: locked).title == ImportAlert.failureTitle)
        #expect(dup.merged(with: fail).title == ImportAlert.failureTitle)
        #expect(fail.merged(with: dup).title == ImportAlert.failureTitle)
        #expect(dup.merged(with: dup).title == ImportAlert.duplicateTitle)
        #expect(locked.merged(with: locked).title == LibraryWriteAccess.readOnlyTitle)
        #expect(fail.merged(with: fail).title == ImportAlert.failureTitle)
        #expect(locked.merged(with: dup).message == "L\nD")
        #expect(dup.merged(with: locked).message == "D\nL")
    }

    // OC-T9-W1b. Through the importer: a locked notice already showing, then a duplicate posted. One alert, locked title, both lines.
    @Test func lockedThenDuplicateThroughPostKeepsTheLockedTitle() {
        let importer = BookImporter(access: LibraryWriteAccess(isReadOnly: true))
        importer.post(alert(LibraryWriteAccess.readOnlyTitle, LibraryWriteAccess.readOnlyImportMessage))
        importer.post(alert(ImportAlert.duplicateTitle, "Already in your library"))
        #expect(importer.alert?.title == LibraryWriteAccess.readOnlyTitle)
        #expect(importer.alert?.message == LibraryWriteAccess.readOnlyImportMessage + "\nAlready in your library")
    }

    private func sandbox() throws -> (root: URL, books: URL, covers: URL, inbox: URL, files: URL, container: ModelContainer) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("t9-\(UUID().uuidString)")
        let dirs = ["Books", "Covers", "Inbox", "Files"].map { root.appendingPathComponent($0) }
        for d in dirs { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return (root, dirs[0], dirs[1], dirs[2], dirs[3], container)
    }

    // OC-T9-W2a. given: the SAME invalid bytes under three names, imported at once by three callers.
    // then: each caller reports its OWN file name with a failure; no book, no file left behind.
    // Red if: a waiter swallows the first caller's error (alert missing a name) or a copy is left in Books.
    @Test func threeIdenticalInvalidFilesEachReportTheirOwnFailure() async throws {
        let s = try sandbox(); defer { try? FileManager.default.removeItem(at: s.root) }
        let bytes = Data("definitely not an epub".utf8)
        let urls = ["a.epub", "b.epub", "c.epub"].map { s.files.appendingPathComponent($0) }
        for u in urls { try bytes.write(to: u) }
        let importer = BookImporter(booksDirectory: s.books, coversDirectory: s.covers, inboxDirectories: [s.inbox])
        let ctx = s.container.mainContext
        let r0 = Task { @MainActor in await importer.importURLs([urls[0]], context: ctx) }
        let r1 = Task { @MainActor in await importer.importURLs([urls[1]], context: ctx) }
        let r2 = Task { @MainActor in await importer.importURLs([urls[2]], context: ctx) }
        await r0.value; await r1.value; await r2.value
        let message = try #require(importer.alert).message
        for n in ["a.epub", "b.epub", "c.epub"] { #expect(message.contains(n), "\(n) lost its error") }
        #expect(importer.alert?.title == ImportAlert.failureTitle)
        #expect(try ctx.fetchCount(FetchDescriptor<Book>()) == 0)
        #expect((try FileManager.default.contentsOfDirectory(atPath: s.books.path)).isEmpty)
        #expect(!importer.isImporting)
    }

    // OC-T9-W2b. given: the SAME valid EPUB under two names, imported at once.
    // then: one book on disk and in the store (count delta 1), the other caller is told duplicate, the book
    // title survives. Red if: the in-flight dedupe is removed (2 books) or the waiter's outcome is dropped.
    @Test func twoIdenticalValidFilesAtOnceAddOneBookAndReportOneDuplicate() async throws {
        let s = try sandbox(); defer { try? FileManager.default.removeItem(at: s.root) }
        let data = TestEPUBBuilder.epub(title: "Twin Book")
        let urls = ["x.epub", "y.epub"].map { s.files.appendingPathComponent($0) }
        for u in urls { try data.write(to: u) }
        let importer = BookImporter(booksDirectory: s.books, coversDirectory: s.covers, inboxDirectories: [s.inbox])
        let ctx = s.container.mainContext
        let r0 = Task { @MainActor in await importer.importURLs([urls[0]], context: ctx) }
        let r1 = Task { @MainActor in await importer.importURLs([urls[1]], context: ctx) }
        await r0.value; await r1.value
        let books = try ctx.fetch(FetchDescriptor<Book>())
        #expect(books.count == 1)
        #expect(books.first?.title == "Twin Book")
        #expect((try FileManager.default.contentsOfDirectory(atPath: s.books.path)).count == 1)
        #expect(importer.alert?.title == ImportAlert.duplicateTitle)
        #expect(importer.alert?.message.contains("Twin Book") == true)
        #expect(importer.lastImportedBookID == books.first?.id)
    }

    // OC-T9-W2c. A valid book and an invalid file at once: the book lands, the failure is reported, neither hides the other.
    @Test func aValidAndAnInvalidFileAtOnceEachGetTheirOutcome() async throws {
        let s = try sandbox(); defer { try? FileManager.default.removeItem(at: s.root) }
        let good = s.files.appendingPathComponent("good.epub"), bad = s.files.appendingPathComponent("bad.epub")
        try TestEPUBBuilder.epub(title: "Good One").write(to: good)
        try Data("junk".utf8).write(to: bad)
        let importer = BookImporter(booksDirectory: s.books, coversDirectory: s.covers, inboxDirectories: [s.inbox])
        let ctx = s.container.mainContext
        let r0 = Task { @MainActor in await importer.importURLs([good], context: ctx) }
        let r1 = Task { @MainActor in await importer.importURLs([bad], context: ctx) }
        await r0.value; await r1.value
        #expect(try ctx.fetch(FetchDescriptor<Book>()).map(\.title) == ["Good One"])
        #expect(importer.alert?.title == ImportAlert.failureTitle)
        #expect(importer.alert?.message.contains("bad.epub") == true)
    }

    // OC-T9-W2d. A failed import is not cached: the same bytes, imported again after the failure, fail again
    // (and a later fixed file with other bytes imports). Red if: `inFlight` entry survives the failure.
    @Test func aFailureLeavesNoStaleInFlightEntry() async throws {
        let s = try sandbox(); defer { try? FileManager.default.removeItem(at: s.root) }
        let bad = s.files.appendingPathComponent("bad.epub")
        try Data("junk".utf8).write(to: bad)
        let importer = BookImporter(booksDirectory: s.books, coversDirectory: s.covers, inboxDirectories: [s.inbox])
        let ctx = s.container.mainContext
        await importer.importURLs([bad], context: ctx)
        importer.alert = nil
        await importer.importURLs([bad], context: ctx)
        #expect(importer.alert?.title == ImportAlert.failureTitle)
        #expect(try ctx.fetchCount(FetchDescriptor<Book>()) == 0)
    }
}

// MARK: - W3: ReadingSession re-binding across a store swap

@Suite(.serialized) @MainActor
struct QATask009RebindTests {

    private func store() throws -> ModelContainer {
        try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private struct Rig {
        let session: ReadingSession
        let standIn: ModelContainer, real: ModelContainer
        let standInBook: Book, realBook: Book?
        let access: LibraryWriteAccess
        let cleanup: () -> Void
    }

    private func rig(realHasBook: Bool) async throws -> Rig {
        let standIn = try store(), real = try store()
        let name = "qa9-\(UUID().uuidString).epub"
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let file = URL.booksDirectory.appendingPathComponent(name)
        try TestEPUBBuilder.epub(title: "Swap", body: (1...40).map { "w\($0)" }.joined(separator: " ")).write(to: file)
        let id = UUID()
        let a = Book(id: id, title: "Swap", author: "A", storedFilename: name)
        standIn.mainContext.insert(a); try standIn.mainContext.save()
        var b: Book?
        if realHasBook {
            b = Book(id: id, title: "Swap", author: "A", storedFilename: name)
            real.mainContext.insert(b!); try real.mainContext.save()
        }
        let access = LibraryWriteAccess(isReadOnly: true)
        let session = ReadingSession(book: a, context: standIn.mainContext, library: LibraryStore(access: access), appleEngine: QuietAudio.appleEngine())
        await session.load()
        return Rig(session: session, standIn: standIn, real: real, standInBook: a, realBook: b, access: access,
                   cleanup: { try? FileManager.default.removeItem(at: file) })
    }

    private func progressCount(_ c: ModelContainer) throws -> Int {
        // A FRESH context on the same container: only what was actually saved is visible (B4).
        try ModelContext(c).fetchCount(FetchDescriptor<ReadingProgress>())
    }

    private func savedWordIndexes(_ c: ModelContainer) throws -> [Int] {
        try ModelContext(c).fetch(FetchDescriptor<ReadingProgress>()).map(\.wordIndex)
    }

    // OC-T9-W3x. given: the real store holds the same book under a newer title. when: the session re-binds.
    // then: the title the reader's top bar shows is the real store's, not the discarded stand-in's.
    // Red if: the reader keeps showing the `Book` it was opened with.
    @Test func afterRebindTheTitleIsTheRealStoresTitle() async throws {
        let r = try await rig(realHasBook: true); defer { r.cleanup() }
        r.realBook?.title = "Swap, Second Edition"
        try r.real.mainContext.save()
        #expect(r.session.title == "Swap")
        #expect(r.session.rebind(to: r.real.mainContext))
        #expect(r.session.title == "Swap, Second Edition")
    }

    // OC-T9-W3a. given: a session opened on the stand-in, the real store takes over with the same book.
    // when: access lifts and the user scrolls. then: the write lands in the REAL store's book (count delta 1,
    // identity = realBook), and the stand-in gets nothing. Red if: `rebind` forgets to swap `book` or `context`.
    @Test func afterRebindSavesGoToTheRealStore() async throws {
        let r = try await rig(realHasBook: true); defer { r.cleanup() }
        #expect(r.session.rebind(to: r.real.mainContext))
        r.access.setReadOnly(false)
        r.session.noteSilentScroll(toWord: 7)
        #expect(try savedWordIndexes(r.real) == [7], "saved through a fresh context")
        #expect(try progressCount(r.real) == 1)
        #expect(try progressCount(r.standIn) == 0)
        #expect(r.standInBook.progress == nil)
        #expect(!r.standIn.mainContext.hasChanges)
        #expect(r.session.isReadOnly == false)
    }

    // OC-T9-W3b. given: the real book already has stored progress. when: rebind then scroll.
    // then: that ReadingProgress is updated in place (still exactly 1). Red if: a second row is inserted.
    @Test func rebindOntoAnExistingProgressRowUpdatesItInPlace() async throws {
        let r = try await rig(realHasBook: true); defer { r.cleanup() }
        let existing = ReadingProgress()
        existing.wordIndex = 30
        r.real.mainContext.insert(existing); r.realBook?.progress = existing
        try r.real.mainContext.save()
        #expect(r.session.rebind(to: r.real.mainContext))
        r.access.setReadOnly(false)
        r.session.noteSilentScroll(toWord: 5)
        #expect(try progressCount(r.real) == 1)
        #expect(try savedWordIndexes(r.real) == [5], "updated in place and saved")
    }

    // OC-T9-W3c. given: the new store lacks the book. then: rebind says false, the session is read-only
    // even though access is writable, and NOTHING is written to either store. Red if: `storeLost` is not
    // part of `isReadOnly`, or `saveProgress` loses its guard.
    @Test func aMissingBookStopsEveryWrite() async throws {
        let r = try await rig(realHasBook: false); defer { r.cleanup() }
        r.access.setReadOnly(false)
        #expect(r.session.rebind(to: r.real.mainContext) == false)
        #expect(r.session.isReadOnly)
        r.session.noteSilentScroll(toWord: 9)
        r.session.setSpeechRate(1.7)
        r.session.saveProgress(throttled: false)
        #expect(try progressCount(r.real) == 0)
        #expect(try progressCount(r.standIn) == 0)
        #expect(r.standInBook.progress == nil)
        #expect(!r.standIn.mainContext.hasChanges)
        #expect(!r.real.mainContext.hasChanges)
    }

    // OC-T9-W3d. A lost store is recoverable: a later rebind to a store that does have the book resumes saving.
    @Test func aLaterRebindToAStoreWithTheBookRecovers() async throws {
        let r = try await rig(realHasBook: false); defer { r.cleanup() }
        r.access.setReadOnly(false)
        #expect(r.session.rebind(to: r.real.mainContext) == false)
        let third = try store()
        let again = Book(id: r.standInBook.id, title: "Swap", author: "A", storedFilename: r.standInBook.storedFilename)
        third.mainContext.insert(again); try third.mainContext.save()
        #expect(r.session.rebind(to: third.mainContext))
        #expect(r.session.isReadOnly == false)
        r.session.noteSilentScroll(toWord: 4)
        #expect(again.progress?.wordIndex == 4)
        #expect(try progressCount(r.real) == 0)
    }

    // OC-T9-W3e. Notice semantics: locked access shows the notice, a lost store does not claim "locked".
    @Test func theLockedNoticeFollowsAccessNotTheLostStore() async throws {
        let r = try await rig(realHasBook: false); defer { r.cleanup() }
        #expect(r.session.readOnlyNotice == LibraryWriteAccess.readOnlyReaderNotice)
        r.access.setReadOnly(false)
        _ = r.session.rebind(to: r.real.mainContext)
        #expect(r.session.readOnlyNotice == nil)
        #expect(r.session.isReadOnly)
    }

    // OC-T9-W3f. Rebinding to the very same context is a harmless no-op that keeps saving to it.
    @Test func rebindToTheSameContextKeepsSaving() async throws {
        let r = try await rig(realHasBook: true); defer { r.cleanup() }
        r.access.setReadOnly(false)
        #expect(r.session.rebind(to: r.standIn.mainContext))
        r.session.noteSilentScroll(toWord: 2)
        #expect(r.standInBook.progress?.wordIndex == 2)
        #expect(try progressCount(r.standIn) == 1)
    }
}
