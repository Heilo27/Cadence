import XCTest

/// TASK-027 blind QA (Worf): attacks on touch-and-hold (RDR-1 AC3, RDR-2 AC5). The place is read from the
/// debug badge ("... · w123"); reading it brings the bars up with a plain tap, which moves nothing.
/// While narrating, narration only moves forward, so a word index below the one already spoken can only
/// come from a seek.
final class QATask027AttackUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        executionTimeAllowance = 600
        app = XCUIApplication.launchedForUITest()
    }

    // MARK: helpers (same shape as TapAndHoldUITests, which keeps its own private)

    private var nextButton: XCUIElement { app.buttons["Next chapter"] }
    private var barsShown: Bool { app.barsShown }
    private func page(_ x: CGFloat = 0.5, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }
    private func waitBars(_ want: Bool, _ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if barsShown == want { usleep(350_000); return true }; usleep(150_000) }   // 0.25 s fade
        return barsShown == want
    }
    private func ensureBars() { if !barsShown { page(0.5, 0.5).tap(); _ = waitBars(true, 5) } }
    private func ensureBarsHidden() { if barsShown { _ = waitBars(false, 10) } }
    private var badge: String {
        let b = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
        return b.exists ? b.label : "(no badge)"
    }
    private var wordIndex: Int? {
        guard let tail = badge.components(separatedBy: " w").last else { return nil }
        return Int(tail.replacingOccurrences(of: ",", with: ""))
    }
    /// A bar can fade (3 s idle) between `ensureBars` and the read, taking the badge with it, so it retries.
    private func readWord() throws -> Int {
        for _ in 0..<4 {
            ensureBars()
            if let w = wordIndex { return w }
        }
        return try XCTUnwrap(wordIndex, "badge: \(badge)")
    }
    /// Bars hidden -> plain tap on text shows them -> plain tap on text hides them, both inside one 3 s idle window so
    /// the idle fade cannot be mistaken for the tap's hide. A missed window starts over; a tap that never hides fails.
    private func tapTextToShowThenHide(at y: CGFloat) -> Bool {
        for _ in 0..<3 {
            ensureBarsHidden()
            page(0.5, y).tap()
            guard waitBars(true, 5) else { return false }
            let shownAt = Date()
            sleep(1)                                  // two taps this close together read as a double tap
            guard barsShown, Date().timeIntervalSince(shownAt) < 2.0 else { continue }
            page(0.5, y).tap()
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
        XCTAssertTrue(cover.waitForExistence(timeout: 120), "no cover in library")
        cover.tap()
        XCTAssertTrue(nextButton.waitForExistence(timeout: 60), "reader did not open")
        sleep(2)
    }
    private func goToChapter3() throws {
        for _ in 0..<8 {
            ensureBars()
            let current = try XCTUnwrap(chapterNumber, "no chapter label")
            if current == 3 { return }
            app.buttons[current < 3 ? "Next chapter" : "Previous chapter"].tap()
            let end = Date().addingTimeInterval(20)
            while Date() < end, chapterNumber == nil || chapterNumber == current { usleep(200_000) }
        }
        XCTFail("could not reach chapter 3")
    }
    private func readSilentlyIntoChapter3() throws {
        try openFirstBook()
        try goToChapter3()
        ensureBarsHidden()
        let from = page(0.5, 0.75), to = page(0.5, 0.45)
        for _ in 0..<2 { from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4) }
        sleep(2)
    }
    /// Reads the place until two reads 4 s apart agree: a silent scroll saves on a debounce, so an immediate read can be stale.
    private func settledWord() throws -> Int {
        var last = try readWord()
        for _ in 0..<6 {
            ensureBarsHidden(); sleep(4)
            let now = try readWord()
            if now == last { return now }
            last = now
        }
        return last
    }
    /// Starts narration and waits until it has spoken `ahead` words past where it began (up to
    /// `NarrationWait.allowance`: the first utterance starts 15-20 s after Play). Fails, never skips, if it does not.
    private func narrateAhead(_ ahead: Int) throws -> Int {
        let start = try readWord()
        ensureBars()
        app.buttons["Play"].firstMatch.tap()
        let spoken = NarrationWait.spokenWord(reaching: start + ahead, from: start) { wordIndex ?? (try? readWord()) }
        XCTAssertGreaterThanOrEqual(spoken, start + ahead,
            "narration did not speak \(ahead) words in \(Int(NarrationWait.allowance)) s (reached \(spoken) from \(start))")
        return spoken
    }

    // MARK: attacks

    /// OC-027-A1 · RDR-1 AC3 · A plain tap on text while narrating never moves playback.
    /// Red if: a tap on text seeks (the old behaviour).
    func testPlainTapsOnTextWhileNarratingNeverMovePlayback() throws {
        try readSilentlyIntoChapter3()
        let spoken = try narrateAhead(60)
        let readAt = Date()
        // hidden -> shown -> hidden; the second tap is the one the old code seeked on
        XCTAssertTrue(tapTextToShowThenHide(at: 0.2), "plain taps on text did not show then hide the bars")
        let after = try readWord()
        XCTAssertGreaterThanOrEqual(after, spoken, "a plain tap moved playback back (\(spoken) -> \(after))")
        XCTAssertLessThan(after, NarrationWait.furthest(from: spoken, over: Date().timeIntervalSince(readAt)),
                          "narration jumped forward (\(spoken) -> \(after))")
    }

    /// OC-027-A2 · RDR-1 AC3 · A double tap on text never moves the place.
    /// Red if: a double tap is read as a hold or a seek.
    func testADoubleTapNeverMovesThePlace() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        page(0.5, 0.7).doubleTap()
        sleep(2)
        XCTAssertEqual(try readWord(), before, "a double tap moved the place")
    }

    /// OC-027-A3 · RDR-1 AC3 · A hold on an empty margin moves nothing.
    /// Red if: the hold gesture is attached beyond the paragraph's own frame.
    func testAHoldOnTheMarginMovesNothing() throws {
        try marginSweep([4])                          // with its control: a centre hold at the same height does move the place
    }

    /// OC-027-A4 · RDR-1 AC3 · A hold on the bars (bars showing) moves nothing.
    /// Red if: a hold on a bar reaches the page's paragraph beneath.
    func testAHoldOnTheBarsMovesNothing() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        ensureBars()
        let play = app.buttons["Play"].frame
        let voice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Voice")).firstMatch.frame
        let row = app.buttons["Next chapter"].frame
        let gap = voice.minX - play.maxX
        XCTAssertGreaterThanOrEqual(gap, 4, "the gap between Play and Voice is \(gap)pt: too narrow to hold the bar without pressing a button")
        // hold the playback bar's own area (the gap between Play and Voice) and the top bar
        let p = point(play.maxX + gap / 2, row.midY)
        p.press(forDuration: 1.2)
        page(0.5, 0.03).press(forDuration: 1.2)
        XCTAssertEqual(try readWord(), before, "a hold on a bar moved the place")
        // control: a hold on text with the bars gone does move it. The height is chosen by `HoldProbe`: a fixed one can land
        // on the paragraph that already starts at the place, where a working hold is a no-op.
        let control = try HoldProbe.holdUntilPlaceMoves(
            hideBars: { ensureBarsHidden() }, hold: { page(0.5, $0).press(forDuration: 1.2) },
            readPlace: { sleep(1); return try readWord() }, moved: { $0 != before })
        XCTAssertNotNil(control, "control: a hold on text at no height moved the place, so the bar result above proves nothing")
    }

    /// OC-027-A5 · RDR-1 AC3 · A press that starts, then drags (scrolling) before the hold completes, moves nothing
    /// while narrating (narration is not seeked back to the pressed paragraph).
    /// Red if: the hold fires on a drag that began before 0.5 s.
    func testAPressThatDragsBeforeTheHoldCompletesMovesNothing() throws {
        try readSilentlyIntoChapter3()
        let spoken = try narrateAhead(60)
        ensureBarsHidden()
        page(0.5, 0.2).press(forDuration: 0.2, thenDragTo: page(0.5, 0.6), withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(1)
        let after = try readWord()
        XCTAssertGreaterThanOrEqual(after, spoken, "a drag moved playback back (\(spoken) -> \(after))")
    }

    /// OC-027-A6 · RDR-1 AC3 · A hold that completes (0.5 s) and then drags: the move happens at finger-up, and a drag cancels it.
    /// Red if: playback is moved to the held paragraph although the finger then scrolled the page.
    func testAHoldThatEndsInADragMovesNothing() throws {
        try readSilentlyIntoChapter3()
        let spoken = try narrateAhead(20)
        ensureBarsHidden()
        page(0.5, 0.2).press(forDuration: 1.0, thenDragTo: page(0.5, 0.6), withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(1)
        let after = try readWord()
        XCTAssertGreaterThanOrEqual(after, spoken, "a hold that ended in a drag moved playback back (\(spoken) -> \(after))")
    }

    /// OC-027-A7 · RDR-1 AC2/AC3 · A tap straight after a fling does nothing (bars stay hidden, place unmoved).
    /// Red if: the quiet window no longer guards the tap.
    func testATapRightAfterAFlingDoesNothing() throws {
        app.terminate()
        app.launchEnvironment["CADENCE_UITEST_TAP_QUIET_MS"] = "5000"
        app.launch()
        try readSilentlyIntoChapter3()
        ensureBarsHidden()
        app.swipeUp(velocity: .fast)
        page(0.5, 0.6).tap()
        XCTAssertFalse(barsShown, "a tap right after a fling showed the bars")
    }

    // MARK: round 2 (D1, D2, finger-up risk)

    /// A point in the app window by absolute x, y in points (the margins are a few points wide).
    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }

    /// OC-027-R2-D1 · RDR-1 AC3 · A hold at any x outside the text column moves nothing; the same hold inside the
    /// column, same height, moves the place (so the test can fail). All margin holds first, ONE read at the end: they
    /// all land on the same paragraph, so any one that seeked would leave that paragraph's first word as the place.
    /// Red if: the hold gesture accepts a start location outside the paragraph again (the round-1 defect D1).
    /// Where margin and control holds land: chosen at run time. A fixed height can land on the paragraph that already
    /// starts at the place, where the control cannot move anything (Worf, round 4). So: a centre hold at the first height
    /// that moves the place puts it on paragraph B's first word. Then, at each height in turn, every margin hold must leave
    /// B, and a centre hold at that same height must leave B too, which proves a paragraph other than B is under that
    /// height and the margin holds were aimed at text that a centre hold does seek to. A height where the control is a
    /// no-op sits on B itself, proves nothing, and the next height is tried; none conclusive fails the test.
    private func marginSweep(_ xs: [CGFloat]) throws {
        try readSilentlyIntoChapter3()
        let start = try settledWord()
        let h = app.frame.height, w = app.frame.width
        let hide = { self.ensureBarsHidden() }
        let moved = try XCTUnwrap(
            try HoldProbe.holdUntilPlaceMoves(hideBars: hide, hold: { self.point(w / 2, h * $0).press(forDuration: 1.2) },
                                              readPlace: { sleep(1); return try self.readWord() }, moved: { $0 != start }),
            "a hold in the column at no height moved the place from \(start): holds do nothing")
        let b = moved.place
        for y in HoldProbe.heights {
            ensureBarsHidden()
            for x in xs { point(x, h * y).press(forDuration: 0.9) }
            sleep(1)
            XCTAssertEqual(try readWord(), b, "a hold in the margin (x in \(xs), y \(y)) moved the place")
            ensureBarsHidden()
            point(w / 2, h * y).press(forDuration: 1.2)
            sleep(1)
            if try readWord() != b { return }          // control moved it: the margin result above was about real text
        }
        XCTFail("control: a hold in the column moved the place at no height, so the margin result proves nothing")
    }
    func testAHoldAtEveryXInTheLeftMarginMovesNothingButOneInTheColumnDoes() throws {
        try marginSweep([1, 2, 4, 8, 12, 16, 20, 22, 23])
    }
    func testAHoldAtEveryXInTheRightMarginMovesNothingButOneInTheColumnDoes() throws {
        let w = app.frame.width
        try marginSweep([1, 2, 4, 8, 12, 16, 20, 22, 23].map { w - $0 })
    }

    /// OC-027-R2-D1b · RDR-1 AC3 · Just inside the column a hold still seeks (left and right edges). A silent drag
    /// first puts the place on the top visible word, which is almost never a paragraph's first word, so a seek shows.
    /// Red if: the margin guard is widened to reject text near the edge.
    func testAHoldJustInsideTheColumnEdgeStillMovesThePlace() throws {
        try readSilentlyIntoChapter3()
        let w = app.frame.width, h = app.frame.height
        for x in [CGFloat(34), w - 34] {
            ensureBarsHidden()
            page(0.5, 0.75).press(forDuration: 0.05, thenDragTo: page(0.5, 0.45), withVelocity: .slow, thenHoldForDuration: 0.4)
            sleep(2)
            let before = try settledWord()
            let held = try HoldProbe.holdUntilPlaceMoves(
                hideBars: { ensureBarsHidden() }, hold: { point(x, h * $0).press(forDuration: 1.2) },
                readPlace: { sleep(1); return try readWord() }, moved: { $0 != before })
            XCTAssertNotNil(held, "a hold at x=\(x) inside the column moved the place from \(before) at no height")
        }
    }

    /// OC-027-R2-D2 · RDR-1 AC3 · A hold that completes (1.0 s) and then drags moves nothing. Observed on this build:
    /// the page does not scroll after a recognised hold (SwiftUI keeps the touch), so the place must stay exactly
    /// where it was, or move to earlier text if the page does scroll. Never to the held paragraph's first word.
    /// Control: the same hold with no drag moves the place, so the equality above can fail.
    /// Red if: the seek fires at hold completion instead of at finger-up (the round-1 defect D2).
    func testAHoldThatDragsOnSilentlyLeavesThePlaceAtTheScrolledPage() throws {
        try readSilentlyIntoChapter3()
        let before = try settledWord()
        ensureBarsHidden()
        page(0.5, 0.3).press(forDuration: 1.0, thenDragTo: page(0.5, 0.75), withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(2)
        let afterDrag = try settledWord()
        XCTAssertLessThanOrEqual(afterDrag, before, "the place moved forward after a hold that turned into a drag (\(before) -> \(afterDrag))")
        let control = try HoldProbe.holdUntilPlaceMoves(
            hideBars: { ensureBarsHidden() }, hold: { page(0.5, $0).press(forDuration: 1.2) },
            readPlace: { sleep(1); return try readWord() }, moved: { $0 != afterDrag })
        XCTAssertNotNil(control, "control: a plain hold at no height moved the place, so the drag result proves nothing")
    }

    /// OC-027-R2-D2b · RDR-1 AC3 · A plain drag (no hold) still scrolls the page: the place follows the page.
    /// Red if: the hold gesture swallows the scroll view's drag.
    func testAPlainDragStillScrolls() throws {
        try readSilentlyIntoChapter3()
        let before = try settledWord()
        ensureBarsHidden()
        page(0.5, 0.75).press(forDuration: 0.05, thenDragTo: page(0.5, 0.3), withVelocity: .slow, thenHoldForDuration: 0.2)
        sleep(2)
        XCTAssertGreaterThan(try settledWord(), before, "a plain drag up did not scroll forward")
    }

    // Removed in round 4: testACatchAndHoldDuringACoastMovesNothing (R2-F1). It had no assertion and cannot have an honest
    // one here: it needed a private-selector swizzle to land a touch mid-coast, a run cannot observe whether the touch
    // really caught a coasting page, and "seeked to the held paragraph" is not distinguishable on screen from "scrolled
    // to the place". The latch it aimed at (a hold that began by catching a fling never moves the place, even after the
    // page settles) is proven at the seam by QATask027HoldTests G5-G8.
}
