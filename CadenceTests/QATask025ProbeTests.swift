import Testing
import Foundation
@testable import Cadence

// QA probes for TASK-025 / NAR-8 AC9, written blind by Worf. Each test names the change that turns it red.

// MARK: - Policy unit tests (pure; dates injected)

@Suite struct QATask025PolicyTests {
    private func t(_ s: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 1_000_000 + s) }

    // AC9(a). Red if `guard deliveredAudio` is removed from record(...).
    @Test func failureBeforeAnySoundStaysOnAppleOnTheFirstFailure() {
        var p = HDRecoveryPolicy()
        #expect(p.record(failureAt: t(0), deliveredAudio: false) == .stayOnApple)
    }

    // AC9(b) at the count boundary: 1 and 2 retry, 3rd inside 5 minutes stays. Red if maxFailuresInWindow changes.
    @Test func thirdFailureInsideTheWindowStaysOnApple() {
        var p = HDRecoveryPolicy()
        #expect(p.record(failureAt: t(0), deliveredAudio: true) == .retry)
        #expect(p.record(failureAt: t(100), deliveredAudio: true) == .retry)
        #expect(p.record(failureAt: t(299), deliveredAudio: true) == .stayOnApple)
    }

    // Window edge, outside: oldest failure is 301 s old at the third failure, so only 2 count. Red if window grows.
    @Test func failureOlderThanFiveMinutesNoLongerCounts() {
        var p = HDRecoveryPolicy()
        _ = p.record(failureAt: t(0), deliveredAudio: true)
        _ = p.record(failureAt: t(150), deliveredAudio: true)
        #expect(p.record(failureAt: t(301), deliveredAudio: true) == .retry)
    }

    // Window edge, exactly 300 s: "3 times within 5 minutes" read inclusively. Red if the prune turns `>` into `>=`.
    @Test func failureExactlyFiveMinutesApartStillCountsAsWithin() {
        var p = HDRecoveryPolicy()
        _ = p.record(failureAt: t(0), deliveredAudio: true)
        _ = p.record(failureAt: t(150), deliveredAudio: true)
        #expect(p.record(failureAt: t(300), deliveredAudio: true) == .stayOnApple)
    }

    // A slow trickle (one per 4 minutes, forever) is not "keeps failing": always retry. Red if pruning is dropped.
    @Test func aSlowTrickleOfFailuresNeverTripsTheLimit() {
        var p = HDRecoveryPolicy()
        for i in 0..<10 {
            #expect(p.record(failureAt: t(Double(i) * 240), deliveredAudio: true) == .retry, "failure \(i)")
        }
    }

    // The user's off/on forgets the history. Red if reset() stops clearing.
    @Test func resetForgetsEarlierFailures() {
        var p = HDRecoveryPolicy()
        _ = p.record(failureAt: t(0), deliveredAudio: true)
        _ = p.record(failureAt: t(1), deliveredAudio: true)
        p.reset()
        #expect(p.record(failureAt: t(2), deliveredAudio: true) == .retry)
        #expect(p.record(failureAt: t(3), deliveredAudio: true) == .retry)
        #expect(p.record(failureAt: t(4), deliveredAudio: true) == .stayOnApple)
    }

    // A failure before sound still counts toward the window (no free pass for the next ones). Red if
    // the pre-audio guard moves above the append.
    @Test func aPreSoundFailureIsRememberedInTheWindow() {
        var p = HDRecoveryPolicy()
        _ = p.record(failureAt: t(0), deliveredAudio: true)
        #expect(p.record(failureAt: t(10), deliveredAudio: false) == .stayOnApple)
        // two earlier failures already on the books: the next delivered one is the 3rd in the window
        #expect(p.record(failureAt: t(20), deliveredAudio: true) == .stayOnApple)
    }
}

// MARK: - Session-level probes

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _enqueued = 0, _calls = 0, _throws = 0, _enqAtThrow = 0
    private var _texts: [String] = []
    private var _broken = false
    var enqueued: Int { lock.withLock { _enqueued } }
    var calls: Int { lock.withLock { _calls } }
    var throwCount: Int { lock.withLock { _throws } }
    var texts: [String] { lock.withLock { _texts } }
    /// when true every synthesis call throws, whatever the run has or has not said yet
    var broken: Bool { get { lock.withLock { _broken } } set { lock.withLock { _broken = newValue } } }
    func enq() { lock.withLock { _enqueued += 1 } }
    func call(_ t: String) { lock.withLock { _calls += 1; _texts.append(t) } }
    func thr() { lock.withLock { _throws += 1; _enqAtThrow = _enqueued } }
    /// audio enqueued since the last failure: the "this run has spoken" signal
    var enqueuedSinceThrow: Int { lock.withLock { _enqueued - _enqAtThrow } }
}

/// `failBeforeAudio`: throws on every call that precedes any enqueued audio (a model that never works).
/// otherwise: throws after audio exists, `failures` times (nil = forever).
private final class ProbeSynth: PocketSynthesizing, @unchecked Sendable {
    struct Boom: Error {}
    let sampleRate = 24_000.0
    let log: ProbeLog
    let failBeforeAudio: Bool
    let failures: Int?
    init(log: ProbeLog, failBeforeAudio: Bool = false, failures: Int? = 1) {
        self.log = log; self.failBeforeAudio = failBeforeAudio; self.failures = failures
    }
    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] {
        log.call(text)
        if failBeforeAudio || log.broken { log.thr(); throw Boom() }
        if log.enqueuedSinceThrow > 0, failures.map({ log.throwCount < $0 }) ?? true { log.thr(); throw Boom() }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
}

@MainActor
private final class ProbeBox { var engine: PocketSpeechEngine? }

@MainActor
private final class ProbeOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var playedFrames: Int { 0 }
    let log: ProbeLog
    init(log: ProbeLog) { self.log = log }
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) { log.enq() }
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() {}
    func deactivateAudioSession() {}
}

extension HDReadingSessionTests {

    @MainActor
    private func probeEnv(_ log: ProbeLog, failBeforeAudio: Bool = false, failures: Int? = 1,
                          background: Bool = false, capture: ProbeBox? = nil) throws -> Env {
        var c = PocketSpeechEngine.Configuration()
        c.tick = .milliseconds(5); c.backPressurePoll = .milliseconds(10); c.stallLimit = 600
        return try Env(installModels: true, enabled: true, hdEngineFactory: { _ in
            let engine = PocketSpeechEngine(synthesizer: ProbeSynth(log: log, failBeforeAudio: failBeforeAudio, failures: failures),
                               aligner: nil, output: ProbeOutput(log: log), configuration: c,
                               notificationCenter: NotificationCenter(), isInBackground: { background })
            capture?.engine = engine
            return engine
        })
    }

    @MainActor
    private func probeWait(seconds: Double = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    @MainActor
    private func offerBoundaries(_ session: ReadingSession, count: Int, token: Int = 12) async {
        for _ in 0..<count {
            session.appleEngine.onSentenceFinished?(token)
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // Round 2, hdHasSpoken. "Has ever spoken this session" is cleared by the user's off/on: the model may
    // have been replaced since, so the first pre-speech failure after the off/on is the end of HD again, not a
    // hiccup to retry. HD speaks, then every call fails: 3 tries and it gives up. After off/on it speaks
    // nothing and fails: exactly ONE more failure, then Apple, no retries.
    // Red if setHDVoiceEnabled(true) stops clearing hdHasSpoken (then the failure is budgeted: 3 more throws).
    @Test func probe_offOnForgetsThatHDEverSpoke() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failures: nil)      // speaks, then fails after every bit of audio
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        #expect(log.enqueued > 0, "HD was meant to speak before its first failure")
        env.session.appleEngine.onWord = nil
        await offerBoundaries(env.session, count: 300)
        #expect(log.throwCount == 3, "expected the 3-in-5-minutes budget to end HD, saw \(log.throwCount) failures")

        log.broken = true                               // from here no run gets to say anything first
        env.session.setHDVoiceEnabled(false)
        env.session.setHDVoiceEnabled(true)
        #expect(await probeWait { log.throwCount > 3 }, "HD did not start again after the user's off/on")
        env.session.appleEngine.onWord = nil
        await offerBoundaries(env.session, count: 150)
        #expect(log.throwCount == 4, "a failure before any sound after off/on must end HD at once, saw \(log.throwCount - 3) failures")
        #expect(env.settings.isEnabled)
        await env.tearDown()
    }

    // Round 2, Q6 guard, second half. A failure that lands after the user switched HD off must not leave Apple
    // "covering until HD is warm" behind: when the user switches HD back on, HD takes over at once, with no
    // Apple sentence boundary needed. Apple's boundary callback is cut so only the session's own state can
    // hand over. Red if handleHDFailure arms the Apple cover without checking that HD is still wanted.
    @Test func probe_lateFailureWhileOffDoesNotDelayHDWhenSwitchedBackOn() async throws {
        let log = ProbeLog()
        let box = ProbeBox()
        let env = try probeEnv(log, failures: 0, capture: box)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { log.enqueued > 0 }, "HD never spoke")
        env.session.setHDVoiceEnabled(false)
        env.session.appleEngine.onWord = nil
        env.session.appleEngine.onSentenceFinished = nil
        let engine = try #require(box.engine)
        engine.onFailure?("late: output lost")
        #expect(env.session.hdNotice == nil)
        let before = log.enqueued
        env.session.setHDVoiceEnabled(true)
        #expect(await probeWait(seconds: 6) { log.enqueued > before }, "HD did not take over at once after being switched back on")
        await env.tearDown()
    }

    // AC9(a) end to end. HD that never produces sound is not retried at all. Red if the session ignores
    // the policy verdict for a failure with no audio (or deliveredAudio were set before sound exists).
    @Test func probe_failureBeforeAnySoundIsNeverRetried() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failBeforeAudio: true)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        env.session.appleEngine.onWord = nil
        let callsAtFailure = log.calls
        #expect(log.enqueued == 0)
        await offerBoundaries(env.session, count: 150)
        #expect(log.calls == callsAtFailure, "HD was retried after a failure with no sound: \(log.calls - callsAtFailure) extra synth calls")
        #expect(env.settings.isEnabled)
        await env.tearDown()
    }

    // AC9 last sentence: the 3-strike state ends only with the user's off/on, and the off/on really brings
    // HD back, with a fresh budget. Red if setHDVoiceEnabled(true) stops clearing hdFellBack or the policy.
    @Test func probe_offOnAfterGivingUpBringsHDBackWithAFreshBudget() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failures: nil)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        env.session.appleEngine.onWord = nil
        await offerBoundaries(env.session, count: 300)
        let settled = log.throwCount
        #expect(settled == 3, "expected exactly 3 failures before giving up, saw \(settled)")

        env.session.setHDVoiceEnabled(false)
        env.session.setHDVoiceEnabled(true)
        #expect(env.session.hdNotice == nil)
        // HD takes over at once when the user switches it on, and fails again, then gets a fresh budget
        #expect(await probeWait { log.throwCount > settled }, "HD did not come back after the user's off/on")
        env.session.appleEngine.onWord = nil
        await offerBoundaries(env.session, count: 300)
        #expect(log.throwCount == settled + 3, "fresh budget should allow exactly 3 more failures, saw \(log.throwCount - settled)")
        await env.tearDown()
    }

    // Toggling HD off while Apple covers a retry must end the retry: no HD tries while the switch is off.
    // Red if appleCoversUntilHDWarm/shouldUseHD stop honoring the switch.
    @Test func probe_switchingOffDuringTheRetryWindowCancelsTheRetry() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failures: 1)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        env.session.appleEngine.onWord = nil
        env.session.setHDVoiceEnabled(false)
        let calls = log.calls
        await offerBoundaries(env.session, count: 100)
        #expect(log.calls == calls, "HD synthesized while the user's switch was off")
        #expect(env.session.hdVoiceEnabled == false)
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // After HD recovers and is speaking again, the settings sheet must not still warn that HD failed.
    // Red today if hdNotice survives the recovery.
    @Test func probe_noStaleFailureNoticeOnceHDIsSpeakingAgain() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failures: 1)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        env.session.appleEngine.onWord = nil
        let enqueuedAtFailure = log.enqueued
        let back = await probeWait {
            env.session.appleEngine.onSentenceFinished?(12)
            return log.enqueued > enqueuedAtFailure
        }
        #expect(back, "HD never spoke again")
        #expect(env.session.hdNotice == nil, "settings still shows: \(env.session.hdNotice ?? "")")
        #expect(UserDefaults.standard.string(forKey: HDVoiceSettings.lastFailureKey) == nil,
                "persisted lastFailure survives a recovery; a new session will show it again")
        await env.tearDown()
    }

    // Handover continuity on the retry: the first sentence HD speaks after the failure begins exactly at the
    // word Apple reported as next, the highlight is there, and no earlier word is re-spoken.
    @Test func probe_retryHandoverStartsAtTheNextSentenceWord() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failures: 1)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        env.session.appleEngine.onWord = nil
        let words = try #require(env.session.currentChapter).words
        let next = 30
        #expect(words.count > next + 5)
        let callsAtFailure = log.calls
        // offer the same boundary until HD reloads and takes it
        let handedOver = await probeWait {
            env.session.appleEngine.onSentenceFinished?(next)
            return log.calls > callsAtFailure
        }
        #expect(handedOver)
        let first = log.texts[callsAtFailure]
        let expectedFirstWord = words[next].text
        #expect(first.hasPrefix(expectedFirstWord), "HD resumed with \"\(first.prefix(30))\", expected to begin with \"\(expectedFirstWord)\"")
        #expect(env.session.highlightedTokenIndex >= next, "highlight \(env.session.highlightedTokenIndex) behind handover token \(next)")
        await env.tearDown()
    }

    // Same recovery with the app reported as backgrounded (lock screen narration): nothing in the session's
    // retry path may depend on foreground state. Red if the handover grows a foreground-only guard.
    @Test func probe_retryAlsoRunsWhileBackgrounded() async throws {
        let log = ProbeLog()
        let env = try probeEnv(log, failures: 1, background: true)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await probeWait { env.session.hdNotice != nil })
        env.session.appleEngine.onWord = nil
        let calls = log.calls
        let back = await probeWait {
            env.session.appleEngine.onSentenceFinished?(12)
            return log.calls > calls
        }
        #expect(back)
        await env.tearDown()
    }
}
