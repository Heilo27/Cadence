import Testing
import CoreGraphics
@testable import Cadence

// TASK-019: the restore asks the scroll view for a position on each pass. A page that lands short of the
// ask (lazily laid-out paragraphs above it are estimated until realised) must not lower the next ask.

struct RestoreAimTests {

    @Test func firstAskIsTheMeasuredPageMovedByTheError() {
        var aim = RestoreAim()
        #expect(aim.next(probe: 1000, error: 300) == 1300)
    }

    @Test func aLaterAskAddsToTheLastAskNotToWhereThePageLanded() {
        var aim = RestoreAim()
        #expect(aim.next(probe: 1000, error: 300) == 1300)
        // The page landed at 1200, 100 short of the ask; the word is still 100 below the top.
        #expect(aim.next(probe: 1200, error: 100) == 1400)
        #expect(aim.next(probe: 1390, error: 10) == 1410)
    }

    @Test func anErrorOfOppositeSignPullsTheAskBack() {
        var aim = RestoreAim()
        #expect(aim.next(probe: 500, error: 200) == 700)
        #expect(aim.next(probe: 720, error: -20) == 680)
    }
}
