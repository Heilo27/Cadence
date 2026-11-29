import XCTest

/// TASK-015 blind QA (Worf): the reader chrome as the reader touches it (RDR-1), driven through
/// real touches on a simulator. A hidden bar fades by opacity, takes no touches (`allowsHitTesting`)
/// and is `accessibilityHidden`; under XCUITest it can still resolve in the hierarchy, so "shown"
/// below means the `reader.chromeState` seam says "shown" (`app.barsShown`), never `exists` alone.
final class ReaderChromeUITests: XCTestCase {
    private var app: XCUIApplication!
    private var shown: Bool { app.barsShown }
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

    private func waitLabel(_ element: XCUIElement, _ expected: String, _ timeout: TimeInterval = 2) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if element.label == expected { return true }; usleep(100_000) }
        return element.label == expected
    }

    private func tapWhenHittable(_ element: XCUIElement, _ timeout: TimeInterval = 3) {
        _ = element.waitForExistence(timeout: timeout)
        let end = Date().addingTimeInterval(timeout)
        while Date() < end && !element.isHittable { usleep(100_000) }
        element.tap()
    }

    private func pageCenterTap() { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }

    private func showBars() {
        guard !shown else { return }
        pageCenterTap()
        _ = waitShown(true, 3)
    }

    /// OC-015-U1 · AC1 · bars up on first open and gone by themselves a few seconds later.
    func testBarsAutoHideOnFirstOpen() throws {
        try openFirstBook()
        XCTAssertTrue(shown)
        XCTAssertTrue(waitShown(false, 8), "bars did not fade on their own")
        XCTAssertFalse(shown)
    }

    /// OC-015-U2 · AC3 · tap on text with bars hidden reveals and does not seek; tap while shown hides.
    func testTapRevealsWithoutSeekingThenHides() throws {
        try openFirstBook()
        let before = badge   // the badge goes with the bars, so read it while they are up (first open)
        XCTAssertTrue(waitShown(false, 8))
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

    /// The highlighted word index shown in the dev badge ("... · w123").
    private var wordIndex: Int? {
        guard let tail = badge.components(separatedBy: " w").last else { return nil }
        return Int(tail.replacingOccurrences(of: ",", with: ""))   // the badge groups thousands: "w1,492"
    }

    /// OC-015-U4 (advisory; the model tests are the gate) · AC2/AC3 · a tap straight after a fling
    /// never moves playback. Given narration is playing and the bars have faded, when the reader
    /// flings and taps straight away, then the highlighted word has not jumped to the paragraph under
    /// the tap (a seek lands hundreds of words away; narration alone moves a handful).
    /// HARNESS LIMIT, measured: XCUITest waits for the app to go idle, so `swipeUp` returns (~2.6 s)
    /// only after the fling has stopped and the next tap lands on a page at rest, never on a coasting
    /// one. The "touch that stops a fling does not reveal" rule is therefore NOT reachable here and
    /// is gated by the model tests OC-015-16/17/18/19/20/33/35/41 alone; this test only guards the
    /// seek side (a tap that reveals must not seek). While audio plays `noteSilentScroll` is a no-op,
    /// so the badge word index is a clean seek signal; with nothing playing it is not (silent scrolls
    /// move the highlight), hence the Play + XCTSkipIf below.
    /// Red if: a tap right after a fling seeks playback.
    func testTapStraightAfterAFlingNeverMovesPlayback() throws {
        try openFirstBook()
        app.buttons["Play"].firstMatch.tap()
        // The badge goes with the bars, so it can only be read while they are up. Narration must be
        // running for the seek signal to mean anything: reveal the bars (a reveal tap never seeks, that is
        // the rule under test) and read until the highlight has moved.
        let start = revealedWordIndex() ?? 0
        var before = start
        var beforeAt = Date()
        let moveEnd = Date().addingTimeInterval(40)
        while Date() < moveEnd, before == start {
            usleep(500_000)
            if let word = revealedWordIndex() { before = word; beforeAt = Date() }
        }
        try XCTSkipIf(before == start,
                      "narration never advanced the highlight on this simulator; seek signal unavailable (advisory test)")
        XCTAssertTrue(waitShown(false, 12), "bars did not fade while narrating")
        for _ in 0..<3 { app.swipeUp(velocity: .fast) }   // far from the narrated word, so a seek is unmistakable
        pageCenterTap()                                    // reveals the bars; the badge is readable again
        if !waitShown(true, 2) { pageCenterTap() }
        XCTAssertTrue(waitShown(true, 3), "tap on hidden bars did not reveal them")
        let after = try XCTUnwrap(wordIndex)
        // The last reading was taken while the bars were up, so narration has run on since (fade wait +
        // flings + tap, measured ~10-15 s) instead of ~1 s as when the badge stayed on screen. Allow it
        // the time elapsed; a seek jumps a screen or more (200+ measured) on top of that.
        let elapsed = Date().timeIntervalSince(beforeAt)
        let narrationAllowance = Int(elapsed * Self.narrationWordsPerSecondCeiling)
        XCTAssertLessThan(abs(after - before), 25 + narrationAllowance,
                          "a tap right after the fling moved playback (\(before) -> \(after) in \(Int(elapsed)) s)")
    }

    /// More words per second than narration reaches at the default rate; the fixed 25 above it covers
    /// the unmeasured edges (a sentence boundary, a paragraph pause).
    private static let narrationWordsPerSecondCeiling = 4.0

    /// Reveals the bars if they are hidden (a tap on the page; never a seek) and reads the badge's word index.
    private func revealedWordIndex() -> Int? {
        if !shown {
            pageCenterTap()
            guard waitShown(true, 2) else { return nil }
        }
        return wordIndex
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

    private func saveShot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways
        add(shot)
        // The simulator shares the host filesystem: drop a copy where the reviewer can open it.
        let dir = "/private/tmp/claude-501/-Users-ryan-Documents-Development/040c7178-f606-4f90-9410-5e450942bb3b/scratchpad"
        if FileManager.default.fileExists(atPath: dir) {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/w015-\(name).png"))
        }
    }

    /// OC-015-U7 · AC1 · the speed dialog holds the bars up. Given the dialog has been open for 5 s
    /// (well past the 3 s fade), when it is dismissed, then the bars are still up (they did not fade
    /// behind it), then they fade 3 s after the dismissal. Choosing a speed changes the speed label.
    /// Red if: the speed dialog stops feeding `setSheetPresented` (bars fade at 3 s behind the dialog).
    func testSpeedDialogHoldsBarsAndChoosingWorks() throws {
        try openFirstBook()
        let speedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reading speed")).firstMatch
        // The sim keeps the chosen speed between runs: pick a target that differs from whatever is set.
        let original = speedButton.label.replacingOccurrences(of: "Reading speed, ", with: "")
        let target = original == "1.5×" ? "2×" : "1.5×"
        showBars()
        speedButton.tap()
        XCTAssertTrue(app.staticTexts["Reading Speed"].waitForExistence(timeout: 3), "dialog did not open\n\(app.debugDescription)")
        sleep(5)
        saveShot("speed-dialog-after-5s")
        XCTAssertTrue(app.staticTexts["Reading Speed"].exists, "dialog vanished while open")
        tapWhenHittable(app.buttons[target].firstMatch)
        // Dismissed 5+ s after opening: pinned bars are still up, unpinned ones faded at 3 s.
        XCTAssertTrue(waitShown(true, 1), "bars faded behind the open speed dialog")
        XCTAssertTrue(waitLabel(speedButton, "Reading speed, \(target)"), "choosing a speed did not take: \(speedButton.label)")
        XCTAssertTrue(waitShown(false, 8), "bars did not fade after the dialog closed")
        // Leave the sim's setting as found.
        pageCenterTap()
        XCTAssertTrue(waitShown(true, 2), "tap did not reveal the faded bars")
        speedButton.tap()
        XCTAssertTrue(app.staticTexts["Reading Speed"].waitForExistence(timeout: 3))
        tapWhenHittable(app.buttons[original].firstMatch)
        XCTAssertTrue(waitLabel(speedButton, "Reading speed, \(original)"), "restoring the speed did not take: \(speedButton.label)")
    }

    /// A row of the voice dialog by voice name. The row for the voice in use carries a "\u{2713} " prefix
    /// (Worf W-1), so match on the end of the label.
    private func voiceChoice(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", name)).firstMatch
    }

    /// OC-015-U8 · AC1 · the voice choice (now a dialog, was a Menu) offers the same two choices, holds
    /// the bars up while open, and choosing works. Given the dialog open 5 s, when "Male" is chosen,
    /// then the bars are still up and the voice label says Male; Female is offered too.
    /// Red if: the voice dialog stops feeding `setSheetPresented`, loses a choice, or choosing does nothing.
    func testVoiceDialogHoldsBarsOffersBothVoicesAndChoosingWorks() throws {
        try openFirstBook()
        let voiceButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Voice:")).firstMatch
        let before = voiceButton.label
        let other = before == "Voice: Male" ? "Female" : "Male"
        showBars()
        voiceButton.tap()
        XCTAssertTrue(app.staticTexts["Voice"].waitForExistence(timeout: 3), "voice dialog did not open\n\(app.debugDescription)")
        XCTAssertTrue(voiceChoice("Female").exists && voiceChoice("Male").exists, "voice dialog lost a choice\n\(app.debugDescription)")
        sleep(5)
        saveShot("voice-dialog-after-5s")
        XCTAssertTrue(app.staticTexts["Voice"].exists, "voice dialog vanished while open")
        tapWhenHittable(voiceChoice(other))
        XCTAssertTrue(waitShown(true, 1), "bars faded behind the open voice dialog")
        XCTAssertTrue(waitLabel(voiceButton, "Voice: \(other)"), "choosing a voice did not take: \(voiceButton.label)")
        // Put it back so the setting is not left changed on the sim.
        voiceButton.tap()
        XCTAssertTrue(app.staticTexts["Voice"].waitForExistence(timeout: 3))
        tapWhenHittable(voiceChoice(before.replacingOccurrences(of: "Voice: ", with: "")))
        XCTAssertTrue(waitLabel(voiceButton, before), "restoring the voice did not take: \(voiceButton.label)")
    }

    /// OC-015-U9 · AC1 · dismissing the voice dialog with no choice (on this iPhone it is a popover with
    /// no Cancel button: a tap outside it dismisses) also releases the pin: the bars fade 3 s later.
    /// Red if: dismissing without choosing leaves the pin stuck on (bars never fade again).
    func testCancellingTheVoiceDialogReleasesTheBars() throws {
        try openFirstBook()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Voice:")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Voice"].waitForExistence(timeout: 3))
        sleep(4)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.45)).tap()   // outside the popover
        XCTAssertTrue(app.staticTexts["Voice"].waitForNonExistence(timeout: 3), "voice dialog did not dismiss")
        XCTAssertTrue(waitShown(true, 1), "bars faded behind the open voice dialog")
        XCTAssertTrue(waitShown(false, 8), "bars stayed up after the dialog was cancelled (pin stuck)")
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
