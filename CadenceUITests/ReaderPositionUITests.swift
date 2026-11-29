import XCTest

/// TASK-019 regression (Ryan's report, 2026-11-11): reading by sight must survive closing the app.
/// Reported as: scroll silently, kill the app, reopen, and the book opens at the start of the
/// chapter. These drive the real reader on a simulator with real swipes and a real relaunch.
final class ReaderPositionUITests: XCTestCase {
    private var app: XCUIApplication!
    private var chapterLabelOnOpen = ""

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func openFirstBook(settle: Bool = true) throws {
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library (sample books not seeded?)\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(app.buttons["Next chapter"].waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)")
        chapterLabelOnOpen = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch.label
        if settle { sleep(2) }   // let a restore settle
    }

    /// N of the "Chapter N of M" bar label (nil while the bars are hidden).
    private var chapterNumber: Int? {
        let label = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch
        guard label.exists else { return nil }
        return label.label.split(separator: " ").dropFirst().first.flatMap { Int($0) }
    }

    /// The word index in the dev badge ("... · w123").
    private var badgeLabel: String {
        let badge = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
        return badge.exists ? badge.label : "(no badge)"
    }

    private var wordIndex: Int? {
        guard let tail = badgeLabel.components(separatedBy: " w").last else { return nil }
        return Int(tail.replacingOccurrences(of: ",", with: ""))   // the badge groups thousands: "w1,492"
    }

    /// The paragraph under a line a little below the top of the screen: its text and where it starts.
    private func paragraphAtTop() -> (label: String, minY: CGFloat)? {
        let probe = app.frame.minY + 140
        let lines = app.staticTexts.allElementsBoundByIndex.compactMap { element -> (label: String, minY: CGFloat, maxY: CGFloat)? in
            guard element.exists else { return nil }
            let frame = element.frame
            let label = element.label
            guard frame.width > 300, !label.hasPrefix("Chapter "), !label.hasPrefix("\u{2699}") else { return nil }
            return (label, frame.minY, frame.maxY)
        }
        guard let first = lines.filter({ $0.maxY > probe }).min(by: { $0.maxY < $1.maxY }) else { return nil }
        return (first.label, first.minY)
    }

    private func waitForBarsToFade() {
        let end = Date().addingTimeInterval(10)
        while Date() < end, app.barsShown { usleep(200_000) }
    }

    /// Taps Next/Previous (the bars must be up) until the bar label reads chapter `target`.
    private func walkToChapter(_ target: Int) throws {
        var reached = false
        for _ in 0..<12 {
            revealBars()
            let current = try XCTUnwrap(chapterNumber, "no chapter label\n\(app.debugDescription)")
            if current == target { reached = true; break }
            var moved = false
            for _ in 0..<3 where !moved {
                revealBars()
                app.buttons[current < target ? "Next chapter" : "Previous chapter"].tap()
                let end = Date().addingTimeInterval(8)
                while Date() < end, chapterNumber == nil || chapterNumber == current { usleep(200_000) }
                revealBars()
                moved = chapterNumber != nil && chapterNumber != current
            }
            XCTAssertTrue(moved, "chapter did not change\n\(app.debugDescription)")
        }
        XCTAssertTrue(reached, "could not reach chapter \(target)")
    }

    /// Brings the bars up if they have faded: a tap on the page only reveals them.
    private func revealBars() {
        let end = Date().addingTimeInterval(10)
        while Date() < end, !app.barsShown {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let settle = Date().addingTimeInterval(2)
            while Date() < settle, !app.barsShown { usleep(100_000) }
        }
    }

    /// OC-019-U9 · Given chapter 3 left deep in the text and restored on a relaunch, when the reader goes to
    /// Previous and then Next back into chapter 3, then the chapter opens at its first line with the badge at w0,
    /// not at the end of the chapter carried over from the last visit.
    /// Red if: the old chapter's scroll position survives the chapter swap (badge says w0, the page shows the end,
    /// shifted sideways).
    func testReenteringAChapterOpensAtItsStart() throws {
        executionTimeAllowance = 300
        try openFirstBook(settle: false)
        try walkToChapter(3)
        sleep(2)
        waitForBarsToFade()
        for _ in 0..<40 { app.swipeUp(velocity: .fast) }   // deep into the chapter: the place that gets restored
        sleep(2)

        app.terminate()
        app.launch()
        try openFirstBook()
        XCTAssertEqual(chapterLabelOnOpen, "Chapter 3 of 12", "reopened on a different chapter")
        XCTAssertGreaterThan(try XCTUnwrap(wordIndex, "badge: \(badgeLabel)"), 1000, "fixture is not deep in the chapter")

        revealBars()
        try walkToChapter(2)
        revealBars()
        try walkToChapter(3)
        sleep(2)
        XCTAssertEqual(wordIndex, 0, "badge: \(badgeLabel)")
        // Chapter 3 of the sample book opens with the heading "Chapter 1" and then this title line, which sits
        // below the top inset at the page margin. Anywhere else, the old chapter's offset came along.
        let title = app.staticTexts["Defying Dumbledore"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the chapter's first lines are not on screen\n\(app.debugDescription)")
        XCTAssertEqual(title.frame.minY, 139, accuracy: 20, "chapter did not open at its first line")
        XCTAssertEqual(title.frame.minX, 24, accuracy: 4, "the page is shifted sideways")
    }

    /// OC-019-U1 · Given silent reading scrolled well into the chapter and the app killed, when the book
    /// is reopened, then the same paragraph is at the top, within one line, and the saved word is the
    /// scrolled-to word (not the chapter start).
    /// Red if: the place is not saved, or saved and not restored (the view opens at the chapter start).
    func testSilentPlaceSurvivesKillAndReopen() throws {
        try openFirstBook(settle: false)   // the bars are about to auto-hide: use them now
        // Chapters 1 and 2 of the sample book are a title page and a contents list; read on in chapter 3,
        // which also covers a place in a later chapter coming back on that chapter.
        // The simulator keeps the last run's place, so walk to chapter 3 from wherever the book opens.
        try walkToChapter(3)
        sleep(2)
        waitForBarsToFade()
        for _ in 0..<3 { app.swipeUp() }
        sleep(2)   // the scroll rests, the place is saved after its short debounce
        let before = try XCTUnwrap(paragraphAtTop(), "no paragraph under the top of the page\n\(app.debugDescription)")
        let wordBefore = try XCTUnwrap(wordIndex, "badge: \(badgeLabel)")
        XCTAssertGreaterThan(wordBefore, 0, "silent scrolling did not move the place")

        app.terminate()
        app.launch()
        try openFirstBook()
        XCTAssertEqual(chapterLabelOnOpen, "Chapter 3 of 12", "reopened on a different chapter")
        waitForBarsToFade()

        let after = try XCTUnwrap(paragraphAtTop(), "no paragraph under the top of the page after reopening\n\(app.debugDescription)")
        XCTAssertEqual(after.label, before.label, "reopened on a different paragraph")
        XCTAssertEqual(after.minY, before.minY, accuracy: 36, "reopened more than a line away from where the page was left")
        waitForBarsToFade()
        XCTAssertEqual(try XCTUnwrap(wordIndex, "badge: \(badgeLabel)"), wordBefore, accuracy: 1, "the saved word is not the scrolled-to word")
    }
}
