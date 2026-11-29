import XCTest

/// TASK-029 (Ryan's report, 2026-11-11): "the next chapter button does not register a hit".
/// Drives the real reader: tap Next chapter / Previous chapter and read the "Chapter N of M" label in the top bar.
final class NextChapterUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func openFirstBook() throws {
        // A library carrying Ryan's copied state: open Goblet of Fire by title; otherwise the first cover.
        let goblet = app.staticTexts["Harry Potter and the Goblet of Fire (The Second Time)"].firstMatch
        if goblet.waitForExistence(timeout: 20) { goblet.tap()
            XCTAssertTrue(app.buttons["Next chapter"].waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)"); return }
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library (sample books not seeded?)\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(app.buttons["Next chapter"].waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)")
    }

    private var labelElement: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch
    }
    /// (N, M) of the "Chapter N of M" label; nil while the bars are hidden.
    private var chapter: (n: Int, of: Int)? {
        guard labelElement.exists else { return nil }
        let parts = labelElement.label.split(separator: " ")
        guard parts.count == 4, let n = Int(parts[1]), let m = Int(parts[3]) else { return nil }
        return (n, m)
    }
    private func waitChapter(_ n: Int, timeout: TimeInterval = 8) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if chapter?.n == n { return true }; usleep(150_000) }
        return chapter?.n == n
    }
    private func tapBar(_ name: String) {
        let b = app.buttons[name]
        if !b.isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(1) }
        b.tap()
    }

    /// Next then Next then Previous then Next: every tap moves the label by one, and it stays there.
    func testNextAndPreviousChangeTheChapterLabel() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label").n
        for step in 1...3 {
            tapBar("Next chapter")
            XCTAssertTrue(waitChapter(start + step), "Next #\(step): label stayed at \(String(describing: chapter))\n\(app.debugDescription)")
        }
        tapBar("Previous chapter")
        XCTAssertTrue(waitChapter(start + 2), "Previous: label \(String(describing: chapter))")
        tapBar("Next chapter")
        XCTAssertTrue(waitChapter(start + 3), "Next after Previous: label \(String(describing: chapter))")
        sleep(3)
        XCTAssertEqual(chapter?.n, start + 3, "chapter reverted after settling")
    }

    /// Same, while Apple narration is playing.
    func testNextWhileNarrating() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label").n
        tapBar("Play")
        sleep(3)
        tapBar("Next chapter")
        XCTAssertTrue(waitChapter(start + 1), "Next while narrating: label \(String(describing: chapter))")
        sleep(3)
        XCTAssertEqual(chapter?.n, start + 1, "chapter changed again while narrating (reverted or double advance)")
    }

    private func waitForBarsToFade() {
        let end = Date().addingTimeInterval(10)
        while Date() < end, app.buttons["Next chapter"].isHittable { usleep(200_000) }
    }

    /// Next after the reader has scrolled deep into a chapter by hand (silent), with no relaunch.
    func testNextAfterScrollingDeepSilently() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label").n
        tapBar("Next chapter"); XCTAssertTrue(waitChapter(start + 1))
        waitForBarsToFade()
        for _ in 0..<8 { app.swipeUp(velocity: .fast) }
        sleep(2)
        tapBar("Next chapter")
        XCTAssertTrue(waitChapter(start + 2), "Next after a deep silent scroll: label \(String(describing: chapter))")
        sleep(3)
        XCTAssertEqual(chapter?.n, start + 2, "chapter reverted after settling")
    }

    /// Next on a book reopened at a saved place deep in a chapter (the restore path runs on open).
    func testNextAfterRelaunchRestoredDeepPlace() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label").n
        tapBar("Next chapter"); XCTAssertTrue(waitChapter(start + 1))
        waitForBarsToFade()
        for _ in 0..<8 { app.swipeUp(velocity: .fast) }
        sleep(2)
        app.terminate()
        app.launch()
        try openFirstBook()
        XCTAssertEqual(chapter?.n, start + 1, "did not reopen on the saved chapter")
        tapBar("Next chapter")
        XCTAssertTrue(waitChapter(start + 2), "Next after relaunch restore: label \(String(describing: chapter))")
        sleep(3)
        XCTAssertEqual(chapter?.n, start + 2, "chapter reverted after settling")
    }

    /// Ryan's real library state (copied onto the sim): Goblet of Fire, chapter 28 of 52.
    func testNextFromRestoredPhoneState() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label")
        tapBar("Next chapter")
        XCTAssertTrue(waitChapter(start.n + 1), "Next: label stayed at \(String(describing: chapter))\n\(app.debugDescription)")
        tapBar("Previous chapter")
        XCTAssertTrue(waitChapter(start.n), "Previous: label \(String(describing: chapter))")
        tapBar("Next chapter")
        XCTAssertTrue(waitChapter(start.n + 1), "Next after Previous: label \(String(describing: chapter))")
    }

    /// A finger rests longer than XCUIElement.tap(): press for a realistic duration, with a small drift.
    func testHeldPressesOnNextAndPrevious() throws {
        try openFirstBook()
        var n = try XCTUnwrap(chapter, "no label").n
        for dur in [0.05, 0.12, 0.25, 0.5, 1.0] {
            for (name, delta) in [("Next chapter", 1), ("Previous chapter", -1)] {
                if !app.buttons[name].isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(1) }
                let b = app.buttons[name]
                let c = b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                c.press(forDuration: dur)
                let ok = waitChapter(n + delta, timeout: 3)
                XCTAssertTrue(ok, "\(name) held \(dur)s from chapter \(n): label \(String(describing: chapter))")
                if ok { n += delta }
            }
        }
    }
}
