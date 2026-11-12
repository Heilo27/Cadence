import XCTest

/// TASK-027 (RDR-1 AC3, RDR-2 AC5): a plain tap only shows or hides the bars and never moves playback or
/// the place; a touch-and-hold on text moves both to that paragraph, with the bars showing or hidden,
/// narrating or silent.
///
/// The place is read from the debug badge ("... · w123"). Reading it first brings the bars up with a plain
/// tap when they are hidden, which moves nothing (the rule under test), so it never disturbs the place.
/// Whether the bars are up is judged by `isShownAndHittable` (a mid-fade bar has no hit point). Written by the
/// implementer from the ticket's ACs: Worf attacks these blind.
final class TapAndHoldUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        ShownGuard.test = self
        executionTimeAllowance = 600
        app = XCUIApplication()
        app.launch()
    }

    // MARK: helpers

    private var nextButton: XCUIElement { app.buttons["Next chapter"] }
    private var barsShown: Bool { nextButton.isShownAndHittable }

    private func page(_ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
    }

    private func waitBars(_ want: Bool, _ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if barsShown == want { return true }; usleep(150_000) }
        return barsShown == want
    }

    /// Brings the bars up only if hidden (a blind tap toggles, so it would race the 3 s fade).
    private func ensureBars() {
        if !barsShown { page(0.5).tap(); _ = waitBars(true, 5) }
    }

    private func ensureBarsHidden() {
        if barsShown { _ = waitBars(false, 10) }
    }

    private var badge: String {
        let b = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
        return b.exists ? b.label : "(no badge)"
    }

    private var wordIndex: Int? {
        guard let tail = badge.components(separatedBy: " w").last else { return nil }
        return Int(tail.replacingOccurrences(of: ",", with: ""))
    }

    /// The saved/spoken word. Reveals the bars with a plain tap only when they are hidden.
    private func readWord() throws -> Int {
        ensureBars()
        return try XCTUnwrap(wordIndex, "badge: \(badge)\n\(app.debugDescription)")
    }

    private var chapterNumber: Int? {
        let label = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch
        guard label.exists else { return nil }
        return label.label.split(separator: " ").dropFirst().first.flatMap { Int($0) }
    }

    private func openFirstBook() throws {
        let cover = app.scrollViews.firstMatch.images.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library\n\(app.debugDescription)")
        cover.tap()
        XCTAssertTrue(nextButton.waitForExistence(timeout: 60), "reader did not open\n\(app.debugDescription)")
        sleep(2)
    }

    /// Chapter 3 of the sample book is the first with real prose (the first two are a title page and contents).
    private func goToChapter3() throws {
        for _ in 0..<8 {
            ensureBars()
            let current = try XCTUnwrap(chapterNumber, "no chapter label\n\(app.debugDescription)")
            if current == 3 { return }
            app.buttons[current < 3 ? "Next chapter" : "Previous chapter"].tap()
            let end = Date().addingTimeInterval(20)
            while Date() < end, chapterNumber == nil || chapterNumber == current { usleep(200_000) }
        }
        XCTFail("could not reach chapter 3")
    }

    /// A silent, mid-chapter place with the page at rest and the bars faded.
    private func readSilentlyIntoChapter3() throws {
        try openFirstBook()
        try goToChapter3()
        ensureBarsHidden()
        let from = page(0.75), to = page(0.45)
        for _ in 0..<2 { from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4) }
        sleep(2)   // the debounced save lands
    }

    /// Holds the finger on text long enough for the long press (0.5 s) with margin.
    private func hold(at y: CGFloat) { page(y).press(forDuration: 1.2) }

    // MARK: tests

    /// OC-027-U1 · RDR-1 AC3 / RDR-2 AC5 · A plain tap on text, bars showing, hides them and moves nothing; the next
    /// plain tap on text shows them and moves nothing.
    /// Red if a tap on text moves the saved word (the old jump to the tapped paragraph).
    func testAPlainTapOnTextNeverMovesThePlace() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()                  // bars are up now
        XCTAssertGreaterThan(before, 100, "fixture is not in the chapter")
        page(0.7).tap()                              // on text, bars showing: hides
        XCTAssertTrue(waitBars(false, 8), "a tap on shown bars did not hide them")
        sleep(1)                                     // two taps this close together read as a double tap, not two taps
        page(0.7).tap()                              // on text, bars hidden: shows
        XCTAssertTrue(waitBars(true, 8), "a tap on hidden bars did not show them")
        XCTAssertEqual(try readWord(), before, "a plain tap moved the place")

        // The same taps while narrating must not move playback either (the old tap seeked to the paragraph tapped).
        ensureBars()
        app.buttons["Play"].firstMatch.tap()
        let start = try readWord()
        var spoken = start
        let end = Date().addingTimeInterval(45)
        while Date() < end, spoken < start + 40 {
            sleep(2)
            if let w = wordIndex { spoken = w } else if let w = try? readWord() { spoken = w }
        }
        try XCTSkipIf(spoken < start + 40, "narration never advanced on this simulator (the silent half above ran)")
        ensureBarsHidden()
        page(0.2).tap()                              // bars hidden: shows
        _ = waitBars(true, 6)
        sleep(1)
        page(0.2).tap()                              // bars showing: hides (the old code seeked back to the top paragraph here)
        _ = waitBars(false, 6)
        let narrating = try readWord()
        XCTAssertGreaterThanOrEqual(narrating, spoken, "a plain tap while narrating moved playback back (\(spoken) -> \(narrating))")
        XCTAssertLessThan(narrating, spoken + 80, "narration jumped far forward after a tap (\(spoken) -> \(narrating))")
    }

    /// OC-027-U2 · RDR-1 AC3 · A touch-and-hold on text with the bars hidden moves the place to that paragraph and
    /// leaves the bars hidden.
    /// Red if the hold does nothing, or also reveals the bars.
    func testAHoldOnTextMovesThePlaceWithTheBarsHidden() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        ensureBarsHidden()
        hold(at: 0.7)
        XCTAssertFalse(barsShown, "the hold also showed the bars")
        let after = try readWord()                   // plain tap reveals the bars; moves nothing
        XCTAssertGreaterThan(after, before + 5, "the hold did not move the place to the paragraph held")
    }

    /// OC-027-U3 · RDR-1 AC3 · A touch-and-hold with the bars showing moves the place and leaves the bars showing.
    /// Red if the hold hides the bars (a tap) or does nothing.
    func testAHoldOnTextMovesThePlaceWithTheBarsShowing() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        ensureBarsHidden()
        page(0.5).tap()                              // show
        XCTAssertTrue(waitBars(true, 8))
        hold(at: 0.7)
        XCTAssertTrue(barsShown, "the hold hid the bars")
        let after = try XCTUnwrap(wordIndex, "badge: \(badge)")
        XCTAssertGreaterThan(after, before + 5, "the hold did not move the place to the paragraph held")
    }

    /// OC-027-U4 · RDR-1 AC3 · The place a hold sets is the saved place: it is still there after a kill and reopen.
    /// Red if the hold moves only the highlight and not the stored place.
    func testAHoldSurvivesAKillAndReopen() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        hold(at: 0.7)
        let held = try readWord()
        // The top word is mid-paragraph and a hold sets a paragraph start, so the place can move down as well as up
        // when the held paragraph already spans the top of the page. Nothing else moves a silent reader's place.
        XCTAssertNotEqual(held, before, "the hold did not move the place")
        sleep(1)
        app.terminate()
        app.launch()
        try openFirstBook()
        XCTAssertEqual(try readWord(), held, "the held place was not saved")
    }

    /// OC-027-U5 · RDR-1 AC3 · While narrating, a hold on a paragraph above the spoken word moves playback back to
    /// that paragraph. Narration only moves forward, so a lower word index afterwards can only be the hold.
    /// Red if the hold does not move narration.
    func testAHoldWhileNarratingMovesPlayback() throws {
        try readSilentlyIntoChapter3()
        let start = try readWord()
        ensureBars()
        app.buttons["Play"].firstMatch.tap()
        // Let narration run well past the paragraph that will be held.
        let end = Date().addingTimeInterval(45)
        var spoken = start
        while Date() < end, spoken < start + 60 {
            sleep(2)
            if let w = wordIndex { spoken = w } else if let w = try? readWord() { spoken = w }
        }
        try XCTSkipIf(spoken < start + 60, "narration never advanced on this simulator (advisory test)")
        ensureBarsHidden()
        hold(at: 0.2)                                // near the top of the page: text narration has already passed
        let after = try readWord()
        XCTAssertLessThan(after, spoken, "the hold did not move playback back (\(spoken) -> \(after))")
    }
}
