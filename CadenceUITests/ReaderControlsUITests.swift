import XCTest

final class ReaderControlsUITests: XCTestCase {
    private var app: XCUIApplication!
    private let minimumTarget: CGFloat = 44

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func openFirstBook() throws {
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(app.buttons["Next chapter"].waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)")
        try rewindToLeaveRoom()
    }

    private var chapterCount: Int? {
        guard chapterLabel.exists else { return nil }
        let parts = chapterLabel.label.split(separator: " ")
        guard parts.count == 4 else { return nil }
        return Int(parts[3])
    }

    private func rewindToLeaveRoom() throws {
        let total = try XCTUnwrap(chapterCount, "no chapter count")
        while let current = chapter, current + 5 > total, current > 1 {
            tap("Previous chapter")
            XCTAssertTrue(waitChapter(current - 1), "rewind stuck at \(current)")
        }
    }

    private var chapterLabel: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch
    }

    private var chapter: Int? {
        guard chapterLabel.exists else { return nil }
        let parts = chapterLabel.label.split(separator: " ")
        guard parts.count == 4 else { return nil }
        return Int(parts[1])
    }

    private func waitChapter(_ n: Int, timeout: TimeInterval = 8) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if chapter == n { return true }; usleep(150_000) }
        return chapter == n
    }

    private func showBars() {
        guard !app.barsShown else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        let end = Date().addingTimeInterval(3)
        while Date() < end, !app.barsShown { usleep(100_000) }
    }

    private func tap(_ name: String, dx: CGFloat = 0, dy: CGFloat = 0) {
        showBars()
        let frame = app.buttons[name].frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: frame.midX + dx, dy: frame.midY + dy)).tap()
    }

    func testNextAndPreviousChangeTheChapterLabel() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label")
        for step in 1...3 {
            tap("Next chapter")
            XCTAssertTrue(waitChapter(start + step), "Next #\(step): label \(String(describing: chapter))")
        }
        tap("Previous chapter")
        XCTAssertTrue(waitChapter(start + 2), "Previous: label \(String(describing: chapter))")
        tap("Next chapter")
        XCTAssertTrue(waitChapter(start + 3), "Next after Previous: label \(String(describing: chapter))")
        sleep(3)
        XCTAssertEqual(chapter, start + 3, "chapter reverted after settling")
    }

    func testNextWhileNarrating() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label")
        tap("Play")
        sleep(3)
        tap("Next chapter")
        XCTAssertTrue(waitChapter(start + 1), "Next while narrating: label \(String(describing: chapter))")
        sleep(3)
        XCTAssertEqual(chapter, start + 1, "chapter changed again while narrating")
    }

    func testChapterButtonsAreAtLeastTheMinimumTouchTarget() throws {
        try openFirstBook()
        showBars()
        for name in ["Previous chapter", "Next chapter", "Play"] {
            let frame = app.buttons[name].frame
            XCTAssertGreaterThanOrEqual(frame.width, minimumTarget - 0.01, "\(name) is \(frame.width)pt wide")
            XCTAssertGreaterThanOrEqual(frame.height, minimumTarget - 0.01, "\(name) is \(frame.height)pt tall")
        }
        for prefix in ["Reading speed", "Voice"] {
            let frame = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch.frame
            XCTAssertGreaterThanOrEqual(frame.width, minimumTarget - 0.01, "\(prefix) is \(frame.width)pt wide")
            XCTAssertGreaterThanOrEqual(frame.height, minimumTarget - 0.01, "\(prefix) is \(frame.height)pt tall")
        }
    }

    func testNextRegistersATapBesideTheGlyph() throws {
        try openFirstBook()
        let start = try XCTUnwrap(chapter, "no chapter label")
        let reach: CGFloat = 18
        var expected = start
        for (dx, dy) in [(reach, 0), (-reach, 0), (0, reach), (0, -reach)] as [(CGFloat, CGFloat)] {
            tap("Next chapter", dx: dx, dy: dy)
            expected += 1
            XCTAssertTrue(waitChapter(expected, timeout: 4), "Next tapped \(dx),\(dy) from its centre did nothing: label \(String(describing: chapter))")
        }
    }

    func testPreviousRegistersATapBesideTheGlyph() throws {
        try openFirstBook()
        tap("Next chapter")
        tap("Next chapter")
        let start = try XCTUnwrap(chapter, "no chapter label")
        var expected = start
        let reach: CGFloat = 18
        for (dx, dy) in [(reach, 0), (-reach, 0)] as [(CGFloat, CGFloat)] {
            tap("Previous chapter", dx: dx, dy: dy)
            expected -= 1
            XCTAssertTrue(waitChapter(expected, timeout: 4), "Previous tapped \(dx),\(dy) from its centre did nothing: label \(String(describing: chapter))")
        }
    }

    func testSpeedAndVoiceRegisterATapBesideTheGlyph() throws {
        try openFirstBook()
        for (prefix, title) in [("Reading speed", "Reading Speed"), ("Voice", "Voice")] {
            showBars()
            let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            let frame = button.frame
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY + 18)).tap()
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 3), "\(prefix) tapped below its label did nothing\n\(app.debugDescription)")
            if app.buttons["Cancel"].exists {
                app.buttons["Cancel"].tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
            }
            XCTAssertTrue(app.staticTexts[title].waitForNonExistence(timeout: 3), "\(title) dialog did not dismiss")
        }
    }
}
