import Testing
import SwiftUI
import SwiftData
import UIKit
@testable import Cadence

/// TASK-027 blind QA (Worf): the touch-and-hold guard (`ReaderChromeModel.longPressMovesPlace`) and the
/// VoiceOver "Read from here" action (FRD-reader RDR-1 AC3, AC5; RDR-2 AC5). Expected values are literals.
@MainActor
struct QATask027HoldGuardTests {
    private let t0 = ContinuousClock.now
    private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }
    private func opened() -> ReaderChromeModel {
        let m = ReaderChromeModel(); m.contentAppeared(now: t0); return m
    }

    /// OC-027-W1 · RDR-1 AC3 · class:happy
    /// Given a page at rest and a finger that went down and stayed, when the hold completes, then it moves the place.
    /// Red if: the guard is inverted or always false (a hold never moves the place).
    @Test func aHoldOnAPageAtRestMovesThePlace() {
        let m = opened()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5000))
        #expect(m.longPressMovesPlace() == true)
    }

    /// OC-027-W2 · RDR-1 AC3 · class:negative
    /// Given the finger is dragging the page, when a hold completes, then it moves nothing.
    /// Red if: the `inMotion` term is dropped from the guard.
    @Test func aHoldWhileTheFingerIsDraggingMovesNothing() {
        let m = opened()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5000))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(5100))
        #expect(m.longPressMovesPlace() == false)
    }

    /// OC-027-W3 · RDR-1 AC3 · class:negative
    /// Given the page is coasting after a fling, when a hold completes, then it moves nothing.
    /// Red if: the `inMotion` term is dropped from the guard.
    @Test func aHoldWhileThePageCoastsMovesNothing() {
        let m = opened()
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(5000))
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(5100))
        #expect(m.longPressMovesPlace() == false)
    }

    /// OC-027-W4 · RDR-1 AC3 · class:negative
    /// Given the finger that caught a coasting page is still down, when a hold completes, then it moves nothing.
    /// Red if: the `touchStoppedFling` term is dropped from the guard.
    @Test func aHoldByTheFingerThatCaughtAFlingMovesNothing() {
        let m = opened()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        #expect(m.longPressMovesPlace() == false)
    }

    /// OC-027-W5 · RDR-1 AC3 · class:boundary
    /// Given a catch that lifted and a fresh touch afterwards, when that touch holds, then it moves the place
    /// (the catch refusal lasts one touch only).
    /// Red if: the catch flag outlives the touch that caught the fling.
    @Test func aFreshHoldAfterACaughtFlingHasLiftedMovesThePlace() {
        let m = opened()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(4600))
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(9000))
        #expect(m.longPressMovesPlace() == true)
    }

    /// OC-027-W6 · RDR-1 AC3 · class:boundary
    /// Given a drag that has just lifted (page idle, motion stamped 1 ms ago) and a new touch, when it holds, then it
    /// moves the place: a hold needs no quiet window, it already lasted half a second.
    /// Red if: a quiet-window check is added to the hold.
    @Test func aHoldNeedsNoQuietWindowAfterAScroll() {
        let m = opened()
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(5000))
        m.scrollPhaseChanged(from: .interacting, to: .idle, now: at(5100))
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5101))
        #expect(m.longPressMovesPlace() == true)
    }

    /// OC-027-W7 · RDR-1 AC3 · class:negative
    /// Given the bars are hidden or showing, when a hold completes, then the bars are exactly as they were and the
    /// pending countdown is untouched.
    /// Red if: the hold path toggles the bars or restarts the countdown.
    @Test func aHoldLeavesTheBarsAndTheirCountdownAlone() {
        let shown = opened()
        let deadline = shown.idleDeadline
        let token = shown.idleToken
        _ = shown.longPressMovesPlace()
        #expect(shown.isShown == true)
        #expect(shown.idleDeadline == deadline)
        #expect(shown.idleToken == token)

        let hidden = opened()
        hidden.idleElapsed(now: at(3000))
        _ = hidden.longPressMovesPlace()
        #expect(hidden.isShown == false)
        #expect(hidden.idleDeadline == nil)
    }
}

/// A real session over a three-chapter book whose chapters each have three paragraphs of 5, 4 and 6 words
/// ("c{k}p{i}w{j}"), so a paragraph's first word is a literal: 0, 5, 9.
@MainActor
private struct ParagraphBook {
    let container: ModelContainer
    let book: Book
    let file: URL
    let session: ReadingSession

    static func epub() -> Data {
        func xhtml(_ k: Int) -> Data {
            let counts = [5, 4, 6]
            let body = counts.enumerated().map { i, n in
                "<p>" + (0..<n).map { "c\(k)p\(i)w\($0)" }.joined(separator: " ") + "</p>"
            }.joined()
            return Data("<html><body>\(body)</body></html>".utf8)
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
            ("c1.xhtml", xhtml(1)), ("c2.xhtml", xhtml(2)), ("c3.xhtml", xhtml(3)),
        ])
    }

    init() throws {
        container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let name = "qa027-\(UUID().uuidString).epub"
        file = URL.booksDirectory.appendingPathComponent(name)
        try Self.epub().write(to: file)
        book = Book(title: "QA", author: "QA", storedFilename: name)
        container.mainContext.insert(book)
        try container.mainContext.save()
        session = ReadingSession(book: book, context: container.mainContext, library: LibraryStore(), appleEngine: QuietAudio.appleEngine())
    }

    func tearDown() { session.stopAudio(); try? FileManager.default.removeItem(at: file) }
}

/// SEAM TESTS, not touch-driven ones: they call `ReaderHold.complete`, the function the view's long-press
/// closure calls, and prove the scroll guard sits in it. That the gesture reaches it from a real finger is
/// covered by the UI suites (TapAndHoldUITests, QATask027AttackUITests).
@MainActor
struct QATask027HoldSeamTests {
    private let t0 = ContinuousClock.now

    /// OC-027-G1a . RDR-1 AC3 . class:negative
    /// Given the finger is dragging the page, when a hold completes on the paragraph starting at word 5, then the
    /// saved place and the highlighted word stay at 2.
    /// Red if: `ReaderHold.complete` seeks without asking the chrome guard.
    @Test func aCompletedHoldWhileScrollingLeavesThePlaceWhereItWas() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .tracking, to: .interacting, now: t0 + .seconds(5))
        ReaderHold.recognised(chrome: chrome)
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 2)
        #expect(f.book.progress?.wordIndex == 2)
        f.tearDown()
    }

    /// OC-027-G1b . RDR-1 AC3 . class:happy
    /// Given a page at rest, when a hold completes on the paragraph starting at word 5, then the highlighted word and
    /// the saved place are both 5, and the bars are as they were.
    /// Red if: the hold never seeks.
    @Test func aCompletedHoldOnAPageAtRestMovesTheSavedPlace() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .idle, to: .tracking, now: t0 + .seconds(5))
        let shown = chrome.isShown
        ReaderHold.recognised(chrome: chrome)
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 5)
        #expect(f.book.progress?.wordIndex == 5)
        #expect(chrome.isShown == shown)
        f.tearDown()
    }

    /// OC-027-G1c . RDR-1 AC3 . class:negative
    /// Given the finger that caught a coasting page, when its hold completes, then the place stays at 2.
    /// Red if: the `touchStoppedFling` term leaves the guard.
    @Test func aCompletedHoldByTheFingerThatCaughtAFlingLeavesThePlace() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .interacting, to: .decelerating, now: t0 + .seconds(4))
        chrome.scrollPhaseChanged(from: .decelerating, to: .tracking, now: t0 + .seconds(5))
        ReaderHold.recognised(chrome: chrome)
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 2)
        f.tearDown()
    }

    /// OC-027-G4 . RDR-1 AC3 . class:negative
    /// Given a finger that caught a coasting page, held, and then lifted (the page reports idle) before the hold's
    /// completion is delivered, when the hold completes, then the place stays at 2.
    /// Red if: the catch refusal is cleared by the finger lifting, so a hold that began as a catch seeks.
    @Test func aCompletedHoldWhoseCatchHasAlreadyLiftedLeavesThePlace() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .interacting, to: .decelerating, now: t0 + .seconds(4))
        chrome.scrollPhaseChanged(from: .decelerating, to: .tracking, now: t0 + .seconds(5))
        ReaderHold.recognised(chrome: chrome)
        chrome.scrollPhaseChanged(from: .tracking, to: .idle, now: t0 + .seconds(6))
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 2)
        #expect(f.book.progress?.wordIndex == 2)
        f.tearDown()
    }

    /// OC-027-G5 . RDR-1 AC3 . class:negative
    /// Given a page at rest and a hold that was never recognised (no 0.5 s press happened), when `complete` runs
    /// anyway, then the saved place stays at 2: a hold that was never recognised never moves the place.
    /// Red if: `holdMovesPlace` defaults to true when no hold was recognised, or `complete` falls back to the live guard.
    @Test func aCompletionWithNoRecognitionLeavesThePlaceEvenOnAPageAtRest() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .idle, to: .tracking, now: t0 + .seconds(5))
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 2)
        #expect(f.book.progress?.wordIndex == 2)
        f.tearDown()
    }

    /// OC-027-G6 . RDR-1 AC3 . class:boundary
    /// Given one recognised hold that completed (moved to word 5) and the place then put back at 2, when a second
    /// completion arrives with no fresh recognition, then the place stays at 2: one recognition buys one move.
    /// Red if: the latch is never cleared after use.
    @Test func oneRecognitionBuysExactlyOneMove() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .idle, to: .tracking, now: t0 + .seconds(5))
        ReaderHold.recognised(chrome: chrome)
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 5)
        f.session.seekToWord(2)
        ReaderHold.complete(word: 9, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 2)
        #expect(f.book.progress?.wordIndex == 2)
        f.tearDown()
    }

    /// OC-027-G7 . RDR-1 AC3 . class:negative
    /// Given a hold recognised on a page at rest whose finger-up was rejected (margin start or a drag after the hold,
    /// so `complete` never ran: the allow is left set), when the next touch catches a coasting page and holds, then
    /// that hold moves nothing: a fresh recognition replaces the stale allow.
    /// Red if: `holdRecognised` keeps an earlier allow (for example `holdAllowed = holdAllowed ?? ...`).
    @Test func aFreshRecognitionReplacesAStaleAllow() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .idle, to: .tracking, now: t0 + .seconds(5))
        ReaderHold.recognised(chrome: chrome)
        chrome.scrollPhaseChanged(from: .tracking, to: .idle, now: t0 + .seconds(6))
        chrome.scrollPhaseChanged(from: .tracking, to: .interacting, now: t0 + .seconds(7))
        chrome.scrollPhaseChanged(from: .interacting, to: .decelerating, now: t0 + .seconds(8))
        chrome.scrollPhaseChanged(from: .decelerating, to: .tracking, now: t0 + .seconds(9))
        ReaderHold.recognised(chrome: chrome)
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 2)
        f.tearDown()
    }

    /// OC-027-G8 . RDR-1 AC3 . class:boundary
    /// Given a hold recognised while the finger was dragging (refused) and never completed, when the next touch holds
    /// on a page at rest and completes, then it moves the place to 5: a stale refusal does not stick.
    /// Red if: a refusal outlives its hold and blocks the next one.
    @Test func aStaleRefusalDoesNotBlockTheNextHold() async throws {
        let f = try ParagraphBook()
        await f.session.load()
        f.session.seekToWord(2)
        let chrome = ReaderChromeModel()
        chrome.contentAppeared(now: t0)
        chrome.scrollPhaseChanged(from: .tracking, to: .interacting, now: t0 + .seconds(5))
        ReaderHold.recognised(chrome: chrome)
        chrome.scrollPhaseChanged(from: .interacting, to: .idle, now: t0 + .seconds(6))
        chrome.scrollPhaseChanged(from: .idle, to: .tracking, now: t0 + .seconds(9))
        ReaderHold.recognised(chrome: chrome)
        ReaderHold.complete(word: 5, chrome: chrome, session: f.session)
        #expect(f.session.highlightedTokenIndex == 5)
        #expect(f.book.progress?.wordIndex == 5)
        f.tearDown()
    }
}

/// The VoiceOver path: hosts the real `HighlightedTextView` and reads its accessibility tree, the same tree
/// VoiceOver walks, then performs the "Read from here" action it finds.
@MainActor
struct QATask027VoiceOverActionTests {
    private func chapter(_ paragraphs: [String]) -> Chapter {
        var text = ""
        var words: [WordToken] = []
        var id = 0
        for (i, p) in paragraphs.enumerated() {
            if i > 0 { text += "\n\n" }
            var start = text.endIndex
            text += p
            var cursor = p.startIndex
            _ = start
            while cursor < p.endIndex {
                let end = p[cursor...].firstIndex(of: " ") ?? p.endIndex
                let off = text.distance(from: text.startIndex, to: text.endIndex) - p.count
                let lo = text.index(text.startIndex, offsetBy: off + p.distance(from: p.startIndex, to: cursor))
                let hi = text.index(text.startIndex, offsetBy: off + p.distance(from: p.startIndex, to: end))
                words.append(WordToken(id: id, text: String(p[cursor..<end]), range: lo..<hi))
                id += 1
                cursor = end < p.endIndex ? p.index(after: end) : p.endIndex
            }
            start = text.endIndex
        }
        return Chapter(title: "T", plainText: text, words: words)
    }

    /// SwiftUI only builds its accessibility tree once an assistive client is attached; XCUITest does this by flipping
    /// the automation switch, so do the same here (the symbols are in libAccessibility, resolved at runtime).
    private static func enableAccessibilityTree() {
        guard let h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return }
        for name in ["_AXSSetAutomationEnabled", "_AXSAutomationSetEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            if let sym = dlsym(h, name) {
                typealias F = @convention(c) (Bool) -> Void
                unsafeBitCast(sym, to: F.self)(true)
            }
        }
    }

    private func customActions(in node: Any, depth: Int = 0, into out: inout [(String, UIAccessibilityCustomAction)], seen: inout Set<ObjectIdentifier>) {
        if depth > 40 { return }
        if let o = node as? NSObject {
            guard seen.insert(ObjectIdentifier(o)).inserted else { return }
            for a in o.accessibilityCustomActions ?? [] { out.append((a.name, a)) }
            for child in (o.accessibilityElements ?? []) { customActions(in: child, depth: depth + 1, into: &out, seen: &seen) }
            if let v = o as? UIView { for s in v.subviews { customActions(in: s, depth: depth + 1, into: &out, seen: &seen) } }
            let n = o.accessibilityElementCount()
            if n != NSNotFound, n > 0 && n < 500 {
                for i in 0..<n { if let e = o.accessibilityElement(at: i) { customActions(in: e, depth: depth + 1, into: &out, seen: &seen) } }
            }
        }
    }

    /// OC-027-V1 · RDR-1 AC5 · class:happy
    /// Given a chapter of three paragraphs on screen, when the accessibility tree is read, then each paragraph offers
    /// "Read from here", and performing the one on the second paragraph reports ITS first word (5), not another's.
    /// Red if: the action is removed, renamed, or wired to the wrong word.
    @Test func eachParagraphOffersReadFromHereAndItMovesToThatParagraph() async throws {
        let ch = chapter(["alpha beta gamma delta epsilon", "one two three", "red green blue yellow"])
        var tapped = 0
        var longPressed: [Int] = []
        var read: [Int] = []
        let view = HighlightedTextView(chapter: ch, highlightedTokenIndex: -1, settings: ReaderSettings(),
                                       onTap: { tapped += 1 },
                                       onLongPressWord: { longPressed.append($0) },
                                       onReadFromWord: { read.append($0) })
        Self.enableAccessibilityTree()
        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(800))
        host.view.layoutIfNeeded()

        var found: [(String, UIAccessibilityCustomAction)] = []
        var seen = Set<ObjectIdentifier>()
        customActions(in: host.view as Any, into: &found, seen: &seen)
        let readFromHere = found.filter { $0.0 == "Read from here" }
        #expect(readFromHere.count == 3, "found actions: \(found.map(\.0))")
        if readFromHere.count == 3 {
            _ = readFromHere[1].1.actionHandler?(readFromHere[1].1)
            #expect(read == [5])
            #expect(longPressed.isEmpty)
            #expect(tapped == 0)
        }
    }

    /// OC-027-G2 . RDR-1 AC5 . class:happy
    /// Given the whole reader open on a three-paragraph chapter (paragraphs start at words 0, 5, 9), when VoiceOver's
    /// "Read from here" on the third paragraph is performed, then the SAVED place is word 9.
    /// Red if: the reader's `onReadFromWord` stops reaching `session.seekToWord` (nothing saved, or the wrong word).
    @Test func readFromHereOnTheThirdParagraphMovesTheSavedPlace() async throws {
        let f = try ParagraphBook()
        let library = LibraryStore()
        Self.enableAccessibilityTree()
        let host = UIHostingController(rootView: ReaderContainerView(book: f.book)
            .modelContainer(f.container)
            .environment(library))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()

        var readFromHere: [(String, UIAccessibilityCustomAction)] = []
        var found: [(String, UIAccessibilityCustomAction)] = []
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(250))
            host.view.layoutIfNeeded()
            found = []
            var seen = Set<ObjectIdentifier>()
            customActions(in: host.view as Any, into: &found, seen: &seen)
            readFromHere = found.filter { $0.0 == "Read from here" }
            if readFromHere.count == 3 { break }
        }
        #expect(readFromHere.count == 3, "found actions: \(found.map(\.0))")
        guard readFromHere.count == 3 else { f.tearDown(); return }
        #expect((f.book.progress?.wordIndex ?? 0) == 0)
        _ = readFromHere[2].1.actionHandler?(readFromHere[2].1)
        #expect(f.book.progress?.wordIndex == 9)
        f.tearDown()
    }
}
