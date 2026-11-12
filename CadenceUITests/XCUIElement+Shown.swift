import XCTest

extension XCUIElement {
    /// True when the element is on screen and takes touches, without failing the test when the OS cannot
    /// compute a hit point. While a bar fades in or out (opacity animating, hit testing flipping) the
    /// button is in the hierarchy with no valid activation point, and `isHittable` then records "Failed to
    /// determine hittability" as a test failure instead of answering false. That is the U4/U8/V3 flake:
    /// a poll caught the fade mid-flight. Mid-fade is "not shown yet", so it is reported as false.
    var isShownAndHittable: Bool {
        var result = false
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        XCTExpectFailure("a bar mid-fade has no hit point", options: options) {
            result = exists && isHittable
        }
        return result
    }
}
