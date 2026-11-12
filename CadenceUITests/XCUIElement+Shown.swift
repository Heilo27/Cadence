import XCTest

/// The test case currently running. A UI test class sets this in `setUpWithError` (`ShownGuard.test = self`) so
/// `isShownAndHittable` can keep the test alive across a swallowed mid-fade failure (see below).
enum ShownGuard {
    nonisolated(unsafe) static weak var test: XCTestCase?
}

extension XCUIElement {
    /// True when the element is on screen and takes touches. While a bar fades, the OS has no hit point and
    /// `isHittable` records "Failed to determine hittability"; that is swallowed here and reads as "not shown yet".
    ///
    /// The swallow only works while the test has `continueAfterFailure == true`. Every UI test sets it to false, and
    /// with it false an `XCTExpectFailure`d issue still ABORTS the test body at that line and XCTest then reports the
    /// test as PASSED with the rest never run (TASK-027 round 2, Worf: a test that cannot fail, B7; the first version
    /// of this helper did exactly that). So it raises `continueAfterFailure` for the duration of the one query.
    /// A test that forgot to register fails loudly here instead of passing silently.
    var isShownAndHittable: Bool {
        guard let test = ShownGuard.test else {
            XCTFail("ShownGuard.test is not set: add `ShownGuard.test = self` to setUpWithError")
            return false
        }
        guard exists else { return false }
        let saved = test.continueAfterFailure
        test.continueAfterFailure = true
        defer { test.continueAfterFailure = saved }
        var result = false
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        XCTExpectFailure("a bar mid-fade has no hit point", options: options) {
            result = isHittable
        }
        return result
    }
}
