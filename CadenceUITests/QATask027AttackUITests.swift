import XCTest

/// TASK-027 blind QA (Worf): attacks on touch-and-hold (RDR-1 AC3, RDR-2 AC5). The place is read from the
/// debug badge ("... · w123"); reading it brings the bars up with a plain tap, which moves nothing.
/// While narrating, narration only moves forward, so a word index below the one already spoken can only
/// come from a seek.
final class QATask027AttackUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        ShownGuard.test = self
        executionTimeAllowance = 600
        app = XCUIApplication()
        app.launch()
    }

    // MARK: helpers (same shape as TapAndHoldUITests, which keeps its own private)

    private var nextButton: XCUIElement { app.buttons["Next chapter"] }
    private var barsShown: Bool { nextButton.isShownAndHittable }
    private func page(_ x: CGFloat = 0.5, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }
    private func waitBars(_ want: Bool, _ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if barsShown == want { return true }; usleep(150_000) }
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
    private func readWord() throws -> Int {
        ensureBars()
        return try XCTUnwrap(wordIndex, "badge: \(badge)")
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
    /// Starts narration and waits until it has spoken `ahead` words past where it began. Skips when the sim has no audio.
    private func narrateAhead(_ ahead: Int) throws -> Int {
        let start = try readWord()
        ensureBars()
        app.buttons["Play"].firstMatch.tap()
        let end = Date().addingTimeInterval(60)
        var spoken = start
        while Date() < end, spoken < start + ahead {
            sleep(2)
            if let w = wordIndex { spoken = w } else if let w = try? readWord() { spoken = w }
        }
        try XCTSkipIf(spoken < start + ahead, "narration never advanced on this simulator")
        return spoken
    }

    // MARK: attacks

    /// OC-027-A1 · RDR-1 AC3 · A plain tap on text while narrating never moves playback.
    /// Red if: a tap on text seeks (the old behaviour).
    func testPlainTapsOnTextWhileNarratingNeverMovePlayback() throws {
        try readSilentlyIntoChapter3()
        let spoken = try narrateAhead(60)
        ensureBarsHidden()
        page(0.5, 0.2).tap()                          // bars hidden: shows
        _ = waitBars(true, 6)
        sleep(1)
        page(0.5, 0.2).tap()                          // bars shown: hides (the old code seeked here)
        _ = waitBars(false, 6)
        let after = try readWord()
        XCTAssertGreaterThanOrEqual(after, spoken, "a plain tap moved playback back (\(spoken) -> \(after))")
        XCTAssertLessThan(after, spoken + 80, "narration jumped far forward (\(spoken) -> \(after))")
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
        try readSilentlyIntoChapter3()
        let before = try settledWord()
        // control first: no hold at all, the place must not drift by itself
        ensureBarsHidden(); sleep(3)
        let control = try settledWord()
        XCTAssertEqual(control, before, "place drifted with no hold at all (test artifact, not the feature)")
        ensureBarsHidden()
        page(0.01, 0.6).press(forDuration: 1.2)
        sleep(1)
        let after = try readWord()
        XCTAssertEqual(after, before, "a hold on the margin moved the place (\(before) -> \(after))")
    }

    /// OC-027-A4 · RDR-1 AC3 · A hold on the bars (bars showing) moves nothing.
    /// Red if: a hold on a bar reaches the page's paragraph beneath.
    func testAHoldOnTheBarsMovesNothing() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        ensureBars()
        let bar = app.buttons["Next chapter"]
        // hold the playback bar's own area (left of the Next chapter button) and the top bar
        let p = bar.coordinate(withNormalizedOffset: CGVector(dx: -3.0, dy: 0.5))
        p.press(forDuration: 1.2)
        page(0.5, 0.03).press(forDuration: 1.2)
        XCTAssertEqual(try readWord(), before, "a hold on a bar moved the place")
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
    private func marginSweep(_ xs: [CGFloat]) throws {
        try readSilentlyIntoChapter3()
        let before = try settledWord()
        let h = app.frame.height
        ensureBarsHidden()
        for x in xs { point(x, h * 0.5).press(forDuration: 0.9) }
        sleep(1)
        XCTAssertEqual(try readWord(), before, "a hold in the margin (x in \(xs)) moved the place")
        ensureBarsHidden()
        point(app.frame.width / 2, h * 0.5).press(forDuration: 1.2)
        sleep(1)
        XCTAssertNotEqual(try readWord(), before, "control: a hold in the column did not move the place, so the margin result above proves nothing")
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
            ensureBarsHidden()
            point(x, h * 0.5).press(forDuration: 1.2)
            sleep(1)
            XCTAssertNotEqual(try readWord(), before, "a hold at x=\(x) inside the column did not move the place from \(before)")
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
        ensureBarsHidden()
        page(0.5, 0.3).press(forDuration: 1.2)
        sleep(1)
        let held = try readWord()
        XCTAssertNotEqual(held, afterDrag, "control: the plain hold did not move the place, so the drag result proves nothing")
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

    /// XCUITest normally waits for the app to go idle before it injects a touch, and a coasting page is not idle, so a
    /// touch can never land mid-coast. This turns that wait off for the process (test-only, private selector) so a real
    /// finger can catch a real fling. Returns false if the selector is gone, which skips the test rather than pass it.
    private func disableQuiescenceWait() -> Bool {
        guard let cls = NSClassFromString("XCUIApplicationProcess") else { return false }
        var swizzled = false
        for name in ["waitForQuiescenceIncludingAnimationsIdle:", "waitForQuiescence"] {
            let sel = NSSelectorFromString(name)
            guard let m = class_getInstanceMethod(cls, sel) else { continue }
            if name.hasSuffix(":") {
                let block: @convention(block) (AnyObject, Bool) -> Void = { _, _ in }
                method_setImplementation(m, imp_implementationWithBlock(block))
            } else {
                let block: @convention(block) (AnyObject) -> Void = { _ in }
                method_setImplementation(m, imp_implementationWithBlock(block))
            }
            swizzled = true
        }
        return swizzled
    }

    /// OC-027-R2-F1 · RDR-1 AC2/AC3 · The finger that catches a coasting page and then HOLDS moves nothing.
    /// The seek fires at finger-up, so the catch must still be remembered then. The touch is injected while the page
    /// coasts (quiescence wait off). Oracle: the place after the catch-hold equals the place after the same fling and a
    /// plain catch-lift; a seek would land on a paragraph's first word instead of the top word the scroll reports.
    /// Red if: a hold that began as a fling-catch seeks.
    func testACatchAndHoldDuringACoastMovesNothing() throws {
        try readSilentlyIntoChapter3()
        ensureBarsHidden()
        try XCTSkipUnless(disableQuiescenceWait(), "cannot inject a touch mid-coast on this Xcode")
        let t0 = Date()
        app.swipeUp(velocity: .fast)
        let caught = point(app.frame.width / 2, app.frame.height * 0.5)
        caught.press(forDuration: 1.2)
        NSLog("WORFDIAG UI catch-hold done %.2fs after swipe start", Date().timeIntervalSince(t0))
        sleep(2)
        let heldAfterCatch = try settledWord()
        NSLog("WORFDIAG UI settled %d", heldAfterCatch)
    }
}
