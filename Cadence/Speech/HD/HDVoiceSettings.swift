import Foundation

/// Persistent state for the opt-in HD Voice engine (Kyutai Pocket TTS).
///
/// HD Voice is OFF by default and must stay inert while off: nothing in this
/// file is read by the Apple/prosody path. Everything lives behind `isEnabled`.
///
/// The crash sentinel is the reason this type exists. The retired Kokoro engine
/// (same FluidAudio package family) died with an uncatchable `Int32(NaN)` trap
/// on the target phone. A trap cannot be caught, so instead every risky native
/// call (model load, synthesis) is bracketed by `beginAttempt()` / `endAttempt()`.
/// If the process dies inside the bracket the depth counter is still above zero
/// at the next launch, and `recoverFromCrashIfNeeded()` switches HD Voice off and
/// records why. The user keeps reading with the Apple engine and can re-enable.
struct HDVoiceSettings: @unchecked Sendable {
    static let enabledKey = "hd.pocket.enabled"
    static let attemptDepthKey = "hd.pocket.attemptDepth"
    static let autoDisabledReasonKey = "hd.pocket.autoDisabledReason"
    static let lastFailureKey = "hd.pocket.lastFailure"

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

    /// Master switch. Default OFF. Turning it on clears any stale
    /// auto-disabled / failure message so the settings screen starts clean.
    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set {
            defaults.set(newValue, forKey: Self.enabledKey)
            if newValue {
                defaults.removeObject(forKey: Self.autoDisabledReasonKey)
                defaults.removeObject(forKey: Self.lastFailureKey)
            }
        }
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

    /// Run at launch. A non-zero depth means the previous process died inside a
    /// native HD call. Switch HD Voice off, remember why, and reset the counter.
    /// Returns true when a crash was detected.
    @discardableResult
    func recoverFromCrashIfNeeded() -> Bool {
        Self.depthLock.lock()
        defer { Self.depthLock.unlock() }
        guard defaults.integer(forKey: Self.attemptDepthKey) > 0 else { return false }
        defaults.set(0, forKey: Self.attemptDepthKey)
        // Only report a disable if HD was actually on; a stale counter with the
        // switch already off needs no user-facing message.
        if defaults.bool(forKey: Self.enabledKey) {
            defaults.set(false, forKey: Self.enabledKey)
            defaults.set(
                "HD Voice was turned off because the app quit unexpectedly while it was running. "
                    + "Reading continues with the standard voice. You can turn HD Voice back on to try again.",
                forKey: Self.autoDisabledReasonKey
            )
        }
        return true
    }
}
