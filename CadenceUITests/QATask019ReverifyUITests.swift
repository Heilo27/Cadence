import XCTest

/// Worf, adversarial re-verification of TASK-019 (RDR-2) after the restore rewrite (commit eb03994).
/// Same oracle as QAPositionUITests: the saved word is drawn tan (found in a real screenshot) and named by the
/// debug badge. These tests go after what the first pass did not: a touch DURING the restore, a LIVE font change,
/// and a tap on text while silent.
final class QATask019ReverifyUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        executionTimeAllowance = 600
        app = XCUIApplication.launchedForUITest()
    }

    // MARK: helpers (self-contained; the first-pass helpers are private to their class)

    private var nextButton: XCUIElement { app.buttons["Next chapter"] }
    private var center: XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
    private var indicator: XCUIElement {
        app.otherElements.matching(NSPredicate(format: "label BEGINSWITH %@", "Vertical scroll bar")).firstMatch
    }

    private func openFirstBook(settle: UInt32 = 2) throws {
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(nextButton.waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)")
        if settle > 0 { sleep(settle) }
    }

    private var chapterNumber: Int? {
        let label = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch
        guard label.exists else { return nil }
        return label.label.split(separator: " ").dropFirst().first.flatMap { Int($0) }
    }

    private func waitForBars() {
        let end = Date().addingTimeInterval(5)
        while Date() < end, !(app.barsShown) { usleep(200_000) }
    }

    /// Brings the bars up only if they are hidden. A blind tap is wrong: with the bars up, a tap HIDES them (RDR-1 AC3),
    /// which is how the first pass's U4 and U8 raced the 3 s fade.
    private func ensureBars() {
        if !(app.barsShown) { center.tap(); waitForBars() }
    }

    private func openTextSize() throws -> XCUIElement {
        for _ in 0..<3 {
            ensureBars()
            let b = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "textformat", "text size")).firstMatch
            if b.waitForExistence(timeout: 3), app.barsShown { b.tap(); break }
        }
        let slider = app.sliders.firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "no font-size slider\n\(app.debugDescription)")
        return slider
    }

    private func waitForBarsToFade() {
        let end = Date().addingTimeInterval(10)
        while Date() < end, app.barsShown { usleep(200_000) }
    }

    private func goToChapter(_ target: Int) throws {
        for _ in 0..<14 {
            ensureBars()
            let current = try XCTUnwrap(chapterNumber, "no chapter label (bars hidden?)\n\(app.debugDescription)")
            if current == target { return }
            for _ in 0..<3 {
                ensureBars()
                app.buttons[current < target ? "Next chapter" : "Previous chapter"].tap()
                let end = Date().addingTimeInterval(8)
                while Date() < end, chapterNumber == nil || chapterNumber == current { usleep(200_000) }
                ensureBars()
                if let now = chapterNumber, now != current { break }
            }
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

    /// Reads the saved word. Only taps (to bring the bars, which carry the badge) when they are hidden, so the tap
    /// is the harmless reveal tap (RDR-1 AC3), never a tap that hides them.
    private func readWord() throws -> Int {
        if badgeLabel == "(no badge)" { center.tap(); waitForBars() }
        return try XCTUnwrap(wordIndex, "badge: \(badgeLabel)\n\(app.debugDescription)")
    }

    private struct Hit { let minY: CGFloat; let maxY: CGFloat }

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
        return Hit(minY: CGFloat(top) / scale, maxY: CGFloat(rowEnd) / scale)
    }

    private func dragUp(_ fraction: CGFloat) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75 - fraction))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    private func hardFlick() {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 3500, thenHoldForDuration: 0)
    }

    /// Chapter 3 of the sample book, flicked deep (several thousand words in), bars faded, page at rest.
    private func readDeepInChapter3(flicks: Int) throws {
        try openFirstBook()
        try goToChapter(2)
        try goToChapter(3)
        sleep(2)
        waitForBarsToFade()
        for _ in 0..<flicks { hardFlick() }
        dragUp(0.30)
        sleep(2)
    }

    private func settledWord() throws -> Int {
        waitForBarsToFade()
        sleep(1)
        return try readWord()
    }

    // MARK: tests

    /// OC-019-V1 - TOUCH DURING RESTORE. Given a deep place and the app killed, when the book is reopened and the
    /// reader swipes the page up at once (while the restore is still re-asking for the saved paragraph), then the
    /// page stays where the reader's finger put it: the word after the restore has settled is past the saved one.
    /// Red if the restore's repeated scrollTo(id:) keeps pulling the page back to the saved word after a user scroll.
    func testASwipeDuringTheRestoreIsNotFoughtOver() throws {
        try readDeepInChapter3(flicks: 6)
        var base = try settledWord()
        XCTAssertGreaterThan(base, 800, "fixture is not deep in the chapter")
        var swipeLandedInRestore = false
        for attempt in 1...3 {
            app.terminate()
            app.launchEnvironment["CADENCE_UITEST_RESTORE_HOLD_MS"] = "3000"
            app.launch()
            let cover = app.scrollViews.firstMatch.images.firstMatch
            XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library")
            cover.tap()
            let t0 = Date()
            while Date().timeIntervalSince(t0) < 60, !nextButton.exists { usleep(50_000) }
            app.swipeUp(velocity: .fast)
            let stateAtSwipeEnd = app.restoreState
            print("V1 attempt \(attempt) swipe returned \(Date().timeIntervalSince(t0))s after the reader appeared, restoreState=\(stateAtSwipeEnd ?? "nil")")
            sleep(6)
            let after = try settledWord()
            print("V1 attempt \(attempt) base=\(base) after=\(after)")
            if stateAtSwipeEnd == "restoring" || stateAtSwipeEnd == "yielded" {
                swipeLandedInRestore = true
                XCTAssertGreaterThan(after, base + 60, "the page was pulled back to the saved word after the reader scrolled")
                break
            }
            base = after
        }
        XCTAssertTrue(swipeLandedInRestore, "no swipe landed inside the restore in 3 attempts, so nothing was checked")
    }

    /// OC-019-V5 · Given a deep silent place restored on reopen, when the chrome fades and returns twice
    /// (the status bar hides and shows each time, changing the scroll view's safe area) with no touch on the
    /// text, then the saved word does not move: the restore leaves no stored scroll position behind to be
    /// re-applied.
    /// Red if: the restore stops clearing its stored position after it settles (the page is yanked by the
    /// next safe-area change, and the word moves).
    func testSettledRestoreIsNotReappliedWhenChromeFades() throws {
        try readDeepInChapter3(flicks: 6)
        let saved = try settledWord()
        XCTAssertGreaterThan(saved, 800, "fixture is not deep in the chapter")
        app.terminate()
        app.launch()
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library")
        cover.tap()
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 60, !nextButton.exists { usleep(50_000) }
        sleep(6)                                    // restore window is over
        let w1 = try settledWord()
        let w2 = try settledWord()
        let w3 = try settledWord()
        print("V5 saved=\(saved) w1=\(w1) w2=\(w2) w3=\(w3)")
        XCTAssertEqual(w1, saved, accuracy: 40, "restore did not land on the saved place")
        XCTAssertEqual(w2, w1, accuracy: 3, "the page moved when the chrome faded")
        XCTAssertEqual(w3, w1, accuracy: 3, "the page moved when the chrome faded again")
    }

    /// OC-019-V2 - LIVE FONT CHANGE. Given a deep place, when the text size is raised while reading (no relaunch),
    /// then the saved word is still the same word (within 10) - the place is a word, not a point offset.
    /// Red if a layout change makes the next scroll report overwrite the place with whatever word the old point
    /// offset now lands on (thousands of words off in a deep chapter).
    func testALiveFontChangeKeepsTheSavedWord() throws {
        try readDeepInChapter3(flicks: 6)
        let before = try settledWord()
        XCTAssertGreaterThan(before, 800, "fixture is not deep in the chapter")
        let slider = try openTextSize()
        let original = slider.normalizedSliderPosition
        // Always put the size back, wherever the test stops (the first pass's teardown ran after the sheet had closed).
        addTeardownBlock { [app] in
            guard let app else { return }
            if app.state != .runningForeground { app.activate() }
            if !app.barsShown { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(1) }
            let b = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "textformat", "text size")).firstMatch
            if b.waitForExistence(timeout: 3), app.barsShown {
                b.tap()
                let s = app.sliders.firstMatch
                if s.waitForExistence(timeout: 5) { s.adjust(toNormalizedSliderPosition: original) }
                if app.buttons["Done"].exists { app.buttons["Done"].tap() }
            }
        }
        slider.adjust(toNormalizedSliderPosition: min(1, original + 0.3))
        app.buttons["Done"].tap()
        sleep(1)
        let afterLive = try settledWord()
        print("V2 before=\(before) afterLive=\(afterLive)")
        XCTAssertEqual(afterLive, before, accuracy: 10, "a live font change moved the saved place to another word")
    }

    /// OC-019-V3 - TAP ON TEXT WITH THE BARS UP. Given a mid-chapter place read by sight (bars hidden), when the
    /// reader taps once to show the bars and once more on text to hide them, then neither tap moves the place
    /// (RDR-1 AC3, RDR-2 AC5; TASK-027 removed the old exception where the hide tap sought).
    /// Red if either tap changes the saved word.
    func testRevealThenHideTapKeepsThePlaceNearby() throws {
        try readDeepInChapter3(flicks: 2)
        let before = try settledWord()
        XCTAssertGreaterThan(before, 200, "fixture is not deep in the chapter")
        let hitBefore = try XCTUnwrap(highlight(), "no highlight")
        waitForBarsToFade()                          // settledWord left the bars up; let them go so the next tap is the reveal
        center.tap(); waitForBars()                  // reveal: must move nothing
        let revealed = try XCTUnwrap(wordIndex)
        XCTAssertEqual(revealed, before, "the reveal tap changed the saved word")
        center.tap()                                 // on text, bars up: hides, moves nothing (RDR-1 AC3)
        sleep(2)
        let after = try settledWord()
        let hitAfter = highlight()
        print("V3 before=\(before) y=\(hitBefore.minY) afterHideTap=\(after) y=\(String(describing: hitAfter?.minY))")
        XCTAssertEqual(after, before, "the hide tap moved the place")
    }

    /// OC-019-V4 - RE-ENTER A CHAPTER WITH A SAVED DEEP PLACE ELSEWHERE. Given a deep place in chapter 3, when the
    /// reader goes to chapter 4 and back to chapter 3, then chapter 3 opens at its start (RDR-2 AC3: changing chapter
    /// opens the new chapter at its start) with the badge at word 0, and a kill and reopen returns to chapter 3 start.
    /// Red if the restore carries the old chapter's word index into the new chapter.
    func testLeavingAndReturningOpensAtTheStart() throws {
        try readDeepInChapter3(flicks: 3)
        let deep = try settledWord()
        XCTAssertGreaterThan(deep, 500, "fixture is not deep in the chapter")
        ensureBars()
        try goToChapter(4)
        try goToChapter(3)
        sleep(4)                                     // longer than the whole restore window
        let word = try readWord()
        print("V4 deep=\(deep) wordOnReturn=\(word)")
        XCTAssertLessThan(word, 20, "returning to the chapter did not open at its start")
        app.terminate()
        app.launch()
        try openFirstBook()
        let reopened = try readWord()
        XCTAssertLessThan(reopened, 20, "after a kill the chapter-start place became a deep place")
    }
}
