import XCTest

final class QATask029AdversarialUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        executionTimeAllowance = 600
        app = XCUIApplication()
        app.launch()
    }

    private func page(_ x: CGFloat = 0.5, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }
    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }
    private func waitBars(_ want: Bool, _ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if app.barsShown == want { usleep(350_000); return true }; usleep(150_000) }
        return app.barsShown == want
    }
    private func ensureBars() { if !app.barsShown { page(0.5, 0.5).tap(); _ = waitBars(true, 5) } }
    private func ensureBarsHidden() { if app.barsShown { _ = waitBars(false, 10) } }
    private var badge: String {
        let b = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
        return b.exists ? b.label : "(no badge)"
    }
    private var wordIndex: Int? {
        guard let tail = badge.components(separatedBy: " w").last else { return nil }
        return Int(tail.replacingOccurrences(of: ",", with: ""))
    }
    private func readWord() throws -> Int {
        for _ in 0..<4 {
            ensureBars()
            if let w = wordIndex { return w }
        }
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
        XCTAssertTrue(app.buttons["Next chapter"].waitForExistence(timeout: 60), "reader did not open")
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
    private func buttonFrame(_ prefix: String) -> CGRect {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch.frame
    }
    private var barButtonFrames: [CGRect] {
        let prefixes = ["Previous chapter", "Reading speed", "Play", "Pause", "Voice", "Next chapter"]
        return prefixes.compactMap { prefix -> CGRect? in
            let el = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            guard el.exists else { return nil }
            let f = el.frame
            return (f.isNull || f.isEmpty || f.isInfinite) ? nil : f
        }
    }

    func testTheOldProbeOffsetLandsInsideThePlayButton() throws {
        try openFirstBook()
        ensureBars()
        let next = app.buttons["Next chapter"].frame
        let play = buttonFrame("Play")
        let oldX = next.minX + (-3.0) * next.width
        let oldY = next.midY
        print("ADV frames next=\(next) play=\(play) oldProbe=(\(oldX),\(oldY))")
        XCTAssertTrue(play.contains(CGPoint(x: oldX, y: oldY)), "the old probe (\(oldX),\(oldY)) is not inside Play \(play)")
    }

    func testHoldsInEveryBarGapMoveNothingAndPressNoButton() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        let chapterBefore = try XCTUnwrap(chapterNumber)
        ensureBars()
        let frames = barButtonFrames.sorted { $0.minX < $1.minX }
        XCTAssertEqual(frames.count, 5)
        let rowY = frames[0].midY
        var probes: [CGFloat] = []
        for i in 0..<(frames.count - 1) {
            let gap = frames[i + 1].minX - frames[i].maxX
            guard gap >= 4 else { continue }
            probes.append(frames[i].maxX + gap / 2)
        }
        print("ADV gap probes x=\(probes) y=\(rowY) frames=\(frames)")
        XCTAssertFalse(probes.isEmpty, "no bar gap wide enough to probe")
        for x in probes {
            let p = CGPoint(x: x, y: rowY)
            XCTAssertFalse(frames.contains { $0.contains(p) }, "probe \(p) is inside a button")
            ensureBars()
            point(x, rowY).press(forDuration: 1.2)
        }
        XCTAssertEqual(try readWord(), before, "a hold in a bar gap moved the place")
        XCTAssertEqual(chapterNumber, chapterBefore, "a hold in a bar gap changed the chapter")
        XCTAssertTrue(app.buttons["Play"].exists, "a hold in a bar gap started narration")
    }

    func testAHoldInTheBarPaddingMovesNothing() throws {
        try readSilentlyIntoChapter3()
        let before = try readWord()
        ensureBars()
        let screenW = app.frame.width
        let frames = barButtonFrames
        let play = frames.first { $0.width > 60 } ?? frames[0]
        let next = frames.max { $0.maxX < $1.maxX }!
        let probes = [
            CGPoint(x: play.midX, y: play.maxY + 12),
            CGPoint(x: play.midX, y: play.minY - 6),
            CGPoint(x: min(next.maxX + 6, screenW - 14), y: next.midY),
        ]
        print("ADV padding probes \(probes) screenW=\(screenW)")
        for p in probes {
            ensureBars()
            point(p.x, p.y).press(forDuration: 1.2)
        }
        XCTAssertEqual(try readWord(), before, "a hold in the bar padding moved the place")
        XCTAssertTrue(app.buttons["Play"].exists, "a hold in the bar padding started narration")
    }

    func testMapHitSlopAroundNext() throws {
        try openFirstBook()
        ensureBars()
        let next = app.buttons["Next chapter"].frame
        print("ADV next frame \(next)")
        func probe(_ name: String, _ dx: CGFloat, _ dy: CGFloat) {
            sleep(3)
            ensureBars()
            let before = chapterNumber ?? -1
            point(next.midX + dx, next.midY + dy).tap()
            let end = Date().addingTimeInterval(7)
            while Date() < end, chapterNumber == before || chapterNumber == nil { usleep(150_000) }
            print("ADV probe \(name) dx=\(dx) dy=\(dy) hit=\(chapterNumber != before)")
        }
        probe("control", 0, 0)
        for d: CGFloat in [21.5, 25, 30] { probe("right", d, 0) }
        for d: CGFloat in [21.5, 25, 30] { probe("down", 0, d) }
        for d: CGFloat in [21.5, 25, 30] { probe("up", 0, -d) }
        for d: CGFloat in [21.5, 25, 30] { probe("downRight", d, d) }
        for d: CGFloat in [21.5, 25, 30] { probe("upLeft", -d, -d) }
    }
}
