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
        for _ in 0..<30 {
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

    func testAHoldAnywhereOnTheBarMovesNothing() throws {
        try readSilentlyIntoChapter3()
        _ = try settledWord()
        ensureBars()
        let frames = barButtonFrames
        let play = frames.first { $0.width > 60 } ?? frames[0]
        let rowMid = play.midY
        let probes: [(String, CGPoint)] = [
            ("bottomMid", CGPoint(x: 202, y: play.maxY + 12)),
            ("bottomLeft", CGPoint(x: 100, y: play.maxY + 12)),
            ("bottomRight", CGPoint(x: 330, y: play.maxY + 12)),
            ("aboveRowMid", CGPoint(x: 202, y: play.minY - 6)),
            ("rightOfNext368", CGPoint(x: 368, y: rowMid)),
            ("rightOfNext364", CGPoint(x: 364, y: rowMid)),
            ("rightOfNext380", CGPoint(x: 380, y: rowMid)),
            ("rightOfNext388", CGPoint(x: 388, y: rowMid)),
            ("leftOfPrevious20", CGPoint(x: 20, y: rowMid)),
            ("leftOfPrevious12", CGPoint(x: 12, y: rowMid)),
            ("progressLine", CGPoint(x: 202, y: play.minY - 14)),
            ("topPadding", CGPoint(x: 202, y: play.minY - 24)),
        ]
        var moved: [String] = []
        for (name, p) in probes {
            let before = try settledWord()
            ensureBars()
            XCTAssertTrue(app.barsShown, "\(name): bars not shown before the press")
            point(p.x, p.y).press(forDuration: 1.2)
            let after = try settledWord()
            print("ADV pad \(name) at (\(p.x),\(p.y)) before=\(before) after=\(after)")
            if after != before { moved.append(name) }
        }
        XCTAssertTrue(moved.isEmpty, "holds that moved the place: \(moved)")
    }

    func testControlDriftAndRightOfNextHold() throws {
        try readSilentlyIntoChapter3()
        var controls: [Int] = []
        for _ in 0..<5 {
            ensureBarsHidden(); sleep(4)
            controls.append(try readWord())
        }
        print("ADV control reads \(controls) chapter=\(chapterNumber ?? -1)")
        ensureBars()
        let play = barButtonFrames.first { $0.width > 60 } ?? barButtonFrames[0]
        let nextFrame = buttonFrame("Next chapter")
        print("ADV frames play=\(play) next=\(nextFrame)")
        for x in [368.0, 368.0, 364.0, 376.0] {
            ensureBars()
            let w0 = try readWord(); let c0 = chapterNumber ?? -1
            XCTAssertTrue(app.barsShown)
            point(x, play.midY).press(forDuration: 1.2)
            let shownAfter = app.barsShown
            sleep(1)
            let w1 = try readWord(); let c1 = chapterNumber ?? -1
            ensureBarsHidden(); sleep(4)
            let w2 = try readWord(); let c2 = chapterNumber ?? -1
            print("ADV rightOfNext x=\(x) w0=\(w0) c0=\(c0) w1=\(w1) c1=\(c1) w2=\(w2) c2=\(c2) barsAfterPress=\(shownAfter)")
        }
    }

    private var playing: Bool { app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pause")).firstMatch.exists }

    func testAttributeEachPaddingHold() throws {
        try readSilentlyIntoChapter3()
        ensureBars()
        let play = barButtonFrames.first { $0.width > 60 } ?? barButtonFrames[0]
        let probes: [(String, CGPoint)] = [
            ("bottomMid12", CGPoint(x: 202, y: play.maxY + 12)),
            ("bottomMid20", CGPoint(x: 202, y: play.maxY + 20)),
            ("bottomLeft", CGPoint(x: 100, y: play.maxY + 12)),
            ("bottomRight", CGPoint(x: 330, y: play.maxY + 12)),
            ("aboveRowMid", CGPoint(x: 202, y: play.minY - 6)),
            ("topPadding", CGPoint(x: 202, y: play.minY - 24)),
        ]
        for (name, p) in probes {
            ensureBars()
            if playing { app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pause")).firstMatch.tap(); sleep(1) }
            ensureBars()
            let w0 = try readWord(); let c0 = chapterNumber ?? -1; let p0 = playing
            point(p.x, p.y).press(forDuration: 1.2)
            let p1 = playing; let shown = app.barsShown
            sleep(1)
            let w1 = try readWord(); let c1 = chapterNumber ?? -1
            print("ADV attribute \(name) at (\(p.x),\(p.y)) playing \(p0)->\(p1) barsShown=\(shown) word \(w0)->\(w1) chapter \(c0)->\(c1)")
        }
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
