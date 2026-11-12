import Foundation

/// Decides whether a failed HD voice gets another chance this session.
///
/// A failure used to switch HD off until the user flipped the setting, so one hiccup (a synthesis
/// timeout, a starved background run, an audio-route change) left the reader on the Apple voice
/// for good. HD now returns at the next sentence boundary unless the failure looks persistent:
///   - HD failed before it had ever produced audio (models will not load, output never opens):
///     trying again would fail the same way, so Apple keeps the book. Once HD has spoken, a retry
///     that fails before it speaks again is just another failure and counts against the budget.
///   - HD has failed `maxFailuresInWindow` times within `window`: it is flapping, and each retry
///     costs an audible Apple/HD switch, so Apple keeps the book.
/// Either way the user's switch is untouched; toggling HD off and on clears the record.
struct HDRecoveryPolicy {
    static let window: TimeInterval = 300
    static let maxFailuresInWindow = 3

    enum Verdict: Equatable {
        /// Apple covers for now; HD is warmed up again and takes over at a sentence boundary.
        case retry
        /// HD stays off for the rest of the session (until the user toggles it).
        case stayOnApple
    }

    private var failures: [Date] = []

    /// Records a failure and returns what to do about it. `deliveredAudio` is whether HD has
    /// produced audio at any point (since the session began or the user last switched it on), not
    /// just in the run that failed.
    mutating func record(failureAt now: Date = Date(), deliveredAudio: Bool) -> Verdict {
        failures.removeAll { now.timeIntervalSince($0) > Self.window }
        failures.append(now)
        guard deliveredAudio else { return .stayOnApple }
        return failures.count < Self.maxFailuresInWindow ? .retry : .stayOnApple
    }

    mutating func reset() { failures.removeAll() }
}
