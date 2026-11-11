import Testing
import SwiftUI
@testable import Cadence

/// TASK-015 fix: a playback error shows only in the playback bar, so it must bring the bars up and
/// hold them (FRD-reader RDR-1 AC7). Times are offsets from an injected `t0`.
@MainActor
struct Task015PlaybackErrorChromeTests {
    private let t0 = ContinuousClock.now
    private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

    /// Bars hidden by the idle countdown at 3 s.
    private func idleHidden() -> ReaderChromeModel {
        let m = ReaderChromeModel()
        m.contentAppeared(now: t0)
        m.idleElapsed(now: at(3000))
        return m
    }

    @Test func errorRevealsHiddenBarsAndHoldsThemPastTheIdleDelay() {
        let m = idleHidden()
        m.playbackErrorChanged(present: true, now: at(5000))
        #expect(m.isShown)
        #expect(m.idleDeadline == nil)
        m.idleElapsed(now: at(60_000))
        #expect(m.isShown)
    }

    @Test func touchingABarDoesNotStartTheCountdownWhileTheErrorIsUp() {
        let m = idleHidden()
        m.playbackErrorChanged(present: true, now: at(5000))
        m.barTouched(now: at(6000))
        #expect(m.idleDeadline == nil)
        #expect(m.isShown)
    }

    @Test func clearingTheErrorRestartsTheCountdownFromThen() {
        let m = idleHidden()
        m.playbackErrorChanged(present: true, now: at(5000))
        m.playbackErrorChanged(present: false, now: at(9000))
        #expect(m.isShown)
        #expect(m.idleDeadline == t0 + .milliseconds(12_000))
        m.idleElapsed(now: at(12_000))
        #expect(!m.isShown)
    }

    @Test func tappingThePageDismissesTheErrorHoldAndTheBarsThenFadeAfterTheNextReveal() {
        let m = idleHidden()
        m.playbackErrorChanged(present: true, now: at(5000))
        #expect(m.tap(onText: false, now: at(8000)) == .hid(seeks: false))
        #expect(!m.isShown)
        #expect(!m.errorHeld)
        #expect(m.tap(onText: false, now: at(9000)) == .revealed)
        #expect(m.idleDeadline == t0 + .milliseconds(12_000))
    }

    @Test func errorHoldDoesNotBlockAnOpenSheetFromClosingNorHideBarsEarly() {
        let m = idleHidden()
        m.playbackErrorChanged(present: true, now: at(5000))
        m.setSheetPresented(true, now: at(6000))
        m.setSheetPresented(false, now: at(7000))
        #expect(m.idleDeadline == nil, "the error still holds the bars")
        #expect(m.isShown)
    }
}
