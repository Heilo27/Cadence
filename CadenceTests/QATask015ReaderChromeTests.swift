import Testing
import SwiftUI
@testable import Cadence

/// TASK-015 blind QA (Worf): the reader chrome rules in `ReaderChromeModel` (FRD-reader RDR-1).
/// Every test names the production change that turns it red. Expected values are literals (times are
/// offsets from an injected `t0`; no `idleDelay` / `tapQuietAfterMotion` symbols on the expected side).
@MainActor
struct QATask015ReaderChromeTests {
    private let t0 = ContinuousClock.now

    private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

    /// A model that has just opened a book (bars up, countdown running from t0).
    private func opened() -> ReaderChromeModel {
        let m = ReaderChromeModel()
        m.contentAppeared(now: t0)
        return m
    }

    /// A model whose bars have faded on their own at t0 + 3 s.
    private func idleHidden() -> ReaderChromeModel {
        let m = opened()
        m.idleElapsed(now: at(3000))
        return m
    }

    /// Phases of a flick that ends by coasting to rest: finger down, drag, release into a fling, stop.
    private func fling(_ m: ReaderChromeModel, startMs: Int, restMs: Int) {
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(startMs))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(startMs + 10))
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(startMs + 100))
        m.scrollPhaseChanged(from: .decelerating, to: .idle, now: at(restMs))
    }

    // MARK: AC1 idle auto-hide

    /// OC-015-01 · FRD-reader RDR-1 AC1 · class:happy
    /// Given a book just opened, when nothing happens, then the bars are up, and fade at exactly 3 s
    /// (not 2999 ms, not later).
    /// Red if: contentAppeared does not arm the countdown, or the delay is changed from 3 s.
    @Test func barsAreUpOnOpenAndFadeAtExactlyThreeSeconds() {
        let m = opened()
        #expect(m.isShown)
        #expect(m.idleDeadline == t0 + .seconds(3))

        m.idleElapsed(now: at(2999))
        #expect(m.isShown, "a wake one millisecond early must not hide")
        m.idleElapsed(now: at(3000))
        #expect(!m.isShown)
        #expect(m.idleDeadline == nil)
    }

    /// OC-015-02 · AC1 · class:error
    /// Given the bars never opened a countdown (nobody called contentAppeared), when a stale wake
    /// arrives, then nothing hides and the token does not move.
    /// Red if: idleElapsed hides without a deadline.
    @Test func idleElapsedWithNoDeadlineChangesNothing() {
        let m = ReaderChromeModel()
        let token = m.idleToken
        m.idleElapsed(now: at(60_000))
        #expect(m.isShown)
        #expect(m.idleToken == token)
    }

    /// OC-015-03 · AC1 · class:happy
    /// Given the bars are up, when a bar is touched at 2 s, then the 3 s restart from the touch:
    /// the old 3 s wake does nothing and the bars fade at 5 s.
    /// Red if: barTouched stops re-arming, or re-arms from the old deadline.
    @Test func touchingABarRestartsTheThreeSeconds() {
        let m = opened()
        m.barTouched(now: at(2000))
        #expect(m.idleDeadline == t0 + .milliseconds(5000))

        m.idleElapsed(now: at(3000))
        #expect(m.isShown, "the first countdown was superseded")
        m.idleElapsed(now: at(4999))
        #expect(m.isShown)
        m.idleElapsed(now: at(5000))
        #expect(!m.isShown)
    }

    /// OC-015-04 · AC1 · class:negative
    /// Given the bars are hidden, when something touches the (invisible) bar area, then the bars stay
    /// hidden and no countdown starts.
    /// Red if: barTouched reveals, or arms a countdown while hidden.
    @Test func touchOnHiddenBarDoesNotRevealOrArm() {
        let m = idleHidden()
        let token = m.idleToken
        m.barTouched(now: at(4000))
        #expect(!m.isShown)
        #expect(m.idleDeadline == nil)
        #expect(m.idleToken == token)
    }

    /// OC-015-05 · AC1 · class:happy
    /// Given a sheet opens at 1 s, when 60 s pass, then the bars are still up; when the sheet closes
    /// at 60 s they stay up and fade 3 s after that, not before.
    /// Red if: setSheetPresented does not clear the countdown, or close does not restart it.
    @Test func noFadeWhileSheetOpenAndCountdownRestartsOnClose() {
        let m = opened()
        m.setSheetPresented(true, now: at(1000))
        #expect(m.idleDeadline == nil)
        m.idleElapsed(now: at(60_000))
        #expect(m.isShown)

        m.setSheetPresented(false, now: at(60_000))
        #expect(m.idleDeadline == t0 + .milliseconds(63_000))
        m.idleElapsed(now: at(62_999))
        #expect(m.isShown)
        m.idleElapsed(now: at(63_000))
        #expect(!m.isShown)
    }

    /// OC-015-06 · AC1 · class:error
    /// Given the countdown was running when a sheet opened (its sleep may already be waking), when the
    /// stale wake lands after the original deadline, then the bars stay up.
    /// Red if: idleElapsed ignores the cleared deadline (hides on `now` alone).
    @Test func staleWakeAfterSheetOpenedDoesNotHide() {
        let m = opened()
        m.setSheetPresented(true, now: at(2900))
        m.idleElapsed(now: at(3100))
        #expect(m.isShown)
        #expect(m.sheetPresented)
    }

    /// OC-015-07 · AC1 · class:negative
    /// Given a sheet is open, when a bar is touched or content re-appears, then still no countdown.
    /// Red if: barTouched / contentAppeared arm without checking sheetPresented.
    @Test func touchesAndReappearWhileSheetOpenDoNotArm() {
        let m = opened()
        m.setSheetPresented(true, now: at(500))
        m.barTouched(now: at(600))
        #expect(m.idleDeadline == nil)
        m.contentAppeared(now: at(700))
        #expect(m.idleDeadline == nil)
        m.idleElapsed(now: at(30_000))
        #expect(m.isShown)
    }

    /// OC-015-08 · AC1/AC3 · class:negative
    /// Given the bars are hidden, when a sheet closes, then the bars do not come back and no countdown
    /// starts. (Closing a sheet must not behave like a tap.)
    /// Red if: setSheetPresented(false) forces visible = true.
    @Test func closingASheetWhileHiddenDoesNotRevealBars() {
        let m = idleHidden()
        m.setSheetPresented(true, now: at(4000))
        m.setSheetPresented(false, now: at(5000))
        #expect(!m.isShown)
        #expect(m.idleDeadline == nil)
    }

    /// OC-015-09 · AC1 · class:happy
    /// Given the bars faded, when a tap reveals them at 10 s, then they fade again 3 s later.
    /// Red if: the reveal does not arm a countdown (bars would stay forever once shown).
    @Test func revealedBarsFadeAgainAfterThreeSeconds() {
        let m = idleHidden()
        #expect(m.tap(onText: false, now: at(10_000)) == .revealed)
        #expect(m.idleDeadline == t0 + .milliseconds(13_000))
        m.idleElapsed(now: at(13_000))
        #expect(!m.isShown)
    }

    // MARK: AC2 scrolling never shows or hides, and a tap during/after scrolling is not a tap

    /// OC-015-10 · AC2 · class:negative
    /// Given the bars are hidden, when the reader drags, flings and the page coasts to rest, then the
    /// bars stay hidden at every step and no countdown starts.
    /// Red if: any scroll phase sets visible or arms the countdown.
    @Test func scrollPhasesNeverRevealHiddenBars() {
        let m = idleHidden()
        let token = m.idleToken
        let steps: [(ScrollPhase, ScrollPhase)] = [
            (.idle, .tracking), (.tracking, .interacting), (.interacting, .decelerating),
            (.decelerating, .idle), (.idle, .animating), (.animating, .idle),
        ]
        for (i, s) in steps.enumerated() {
            m.scrollPhaseChanged(from: s.0, to: s.1, now: at(4000 + i * 50))
            #expect(!m.isShown, "step \(i): \(s)")
            #expect(m.idleDeadline == nil, "step \(i): \(s)")
        }
        #expect(m.idleToken == token)
    }

    /// OC-015-11 · AC2 · class:negative
    /// Given the bars are shown, when the reader scrolls, then the bars stay shown (scrolling is not a
    /// hide gesture either) until the idle countdown fires.
    /// Red if: a scroll phase hides the bars.
    @Test func scrollPhasesNeverHideShownBars() {
        let m = opened()
        fling(m, startMs: 500, restMs: 1500)
        #expect(m.isShown)
        #expect(m.idleDeadline != nil)
    }

    /// OC-015-12 · AC2 · class:negative
    /// Given the finger is dragging the page, when a tap arrives, then it is ignored: bars unchanged,
    /// no seek (both with bars hidden and shown).
    /// Red if: the inMotion gate is removed.
    @Test func tapWhileFingerIsDraggingIsIgnored() {
        let hidden = idleHidden()
        hidden.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(4000))
        let outcome = hidden.tap(onText: true, now: at(4050))
        #expect(outcome == .ignored)
        #expect(!outcome.seeks)
        #expect(!hidden.isShown)

        let shown = opened()
        shown.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(1000))
        let o2 = shown.tap(onText: true, now: at(1050))
        #expect(o2 == .ignored)
        #expect(!o2.seeks)
        #expect(shown.isShown)
    }

    /// OC-015-13 · AC2 · class:negative
    /// Given the page is coasting after a fling, when a tap arrives 5 s into the coast, then it is ignored.
    /// Red if: .decelerating stops setting inMotion.
    @Test func tapWhilePageIsCoastingIsIgnoredHoweverLong() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        #expect(m.tap(onText: false, now: at(9000)) == .ignored)
        #expect(!m.isShown)
    }

    /// OC-015-14 · AC2 · class:boundary
    /// Given the page came to rest at 5000 ms, when taps arrive at +299 ms and +301 ms, then the first
    /// is ignored and the second reveals. (The exact 300 ms instant is not asserted: the FRD says
    /// "within a third of a second".)
    /// Red if: the quiet window is dropped (+299 reveals) or lengthened past 301 ms.
    @Test func tapJustInsideAndJustOutsideTheQuietWindow() {
        let early = idleHidden()
        fling(early, startMs: 4000, restMs: 5000)
        #expect(early.tap(onText: false, now: at(5299)) == .ignored)
        #expect(!early.isShown)

        let late = idleHidden()
        fling(late, startMs: 4000, restMs: 5000)
        #expect(late.tap(onText: false, now: at(5301)) == .revealed)
        #expect(late.isShown)
    }

    /// OC-015-15 · AC2 · class:negative
    /// Given the reader drags, releases and the page stops in the same instant (no coast), when a tap
    /// arrives 100 ms later, then it is ignored.
    /// Red if: .idle-from-.interacting stops stamping lastMotion.
    @Test func dragThatStopsWithoutCoastingStillQuietsTheNextTap() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(4000))
        m.scrollPhaseChanged(from: .interacting, to: .idle, now: at(4500))
        #expect(m.tap(onText: false, now: at(4600)) == .ignored)
        #expect(!m.isShown)
    }

    /// OC-015-16 · AC2 · class:happy
    /// Given a fling is coasting and a finger comes down to stop it, when the tap that touch produces
    /// arrives, then it is ignored (no reveal, no seek) and the touch does not leave the bars changed.
    /// Red if: touchStoppedFling is removed AND the touch lands after the 300 ms window.
    @Test func touchThatStopsAFlingIsNotATapEvenAfterTheQuietWindow() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4800))
        // the finger rests on the page (a stopped fling held for a moment), then lifts as a tap
        let outcome = m.tap(onText: true, now: at(5400))
        #expect(outcome == .ignored)
        #expect(!outcome.seeks)
        #expect(!m.isShown)
    }

    /// OC-015-17 · AC2/AC3 · class:negative
    /// Given an ordinary touch with no scrolling (idle to tracking and back), when the tap arrives,
    /// then it is honoured: the gating must not swallow ordinary taps.
    /// Red if: .tracking from .idle sets touchStoppedFling, or tap-gating is always on.
    @Test func ordinaryTapWithNoScrollIsHonoured() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5000))
        #expect(m.tap(onText: false, now: at(5050)) == .revealed)
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(5060))
        #expect(m.isShown)
    }

    /// OC-015-18 · AC2/AC3 · class:error
    /// Given a fling was stopped by a finger that then lifted WITHOUT producing a tap (phases
    /// decelerating, tracking, idle), when the reader deliberately taps 10 s later, then that tap is
    /// honoured. The stopping touch must not leave a flag that swallows an unrelated later tap.
    /// Red today if the flag survives .idle (it is only cleared by being consumed by a tap).
    @Test func flingStopFlagDoesNotSwallowALaterDeliberateTap() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(4600))
        #expect(m.tap(onText: false, now: at(14_600)) == .revealed)
        #expect(m.isShown)
    }

    /// OC-015-19 · AC2/AC3 · class:error
    /// Given the reader catches a fling and keeps dragging (decelerating, tracking, interacting, rest),
    /// when they deliberately tap 10 s after the page rests, then the tap is honoured.
    /// Red today if the catch flag survives the drag it turned into.
    @Test func catchingAFlingAndDraggingDoesNotSwallowALaterTap() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(4520))
        m.scrollPhaseChanged(from: .interacting, to: .idle, now: at(6000))
        #expect(m.tap(onText: false, now: at(16_000)) == .revealed)
        #expect(m.isShown)
    }

    /// OC-015-20 · AC2 · class:happy
    /// Given a fling was caught and the stopping touch DID produce a tap (ignored), when the next
    /// genuine tap comes 2 s later, then it reveals: the flag is spent after one tap.
    /// Red if: the flag is never cleared on consumption.
    @Test func flagIsSpentByTheStoppingTapSoTheNextTapWorks() {
        let m = idleHidden()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        #expect(m.tap(onText: false, now: at(4550)) == .ignored)
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(4560))
        #expect(m.tap(onText: false, now: at(6500)) == .revealed)
    }

    // MARK: AC3 tap to reveal / hide / seek

    /// OC-015-21 · AC3 · class:happy
    /// Given the bars are hidden, when the reader taps ON TEXT, then the bars come back and playback
    /// does NOT move.
    /// Red if: a reveal also seeks (the old behaviour: seek on every text tap).
    @Test func tapOnTextWhileHiddenRevealsWithoutSeeking() {
        let m = idleHidden()
        let outcome = m.tap(onText: true, now: at(5000))
        #expect(outcome == .revealed)
        #expect(!outcome.seeks)
        #expect(m.isShown)
        #expect(m.idleDeadline == t0 + .milliseconds(8000))
    }

    /// OC-015-22 · AC3 · class:happy
    /// Given the bars are showing, when the reader taps on text, then the bars hide AND playback seeks.
    /// Red if: the hide drops the seek, or the seek hides nothing.
    @Test func tapOnTextWhileShownHidesAndSeeks() {
        let m = opened()
        let outcome = m.tap(onText: true, now: at(1000))
        #expect(outcome == .hid(seeks: true))
        #expect(outcome.seeks)
        #expect(!m.isShown)
        #expect(m.idleDeadline == nil)
    }

    /// OC-015-23 · AC3 · class:negative
    /// Given the bars are showing, when the reader taps outside any paragraph, then the bars hide and
    /// nothing seeks.
    /// Red if: off-text taps are made to seek.
    @Test func tapOffTextWhileShownHidesWithoutSeeking() {
        let m = opened()
        let outcome = m.tap(onText: false, now: at(1000))
        #expect(outcome == .hid(seeks: false))
        #expect(!outcome.seeks)
        #expect(!m.isShown)
    }

    /// OC-015-24 · AC3 · class:happy
    /// Given a sequence of four taps 1 s apart starting with bars up, then the outcomes alternate
    /// hid, revealed, hid, revealed with literal seek flags.
    /// Red if: the toggle sticks, or a reveal seeks.
    @Test func fourTapsAlternateHideAndReveal() {
        let m = opened()
        let o = [
            m.tap(onText: true, now: at(1000)),
            m.tap(onText: true, now: at(2000)),
            m.tap(onText: true, now: at(3000)),
            m.tap(onText: false, now: at(4000)),
        ]
        #expect(o == [.hid(seeks: true), .revealed, .hid(seeks: true), .revealed])
        #expect(o.map(\.seeks) == [true, false, true, false])
        #expect(m.isShown)
    }

    /// OC-015-25 · AC3 · class:error
    /// Given a tap hides the bars at 1 s (cancelling the countdown), when the cancelled countdown's
    /// wake arrives at 3 s, then nothing happens and the bars stay hidden; and a reveal at 3.5 s is
    /// not undone by that stale wake.
    /// Red if: idleElapsed acts on a deadline the tap should have cleared.
    @Test func tapCancelsCountdownSoStaleWakeIsHarmless() {
        let m = opened()
        _ = m.tap(onText: false, now: at(1000))
        m.idleElapsed(now: at(3000))
        #expect(!m.isShown)
        #expect(m.tap(onText: false, now: at(3500)) == .revealed)
        m.idleElapsed(now: at(4000))
        #expect(m.isShown, "reveal at 3.5 s armed 6.5 s; the old wake must not hide it")
    }

    /// OC-015-26 · AC1/AC3 · class:happy
    /// Given a tap changes the state, then the idle token changes so the view's sleep restarts
    /// (view re-arms on `idleToken`; without a change the old sleep would outlive the decision).
    /// Red if: tap hides/reveals without bumping idleToken.
    @Test func everyStateChangingTapMovesTheToken() {
        let m = opened()
        var seen = [m.idleToken]
        _ = m.tap(onText: false, now: at(1000)); seen.append(m.idleToken)
        _ = m.tap(onText: false, now: at(2000)); seen.append(m.idleToken)
        #expect(Set(seen).count == 3)
    }

    // MARK: AC5 VoiceOver

    /// OC-015-27 · AC5 · class:happy
    /// Given VoiceOver is running when the book opens, then the bars never fade, even after a minute.
    /// Red if: voiceOverRunning is not considered when arming, or idleElapsed hides regardless.
    @Test func voiceOverKeepsBarsUpForever() {
        let m = ReaderChromeModel()
        m.setVoiceOverRunning(true, now: t0)
        m.contentAppeared(now: t0)
        #expect(m.idleDeadline == nil)
        m.idleElapsed(now: at(60_000))
        #expect(m.isShown)
    }

    /// OC-015-28 · AC5 · class:happy
    /// Given the bars already faded, when VoiceOver starts, then they are shown at once; and when it
    /// stops they go away again without a countdown (state returns to the hidden one).
    /// Red if: isShown ignores voiceOverRunning.
    @Test func voiceOverStartingShowsFadedBarsAndStoppingReturnsThem() {
        let m = idleHidden()
        m.setVoiceOverRunning(true, now: at(5000))
        #expect(m.isShown)
        m.setVoiceOverRunning(false, now: at(6000))
        #expect(!m.isShown)
    }

    /// OC-015-29 · AC5 · class:happy
    /// Given the bars are up and VoiceOver starts at 1 s then stops at 10 s, then the countdown is
    /// cleared during VoiceOver and restarts at 10 s (fades at 13 s).
    /// Red if: turning VoiceOver off does not re-arm.
    @Test func voiceOverStoppingRestartsCountdown() {
        let m = opened()
        m.setVoiceOverRunning(true, now: at(1000))
        #expect(m.idleDeadline == nil)
        m.setVoiceOverRunning(false, now: at(10_000))
        #expect(m.idleDeadline == t0 + .milliseconds(13_000))
    }

    /// OC-015-30 · AC5 · class:happy
    /// Given VoiceOver is on, when the reader taps ON text, then playback seeks and the bars stay
    /// (no hide); a tap OFF text does nothing.
    /// Red if: the VoiceOver branch is removed (tap would hide) or seeks off text.
    @Test func voiceOverTapSeeksButNeverHides() {
        let m = opened()
        m.setVoiceOverRunning(true, now: at(500))
        let onText = m.tap(onText: true, now: at(1000))
        #expect(onText == .seekOnly)
        #expect(onText.seeks)
        #expect(m.isShown)
        let off = m.tap(onText: false, now: at(2000))
        #expect(off == .ignored)
        #expect(!off.seeks)
        #expect(m.isShown)
    }

    /// OC-015-31 · AC5/AC2 · class:negative
    /// Given VoiceOver is on and the page is being scrolled, when a tap arrives during the scroll,
    /// then it does not seek either.
    /// Red if: the VoiceOver branch runs before the motion gate.
    @Test func voiceOverTapDuringScrollDoesNotSeek() {
        let m = opened()
        m.setVoiceOverRunning(true, now: at(500))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(1000))
        let outcome = m.tap(onText: true, now: at(1100))
        #expect(outcome == .ignored)
        #expect(!outcome.seeks)
    }

    // MARK: AC6 status bar follows

    /// OC-015-32 · AC6 · class:happy
    /// The status bar hides on `!isShown`: it must be hidden when the bars are hidden and not
    /// otherwise, at each state of a tap/idle cycle.
    /// Red if: isShown diverges from the bar visibility the view reads.
    @Test func isShownTracksEachStateOfTheCycle() {
        let m = ReaderChromeModel()
        #expect(m.isShown, "bars up before anything happens")
        m.contentAppeared(now: t0)
        #expect(m.isShown)
        m.idleElapsed(now: at(3000))
        #expect(!m.isShown)
        _ = m.tap(onText: false, now: at(4000))
        #expect(m.isShown)
        _ = m.tap(onText: false, now: at(5000))
        #expect(!m.isShown)
    }
}
