import XCTest

/// TASK-015 blind QA (Worf): the reader chrome as the reader touches it (RDR-1), driven through
/// real touches on a simulator. A hidden bar is `accessibilityHidden`, so the Play button exists
/// in the hierarchy exactly when the bars are shown (VoiceOver off).
final class ReaderChromeUITests: XCTestCase {
    private var app: XCUIApplication!
    private var play: XCUIElement { app.buttons["Next chapter"] }  // label-stable bar control (Play flips to Pause)
    /// A faded bar stays in the accessibility tree under XCUITest but is not hittable (opacity 0 +
    /// allowsHitTesting false), so "shown" means hittable.
    private var shown: Bool { play.exists && play.isHittable }
    private func waitShown(_ want: Bool, _ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if shown == want { return true }; usleep(100_000) }
        return shown == want
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    /// Opens the first book in the library and waits for the reader bars.
    private func openFirstBook() throws {
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library (sample books not seeded?)\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(waitShown(true, 60) && waitShown(true, 10), "reader did not open\n\(app.debugDescription)")
    }

    private var badge: String {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch.label
    }

    private func pageCenterTap() { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }

    /// OC-015-U1 · AC1 · bars up on first open and gone by themselves a few seconds later.
    func testBarsAutoHideOnFirstOpen() throws {
        try openFirstBook()
        XCTAssertTrue(app.buttons["Next chapter"].isHittable)
        XCTAssertTrue(waitShown(false, 8), "bars did not fade on their own")
        XCTAssertFalse(app.buttons["Next chapter"].isHittable)
    }

    /// OC-015-U2 · AC3 · tap on text with bars hidden reveals and does not seek; tap while shown hides.
    func testTapRevealsWithoutSeekingThenHides() throws {
        try openFirstBook()
        XCTAssertTrue(waitShown(false, 8))
        let before = badge
        pageCenterTap()
        XCTAssertTrue(waitShown(true, 2), "tap on hidden bars did not reveal them")
        XCTAssertEqual(badge, before, "a reveal tap moved playback")
        pageCenterTap()
        XCTAssertTrue(waitShown(false, 2), "tap on shown bars did not hide them")
    }

    /// OC-015-U3 · AC2 · a swipe never shows the bars (hidden bars, swipe, wait for rest).
    func testSwipeNeverRevealsBars() throws {
        try openFirstBook()
        XCTAssertTrue(waitShown(false, 8))
        app.swipeUp()
        app.swipeUp(velocity: .fast)
        sleep(3)
        XCTAssertFalse(shown, "scrolling brought the bars back")
    }

    /// OC-015-U4 · AC2 · THE FLING-TAP QUESTION. Fling, then tap straight away (the touch that stops
    /// the fling). Bars must stay hidden. Then, once the page rests, a deliberate tap must reveal.
    func testTouchThatStopsAFlingDoesNotRevealBars() throws {
        try openFirstBook()
        XCTAssertTrue(waitShown(false, 8))
        let before = badge
        app.swipeUp(velocity: .fast)
        pageCenterTap()                       // lands while the page is still coasting
        usleep(500_000)
        XCTAssertFalse(shown, "the touch that stopped the fling revealed the bars")
        XCTAssertEqual(badge, before, "the touch that stopped the fling moved playback")
        sleep(3)                              // everything at rest
        pageCenterTap()
        XCTAssertTrue(waitShown(true, 2), "a deliberate tap after the fling did not reveal the bars (swallowed?)")
    }

    /// OC-015-U5 · AC1/AC4 · using a bar keeps it up past the 3 s mark; hidden bars take no touches.
    func testUsingABarKeepsItUp() throws {
        try openFirstBook()
        sleep(2)
        app.buttons["Next chapter"].tap()     // a bar control in use re-arms the 3 s
        sleep(2)
        XCTAssertTrue(shown, "bars faded 4 s in although a control was used at 2 s")
        XCTAssertTrue(waitShown(false, 8))
    }

    /// Open question 2: a speed dialog opened from the playback bar.
    func testSpeedDialogVersusFade() throws {
        try openFirstBook()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reading speed")).firstMatch.tap()
        let title = app.staticTexts["Reading Speed"]
        XCTAssertTrue(title.waitForExistence(timeout: 3), "dialog did not open\n\(app.debugDescription)")
        sleep(5)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "dialog-after-5s"; shot.lifetime = .keepAlways
        add(shot)
        try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/private/tmp/claude-501/-Users-ryan-Documents-Development/040c7178-f606-4f90-9410-5e450942bb3b/scratchpad/dialog5s.png"))
        print("QA015 dialogStillOpenAfter5s=\(title.exists)")
        XCTAssertTrue(title.exists, "dialog vanished while open")
        app.buttons["1.5×"].firstMatch.tap()
        sleep(1)
        print("QA015 barsShownAfterPick=\(shown)")
        let shot2 = XCTAttachment(screenshot: app.screenshot()); shot2.name = "after-pick"; shot2.lifetime = .keepAlways
        add(shot2)
        try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/private/tmp/claude-501/-Users-ryan-Documents-Development/040c7178-f606-4f90-9410-5e450942bb3b/scratchpad/afterpick.png"))
    }

    /// OC-015-U6 · control for U4: a fling that nothing touches, then a deliberate tap, must reveal.
    func testTapAfterUntouchedFlingReveals() throws {
        try openFirstBook()
        XCTAssertTrue(waitShown(false, 8))
        app.swipeUp(velocity: .fast)
        sleep(4)
        pageCenterTap()
        XCTAssertTrue(waitShown(true, 2), "a tap after an untouched fling did not reveal the bars")
    }
}
