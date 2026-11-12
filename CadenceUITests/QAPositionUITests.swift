import XCTest

/// Worf, blind QA of TASK-019 (RDR-2) on a real simulator: real drags, real kills, real relaunches.
/// The place is judged where the reader sees it: the saved word is drawn highlighted (tan), so its row is
/// found in a real screenshot (never the accessibility frames, which are offset in this reader), and the
/// word's identity comes from the debug badge. Before and after a kill must agree within a line.
final class QAPositionUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        ShownGuard.test = self
        app = XCUIApplication()
        app.launch()
    }

    // MARK: helpers

    private var nextButton: XCUIElement { app.buttons["Next chapter"] }

    private func openFirstBook() throws {
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(nextButton.waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)")
        sleep(2)
    }

    private var chapterNumber: Int? {
        let label = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch
        guard label.exists else { return nil }
        return label.label.split(separator: " ").dropFirst().first.flatMap { Int($0) }
    }

    /// Bars are up right after opening; walk to chapter `target` (the sample book's first two are a title page and contents).
    private func goToChapter(_ target: Int) throws {
        for _ in 0..<14 {
            let current = try XCTUnwrap(chapterNumber, "no chapter label (bars hidden?)\n\(app.debugDescription)")
            if current == target { return }
            // A hidden bar still resolves in the tree (exists) but is not hittable: a tap on it lands on the
            // page and only reveals the bars. Reveal first, then press the real control.
            if !(nextButton.isShownAndHittable) {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                waitForBars()
            }
            app.buttons[current < target ? "Next chapter" : "Previous chapter"].tap()
            let end = Date().addingTimeInterval(20)
            while Date() < end, chapterNumber == nil || chapterNumber == current { usleep(200_000) }
        }
        XCTFail("could not reach chapter \(target)")
    }

    private var badgeLabel: String {
        let b = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
        return b.exists ? b.label : "(no badge)"
    }

    private var wordIndex: Int? {
        guard let tail = badgeLabel.components(separatedBy: " w").last else { return nil }
        return Int(tail.replacingOccurrences(of: ",", with: ""))
    }

    private func waitForBarsToFade() {
        let end = Date().addingTimeInterval(10)
        while Date() < end, nextButton.isShownAndHittable { usleep(200_000) }
    }

    private func waitForBars() {
        let end = Date().addingTimeInterval(5)
        while Date() < end, !(nextButton.isShownAndHittable) { usleep(200_000) }
    }

    /// Brings the bars up only if they are hidden. A blind tap toggles, so whether it shows or hides them
    /// would depend on whether the 3 s fade had already run (the U4/U8 flake).
    private func ensureBars() {
        if !(nextButton.isShownAndHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            waitForBars()
        }
    }

    /// One line of body text is about 21.5 pt; RDR-2 AC1 allows one line.
    private let oneLine: CGFloat = 24

    private struct Seen { let word: Int; let y: CGFloat; let x: CGFloat; let width: CGFloat }
    private struct Hit { let minX: CGFloat; let maxX: CGFloat; let minY: CGFloat; let maxY: CGFloat }

    /// The tan highlight of the saved word, found by colour in a screenshot (points, screen space).
    private func highlight() -> Hit? {
        let shot = XCUIScreen.main.screenshot()
        guard let cg = shot.image.cgImage else { return nil }
        let w = cg.width, h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let scale = CGFloat(w) / shot.image.size.width
        func tan(_ x: Int, _ y: Int) -> Bool {
            let i = (y * w + x) * 4
            return Int(buf[i]) - Int(buf[i + 2]) > 60 && buf[i] > 180
        }
        var rowStart: Int?, rowEnd = 0, gap = 0
        for y in 0..<Int(Double(h) * 0.97) {
            var n = 0
            for x in 0..<w where tan(x, y) { n += 1 }
            if n >= 3 {
                if rowStart == nil { rowStart = y }
                rowEnd = y; gap = 0
            } else if rowStart != nil {
                gap += 1
                if gap > 3 { break }
            }
        }
        guard let top = rowStart else { return nil }
        var minX = w, maxX = 0
        for y in top...rowEnd { for x in 0..<w where tan(x, y) { minX = min(minX, x); maxX = max(maxX, x) } }
        return Hit(minX: CGFloat(minX) / scale, maxX: CGFloat(maxX) / scale,
                   minY: CGFloat(top) / scale, maxY: CGFloat(rowEnd) / scale)
    }

    /// The saved word's index from the badge (the badge is only up with the bars: a tap that moves nothing brings them).
    private func readWord() throws -> Int {
        if badgeLabel == "(no badge)" {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            waitForBars()
        }
        return try XCTUnwrap(wordIndex, "badge: \(badgeLabel)\n\(app.debugDescription)")
    }

    /// What the reader sees now: where the highlighted word is drawn (bars hidden) and which word it is.
    private func seenNow() throws -> Seen {
        waitForBarsToFade()
        sleep(1)   // the debounced save lands and the highlight is drawn
        let hit = try XCTUnwrap(highlight(), "no highlighted word on screen")
        let word = try readWord()
        print("SEEN word=\(word) y=\(hit.minY)-\(hit.maxY) x=\(hit.minX)-\(hit.maxX)")
        return Seen(word: word, y: (hit.minY + hit.maxY) / 2, x: hit.minX, width: hit.maxX - hit.minX)
    }

    /// Kill, relaunch, reopen the book, and report what the reader sees.
    private func seenAfterReopen() throws -> Seen {
        app.terminate()
        app.launch()
        try openFirstBook()
        let word = try readWord()          // bars are up on open
        waitForBarsToFade()
        sleep(1)
        let hit = try XCTUnwrap(highlight(), "no highlighted word on screen after reopening")
        print("SEEN-AFTER word=\(word) y=\(hit.minY)-\(hit.maxY) x=\(hit.minX)-\(hit.maxX)")
        return Seen(word: word, y: (hit.minY + hit.maxY) / 2, x: hit.minX, width: hit.maxX - hit.minX)
    }

    /// Drags the page up by `fraction` of the screen height (slow, so it does not fling).
    private func dragUp(_ fraction: CGFloat) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75 - fraction))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    /// The app reopens where the last test left the page, and Next/Previous alone do not reliably bring chapter 3 up at
    /// its first line (the page can come up scrolled to a stale offset while the badge says w0: see the TASK-019 report).
    /// Every test here compares the place before and after a kill, so it only needs to start away from the very end:
    /// leave the chapter, come back, and fling back up the page a little so the next drags have room.
    private func startInChapter3() throws {
        try goToChapter(2)
        try goToChapter(3)
        for _ in 0..<5 { app.swipeDown(velocity: .fast) }
        sleep(1)
    }

    /// Reading chapter 3, bars faded, two slow drags in (the top of the page is inside a paragraph).
    private func readTwoDragsIn() throws {
        try openFirstBook()
        try startInChapter3()
        sleep(2)
        waitForBarsToFade()
        dragUp(0.30)
        sleep(1)
        dragUp(0.30)
        sleep(1)
    }

    private func assertSamePlace(_ after: Seen, _ before: Seen, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(after.word, before.word, accuracy: 10, "reopened on a different word", file: file, line: line)
        XCTAssertEqual(after.y, before.y, accuracy: oneLine, "reopened more than a line from where the page was left", file: file, line: line)
    }

    // MARK: tests

    /// OC-019-U2 · MID-PARAGRAPH. Given the page left two drags into chapter 3, when the app is killed and reopened,
    /// then the same word is highlighted and drawn within a line of where it was.
    /// Red if only paragraph starts are saved (the word index jumps back to the paragraph's first word).
    func testMidParagraphPlaceComesBack() throws {
        try readTwoDragsIn()
        let before = try seenNow()
        XCTAssertGreaterThan(before.word, 20, "fixture is not deep in the chapter")
        assertSamePlace(try seenAfterReopen(), before)
    }

    /// OC-019-U3 · BACKGROUND THEN TERMINATE. Given a mid-chapter place, when the page is scrolled once more and the
    /// app goes to the Home screen at once and is then killed, then the later place is the one that comes back.
    /// Red if the last scroll is not saved (the word would be the earlier one).
    func testPlaceSurvivesBackgroundThenTerminate() throws {
        try readTwoDragsIn()
        let before = try seenNow()
        waitForBarsToFade()
        dragUp(0.12)                       // one more scroll, then leave at once
        XCUIDevice.shared.press(.home)
        let after = try seenAfterReopen()
        XCTAssertGreaterThan(after.word, before.word + 10, "the scroll made just before leaving was lost")
        XCTAssertLessThan(after.word, before.word + 150, "reopened far past the last scroll")
    }

    /// OC-019-U4 · NO-OP TAP. Given a mid-chapter place, when the reader taps the page twice (reveal, hide)
    /// without moving it and the app is killed, then the place is where it was.
    /// Red if a tap that moves nothing rewrites the saved place (e.g. to the paragraph start).
    func testATapThatMovesNothingKeepsThePlace() throws {
        try readTwoDragsIn()
        let before = try seenNow()
        ensureBars()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()   // hide
        sleep(1)
        waitForBarsToFade()
        let afterTaps = try seenNow()
        XCTAssertEqual(afterTaps.word, before.word, "the taps themselves changed the place")
        XCTAssertEqual(afterTaps.y, before.y, accuracy: 4, "the taps themselves moved the page")
        assertSamePlace(try seenAfterReopen(), before)
    }

    /// OC-019-U5 · FAST FLING. Given a fast fling and a kill, then the place the page came to rest on is kept.
    /// (XCUITest returns from a fling only once it has settled, so this checks the settled place is saved
    /// by the time the process dies, not the mid-fling race.)
    func testPlaceAfterAFastFlingSurvivesAnImmediateKill() throws {
        try readTwoDragsIn()
        app.swipeUp(velocity: .fast)
        let rested = try seenNow()
        XCTAssertGreaterThan(rested.word, 60, "the fling did not move the page")
        assertSamePlace(try seenAfterReopen(), rested)
    }

    /// OC-019-U6 · AFTER RESTORE, PLAY. Given a restored mid-chapter place, when Play is pressed, then narration starts
    /// at that word (badge index stays near the saved one), not at the chapter start.
    /// Red if play() ignored the restored highlight.
    func testPlayAfterRestoreStartsAtTheRestoredWord() throws {
        try readTwoDragsIn()
        // The badge is only readable while the bars are up: reveal, read the saved word.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitForBars()
        let saved = try XCTUnwrap(wordIndex, "badge: \(badgeLabel)")
        XCTAssertGreaterThan(saved, 20, "fixture is not deep in the chapter")
        app.terminate()
        app.launch()
        try openFirstBook()                 // bars are up on open
        app.buttons["Play"].firstMatch.tap()
        sleep(3)
        waitForBars()
        if !nextButton.isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); waitForBars() }
        let spoken = try XCTUnwrap(wordIndex, "badge: \(badgeLabel)")
        XCTAssertGreaterThanOrEqual(spoken, saved - 1, "narration started before the restored word (chapter start?)")
        XCTAssertLessThan(spoken, saved + 80, "narration is nowhere near the restored word")
        if app.buttons["Pause"].exists { app.buttons["Pause"].tap() }
    }

    /// OC-019-U7 · LAST WORDS. Given the page flung to the very end of the chapter and the app killed, then the end
    /// of the chapter comes back (same word, same place on the page; not the chapter start).
    /// Red if the end of the chapter saves or restores off the end.
    func testTheEndOfTheChapterComesBack() throws {
        try openFirstBook()
        try startInChapter3()
        sleep(2)
        waitForBarsToFade()
        // Chapter 3 of the sample book is about 15,000 words (118 pages); a fast swipe moves about 130 words. Fling until
        // the page's own scroll indicator reads 100%. No tap on the way.
        let indicator = app.otherElements.matching(NSPredicate(format: "label BEGINSWITH %@", "Vertical scroll bar")).firstMatch
        // A plain fast swipe is ~2.5 s of UI-test time per 130 words, too slow for 15,000 words, so each fling is a hard
        // flick that coasts several pages.
        executionTimeAllowance = 600
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        var atEnd = false
        for _ in 0..<60 {
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 3500, thenHoldForDuration: 0)
            if (indicator.value as? String) == "100%" { atEnd = true; break }
        }
        XCTAssertTrue(atEnd, "end of chapter not reached")
        let before = try seenNow()
        XCTAssertGreaterThan(before.word, 10_000, "not at the end of the chapter")
        assertSamePlace(try seenAfterReopen(), before)
    }

    /// OC-019-U8 · FONT SIZE. Given a mid-chapter place, when the text size is changed and the app is killed and
    /// reopened, then the same word is at the top of the page (the place is a word, not points).
    /// Red if the place were saved as a point offset: a size change would land on a different word.
    func testAFontSizeChangeKeepsThePlace() throws {
        try readTwoDragsIn()
        let before = try seenNow()
        // open the settings sheet (the bars come back on a tap, if they are not already up)
        ensureBars()
        let settings = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "textformat", "text size")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 3), "no text-size button\n\(app.debugDescription)")
        settings.tap()
        let slider = app.sliders.firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "no font-size slider\n\(app.debugDescription)")
        let original = slider.normalizedSliderPosition
        addTeardownBlock { [app] in
            // best effort: put the text size back so later runs and tests start from the same page
            guard let app, app.state == .runningForeground else { return }
            let s = app.sliders.firstMatch
            if s.exists { s.adjust(toNormalizedSliderPosition: original) }
        }
        slider.adjust(toNormalizedSliderPosition: min(1, original + 0.25))
        app.buttons["Done"].tap()
        sleep(2)
        // The contract is the reopen: the same word, at the top of the page, at the new size.
        let after = try seenAfterReopen()
        XCTAssertEqual(after.word, before.word, accuracy: 10, "a font size change moved the place to another word")
        XCTAssertEqual(after.y, before.y, accuracy: oneLine, "the place drifted down the page with the text size")
        // put the size back through the UI
        ensureBars()
        let again = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "textformat", "text size")).firstMatch
        if again.waitForExistence(timeout: 3) {
            again.tap()
            let s = app.sliders.firstMatch
            if s.waitForExistence(timeout: 5) { s.adjust(toNormalizedSliderPosition: original); app.buttons["Done"].tap() }
        }
    }
}
