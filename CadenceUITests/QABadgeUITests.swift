import XCTest
import UIKit

final class QABadgeUITests: XCTestCase {
    private var app: XCUIApplication!
    private var badge: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "⚙︎")).firstMatch
    }

    private func pixels(of frame: CGRect) -> [Double] {
        guard let cg = app.screenshot().image.cgImage else { return [] }
        let scale = CGFloat(cg.width) / app.windows.firstMatch.frame.width
        let rect = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale).integral
        guard let crop = cg.cropping(to: rect) else { return [] }
        let w = 24, h = 8
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        ctx.interpolationQuality = .medium
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return gray.map(Double.init)
    }

    private func difference(_ a: [Double], _ b: [Double]) -> Double {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        return zip(a, b).map { abs($0 - $1) }.reduce(0, +) / Double(a.count)
    }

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
        XCTAssertTrue(badge.waitForExistence(timeout: 5), "badge not in the reader\n\(app.debugDescription)")
        let frame = badge.frame
        XCTAssertGreaterThan(frame.width, 20, "badge frame not measured: \(frame)")
        let withBars = pixels(of: frame)
        XCTAssertEqual(withBars.count, 24 * 8, "no pixels read")
        XCTAssertTrue(wait(10) { !app.barsShown }, "bars did not fade")
        XCTAssertTrue(wait(3) { difference(withBars, pixels(of: frame)) > 15 }, "badge stayed over the text after the bars faded: diff \(difference(withBars, pixels(of: frame)))")
        let hidden = pixels(of: frame)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(wait(5) { app.barsShown }, "tap did not reveal the bars")
        XCTAssertTrue(wait(3) { difference(hidden, pixels(of: frame)) > 15 }, "badge did not come back with the bars")
        XCTAssertLessThan(difference(withBars, pixels(of: frame)), 15, "badge came back different from before")
    }

    func testHiddenBadgeTakesNoTouches() throws {
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        let frame = badge.frame
        XCTAssertGreaterThan(frame.width, 20, "badge frame not measured: \(frame)")
        XCTAssertTrue(wait(10) { !app.barsShown }, "bars did not fade")
        usleep(800_000)
        let win = app.windows.firstMatch.frame
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: frame.midX - win.minX, dy: frame.midY - win.minY)).tap()
        XCTAssertTrue(wait(5) { app.barsShown }, "a tap where the hidden badge sat did not reach the page")
    }

    func testBadgeNamesTheAppleVoiceWhenNothingHDIsSpeaking() throws {
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        let text = badge.label
        XCTAssertTrue(text.contains("neural"), "badge has no Apple voice info: \(text)")
        XCTAssertFalse(text.contains("HD (Pocket)"), "badge claims HD while nothing HD is speaking: \(text)")
    }
}
