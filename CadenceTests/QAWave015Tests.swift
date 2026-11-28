import Testing
import SwiftUI
@testable import Cadence

@MainActor
struct QAWave015Tests {

    private let t0 = ContinuousClock.now

    private func at(_ ms: Int) -> ContinuousClock.Instant { t0.advanced(by: .milliseconds(ms)) }

    private func openedBars() -> ReaderChromeModel {
        let m = ReaderChromeModel()
        m.contentAppeared(now: t0)
        return m
    }

    private func scrollThenRest(_ m: ReaderChromeModel, endingAt endMs: Int) {
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(endMs - 400))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(endMs - 300))
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(endMs - 200))
        m.scrollPhaseChanged(from: .decelerating, to: .idle, now: at(endMs))
    }


    @Test func barsAreUpOnOpenAndFadeExactlyThreeSecondsLater() {
        let m = openedBars()
        #expect(m.visible)
        #expect(m.idleDeadline == at(3000))
        m.idleElapsed(now: at(2999))
        #expect(m.visible)
        m.idleElapsed(now: at(3000))
        #expect(!m.visible)
        #expect(m.idleDeadline == nil)
    }

    @Test func usingABarRestartsTheThreeSeconds() {
        let m = openedBars()
        let tokenBefore = m.idleToken
        m.barTouched(now: at(2000))
        #expect(m.idleDeadline == at(5000))
        #expect(m.idleToken != tokenBefore)
        m.idleElapsed(now: at(3000))
        #expect(m.visible)
        m.idleElapsed(now: at(5000))
        #expect(!m.visible)
    }

    @Test func touchingAHiddenBarDoesNotBringTheBarsBack() {
        let m = openedBars()
        m.idleElapsed(now: at(3000))
        m.barTouched(now: at(3500))
        #expect(!m.visible)
        #expect(m.idleDeadline == nil)
    }

    @Test func anOpenSheetHoldsTheBarsAndClosingItStartsTheThreeSeconds() {
        let m = openedBars()
        m.setSheetPresented(true, now: at(1000))
        #expect(m.idleDeadline == nil)
        m.idleElapsed(now: at(60_000))
        #expect(m.visible)
        m.setSheetPresented(false, now: at(60_000))
        #expect(m.idleDeadline == at(63_000))
        m.idleElapsed(now: at(63_000))
        #expect(!m.visible)
    }

    @Test func aSheetOpenedBeforeTheDeadlineStopsTheFadeEvenIfTheOldSleepWakes() {
        let m = openedBars()
        m.setSheetPresented(true, now: at(2900))
        m.idleElapsed(now: at(3000))
        #expect(m.visible)
    }


    @Test func aFullScrollNeverShowsHiddenBars() {
        let m = openedBars()
        m.idleElapsed(now: at(3000))
        scrollThenRest(m, endingAt: 6000)
        #expect(!m.visible)
        #expect(m.idleDeadline == nil)
    }

    @Test func aFullScrollNeverHidesShownBarsAndLeavesTheirCountdownAlone() {
        let m = openedBars()
        let deadline = m.idleDeadline
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(100))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(200))
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .idle, now: at(800))
        #expect(m.visible)
        #expect(m.idleDeadline == deadline)
    }

    @Test func aTapWhileTheFingerIsDraggingIsIgnored() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(100))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(200))
        #expect(m.tap(now: at(250)) == .ignored)
        #expect(m.visible)
    }

    @Test func aTapWhileThePageCoastsIsIgnored() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        #expect(m.tap(now: at(900)) == .ignored)
        #expect(m.visible)
    }

    @Test func aTapJustInsideTheQuietWindowAfterAScrollIsIgnoredAndJustOutsideIsATap() {
        let m = openedBars()
        scrollThenRest(m, endingAt: 1000)
        #expect(m.tap(now: at(1299)) == .ignored)
        #expect(m.visible)
        #expect(m.tap(now: at(1300)) == .hid)
        #expect(!m.visible)
    }

    @Test func theTouchThatCatchesAFlingNeverTogglesTheBars() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(900))
        #expect(m.tap(now: at(905)) == .ignored)
        #expect(m.visible)
    }

    @Test func aDeliberateTapAfterACaughtFlingIsAnOrdinaryTap() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(900))
        #expect(m.tap(now: at(905)) == .ignored)
        #expect(m.tap(now: at(2000)) == .hid)
        #expect(!m.visible)
    }

    @Test func theTapThatCaughtAFlingIsIgnoredOnceAndTheNextTapBeforeAnyScrollReportIsOrdinary() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        #expect(m.tap(now: at(805)) == .ignored)
        #expect(m.visible)
        #expect(m.tap(now: at(2000)) == .hid)
        #expect(!m.visible)
    }

    @Test func aCaughtFlingLiftedWithoutATapLeavesTheLaterTapOrdinary() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(900))
        #expect(m.tap(now: at(1500)) == .hid)
    }

    @Test func aCaughtFlingThatTurnsIntoADragLeavesTheLaterTapOrdinary() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(850))
        m.scrollPhaseChanged(from: .interacting, to: .idle, now: at(1200))
        #expect(m.tap(now: at(2500)) == .hid)
    }

    @Test func aFingerThatNeverHadAFlingToCatchTapsNormallyRightAway() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5000))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(5050))
        #expect(m.tap(now: at(5060)) == .hid)
    }

    @Test func aProgrammaticAutoFollowScrollNeverBlocksATap() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .idle, to: .animating, now: at(900))
        m.scrollPhaseChanged(from: .animating, to: .idle, now: at(950))
        #expect(m.tap(now: at(960)) == .hid)
    }


    @Test func aTapTogglesHideThenRevealAndRearmsTheCountdownOnReveal() {
        let m = openedBars()
        #expect(m.tap(now: at(1000)) == .hid)
        #expect(m.idleDeadline == nil)
        #expect(m.tap(now: at(2000)) == .revealed)
        #expect(m.visible)
        #expect(m.idleDeadline == at(5000))
    }

    @Test func aTapChangesNothingButTheBarsOnTheOutcomeType() {
        let m = openedBars()
        let outcomes = [m.tap(now: at(1000)), m.tap(now: at(2000)), m.tap(now: at(3000))]
        #expect(outcomes == [.hid, .revealed, .hid])
    }

    @Test func aHoldOnAPageAtRestMovesThePlaceOnceAndThenNotAgain() {
        let m = openedBars()
        m.holdRecognised()
        #expect(m.holdMovesPlace())
        #expect(!m.holdMovesPlace())
    }

    @Test func aLiftWithNoRecognisedHoldNeverMovesThePlace() {
        let m = openedBars()
        #expect(!m.holdMovesPlace())
    }

    @Test func aHoldRecognisedWhileTheFingerDragsMovesNothing() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(200))
        m.holdRecognised()
        m.scrollPhaseChanged(from: .interacting, to: .idle, now: at(900))
        #expect(!m.holdMovesPlace())
    }

    @Test func aHoldBegunByCatchingAFlingMovesNothingEvenAfterThePageReportsIdle() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        m.holdRecognised()
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(850))
        #expect(!m.holdMovesPlace())
    }

    @Test func aFreshHoldAfterARefusedHoldIsAllowed() {
        let m = openedBars()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(300))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(800))
        m.holdRecognised()
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(850))
        #expect(!m.holdMovesPlace())
        m.holdRecognised()
        #expect(m.holdMovesPlace())
    }

    @Test func aHoldNeverTouchesTheBarsOrTheirCountdown() {
        let m = openedBars()
        m.idleElapsed(now: at(3000))
        let token = m.idleToken
        m.holdRecognised()
        _ = m.holdMovesPlace()
        #expect(!m.visible)
        #expect(m.idleToken == token)
        #expect(m.idleDeadline == nil)
    }


    @Test func withVoiceOverTheBarsStayShownEvenAfterTheyHaveFaded() {
        let m = openedBars()
        m.idleElapsed(now: at(3000))
        #expect(!m.isShown)
        m.setVoiceOverRunning(true, now: at(4000))
        #expect(m.isShown)
        #expect(m.idleDeadline == nil)
    }

    @Test func withVoiceOverATapDoesNothingAndTheBarsStayShown() {
        let m = openedBars()
        m.setVoiceOverRunning(true, now: at(100))
        #expect(m.tap(now: at(2000)) == .ignored)
        #expect(m.isShown)
        m.idleElapsed(now: at(60_000))
        #expect(m.isShown)
    }

    @Test func turningVoiceOverOffAgainLetsTheBarsFadeNormally() {
        let m = openedBars()
        m.setVoiceOverRunning(true, now: at(100))
        m.setVoiceOverRunning(false, now: at(1000))
        #expect(m.idleDeadline == at(4000))
        m.idleElapsed(now: at(4000))
        #expect(!m.isShown)
    }


    @Test func anErrorBringsHiddenBarsUpAndHoldsThemThere() {
        let m = openedBars()
        m.idleElapsed(now: at(3000))
        m.playbackErrorChanged(present: true, now: at(5000))
        #expect(m.visible)
        #expect(m.idleDeadline == nil)
        m.idleElapsed(now: at(500_000))
        #expect(m.visible)
    }

    @Test func aDifferentErrorReplacingTheFirstStillHoldsTheBars() {
        let m = openedBars()
        m.playbackErrorChanged(present: true, now: at(100))
        m.playbackErrorChanged(present: true, now: at(200))
        #expect(m.errorHeld)
        #expect(m.idleDeadline == nil)
    }

    @Test func aClearedErrorStartsTheThreeSeconds() {
        let m = openedBars()
        m.playbackErrorChanged(present: true, now: at(100))
        m.playbackErrorChanged(present: false, now: at(10_000))
        #expect(m.idleDeadline == at(13_000))
    }

    @Test func tappingTheErrorAwayHidesTheBarsAndTheNextTapShowsThemAgainForThreeSeconds() {
        let m = openedBars()
        m.playbackErrorChanged(present: true, now: at(100))
        #expect(m.tap(now: at(2000)) == .hid)
        #expect(!m.visible)
        #expect(!m.errorHeld)
        #expect(m.tap(now: at(4000)) == .revealed)
        #expect(m.idleDeadline == at(7000))
    }

    @Test func anErrorWhileASheetIsOpenKeepsTheBarsUpAfterTheSheetCloses() {
        let m = openedBars()
        m.setSheetPresented(true, now: at(100))
        m.playbackErrorChanged(present: true, now: at(200))
        m.setSheetPresented(false, now: at(300))
        #expect(m.idleDeadline == nil)
        #expect(m.visible)
    }
}
