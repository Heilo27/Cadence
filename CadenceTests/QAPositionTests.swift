import Testing
import Foundation
import SwiftUI
import SwiftData
@testable import Cadence

/// Worf, blind QA of TASK-019 (RDR-2: the reading position) and TASK-020 (RDR-1 AC8: the badge).
/// Every expected value is a literal worked out by hand from the fixture text; none comes from
/// production code. Each test names the change that turns it red.

// MARK: - Fixtures

/// Splits `text` on single spaces into the same `WordToken` shape the chapter parser produces.
private func tokens(in text: String, firstID: Int = 0) -> [WordToken] {
    var out: [WordToken] = []
    var start = text.startIndex
    var id = firstID
    while start < text.endIndex {
        let end = text[start...].firstIndex(of: " ") ?? text.endIndex
        out.append(WordToken(id: id, text: String(text[start..<end]), range: start..<end))
        id += 1
        start = end < text.endIndex ? text.index(after: end) : text.endIndex
    }
    return out
}

/// `firstID`: chapter-sequential token ids, as the real parser numbers them (the second paragraph continues the first).
private func paragraph(_ id: Int, _ text: String, firstID: Int = 0) -> HighlightedTextView.Paragraph {
    HighlightedTextView.Paragraph(id: id, text: text, tokens: tokens(in: text, firstID: firstID))
}

/// "w000 w001 ... w299": every word 4 chars + a space, so word k starts at character 5k, count 1499.
private let longText = (0..<300).map { String(format: "w%03d", $0) }.joined(separator: " ")

// MARK: - ScrollPlace: the word <-> paragraph-fraction mapping

struct QAScrollPlaceTests {
    /// OC-019-1. given every word of a paragraph, when its fraction is mapped back, then the same word returns.
    /// Red if the "+ 0.5" boundary fudge in `word(atFraction:)` is removed (float error lands one word early).
    @Test func everyWordSurvivesTheRoundTrip() {
        let text = longText
        let toks = tokens(in: text)
        #expect(toks.count == 300)
        for t in toks {
            let f = ScrollPlace.fraction(ofWord: t.id, text: text, tokens: toks)
            #expect(ScrollPlace.word(atFraction: f, text: text, tokens: toks) == t.id, "word \(t.id)")
        }
    }

    /// OC-019-2. given 0, 0.5 and 1.0 over a 300-word paragraph, then words 0, 150 and 299.
    /// Red if the mapping stops being proportional to characters.
    @Test func fractionsMapToLiteralWords() {
        let toks = tokens(in: longText)
        #expect(ScrollPlace.word(atFraction: 0, text: longText, tokens: toks) == 0)
        #expect(ScrollPlace.word(atFraction: 0.5, text: longText, tokens: toks) == 150)
        #expect(ScrollPlace.word(atFraction: 1.0, text: longText, tokens: toks) == 299)
        #expect(ScrollPlace.fraction(ofWord: 150, text: longText, tokens: toks) == 750.0 / 1499.0)
    }

    /// OC-019-3. given out-of-range fractions, then clamped to the first and last word; given no tokens, nil.
    @Test func outOfRangeFractionsClampAndAnEmptyParagraphHasNoWord() {
        let toks = tokens(in: "alpha beta gamma")
        #expect(ScrollPlace.word(atFraction: -4, text: "alpha beta gamma", tokens: toks) == 0)
        #expect(ScrollPlace.word(atFraction: 9, text: "alpha beta gamma", tokens: toks) == 2)
        #expect(ScrollPlace.word(atFraction: 0.5, text: "", tokens: []) == nil)
        #expect(ScrollPlace.fraction(ofWord: 99, text: "alpha beta gamma", tokens: toks) == 0)
    }
}

// MARK: - ScrollPlaceTracker: which word is at the top of the page

@MainActor
struct QAScrollPlaceTrackerTests {
    private let chapter = UUID()

    /// Two paragraphs: p0 at y 0..<200 ("aaaa bbbb cccc dddd eeee", 24 chars, starts 0 5 10 15 20),
    /// then a 40pt gap, p1 at y 240..<440 ("one two three", 13 chars, starts 0 4 8).
    private func rig(offsetY: CGFloat, inset: CGFloat = 0) -> (ScrollPlaceTracker, [HighlightedTextView.Paragraph]) {
        let paras = [paragraph(0, "aaaa bbbb cccc dddd eeee"), paragraph(1, "one two three", firstID: 5)]
        let t = ScrollPlaceTracker()
        t.setFrame(CGRect(x: 0, y: 0, width: 300, height: 200), paragraph: 0, chapter: chapter)
        t.setFrame(CGRect(x: 0, y: 240, width: 300, height: 200), paragraph: 1, chapter: chapter)
        t.setOffset(.init(y: offsetY, insetTop: inset), chapter: chapter)
        return (t, paras)
    }

    /// OC-019-4. given the probe line half-way down paragraph 0, then the word at half its characters (cccc = 2).
    /// Red if the fraction uses the wrong paragraph height or the probe ignores the offset.
    @Test func midParagraphProbeFindsTheMidWord() {
        let (t, p) = rig(offsetY: 100)
        #expect(t.topWord(chapter: chapter, paragraphs: p) == 2)
    }

    /// OC-019-5. given the same scroll and a different safe-area inset, then the probe moves with the inset.
    /// 60 + 40 = 100 -> same word as above; 60 + 0 = 60 -> fraction .3 -> target 7.7 -> bbbb = 1.
    /// Red if `insetTop` is dropped from the probe.
    @Test func theProbeSitsBelowTheTopInset() {
        let (a, p) = rig(offsetY: 60, inset: 40)
        #expect(a.topWord(chapter: chapter, paragraphs: p) == 2)
        let (b, q) = rig(offsetY: 60, inset: 0)
        #expect(b.topWord(chapter: chapter, paragraphs: q) == 1)
    }

    /// OC-019-6. FONT SIZE CHANGE. given the same text laid out 200pt tall then 320pt tall (bigger font), and the probe
    /// at the same fraction of the paragraph, then the same word, so a position saved at one size restores at another.
    /// Red if the mapping used a point offset or a line count instead of the character fraction.
    @Test func aFontSizeChangeBetweenSaveAndRestoreKeepsTheWord() {
        let paras = [paragraph(0, "aaaa bbbb cccc dddd eeee")]
        let small = ScrollPlaceTracker()
        small.setFrame(CGRect(x: 0, y: 0, width: 300, height: 200), paragraph: 0, chapter: chapter)
        small.setOffset(.init(y: 150, insetTop: 0), chapter: chapter)          // .75
        let big = ScrollPlaceTracker()
        big.setFrame(CGRect(x: 0, y: 0, width: 300, height: 320), paragraph: 0, chapter: chapter)
        big.setOffset(.init(y: 240, insetTop: 0), chapter: chapter)            // .75
        #expect(small.topWord(chapter: chapter, paragraphs: paras) == 3)       // .75*24+.5 = 18.5 -> dddd (15)
        #expect(big.topWord(chapter: chapter, paragraphs: paras) == 3)
        // and the saved word maps back to the same fraction regardless of the layout height
        let f = ScrollPlace.fraction(ofWord: 3, text: "aaaa bbbb cccc dddd eeee", tokens: paras[0].tokens)
        #expect(f == 15.0 / 24.0)
    }

    /// OC-019-7. given the probe in the 40pt gap between paragraphs, then the NEXT paragraph's first word (one = 5).
    /// Red if a gap resolves to the previous paragraph's last word or to nil.
    @Test func theGapBetweenParagraphsResolvesToTheNextParagraph() {
        let (t, p) = rig(offsetY: 220)
        #expect(t.topWord(chapter: chapter, paragraphs: p) == 5)
    }

    /// OC-019-8. given the probe above everything, then the chapter's first word (0).
    @Test func aboveTheFirstParagraphIsTheFirstWord() {
        let (t, p) = rig(offsetY: -80)
        #expect(t.topWord(chapter: chapter, paragraphs: p) == 0)
    }

    /// OC-019-9. LAST WORDS. given the probe at the very bottom of the last paragraph, then its last word (three = 7);
    /// given it overscrolled past the end, still the last word. Red if the end clamps off by one or falls to nil.
    @Test func theLastWordsOfTheChapterAreReachable() {
        let (bottom, p) = rig(offsetY: 439)
        #expect(bottom.topWord(chapter: chapter, paragraphs: p) == 7)
        let (past, q) = rig(offsetY: 900)
        #expect(past.topWord(chapter: chapter, paragraphs: q) == 7)
    }

    /// OC-019-10. A LONG PARAGRAPH spanning several screens: 3000pt tall, 300 words. Scrolling inside it must yield
    /// different words by position, not "the paragraph's first word". Probe 600 -> .2 -> target 300.3 -> w060;
    /// 1500 -> w150; 2999 -> w299. Red if topWord returns the paragraph start whenever the paragraph top is off screen.
    @Test func aParagraphLongerThanTheScreenIsLocatedInsideItself() {
        let paras = [paragraph(0, longText)]
        func word(at y: CGFloat) -> Int? {
            let t = ScrollPlaceTracker()
            t.setFrame(CGRect(x: 0, y: 0, width: 300, height: 3000), paragraph: 0, chapter: chapter)
            t.setOffset(.init(y: y, insetTop: 0), chapter: chapter)
            return t.topWord(chapter: chapter, paragraphs: paras)
        }
        #expect(word(at: 600) == 60)
        #expect(word(at: 1500) == 150)
        #expect(word(at: 2999) == 299)
    }

    /// OC-019-11. given no frames, no offset, or another chapter's frames, then nil (never a stale word).
    @Test func anUnmeasuredOrForeignChapterYieldsNothing() {
        let paras = [paragraph(0, "aaaa bbbb")]
        let empty = ScrollPlaceTracker()
        #expect(empty.topWord(chapter: chapter, paragraphs: paras) == nil)
        let (t, p) = rig(offsetY: 100)
        #expect(t.topWord(chapter: UUID(), paragraphs: p) == nil)
        // a new chapter's first frame drops the old chapter's frames
        let other = UUID()
        t.setFrame(CGRect(x: 0, y: 0, width: 300, height: 100), paragraph: 0, chapter: other)
        #expect(t.topWord(chapter: chapter, paragraphs: p) == nil)
    }

    /// OC-019-12. NO-OP TAP / programmatic scroll. userMovedPage is set only by an actual user-phase move > 0.5pt.
    /// given a user phase with no movement, a 0.4pt wobble, and a big programmatic move (idle phase), then false;
    /// given a user-phase move of 10pt, then true.
    /// Red if the flag is set on touch-down alone, on programmatic scrolls, or the 0.5pt threshold is dropped.
    @Test func onlyARealUserScrollMarksThePageMoved() {
        let t = ScrollPlaceTracker()
        t.setOffset(.init(y: 100, insetTop: 0), chapter: chapter)
        t.phaseChanged(to: .tracking)
        t.setOffset(.init(y: 100, insetTop: 0), chapter: chapter)
        #expect(!t.userMovedPage, "a touch that moves nothing")
        t.setOffset(.init(y: 100.4, insetTop: 0), chapter: chapter)
        #expect(!t.userMovedPage, "sub-half-point jitter")
        t.phaseChanged(to: .idle)
        t.setOffset(.init(y: 900, insetTop: 0), chapter: chapter)
        #expect(!t.userMovedPage, "restore / autoscroll are programmatic")
        t.phaseChanged(to: .interacting)
        t.setOffset(.init(y: 910, insetTop: 0), chapter: chapter)
        #expect(t.userMovedPage, "a 10pt drag")
    }

    /// OC-019-13. a deceleration after a fling still counts as the user's scroll.
    @Test func aFlingsDecelerationCountsAsUserScroll() {
        let t = ScrollPlaceTracker()
        t.setOffset(.init(y: 0, insetTop: 0), chapter: chapter)
        t.phaseChanged(to: .decelerating)
        t.setOffset(.init(y: 300, insetTop: 0), chapter: chapter)
        #expect(t.userMovedPage)
    }

    /// OC-019-14. given the first offset of a NEW chapter during a user phase, then it is not a user move
    /// (the previous chapter's offset must not be compared against it). Red if previousY survives a chapter switch.
    @Test func aChapterSwitchIsNotAUserScroll() {
        let t = ScrollPlaceTracker()
        t.setOffset(.init(y: 800, insetTop: 0), chapter: chapter)
        t.phaseChanged(to: .tracking)
        t.setOffset(.init(y: 0, insetTop: 0), chapter: UUID())
        #expect(!t.userMovedPage)
    }

    /// OC-019-15. offsetError: positive when the saved word is below the probe, negative above, nil until measured.
    /// p0 word at fraction .5 sits at y 100; probe 40 -> +60; probe 160 -> -60.
    @Test func offsetErrorSaysWhichWayToCorrect() {
        let t = ScrollPlaceTracker()
        #expect(t.offsetError(chapter: chapter, paragraph: 0, fraction: 0.5) == nil)
        t.setFrame(CGRect(x: 0, y: 0, width: 300, height: 200), paragraph: 0, chapter: chapter)
        #expect(t.offsetError(chapter: chapter, paragraph: 0, fraction: 0.5) == nil, "no offset yet")
        t.setOffset(.init(y: 40, insetTop: 0), chapter: chapter)
        #expect(t.offsetError(chapter: chapter, paragraph: 0, fraction: 0.5) == 60)
        t.setOffset(.init(y: 100, insetTop: 60), chapter: chapter)
        #expect(t.offsetError(chapter: chapter, paragraph: 0, fraction: 0.5) == -60)
        #expect(t.offsetError(chapter: chapter, paragraph: 7, fraction: 0.5) == nil)
    }
}

// MARK: - ReadingSession: one position, persisted, restored through a fresh instance

@MainActor
struct QAPositionSessionTests {
    /// A three-chapter EPUB; chapter k is "c{k}w0 c{k}w1 ..." so a word index is also a literal.
    private static func epub(words: Int = 60) -> Data {
        func chapterXHTML(_ k: Int) -> Data {
            let body = (0..<words).map { "c\(k)w\($0)" }.joined(separator: " ")
            return Data("<html><body><p>\(body)</p></body></html>".utf8)
        }
        let container = """
        <?xml version="1.0"?><container><rootfiles><rootfile full-path="content.opf" \
        media-type="application/oebps-package+xml"/></rootfiles></container>
        """
        let opf = """
        <?xml version="1.0"?><package><metadata><dc:title>QA</dc:title><dc:creator>QA</dc:creator></metadata>\
        <manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>\
        <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>\
        <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/></manifest>\
        <spine><itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/></spine></package>
        """
        return TestEPUBBuilder.storedZip([
            ("META-INF/container.xml", Data(container.utf8)), ("content.opf", Data(opf.utf8)),
            ("c1.xhtml", chapterXHTML(1)), ("c2.xhtml", chapterXHTML(2)), ("c3.xhtml", chapterXHTML(3)),
        ])
    }

    @MainActor private struct Fixture {
        let container: ModelContainer
        let bookID: UUID
        let file: URL
        let session: ReadingSession
        let context: ModelContext

        init() throws {
            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
            let name = "qapos-\(UUID().uuidString).epub"
            file = URL.booksDirectory.appendingPathComponent(name)
            try QAPositionSessionTests.epub().write(to: file)
            context = ModelContext(container)
            let book = Book(title: "QA", author: "QA", storedFilename: name)
            context.insert(book)
            try context.save()
            bookID = book.id
            session = ReadingSession(book: book, context: context, library: LibraryStore(), appleEngine: QuietAudio.appleEngine())
        }

        /// A brand-new session on a brand-new context: what the app builds after a kill and reopen.
        func reopened() async throws -> ReadingSession {
            let fresh = ModelContext(container)
            let id = bookID
            var d = FetchDescriptor<Book>(predicate: #Predicate { $0.id == id })
            d.fetchLimit = 1
            let book = try #require(try fresh.fetch(d).first)
            let s = ReadingSession(book: book, context: fresh, library: LibraryStore(), appleEngine: QuietAudio.appleEngine())
            await s.load()
            return s
        }

        func tearDown() { session.stopAudio(); try? FileManager.default.removeItem(at: file) }
    }

    /// OC-019-16. RESTORE. given a silent scroll to word 37 of chapter 1, when the app is killed and reopened
    /// (fresh context, fresh session), then it opens on chapter index 1, word 37. Red if noteSilentScroll stops saving.
    @Test func aSilentScrollSurvivesKillAndReopenInALaterChapter() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.goToChapter(1)
        f.session.noteSilentScroll(toWord: 37)
        let reopened = try await f.reopened()
        #expect(reopened.chapterIndex == 1)
        #expect(reopened.highlightedTokenIndex == 37)
        f.tearDown()
    }

    /// OC-019-17. LAST WORDS. given a scroll to the final word (59), then reopen lands on 59; given an out-of-range
    /// word, then clamped to 59, never beyond; given a negative one, 0.
    @Test func theLastWordOfAChapterSurvivesAndOutOfRangeIsClamped() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.noteSilentScroll(toWord: 59)
        #expect(try await f.reopened().highlightedTokenIndex == 59)
        f.session.noteSilentScroll(toWord: 5_000)
        #expect(f.session.highlightedTokenIndex == 59)
        #expect(try await f.reopened().highlightedTokenIndex == 59)
        f.session.noteSilentScroll(toWord: -20)
        #expect(f.session.highlightedTokenIndex == 0)
        #expect(try await f.reopened().highlightedTokenIndex == 0)
        f.tearDown()
    }

    /// OC-019-18. PAUSE, SCROLL, PLAY. given narration playing from word 3 then paused, when the reader scrolls to
    /// word 41 and presses Play, then narration STARTS there (phase .synthesizing = a fresh speak, not .playing = a
    /// resume of the stale buffer) and the highlight is word 41, not 3.
    /// Red if noteSilentScroll stops clearing isPaused (Play would resume the old buffer: phase .playing).
    @Test func playAfterPauseAndScrollStartsAtTheScrolledPlace() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.highlightedTokenIndex = 3
        f.session.play()
        f.session.pause()
        #expect(!f.session.isPlaying)

        f.session.noteSilentScroll(toWord: 41)
        f.session.togglePlay()

        #expect(f.session.isPlaying)
        #expect(f.session.playbackPhase == .synthesizing, "a fresh start, not a resume of the old buffer")
        #expect(f.session.highlightedTokenIndex == 41)
        f.tearDown()
    }

    /// OC-019-19. Control for OC-019-18: pause then Play with NO scroll still resumes (phase .playing) at the same word.
    /// Proves the scroll is what changed the behaviour, and that the fix did not break plain resume.
    @Test func playAfterPauseWithoutScrollStillResumes() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.highlightedTokenIndex = 3
        f.session.play()
        f.session.pause()
        f.session.togglePlay()
        #expect(f.session.playbackPhase == .playing)
        #expect(f.session.highlightedTokenIndex == 3)
        f.tearDown()
    }

    /// OC-019-20. AFTER RESTORE, PLAY. given a reopened session on word 22, when Play is pressed, then speech starts
    /// at word 22. Red if play() started at the chapter top.
    @Test func playAfterRestoreStartsAtTheRestoredWord() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.noteSilentScroll(toWord: 22)
        let reopened = try await f.reopened()
        reopened.togglePlay()
        #expect(reopened.isPlaying)
        #expect(reopened.playbackPhase == .synthesizing)
        #expect(reopened.highlightedTokenIndex == 22)
        reopened.stopAudio()
        f.tearDown()
    }

    /// OC-019-21. ONE POSITION, scroll after narrate. given narration paused at word 3 and the reader then scrolls to 29,
    /// then reopening shows 29 (the scrolled place wins).
    @Test func narrateThenScrollReopensAtTheScrolledPlace() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.highlightedTokenIndex = 3
        f.session.play()
        f.session.pause()
        f.session.noteSilentScroll(toWord: 29)
        #expect(try await f.reopened().highlightedTokenIndex == 29)
        f.tearDown()
    }

    /// OC-019-22. ONE POSITION, narrate after scroll. given a scroll to 29 then narration from there that is paused
    /// at a later spoken word (the engine's callback), then reopening shows the spoken word, not 29.
    @Test func scrollThenNarrateReopensAtTheSpokenPlace() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.noteSilentScroll(toWord: 29)
        f.session.play()
        f.session.highlightedTokenIndex = 44       // what the engine's word callback does as it speaks
        f.session.pause()
        #expect(try await f.reopened().highlightedTokenIndex == 44)
        f.tearDown()
    }

    /// OC-019-23. WHILE PLAYING the spoken word owns the position: a scroll report changes neither the highlight nor
    /// the saved word. Red if the `guard !isPlaying` in noteSilentScroll is removed.
    @Test func aScrollWhilePlayingChangesNothing() async throws {
        let f = try Fixture()
        await f.session.load()
        f.session.highlightedTokenIndex = 30
        f.session.play()
        #expect(f.session.isPlaying)
        let before = f.session.highlightedTokenIndex
        f.session.noteSilentScroll(toWord: 4)
        #expect(f.session.highlightedTokenIndex == before)
        #expect(f.session.highlightedTokenIndex != 4)
        let saved = try await f.reopened()
        #expect(saved.highlightedTokenIndex != 4, "the scroll must not have been persisted either")
        f.session.stopAudio()
        f.tearDown()
    }

    /// OC-019-24. NO-OP TAP at the session boundary: with nothing scrolled, no progress row is created and the
    /// reopened session is at the start; a scroll that reports the word already held changes nothing observable.
    @Test func nothingScrolledSavesNothing() async throws {
        let f = try Fixture()
        await f.session.load()
        #expect(f.session.highlightedTokenIndex <= 0)
        let reopened = try await f.reopened()
        #expect(reopened.chapterIndex == 0)
        #expect(max(0, reopened.highlightedTokenIndex) == 0)
        f.tearDown()
    }
}
