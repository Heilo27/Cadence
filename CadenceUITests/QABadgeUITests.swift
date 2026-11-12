import XCTest

/// Worf blind QA, TASK-020: the DEBUG badge goes with the bars and takes no touches while they are
/// hidden (RDR-1 AC8). Real touches on a simulator. The badge text starts with "⚙︎".
final class QABadgeUITests: XCTestCase {
    private var app: XCUIApplication!
    private var next: XCUIElement { app.buttons["Next chapter"] }
    private var badge: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
    }
    private var barsShown: Bool { next.exists && next.isHittable }
    private var badgeShown: Bool { badge.exists && badge.isHittable }

    private func wait(_ timeout: TimeInterval, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; usleep(100_000) }
        return cond()
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(wait(60) { barsShown }, "reader did not open\n\(app.debugDescription)")
    }

    /// OC-020-U1 · AC8 · the badge is up with the bars and gone with them.
    /// Given the reader has just opened, then the badge is shown with the bars; when the bars fade on
    /// their own, the badge is no longer hittable; when a tap brings the bars back, it returns.
    /// Red if: the badge loses its `ShownWithBars` modifier (it stays over the text, Ryan's report 2).
    func testBadgeFollowsTheBars() throws {
        XCTAssertTrue(wait(5) { badgeShown }, "badge not shown with the bars\n\(app.debugDescription)")
        XCTAssertTrue(wait(10) { !barsShown }, "bars did not fade")
        XCTAssertTrue(wait(3) { !badgeShown }, "badge stayed over the text after the bars faded\n\(app.debugDescription)")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(wait(5) { barsShown }, "tap did not reveal the bars")
        XCTAssertTrue(wait(3) { badgeShown }, "badge did not come back with the bars")
    }

    /// OC-020-U2 · AC8 · a hidden badge takes no touches.
    /// Given the bars (and badge) are hidden, when the reader taps exactly where the badge sat, then the
    /// tap reaches the page and reveals the bars (a hidden badge that swallowed it would leave them hidden).
    /// Red if: `allowsHitTesting(isShown)` is dropped from the badge.
    func testHiddenBadgeTakesNoTouches() throws {
        XCTAssertTrue(wait(5) { badgeShown })
        let frame = badge.frame
        XCTAssertGreaterThan(frame.width, 20, "badge frame not measured: \(frame)")
        XCTAssertTrue(wait(10) { !barsShown }, "bars did not fade")
        XCTAssertTrue(wait(3) { !badgeShown })
        let win = app.windows.firstMatch.frame
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: frame.midX - win.minX, dy: frame.midY - win.minY)).tap()
        XCTAssertTrue(wait(5) { barsShown }, "a tap where the hidden badge sat did not reach the page")
    }

    /// OC-020-U3 · the badge names a voice, never "?" and never HD while HD is off/uninstalled (Apple path).
    /// Given a fresh reader with nothing playing, then the badge reads "<voice> · <quality> · N neural · wN"
    /// and does not claim HD.
    func testBadgeNamesTheAppleVoiceWhenNothingHDIsSpeaking() throws {
        XCTAssertTrue(wait(5) { badgeShown })
        let text = badge.label
        XCTAssertTrue(text.contains("neural"), "badge has no Apple voice info: \(text)")
        XCTAssertFalse(text.contains("HD (Pocket)"), "badge claims HD while nothing HD is speaking: \(text)")
    }
}
