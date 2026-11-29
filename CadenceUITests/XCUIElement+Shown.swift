import XCTest

extension XCUIApplication {
    /// The reader's bar state, read from the DEBUG-only seam `reader.chromeState` (`ReaderContainerView`).
    ///
    /// Nothing else can say it. A hidden bar still resolves in the XCUITest tree with `exists == true` and an
    /// unchanged frame, `isHittable` stays false after a tap reveals the bars, and predicates on hittability are
    /// rejected. The seam element is always present, clear, takes no touches, and its value is "shown" or "hidden".
    /// It follows the model at once, so it leads the 0.25 s fade: callers that need the fade finished wait after it.
    ///
    /// Reading it never records an issue (no hittability query), so a test that reaches its end ran every line.
    var chromeState: String? {
        let seam = otherElements["reader.chromeState"]
        guard seam.exists else { return nil }
        return seam.value as? String
    }

    /// True when the bars are up. False while hidden, and also when the reader is not on screen.
    var barsShown: Bool { chromeState == "shown" }

    var restoreState: String? {
        let seam = otherElements["reader.restoreState"]
        guard seam.exists else { return nil }
        return seam.value as? String
    }
}
