import Testing
import Foundation
@testable import Cadence

// TASK-025: "HD voice drops to Apple mid-session and stays there until HD is toggled off/on".
// Written from the bug report, before the fix. A transient failure after HD has been speaking must
// not end HD for the session; a failure that keeps coming back still must.
// Extends HDReadingSessionTests to share its serialization (one faked HD model folder, one set of
// UserDefaults keys).

/// Shares what the output has been given with the synthesizer, which is Sendable and off the main actor.
private final class RecoveryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _enqueued = 0
    private var _synthCalls = 0
    private var _throws = 0
    var enqueued: Int { lock.withLock { _enqueued } }
    var synthCalls: Int { lock.withLock { _synthCalls } }
    var throwCount: Int { lock.withLock { _throws } }
    func noteEnqueue() { lock.withLock { _enqueued += 1 } }
    func noteSynthCall() { lock.withLock { _synthCalls += 1 } }
    func noteThrow() { lock.withLock { _throws += 1 } }
}

/// Speaks fine until the output holds audio, then throws: `failures` times, or forever when nil.
/// "After audio exists" keeps the failure mid-run, the shape of a glitch in a read that was working.
private final class GlitchySynth: PocketSynthesizing, @unchecked Sendable {
    struct Glitch: Error {}
    let sampleRate = 24_000.0
    private let probe: RecoveryProbe
    private let failures: Int?
    init(probe: RecoveryProbe, failures: Int?) { self.probe = probe; self.failures = failures }

    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] {
        probe.noteSynthCall()
        if probe.enqueued > 0, failures.map({ probe.throwCount < $0 }) ?? true {
            probe.noteThrow()
            throw Glitch()
        }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
}

/// Throws on exactly the listed synth calls (1-based) and speaks on every other: a scripted run of
/// "speaks, glitches, the retry glitches before it has said anything, then works".
private final class ScriptedSynth: PocketSynthesizing, @unchecked Sendable {
    struct Glitch: Error {}
    let sampleRate = 24_000.0
    private let probe: RecoveryProbe
    private let failingCalls: Set<Int>
    init(probe: RecoveryProbe, failingCalls: Set<Int>) { self.probe = probe; self.failingCalls = failingCalls }

    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] {
        probe.noteSynthCall()
        if failingCalls.contains(probe.synthCalls) { probe.noteThrow(); throw Glitch() }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
}

/// Holds the engine the session built, so a test can deliver a failure to it after the fact.
@MainActor
private final class EngineBox { var engine: PocketSpeechEngine? }

/// Never plays, so nothing finishes and nothing looks stalled (stall limit is raised in the config).
@MainActor
private final class CountingOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var playedFrames: Int { 0 }
    private let probe: RecoveryProbe
    init(probe: RecoveryProbe) { self.probe = probe }
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) { probe.noteEnqueue() }
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() {}
    func deactivateAudioSession() {}
}

extension HDReadingSessionTests {

    @MainActor
    private func makeEnv(probe: RecoveryProbe, failures: Int?) throws -> Env {
        var c = PocketSpeechEngine.Configuration()
        c.tick = .milliseconds(5); c.backPressurePoll = .milliseconds(10); c.stallLimit = 600
        return try Env(installModels: true, enabled: true, hdEngineFactory: { _ in
            PocketSpeechEngine(synthesizer: GlitchySynth(probe: probe, failures: failures), aligner: nil,
                               output: CountingOutput(probe: probe), configuration: c,
                               notificationCenter: NotificationCenter(), isInBackground: { false })
        })
    }

    /// Apple's real engine keeps speaking on the simulator and reports its own words. Cut those so
    /// they cannot move the highlight; sentence boundaries stay wired, because the session's handler
    /// for them is the very thing under test and the test calls it directly.
    @MainActor
    private func isolateApple(_ session: ReadingSession) {
        session.appleEngine.onWord = nil
    }

    @MainActor
    private func waitUntil(seconds: Double = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    // AC2 (bug report: "HD drops to Apple mid-session and stays there"). HD speaks, hits one transient
    // failure, Apple covers, and HD must take the narration back at a sentence boundary with no toggle.
    // Red while a failure latches HD off for the session.
    @Test func hdTakesTheNarrationBackAfterATransientFailure() async throws {
        let probe = RecoveryProbe()
        let env = try makeEnv(probe: probe, failures: 1)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { env.session.hdNotice != nil }, "the injected failure never reached the session")
        isolateApple(env.session)
        #expect(probe.throwCount == 1)
        let callsAtFailure = probe.synthCalls

        // Apple finishes sentences while it covers; each boundary is a chance for HD to return.
        let back = await waitUntil {
            env.session.appleEngine.onSentenceFinished?(12)
            return probe.synthCalls > callsAtFailure
        }
        #expect(back, "HD never resumed after a transient failure: still on Apple with HD switched on")
        #expect(env.settings.isEnabled)
        await env.tearDown()
    }

    // AC3. HD that fails every time it is tried ends up on Apple for good, after a bounded number of
    // tries (no stutter loop of Apple, HD, Apple, HD...), without any toggle.
    @Test func aFailureThatKeepsComingBackStaysOnAppleAfterAFewTries() async throws {
        let probe = RecoveryProbe()
        let env = try makeEnv(probe: probe, failures: nil)       // every attempt fails once it has spoken
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { env.session.hdNotice != nil })
        isolateApple(env.session)

        // Offer a boundary generously; HD may take it a few times, then must stop taking it.
        for _ in 0..<300 {
            env.session.appleEngine.onSentenceFinished?(12)
            try? await Task.sleep(for: .milliseconds(10))
        }
        let settled = probe.throwCount
        #expect(settled >= 1 && settled <= 5, "retries are not bounded: \(settled) HD failures")
        for _ in 0..<100 {
            env.session.appleEngine.onSentenceFinished?(12)
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(probe.throwCount == settled, "HD was tried again after it had been given up on")
        #expect(env.settings.isEnabled)                           // the user's switch is untouched
        await env.tearDown()
    }

    @MainActor
    private func makeScriptedEnv(probe: RecoveryProbe, failingCalls: Set<Int>, box: EngineBox? = nil) throws -> Env {
        var c = PocketSpeechEngine.Configuration()
        c.tick = .milliseconds(5); c.backPressurePoll = .milliseconds(10); c.stallLimit = 600
        return try Env(installModels: true, enabled: true, hdEngineFactory: { _ in
            let engine = PocketSpeechEngine(synthesizer: ScriptedSynth(probe: probe, failingCalls: failingCalls), aligner: nil,
                                            output: CountingOutput(probe: probe), configuration: c,
                                            notificationCenter: NotificationCenter(), isInBackground: { false })
            box?.engine = engine
            return engine
        })
    }

    // NAR-8 AC9 (a): only a failure before HD has EVER spoken ends HD. HD speaks (call 1), glitches
    // (call 2), and the retry glitches again before saying anything (call 3). That is the second
    // failure in the window, not a voice that cannot work, so the next retry (call 4) must still
    // happen and speak. Red while a retry that fails before its first sound latches HD off.
    @Test func aRetryThatFailsBeforeSpeakingDoesNotEndHDForTheSession() async throws {
        let probe = RecoveryProbe()
        let env = try makeScriptedEnv(probe: probe, failingCalls: [2, 3])
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { probe.throwCount == 1 }, "the first glitch never happened")
        isolateApple(env.session)
        let spokenBeforeRetries = probe.enqueued
        let back = await waitUntil {
            env.session.appleEngine.onSentenceFinished?(12)
            return probe.enqueued > spokenBeforeRetries
        }
        #expect(probe.throwCount == 2, "the retry was expected to fail before speaking (saw \(probe.throwCount) failures)")
        #expect(back, "HD was written off after a retry failed before speaking, although it had spoken earlier")
        await env.tearDown()
    }

    // Once the retried HD is speaking, the "HD Voice: ..." warning is gone, and so is the persisted
    // copy a new ReadingSession would read back. (Worf's probe covers the same from the outside.)
    @Test func theFailureWarningClearsWhenHDSpeaksAgain() async throws {
        let probe = RecoveryProbe()
        let env = try makeScriptedEnv(probe: probe, failingCalls: [2])
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { env.session.hdNotice != nil })
        isolateApple(env.session)
        let spokenBeforeRetry = probe.enqueued
        #expect(await waitUntil {
            env.session.appleEngine.onSentenceFinished?(12)
            return probe.enqueued > spokenBeforeRetry
        })
        #expect(await waitUntil { env.session.hdNotice == nil })
        #expect(UserDefaults.standard.string(forKey: HDVoiceSettings.lastFailureKey) == nil)
        await env.tearDown()
    }

    // A failure that arrives after the user switched HD off (the engine was winding down) must not
    // raise the warning, in this session or the next. Red while handleHDFailure sets it regardless.
    @Test func aLateFailureAfterSwitchingHDOffRaisesNoWarning() async throws {
        let probe = RecoveryProbe()
        let box = EngineBox()
        let env = try makeScriptedEnv(probe: probe, failingCalls: [], box: box)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { probe.enqueued > 0 }, "HD never started speaking")
        env.session.setHDVoiceEnabled(false)
        let engine = try #require(box.engine)
        engine.onFailure?("late: output lost")
        #expect(env.session.hdNotice == nil, "warning shown for a failure after HD was switched off: \(env.session.hdNotice ?? "")")
        #expect(UserDefaults.standard.string(forKey: HDVoiceSettings.lastFailureKey) == nil)
        #expect(env.session.hdVoiceEnabled == false)
        await env.tearDown()
    }
}
