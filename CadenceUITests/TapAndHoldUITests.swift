import XCTest

/// TASK-027 (RDR-1 AC3, RDR-2 AC5): a plain tap only shows or hides the bars and never moves playback or
/// the place; a touch-and-hold on text moves both to that paragraph, with the bars showing or hidden,
/// narrating or silent.
///
/// The place is read from the debug badge ("... · w123"). Reading it first brings the bars up with a plain
/// tap when they are hidden, which moves nothing (the rule under test), so it never disturbs the place.
/// Whether the bars are up is judged by the `reader.chromeState` seam (`app.barsShown`; no hittability query, which
/// aborts a test body). Written by the implementer from the ticket's ACs: Worf attacks these blind.
final class TapAndHoldUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        executionTimeAllowance = 600
        app = XCUIApplication()
        app.launch()
    }

    // MARK: helpers

    private var nextButton: XCUIElement { app.buttons["Next chapter"] }
    private var barsShown: Bool { app.barsShown }

    private func page(_ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
    }

    private func waitBars(_ want: Bool, _ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if barsShown == want { usleep(350_000); return true }; usleep(150_000) }   // 0.25 s fade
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
    /// A bar can fade (3 s idle) between `ensureBars` and the read, taking the badge with it, so it retries.
    private func readWord() throws -> Int {
        for _ in 0..<4 {
            ensureBars()
            if let w = wordIndex { return w }
        }
        return try XCTUnwrap(wordIndex, "badge: \(badge)\n\(app.debugDescription)")
    }

    /// Waits for narration to have spoken `ahead` words past `start`. Fails, never skips, when it does not.
    private func waitForNarration(from start: Int, ahead: Int) -> Int {
        let spoken = NarrationWait.spokenWord(reaching: start + ahead, from: start) {
            wordIndex ?? (try? readWord())
        }
        XCTAssertGreaterThanOrEqual(spoken, start + ahead,
            "narration did not speak \(ahead) words in \(Int(NarrationWait.allowance)) s (reached \(spoken) from \(start))")
        return spoken
    }

    /// Bars hidden -> plain tap on text shows them -> plain tap on text hides them, with both taps inside one 3 s idle
    /// window so the idle fade cannot be mistaken for the tap's hide (and a tap cannot land on already-faded bars).
    /// A window that was missed starts over from hidden; a tap that never hides fails all three tries.
    private func tapTextToShowThenHide(at y: CGFloat) -> Bool {
        for _ in 0..<3 {
            ensureBarsHidden()
            page(y).tap()
            guard waitBars(true, 5) else { return false }
            let shownAt = Date()
            sleep(1)                                 // two taps this close together read as a double tap, not two taps
            guard barsShown, Date().timeIntervalSince(shownAt) < 2.0 else { continue }
            page(y).tap()
            if waitBars(false, 3), Date().timeIntervalSince(shownAt) < 2.9 { return true }
        }
        return false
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
    private func hold(at y: CGFloat, for seconds: TimeInterval = 1.2) { page(y).press(forDuration: seconds) }

    /// Touching a bar restarts the 3 s idle countdown (RDR-1 AC1), so a test that must see the bars still up after
    /// a hold taps the chapter title (a bar, so it neither toggles the bars nor moves the place) right before it.
    private func keepBarsUp() {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter ")).firstMatch.tap()
    }

    /// Where a hold lands on a paragraph other than the one holding the place (the paragraphs nearer the top are the
    /// ones the silent scroll leaves the place in): low on the page, below the playback bar when the bars are hidden,
    /// above it when they are showing. `heldPointIsClearOfBars` checks the second.
    private let holdYBarsHidden: CGFloat = 0.9
    private let holdYBarsShowing: CGFloat = 0.8
    private func heldPointIsClearOfBars() -> Bool {
        holdYBarsShowing * app.frame.height < nextButton.frame.minY - 8
    }

    // MARK: tests

    /// OC-027-U1 · RDR-1 AC3 / RDR-2 AC5 · A plain tap on text, bars showing, hides them and moves nothing; the next
    /// plain tap on text shows them and moves nothing.
    /// Red if a tap on text moves the saved word (the old jump to the tapped paragraph).
    func testAPlainTapOnTextNeverMovesThePlace() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        XCTAssertGreaterThan(before, 100, "fixture is not in the chapter")
        XCTAssertTrue(tapTextToShowThenHide(at: 0.7), "a plain tap on text did not hide the shown bars, or the next did not show them")
        XCTAssertEqual(try readWord(), before, "a plain tap moved the place")

        // The same taps while narrating must not move playback either (the old tap seeked to the paragraph tapped).
        ensureBars()
        app.buttons["Play"].firstMatch.tap()
        let start = try readWord()
        let spoken = waitForNarration(from: start, ahead: 40)
        let readAt = Date()
        XCTAssertTrue(tapTextToShowThenHide(at: 0.2), "a plain tap while narrating did not hide then show the bars")   // the old code seeked back to the top paragraph here
        let narrating = try readWord()
        XCTAssertGreaterThanOrEqual(narrating, spoken, "a plain tap while narrating moved playback back (\(spoken) -> \(narrating))")
        XCTAssertLessThan(narrating, NarrationWait.furthest(from: spoken, over: Date().timeIntervalSince(readAt)),
                          "narration jumped forward after a tap (\(spoken) -> \(narrating))")
    }

    /// OC-027-U2 · RDR-1 AC3 · A touch-and-hold on text with the bars hidden moves the place to that paragraph and
    /// leaves the bars hidden.
    /// Red if the hold does nothing, or also reveals the bars.
    func testAHoldOnTextMovesThePlaceWithTheBarsHidden() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        ensureBarsHidden()
        hold(at: holdYBarsHidden)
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
        XCTAssertTrue(heldPointIsClearOfBars(), "the hold point would land on the playback bar, not on text")
        keepBarsUp()                                 // the countdown restarts here: hold + sample finish well inside 3 s
        hold(at: holdYBarsShowing, for: 0.8)
        let stillShown = barsShown
        let after = try XCTUnwrap(wordIndex, "bars faded before the read, or no badge: \(badge)")
        XCTAssertTrue(stillShown, "the hold hid the bars")
        XCTAssertGreaterThan(after, before + 5, "the hold did not move the place to the paragraph held")
    }

    /// OC-027-U4 · RDR-1 AC3 · The place a hold sets is the saved place: it is still there after a kill and reopen.
    /// Red if the hold moves only the highlight and not the stored place.
    func testAHoldSurvivesAKillAndReopen() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        let moved = try XCTUnwrap(
            try HoldProbe.holdUntilPlaceMoves(hideBars: { ensureBarsHidden() }, hold: { hold(at: $0) },
                                              readPlace: { try readWord() }, moved: { $0 != before }),
            "the hold did not move the place at any height, from \(before)")
        let held = moved.place
        // The top word is mid-paragraph and a hold sets a paragraph start, so the place can move down as well as up
        // when the held paragraph already spans the top of the page. Nothing else moves a silent reader's place.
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
        let spoken = waitForNarration(from: start, ahead: 60)
        // While narrating the page follows the spoken word, so a fixed height can sit on a paragraph BELOW it, and a hold
        // there moves playback forward (round 4: 3357 -> 3363 at y 0.2; the hold worked, the paragraph was the next one).
        // So heights are tried top-down and a hold counts only when the place ends below every place read so far: narration
        // only moves forward, so nothing but a seek back can lower it. A forward hold raises the baseline and is tried past.
        var latestPlace = spoken
        let held = try HoldProbe.holdUntilPlaceMoves(
            over: HoldProbe.heights.reversed(), hideBars: { ensureBarsHidden() }, hold: { hold(at: $0) },
            readPlace: { try readWord() },
            moved: { place in defer { latestPlace = place }; return place < latestPlace })
        XCTAssertNotNil(held, "the hold did not move playback back at any height (spoken \(spoken))")
    }
}
