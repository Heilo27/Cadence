import XCTest

final class QABadgeUITests: XCTestCase {
    private var app: XCUIApplication!
    private var badge: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
    }
    private var badgeShown: Bool { badge.exists }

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
        XCTAssertTrue(wait(60) { app.barsShown }, "reader did not open\n\(app.debugDescription)")
    }

    func testBadgeFollowsTheBars() throws {
        XCTAssertTrue(wait(5) { badgeShown }, "badge not shown with the bars\n\(app.debugDescription)")
        XCTAssertTrue(wait(10) { !app.barsShown }, "bars did not fade")
        XCTAssertTrue(wait(3) { !badgeShown }, "badge stayed over the text after the bars faded\n\(app.debugDescription)")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(wait(5) { app.barsShown }, "tap did not reveal the bars")
        XCTAssertTrue(wait(3) { badgeShown }, "badge did not come back with the bars")
    }

    func testHiddenBadgeTakesNoTouches() throws {
        XCTAssertTrue(wait(5) { badgeShown })
        let frame = badge.frame
        XCTAssertGreaterThan(frame.width, 20, "badge frame not measured: \(frame)")
        XCTAssertTrue(wait(10) { !app.barsShown }, "bars did not fade")
        XCTAssertTrue(wait(3) { !badgeShown })
        let win = app.windows.firstMatch.frame
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: frame.midX - win.minX, dy: frame.midY - win.minY)).tap()
        XCTAssertTrue(wait(5) { app.barsShown }, "a tap where the hidden badge sat did not reach the page")
    }

    func testBadgeNamesTheAppleVoiceWhenNothingHDIsSpeaking() throws {
        XCTAssertTrue(wait(5) { badgeShown })
        let text = badge.label
        XCTAssertTrue(text.contains("neural"), "badge has no Apple voice info: \(text)")
        XCTAssertFalse(text.contains("HD (Pocket)"), "badge claims HD while nothing HD is speaking: \(text)")
    }
}
