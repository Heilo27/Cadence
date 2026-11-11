import Foundation

/// Persistent state for the HD Voice engine (Kyutai Pocket TTS), the default engine.
///
/// HD Voice is ON unless the user has explicitly turned it off (or the crash sentinel
/// did it for them). The Apple voice narrates until the model files are installed and
/// whenever HD is off; while HD is off nothing in `Speech/HD/` runs.
///
/// The crash sentinel is the reason this type exists. The retired Kokoro engine
/// (same FluidAudio package family) died with an uncatchable `Int32(NaN)` trap
/// on the target phone. A trap cannot be caught, so instead every risky native
/// call (model load, synthesis) is bracketed by `beginAttempt()` / `endAttempt()`.
/// If the process dies inside the bracket the depth counter is still above zero
/// at the next launch, and `recoverFromCrashIfNeeded()` switches HD Voice off and
/// records why. The user keeps reading with the Apple engine and can re-enable.
///
/// A trap and an OS kill look identical from the counter alone: iOS also ends a backgrounded app
/// (memory pressure, a swipe away from the app switcher) with a bracket open, because HD narrates
/// on the lock screen. So the sentinel also records whether the app was in the background
/// (`setAppInBackground`). A death in the foreground is a crash and disables HD at once. A death in the
/// background is ambiguous and is forgiven once: HD stays on until it happens twice in a row
/// (`ambiguousDeathLimit`), and a background synthesis that completes in between proves the first
/// one was not a deterministic crash (`recordHealthyBackgroundSynthesis`). Residual tradeoff: a
/// genuine native crash that only ever happens in the background survives one occurrence, and an
/// OS kill in the foreground disables HD like a crash. NAR-7 AC6 records this.
struct HDVoiceSettings: @unchecked Sendable {
    static let enabledKey = "hd.pocket.enabled"
    static let attemptDepthKey = "hd.pocket.attemptDepth"
    static let autoDisabledReasonKey = "hd.pocket.autoDisabledReason"
    /// The app was in the background when the process last ran (persisted by `setAppInBackground`).
    static let inBackgroundKey = "hd.pocket.inBackground"
    /// Consecutive launches that found a bracket open after a death in the background.
    static let ambiguousDeathsKey = "hd.pocket.ambiguousDeaths"
    /// Ambiguous (background) deaths in a row that disable HD. One is forgiven.
    static let ambiguousDeathLimit = 2
    static let lastFailureKey = "hd.pocket.lastFailure"
    /// The user allowed the ~400 MB model download over cellular / Low Data Mode.
    static let cellularDownloadKey = "hd.pocket.cellularDownload"
    /// The user cancelled the automatic download; it stays stopped until they start it again.
    static let autoDownloadPausedKey = "hd.pocket.autoDownloadPaused"

    /// The only voices the engine will ever load. Both are CC0 LibriVox
    /// recordings. The other shipped voices (cosette, jean) are CC BY-NC and
    /// must never be downloaded or used.
    static let allowedVoices: [String] = ["caro_davy", "peter_yearsley"]

    /// Voice for the reader's gender setting. Always a member of `allowedVoices`.
    static func voice(for gender: VoiceGender) -> String {
        gender == .female ? "caro_davy" : "peter_yearsley"
    }

    /// Read-modify-write on the attempt depth is not atomic in UserDefaults, and
    /// the synthesizer can overlap a model load with a synthesis.
    private static let depthLock = NSLock()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - User-facing state

    /// Master switch. Default ON: a value nobody ever wrote (fresh install, or an existing
    /// install from when HD was opt-in) resolves to ON. Only an explicit `false`, written by
    /// the user's toggle or by the crash sentinel, turns HD off. Turning it on clears any
    /// stale auto-disabled / failure message so the settings screen starts clean.
    var isEnabled: Bool {
        get { Self.resolvedEnabled(defaults.object(forKey: Self.enabledKey)) }
        nonmutating set {
            defaults.set(newValue, forKey: Self.enabledKey)
            if newValue {
                defaults.removeObject(forKey: Self.autoDisabledReasonKey)
                defaults.removeObject(forKey: Self.lastFailureKey)
                // Turning HD back on is a fresh request for the voice: resume automatic download.
                defaults.removeObject(forKey: Self.autoDownloadPausedKey)
            }
        }
    }

    /// The one place the default-engine rule lives: nothing stored means ON.
    static func resolvedEnabled(_ stored: Any?) -> Bool {
        (stored as? Bool) ?? true
    }

    /// Whether the model may download over a metered connection. Default OFF (Wi-Fi only).
    var allowsCellularDownload: Bool {
        get { defaults.bool(forKey: Self.cellularDownloadKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.cellularDownloadKey) }
    }

    /// True after the user cancelled the automatic download. Cleared when they start a download.
    var isAutoDownloadPaused: Bool {
        get { defaults.bool(forKey: Self.autoDownloadPausedKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.autoDownloadPausedKey) }
    }

    /// Why HD Voice was switched off by the crash sentinel, if it was.
    var autoDisabledReason: String? {
        defaults.string(forKey: Self.autoDisabledReasonKey)
    }

    /// The most recent HD failure that made the session fall back to Apple.
    var lastFailure: String? {
        get { defaults.string(forKey: Self.lastFailureKey) }
        nonmutating set {
            if let newValue {
                defaults.set(newValue, forKey: Self.lastFailureKey)
            } else {
                defaults.removeObject(forKey: Self.lastFailureKey)
            }
        }
    }

    // MARK: - Crash sentinel

    /// Number of native calls currently in flight (persisted).
    var attemptDepth: Int { defaults.integer(forKey: Self.attemptDepthKey) }

    /// Mark a risky native call as started. Persisted immediately so the mark
    /// survives a trap that kills the process mid-call.
    func beginAttempt() {
        Self.depthLock.lock()
        defer { Self.depthLock.unlock() }
        defaults.set(defaults.integer(forKey: Self.attemptDepthKey) + 1, forKey: Self.attemptDepthKey)
    }

    /// Mark the native call as returned (success or a caught error).
    func endAttempt() {
        Self.depthLock.lock()
        defer { Self.depthLock.unlock() }
        let next = max(0, defaults.integer(forKey: Self.attemptDepthKey) - 1)
        defaults.set(next, forKey: Self.attemptDepthKey)
    }

    /// Record where the app is. Called on every foreground/background transition and once at launch,
    /// after `recoverFromCrashIfNeeded` has read the previous run's value.
    func setAppInBackground(_ inBackground: Bool) {
        defaults.set(inBackground, forKey: Self.inBackgroundKey)
    }

    /// Persisted count of back-to-back ambiguous (background) deaths.
    var ambiguousDeaths: Int { defaults.integer(forKey: Self.ambiguousDeathsKey) }

    /// A synthesis returned while the app was in the background: native HD work survives there, so an
    /// earlier background death was not a deterministic crash. A foreground synthesis proves nothing
    /// about the background, so it does not clear the count.
    func recordHealthyBackgroundSynthesis() {
        Self.depthLock.lock()
        defer { Self.depthLock.unlock() }
        guard defaults.bool(forKey: Self.inBackgroundKey),
              defaults.integer(forKey: Self.ambiguousDeathsKey) > 0 else { return }
        defaults.set(0, forKey: Self.ambiguousDeathsKey)
    }

    /// Run at launch. A non-zero depth means the previous process died inside a native HD call.
    /// Returns true when that happened (whether or not HD was switched off for it).
    ///
    /// - Died in the foreground: a crash. HD Voice is switched off and the reason recorded.
    /// - Died in the background: possibly iOS ending the app, possibly a crash. HD stays on the first
    ///   time; the second in a row switches it off.
    @discardableResult
    func recoverFromCrashIfNeeded() -> Bool {
        Self.depthLock.lock()
        defer { Self.depthLock.unlock() }
        guard defaults.integer(forKey: Self.attemptDepthKey) > 0 else { return false }
        defaults.set(0, forKey: Self.attemptDepthKey)

        let ambiguous = defaults.bool(forKey: Self.inBackgroundKey)
        if ambiguous {
            let deaths = defaults.integer(forKey: Self.ambiguousDeathsKey) + 1
            if deaths < Self.ambiguousDeathLimit {
                defaults.set(deaths, forKey: Self.ambiguousDeathsKey)
                return true
            }
        }
        defaults.set(0, forKey: Self.ambiguousDeathsKey)

        // Only report a disable if HD was actually on (resolved, so an unset switch counts as
        // on: otherwise a crash loop would never be broken). A stale counter with the switch
        // already off needs no user-facing message. The explicit `false` written here is what
        // makes the sentinel beat the ON default on every later launch.
        if Self.resolvedEnabled(defaults.object(forKey: Self.enabledKey)) {
            defaults.set(false, forKey: Self.enabledKey)
            defaults.set(
                ambiguous
                    ? "HD Voice was turned off because the app quit unexpectedly twice in a row while reading in the background. "
                        + "Reading continues with the standard voice. You can turn HD Voice back on to try again."
                    : "HD Voice was turned off because the app quit unexpectedly while it was running. "
                        + "Reading continues with the standard voice. You can turn HD Voice back on to try again.",
                forKey: Self.autoDisabledReasonKey
            )
        }
        return true
    }
}
