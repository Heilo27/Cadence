import XCTest

/// Picks where a UI test holds, so a hold is never aimed at the paragraph that already starts at the place.
///
/// A hold seeks to the first word of the paragraph under the finger and scrolls the page. A fixed height can therefore
/// land on the paragraph the place already starts at, where the hold is a no-op that looks exactly like a hold that did
/// nothing (TASK-027 round 4: D1b, A4 control, D2 control, U4, U5). The hold point is chosen by trying heights until the
/// place moves, which a hold that stopped working never does: the probe returns nil and the test fails on it.
enum HoldProbe {
    /// Heights tried in order, as fractions of the window: low on the page first (clear of the place near the top).
    static let heights: [CGFloat] = [0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3, 0.2]

    /// Holds at each height in turn, hiding the bars before every hold, until `moved(place)` says the hold moved
    /// the place. Returns that height and the place it produced; nil when no height moved it.
    static func holdUntilPlaceMoves(
        over ys: [CGFloat] = heights,
        hideBars: () -> Void,
        hold: (CGFloat) -> Void,
        readPlace: () throws -> Int,
        moved: (Int) -> Bool
    ) rethrows -> (y: CGFloat, place: Int)? {
        for y in ys {
            hideBars()
            hold(y)
            let place = try readPlace()
            if moved(place) { return (y, place) }
        }
        return nil
    }
}
