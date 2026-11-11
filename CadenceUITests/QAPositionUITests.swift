import XCTest

/// Worf, blind QA of TASK-019 (RDR-2) on a real simulator: real drags, real kills, real relaunches.
/// The place is judged where the reader sees it: the frame of the paragraph under a line near the top
/// of the page, read from the accessibility tree, never from the app's own bookkeeping alone.
final class QAPositionUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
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
            if !(nextButton.exists && nextButton.isHittable) {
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
        while Date() < end, nextButton.isHittable { usleep(200_000) }
    }

    private func waitForBars() {
        let end = Date().addingTimeInterval(5)
        while Date() < end, !(nextButton.exists && nextButton.isHittable) { usleep(200_000) }
    }

    private var probe: CGFloat { app.frame.minY + 140 }

    private struct Place { let label: String; let minY: CGFloat; let height: CGFloat; let fraction: CGFloat }

    /// The paragraph under the probe line, and how far down it the line is.
    private func place() -> Place? {
        let paragraphs = app.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.label.count > 60 }
        for p in paragraphs where p.frame.minY <= probe && p.frame.maxY > probe {
            return Place(label: p.label, minY: p.frame.minY, height: p.frame.height,
                         fraction: (probe - p.frame.minY) / max(p.frame.height, 1))
        }
        return nil
    }

    /// Drags the page up by `fraction` of the screen height (slow, so it does not fling).
    private func dragUp(_ fraction: CGFloat) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75 - fraction))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    /// Reading chapter 3, bars faded, scrolled until the top of the page is inside a long paragraph.
    private func scrollMidParagraph() throws -> Place {
        try openFirstBook()
        try goToChapter(3)
        sleep(2)
        waitForBarsToFade()
        var found: Place?
        for _ in 0..<8 {
            dragUp(0.30)
            sleep(1)
            if let p = place(), p.minY < probe - 70, p.height > 200 { found = p; break }
        }
        sleep(1)   // debounce lands
        return try XCTUnwrap(found ?? place(), "no paragraph under the top of the page\n\(app.debugDescription)")
    }

    private func relaunch() throws {
        app.terminate()
        app.launch()
        try openFirstBook()
        waitForBarsToFade()
    }

    // MARK: tests

    /// OC-019-U2 · MID-PARAGRAPH. Given the page left with the probe line well inside a long paragraph,
    /// when the app is killed and reopened, then that paragraph is under the line again, within a line.
    /// Red if only paragraph starts are saved (the paragraph would sit at the top: minY near the probe, not 70+ above).
    func testMidParagraphPlaceComesBack() throws {
        let before = try scrollMidParagraph()
        XCTAssertLessThan(before.minY, probe - 70, "fixture did not land mid-paragraph")
        try relaunch()
        let after = try XCTUnwrap(place(), "no paragraph under the top after reopening\n\(app.debugDescription)")
        XCTAssertEqual(after.label, before.label, "reopened on a different paragraph")
        XCTAssertEqual(after.minY, before.minY, accuracy: 36, "reopened more than a line from where the page was left")
    }

    /// OC-019-U3 · BACKGROUND THEN TERMINATE. Given a mid-paragraph place, when the app goes to the Home screen
    /// at once (no settle time) and is then killed, then the place is still kept.
    /// Red if the pending save is not flushed when the app leaves the foreground.
    func testPlaceSurvivesBackgroundThenTerminate() throws {
        let before = try scrollMidParagraph()
        dragUp(0.12)                       // one more scroll, then leave at once
        let moved = try XCTUnwrap(place())
        XCTAssertNotEqual(moved.minY, before.minY, "the extra scroll did not move the page")
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        try openFirstBook()
        waitForBarsToFade()
        let after = try XCTUnwrap(place())
        XCTAssertEqual(after.label, moved.label)
        XCTAssertEqual(after.minY, moved.minY, accuracy: 36, "the scroll made just before leaving was lost")
    }

    /// OC-019-U4 · NO-OP TAP. Given a mid-paragraph place, when the reader taps the page twice (reveal, hide)
    /// without moving it and the app is killed, then the place is exactly where it was.
    /// Red if a tap that moves nothing rewrites the saved place (e.g. to the paragraph start).
    func testATapThatMovesNothingKeepsThePlace() throws {
        let before = try scrollMidParagraph()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitForBars()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        sleep(1)
        try relaunch()
        let after = try XCTUnwrap(place())
        XCTAssertEqual(after.label, before.label)
        XCTAssertEqual(after.minY, before.minY, accuracy: 36, "a no-op tap moved the saved place")
    }

    /// OC-019-U5 · FAST FLING. Given a fast fling and an immediate kill, then the place the page came to rest on is kept.
    /// (XCUITest returns from a fling only once it has settled, so this checks the settled place is saved
    /// by the time the process dies, not the mid-fling race.)
    func testPlaceAfterAFastFlingSurvivesAnImmediateKill() throws {
        _ = try scrollMidParagraph()
        app.swipeUp(velocity: .fast)
        let rested = try XCTUnwrap(place(), "no paragraph under the top after the fling\n\(app.debugDescription)")
        app.terminate()
        app.launch()
        try openFirstBook()
        waitForBarsToFade()
        let after = try XCTUnwrap(place())
        XCTAssertEqual(after.label, rested.label, "the place after a fast fling was lost")
        XCTAssertEqual(after.minY, rested.minY, accuracy: 36)
    }

    /// OC-019-U6 · AFTER RESTORE, PLAY. Given a restored mid-chapter place, when Play is pressed, then narration starts
    /// at that word (badge index stays near the saved one), not at the chapter start.
    /// Red if play() ignored the restored highlight.
    func testPlayAfterRestoreStartsAtTheRestoredWord() throws {
        _ = try scrollMidParagraph()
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

    /// OC-019-U7 · LAST WORDS. Given the page scrolled to the very end of the chapter and the app killed, then the same
    /// last page comes back (not the chapter start, not an empty page).
    /// Red if the end of the chapter saves or restores off the end.
    func testTheEndOfTheChapterComesBack() throws {
        try openFirstBook()
        try goToChapter(3)
        sleep(2)
        waitForBarsToFade()
        var last = ""
        for _ in 0..<40 {
            app.swipeUp(velocity: .fast)
            let now = place()?.label ?? app.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.label.count > 60 }.last?.label ?? ""
            if now == last, !now.isEmpty { break }
            last = now
        }
        sleep(1)
        let end = try XCTUnwrap(app.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.label.count > 20 && $0.frame.minY > 40 }.last,
                                "no text at the end of the chapter")
        let endLabel = end.label, endY = end.frame.minY
        try relaunch()
        let again = app.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.label == endLabel }.first
        let found = try XCTUnwrap(again, "the last paragraph is not on screen after reopening\n\(app.debugDescription)")
        XCTAssertEqual(found.frame.minY, endY, accuracy: 60, "reopened away from the end of the chapter")
    }

    /// OC-019-U8 · FONT SIZE. Given a mid-paragraph place, when the text size is changed and the app is killed and
    /// reopened, then the same paragraph is at the top and the line sits about as far down it as before
    /// (the place is a fraction of the paragraph, not points).
    /// Red if the place were saved as a point offset: a size change would land in a different paragraph.
    func testAFontSizeChangeKeepsThePlace() throws {
        let before = try scrollMidParagraph()
        // open the settings sheet (the bars come back on a tap)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitForBars()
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
        let resized = try XCTUnwrap(place(), "no paragraph under the top after resizing")
        // The reader may or may not keep the place while resizing live; the contract is the reopen.
        try relaunch()
        let after = try XCTUnwrap(place(), "no paragraph under the top after reopening\n\(app.debugDescription)")
        XCTAssertEqual(after.label, resized.label.isEmpty ? before.label : before.label, "a font size change moved the place to another paragraph")
        XCTAssertEqual(after.fraction, before.fraction, accuracy: 0.12, "the place within the paragraph drifted with the text size")
        // put the size back through the UI
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitForBars()
        let again = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "textformat", "text size")).firstMatch
        if again.waitForExistence(timeout: 3) {
            again.tap()
            let s = app.sliders.firstMatch
            if s.waitForExistence(timeout: 5) { s.adjust(toNormalizedSliderPosition: original); app.buttons["Done"].tap() }
        }
    }
}
