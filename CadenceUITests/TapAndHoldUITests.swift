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


    /// A point in the app window by absolute x, y in points.
    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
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

    /// A one-line prose paragraph on screen, clear of both bars, with the screen y of its line. Its last (only) line is
    /// short, so the ragged-right gap beside it is empty text column. The paragraph's own accessibility frame spans the
    /// whole column (it reports the same width as a full line), so the width cannot say the line is short; the text can:
    /// at most 30 characters on one line (the frame is one line high) ends well short of the right edge. Headings carry
    /// no closing punctuation and prose does, so only prose is taken. The label is unique, so it finds the paragraph again.
    private func shortParagraphOnScreen() -> (label: String, y: CGFloat)? {
        let h = app.frame.height
        for e in app.staticTexts.allElementsBoundByIndex {
            let label = e.label, f = e.frame
            guard label.count >= 8, label.count <= 30, f.height < 30, let last = label.last,
                  ".!?\"\u{201D}".contains(last),
                  !label.hasPrefix("\u{2699}"), !label.hasPrefix("Chapter ") else { continue }
            if f.midY > 0.2 * h, f.midY < 0.8 * h { return (label, f.midY) }
        }
        return nil
    }

    private func pageSignature() -> String {
        app.staticTexts.allElementsBoundByIndex.map { $0.label }.filter { !$0.hasPrefix("\u{2699}") }.joined(separator: "|")
    }

    private func flingToChapterTop() {
        ensureBarsHidden()
        var last = pageSignature()
        for _ in 0..<40 {
            app.swipeDown(velocity: .fast)
            sleep(1)
            let now = pageSignature()
            if now == last { return }
            last = now
        }
    }

    private func scrollToShortParagraph() throws -> String {
        func drag() {
            ensureBarsHidden()
            page(0.75).press(forDuration: 0.05, thenDragTo: page(0.45), withVelocity: .slow, thenHoldForDuration: 0.4)
            sleep(2)
        }
        flingToChapterTop()
        if let found = shortParagraphOnScreen() { return found.label }
        for _ in 0..<60 {
            drag()
            if let found = shortParagraphOnScreen() { return found.label }
        }
        return try XCTUnwrap(shortParagraphOnScreen()?.label, "no short one-line paragraph on screen after walking the chapter from its top\n\(app.debugDescription)")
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
        var barsStayedHidden = true
        let moved = try HoldProbe.holdUntilPlaceMoves(
            hideBars: { ensureBarsHidden() },
            hold: { hold(at: $0); if barsShown { barsStayedHidden = false } },
            readPlace: { try readWord() },
            moved: { $0 > before + 5 })
        XCTAssertTrue(barsStayedHidden, "the hold also showed the bars")
        XCTAssertNotNil(moved, "the hold did not move the place to the paragraph held, at any height, from \(before)")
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
        var barsStayedShown = true
        let moved = try HoldProbe.holdUntilPlaceMoves(
            over: [holdYBarsShowing, 0.7, 0.6, 0.5, 0.4, 0.3],
            hideBars: { ensureBars(); keepBarsUp() },   // the countdown restarts here: hold + sample finish well inside 3 s
            hold: { hold(at: $0, for: 0.8); if !barsShown { barsStayedShown = false } },
            readPlace: { try XCTUnwrap(wordIndex, "bars faded before the read, or no badge: \(badge)") },
            moved: { $0 > before + 5 })
        XCTAssertTrue(barsStayedShown, "the hold hid the bars")
        XCTAssertNotNil(moved, "the hold did not move the place to the paragraph held, at any height, from \(before)")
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

    /// OC-027-W1 · RDR-1 AC3 (W-5) · A hold in the empty gap to the right of a paragraph's short line, inside the text
    /// column, moves the place to that paragraph: the paragraph owns the whole column width, not just its widest line.
    /// Control at the same height: a hold in the left margin (x < 24) is outside the column and moves nothing, so the
    /// move below is the gap and not a hold that works anywhere on the row.
    /// Red if the paragraph's frame hugs its text (the `.frame(maxWidth: .infinity, alignment: .leading)` is dropped):
    /// the gap then belongs to no paragraph and the hold does nothing.
    /// Named to sort after the others on purpose: the tests share one saved place and the fixed hold heights above
    /// are tuned to where the earlier ones leave it; this one moves the place to a paragraph mid-page, so it runs last.
    func testHoldInTheGapBesideAShortLineMovesThePlace() throws {
        try readSilentlyIntoChapter3()
        let label = try scrollToShortParagraph()
        let before = try settledWord()
        ensureBarsHidden()
        let w = app.frame.width
        let line = app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(line.exists, "the short paragraph \"\(label)\" left the screen while settling")
        let y = line.frame.midY
        XCTAssertTrue(y > 0.2 * app.frame.height && y < 0.8 * app.frame.height, "the short paragraph moved off the held band (y \(y))")

        // Control: the left margin, same height. Nothing there is text.
        point(8, y).press(forDuration: 1.2)
        sleep(1)
        XCTAssertEqual(try readWord(), before, "control: a hold in the left margin (x 8, y \(y)) moved the place")

        // The gap: well right of one short line (30 characters at most), still inside the column (x < w - 24).
        let gapX = w - 36
        ensureBarsHidden()
        point(gapX, y).press(forDuration: 1.2)
        sleep(1)
        let after = try readWord()
        XCTAssertGreaterThan(after, before,
            "a hold in the gap beside \"\(label)\" (x \(gapX), y \(y), column ends at \(w - 24)) did not move the place to that paragraph (\(before) -> \(after))")
    }
}
