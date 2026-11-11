import SwiftUI

/// The one home of the reader's chrome rules (FRD-reader RDR-1): when the top bar and the playback
/// bar are shown, when they fade away, and which touches on the page count as a tap.
///
/// Pure state with no timers and no clock of its own. Every input that depends on time takes `now`,
/// so the rules are testable without waiting. The view runs ONE sleep until `idleDeadline` (re-armed
/// whenever `idleToken` changes) and then calls `idleElapsed(now:)`.
@MainActor
@Observable
final class ReaderChromeModel {
    // MARK: Constants (the only copies)

    /// How long the bars stay up with nothing happening before they fade.
    static let idleDelay: Duration = .seconds(3)
    /// Length of the opacity fade.
    static let fadeDuration: Double = 0.25
    /// A tap this soon after scrolling motion is treated as part of the scroll, not as a tap. This
    /// covers the touch that stops a fling when the scroll view reports it as an ordinary stop.
    static let tapQuietAfterMotion: Duration = .milliseconds(300)

    // MARK: State

    /// What a tap on the page did. The caller seeks only when `seeks` is true.
    enum TapOutcome: Equatable {
        /// Part of a scroll, or nothing to do: the page does nothing at all (no bars, no seek).
        case ignored
        /// The bars were hidden; the tap brought them back and does NOT seek.
        case revealed
        /// The bars were showing; the tap hid them. `onText` taps also seek, as they always did.
        case hid(seeks: Bool)
        /// VoiceOver keeps the bars up, so a tap only seeks.
        case seekOnly

        var seeks: Bool {
            switch self {
            case .hid(let seeks): seeks
            case .seekOnly: true
            case .ignored, .revealed: false
            }
        }
    }

    /// The bars' own state, before VoiceOver is considered. Bars are up on first opening a book.
    private(set) var visible = true
    /// When the bars fade if nothing else happens. Nil while there is nothing to wait for.
    private(set) var idleDeadline: ContinuousClock.Instant?
    /// Changes every time the deadline is re-armed or cleared; the view restarts its sleep on it.
    private(set) var idleToken = 0

    private(set) var voiceOverRunning = false
    /// A sheet, confirmation dialog or menu opened from the reader is up. One flag for all of them:
    /// they hold the bars the same way.
    private(set) var sheetPresented = false
    /// A playback error is showing in the playback bar and the user has not dismissed it.
    private(set) var errorHeld = false

    /// The user's finger is moving the page, or the page is coasting after a fling.
    private var inMotion = false
    private var lastMotion: ContinuousClock.Instant?
    /// The current touch began while the page was coasting: it is stopping the fling, so the tap
    /// that may follow it is not a tap.
    private var touchStoppedFling = false

    /// What the views show. VoiceOver users can always reach the controls.
    var isShown: Bool { visible || voiceOverRunning }

    // MARK: Showing and hiding

    /// Content is on screen: start the first idle countdown (bars are up on first opening).
    func contentAppeared(now: ContinuousClock.Instant) {
        visible = true
        armIdle(now: now)
    }

    /// A touch on a bar or one of its controls. Keeps the bars up and restarts the countdown.
    func barTouched(now: ContinuousClock.Instant) {
        guard visible else { return }
        armIdle(now: now)
    }

    /// A sheet (settings, chapters) or a dialog or menu from a bar (speed, voice) opened or closed. No
    /// fade while one is open; closing restarts the countdown.
    func setSheetPresented(_ presented: Bool, now: ContinuousClock.Instant) {
        sheetPresented = presented
        armIdle(now: now)
    }

    /// The playback error appeared, changed or cleared. A new error brings the bars up and holds them
    /// there, because the error is shown in the playback bar. It clears when the error clears or when
    /// the user hides the bars with a tap (their dismissal); then the countdown starts again.
    func playbackErrorChanged(present: Bool, now: ContinuousClock.Instant) {
        errorHeld = present
        if present { visible = true }
        armIdle(now: now)
    }

    func setVoiceOverRunning(_ running: Bool, now: ContinuousClock.Instant) {
        voiceOverRunning = running
        armIdle(now: now)
    }

    /// The view's sleep reached `idleDeadline`.
    func idleElapsed(now: ContinuousClock.Instant) {
        guard let deadline = idleDeadline, now >= deadline else { return }
        idleDeadline = nil
        idleToken += 1
        visible = false
    }

    // MARK: Scrolling

    /// The scroll view's phase changed. Any scroll, drag or fling keeps the bars exactly as they are.
    func scrollPhaseChanged(from old: ScrollPhase, to new: ScrollPhase, now: ContinuousClock.Instant) {
        switch new {
        case .interacting, .decelerating:
            inMotion = true
            lastMotion = now
            // The touch that caught a fling turned into a drag: it was a scroll, never a tap.
            touchStoppedFling = false
        case .tracking:
            // Finger down. If the page was coasting, this touch is stopping it.
            touchStoppedFling = (old == .decelerating)
            if old == .decelerating { lastMotion = now }
            inMotion = false
        case .idle:
            if old == .interacting || old == .decelerating { lastMotion = now }
            // The touch that caught a fling has lifted. The tap it may produce can arrive just after
            // this, so hand the flag over to the quiet window; it must not outlive the touch.
            if touchStoppedFling { lastMotion = now }
            touchStoppedFling = false
            inMotion = false
        case .animating:
            // Programmatic (auto-follow while narrating): not the user, nothing to guard.
            break
        @unknown default:
            break
        }
    }

    // MARK: Tapping

    /// A tap landed on the page. `onText` is true when it landed on a paragraph (which seeks).
    func tap(onText: Bool, now: ContinuousClock.Instant) -> TapOutcome {
        if touchStoppedFling {
            touchStoppedFling = false
            return .ignored
        }
        if inMotion { return .ignored }
        if let lastMotion, now - lastMotion < Self.tapQuietAfterMotion { return .ignored }

        if voiceOverRunning { return onText ? .seekOnly : .ignored }

        if visible {
            visible = false
            errorHeld = false
            idleDeadline = nil
            idleToken += 1
            return .hid(seeks: onText)
        }
        visible = true
        armIdle(now: now)
        return .revealed
    }

    // MARK: Private

    /// Restart the countdown when the bars are up and nothing holds them there; clear it otherwise.
    private func armIdle(now: ContinuousClock.Instant) {
        if visible, !voiceOverRunning, !sheetPresented, !errorHeld {
            idleDeadline = now + Self.idleDelay
        } else {
            idleDeadline = nil
        }
        idleToken += 1
    }
}
