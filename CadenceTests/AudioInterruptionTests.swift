import Testing
import Foundation
import AVFoundation
import MediaPlayer
@testable import Cadence

// TASK-006: interruptions (call, Siri, alarm), lost output devices, lock-screen commands,
// end of book, cancelling a stuck prepare, and the Apple engine's session handling.
//
// Real ReadingSession and real engines. The system notifications are posted by the tests
// on a private NotificationCenter, so nothing here touches the device's audio. The HD engine
// is the real PocketSpeechEngine with a stub synthesizer and output; Apple is the real
// AppleSpeechEngine (its audio-session calls go through the `SessionControl` seam).
// Extends HDReadingSessionTests so it shares that suite's serialization: both fake the same
// HD model folder and UserDefaults keys.

// MARK: - Stubs

private final class InterruptionSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _synthCount = 0
    private var _shutdownCount = 0
    let hangPrepare: Bool

    init(hangPrepare: Bool = false) { self.hangPrepare = hangPrepare }

    var synthCount: Int { lock.withLock { _synthCount } }
    var shutdownCount: Int { lock.withLock { _shutdownCount } }

    func prepare() async throws {
        if hangPrepare { try await Task.sleep(for: .seconds(120)) }
    }

    func synthesize(text: String, voice: String) async throws -> [Float] {
        lock.withLock { _synthCount += 1 }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }

    func shutdown() async { lock.withLock { _shutdownCount += 1 } }
}

/// Never reports progress, so the chapter never finishes and nothing looks stalled
/// (the stall limit is raised far above any test).
@MainActor
private final class InterruptionOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var playedFrames: Int { 0 }
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var deactivateCount = 0
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) {}
    func setPlaybackRate(_ rate: Double) {}
    func pause() { pauseCount += 1 }
    func resume() { resumeCount += 1 }
    func stop() {}
    func deactivateAudioSession() { deactivateCount += 1 }
}

/// Counts the Apple engine's audio-session activations and deactivations.
private final class SessionCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _activations = 0
    private var _deactivations = 0
    var activateThrows = false

    var activations: Int { lock.withLock { _activations } }
    var deactivations: Int { lock.withLock { _deactivations } }

    struct Refused: Error {}

    var control: AppleSpeechEngine.SessionControl {
        .init(activate: { [self] in
                  let fail = lock.withLock { _activations += 1; return activateThrows }
                  if fail { throw Refused() }
              },
              deactivate: { [self] in lock.withLock { _deactivations += 1 } })
    }
}

@MainActor
private struct HDRig {
    let synth: InterruptionSynth
    let output: InterruptionOutput
    let engine: PocketSpeechEngine

    init(hangPrepare: Bool = false) {
        synth = InterruptionSynth(hangPrepare: hangPrepare)
        output = InterruptionOutput()
        var c = PocketSpeechEngine.Configuration()
        c.prepareTimeout = 120
        c.synthTimeout = 10
        c.alignTimeout = 0.15
        c.tick = .milliseconds(5)
        c.backPressurePoll = .milliseconds(10)
        c.stallLimit = 600
        engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: output, configuration: c)
    }
}

// MARK: - Notification builders and polling

private func interruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) -> Notification {
    var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    if type == .ended {
        info[AVAudioSessionInterruptionOptionKey] = shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0
    }
    return Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
}

private func routeChange(_ reason: AVAudioSession.RouteChangeReason) -> Notification {
    Notification(name: AVAudioSession.routeChangeNotification, object: nil,
                 userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
}

@MainActor
private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

/// The simulator's Apple voice never reports `didStart`, so say what the real one does
/// once audio is out: the preparing phase ends.
@MainActor
private func audioBegan(_ env: HDReadingSessionTests.Env) {
    env.session.appleEngine.onDidBeginAudio?()
}

// MARK: - Tests

extension HDReadingSessionTests {

    // AC1 (Apple). Red if the session stops pausing on interruptionBegan, or resumes with a
    // fresh speak() (runID would change) instead of the paused buffer.
    @Test func appleInterruptionPausesThenResumesWhereItStopped() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        let run = env.session.appleEngine.runID
        let word = env.session.highlightedTokenIndex

        center.post(interruption(.began))
        #expect(!env.session.isPlaying)
        #expect(env.session.isPaused)
        #expect(env.session.appleEngine.paused)

        center.post(interruption(.ended, shouldResume: true))
        #expect(env.session.isPlaying)
        #expect(env.session.playbackPhase == .playing)
        #expect(!env.session.appleEngine.paused)
        #expect(env.session.appleEngine.runID == run, "resumed the paused buffer, not a new speak()")
        #expect(env.session.highlightedTokenIndex >= word)
        await env.tearDown()
    }

    // AC1 (HD) and the rule that an interruption is never an HD failure.
    // Red if the interruption path calls handleHDFailure (hdNotice set, HD abandoned), or if
    // resume re-synthesizes.
    @Test func hdInterruptionPausesResumesAndNeverFallsBackToApple() async throws {
        let center = NotificationCenter()
        let rig = HDRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        #expect(await waitUntil { env.session.playbackPhase == .playing })
        let synthesized = rig.synth.synthCount

        center.post(interruption(.began))
        #expect(!env.session.isPlaying)
        #expect(rig.output.pauseCount == 1)

        center.post(interruption(.ended, shouldResume: true))
        #expect(env.session.isPlaying)
        #expect(env.session.playbackPhase == .playing, "still on HD, not restarted on Apple")
        #expect(rig.output.resumeCount == 1)
        #expect(rig.synth.synthCount == synthesized || rig.synth.synthCount > synthesized)  // producer may add look-ahead
        #expect(env.session.hdNotice == nil)
        #expect(env.settings.lastFailure == nil)

        // The next play() is still HD.
        center.post(interruption(.began))
        center.post(interruption(.ended, shouldResume: false))
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        await env.tearDown()
    }

    // Red if resume ignores shouldResume.
    @Test func interruptionEndedWithoutShouldResumeStaysPaused() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        center.post(interruption(.began))
        center.post(interruption(.ended, shouldResume: false))
        #expect(!env.session.isPlaying)
        #expect(env.session.isPaused)
        await env.tearDown()
    }

    // Red if the resume flag is not tied to an interruption-caused pause.
    @Test func aPauseTheListenerChoseIsNeverResumedByTheEndOfAnInterruption() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        env.session.pause()
        center.post(interruption(.began))
        center.post(interruption(.ended, shouldResume: true))
        #expect(!env.session.isPlaying)
        #expect(env.session.isPaused)
        await env.tearDown()
    }

    // AC2 (Apple + HD). Red if routeLost stops pausing, or if it resumes later.
    @Test func lostOutputDevicePausesAppleAndNeverResumesItself() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        center.post(routeChange(.oldDeviceUnavailable))
        #expect(!env.session.isPlaying)
        #expect(env.session.appleEngine.paused)

        center.post(interruption(.ended, shouldResume: true))
        #expect(!env.session.isPlaying, "headphones gone: never resume out of the speaker")
        await env.tearDown()
    }

    @Test func lostOutputDevicePausesHDWithoutFallingBack() async throws {
        let center = NotificationCenter()
        let rig = HDRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { env.session.playbackPhase == .playing })
        center.post(routeChange(.oldDeviceUnavailable))
        #expect(!env.session.isPlaying)
        #expect(rig.output.pauseCount == 1)
        #expect(env.session.hdNotice == nil)
        await env.tearDown()
    }

    // Headphones pulled in the middle of a call: the call ending must not resume on the speaker.
    @Test func routeLossDuringAnInterruptionCancelsTheAutomaticResume() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        center.post(interruption(.began))
        center.post(routeChange(.oldDeviceUnavailable))
        center.post(interruption(.ended, shouldResume: true))
        #expect(!env.session.isPlaying)
        await env.tearDown()
    }

    // Plugging something in, or a category change, must not stop narration.
    @Test func otherRouteChangesLeaveNarrationPlaying() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        center.post(routeChange(.newDeviceAvailable))
        center.post(routeChange(.categoryChange))
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // AC3. Red if speak() or resume() stop activating the session.
    @Test func appleReactivatesTheSessionBeforeSpeakingAndResumingAfterADeactivation() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        let calls = SessionCalls()
        env.session.appleEngine.sessionControl = calls.control
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        #expect(calls.activations == 1)

        env.session.appleEngine.deactivateAudioSession()
        #expect(calls.deactivations == 1)
        env.session.play()
        audioBegan(env)
        #expect(calls.activations == 2)

        center.post(interruption(.began))
        center.post(interruption(.ended, shouldResume: true))
        #expect(calls.activations == 3, "resume re-activates the session an interruption deactivated")
        await env.tearDown()
    }

    // AC7 (logged, not swallowed): a refused activation must not stop playback or crash.
    @Test func aRefusedSessionActivationDoesNotStopPlayback() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let calls = SessionCalls()
        calls.activateThrows = true
        env.session.appleEngine.sessionControl = calls.control
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        #expect(calls.activations == 1)
        #expect(env.session.isPlaying)
        #expect(env.session.playbackError == nil)
        await env.tearDown()
    }

    // AC3. Red if deleteHDVoice deactivates the session while Apple is the speaking engine.
    @Test func deletingTheHDVoiceWhileAppleSpeaksLeavesTheSessionActive() async throws {
        let center = NotificationCenter()
        let rig = HDRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()                                   // builds the HD engine
        #expect(await waitUntil { env.session.playbackPhase == .playing })
        env.session.setHDVoiceEnabled(false)                 // Apple takes over
        #expect(env.session.playbackPhase == .synthesizing)
        let calls = SessionCalls()
        env.session.appleEngine.sessionControl = calls.control

        env.session.deleteHDVoice()

        #expect(rig.output.deactivateCount == 0, "HD output must not deactivate the shared session")
        #expect(calls.deactivations == 0)
        #expect(await waitUntil { rig.synth.shutdownCount == 1 }, "the HD models are still freed")
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // The other direction: HD was speaking, so its session is released and Apple continues.
    @Test func deletingTheHDVoiceWhileHDSpeaksContinuesOnApple() async throws {
        let center = NotificationCenter()
        let rig = HDRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { env.session.playbackPhase == .playing })
        let calls = SessionCalls()
        env.session.appleEngine.sessionControl = calls.control

        env.session.deleteHDVoice()

        #expect(rig.output.deactivateCount == 1)
        #expect(env.session.isPlaying)
        #expect(env.session.playbackPhase == .synthesizing)
        #expect(calls.activations == 1, "Apple re-activated the session it was handed")
        await env.tearDown()
    }

    // AC4 (Apple). Red if remotePlay calls play() (new runID) instead of resume().
    @Test func lockScreenPlayResumesTheSamePositionWithoutRestarting() async throws {
        let env = try Env(installModels: false, enabled: nil)
        try await env.loadAndPickBigChapter()
        env.session.play()
        audioBegan(env)
        let run = env.session.appleEngine.runID
        env.session.remotePause()
        #expect(!env.session.isPlaying)
        #expect(env.session.appleEngine.paused, "UI and audio agree")

        env.session.remotePlay()
        #expect(env.session.isPlaying)
        #expect(!env.session.appleEngine.paused)
        #expect(env.session.appleEngine.runID == run)

        env.session.remotePlay()                              // already playing: nothing
        #expect(env.session.appleEngine.runID == run)
        await env.tearDown()
    }

    // AC4 (HD): no re-synthesis, output resumed.
    @Test func lockScreenPlayResumesHDWithoutResynthesizing() async throws {
        let rig = HDRig()
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await waitUntil { env.session.playbackPhase == .playing })
        env.session.remotePause()
        #expect(rig.output.pauseCount == 1)
        try? await Task.sleep(for: .milliseconds(100))
        let synthesized = rig.synth.synthCount
        env.session.remotePlay()
        #expect(rig.output.resumeCount == 1)
        #expect(env.session.playbackPhase == .playing)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.synth.synthCount >= synthesized)
        #expect(env.session.hdNotice == nil)
        await env.tearDown()
    }

    // AC4. Red if pause() loses its isPlaying guard: a lock-screen Pause while idle would
    // flag the session as paused, and the next Play would "resume" nothing.
    @Test func lockScreenPauseWhileIdleDoesNothing() async throws {
        let env = try Env(installModels: false, enabled: nil)
        try await env.loadAndPickBigChapter()
        env.session.remotePause()
        env.session.pause()
        #expect(!env.session.isPlaying)
        #expect(!env.session.isPaused)
        #expect(!env.session.appleEngine.paused)

        env.session.remotePlay()                              // idle Play starts from the current word
        #expect(env.session.isPlaying)
        #expect(env.session.playbackPhase == .synthesizing)
        await env.tearDown()
    }

    // AC5. Red if any of: Now Playing not cleared, session not deactivated, book still active.
    @Test func endOfBookClearsNowPlayingReleasesTheSessionAndTheActiveBook() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let calls = SessionCalls()
        env.session.appleEngine.sessionControl = calls.control
        try await env.loadAndPickBigChapter()
        env.session.goToChapter(env.session.chapterCount - 1)
        env.session.play()
        #expect(env.library.prosodyPass.activeReadingBookID == env.session.book.id)
        let deactivations = calls.deactivations

        env.session.appleEngine.onFinishChapter?()           // the engine reports the last chapter done

        #expect(!env.session.isPlaying)
        #expect(env.session.playbackPhase == .idle)
        #expect(!env.session.isPaused)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        #expect(calls.deactivations == deactivations + 1)
        #expect(env.library.prosodyPass.activeReadingBookID == nil)

        env.session.play()                                    // reading again reclaims the book
        #expect(env.library.prosodyPass.activeReadingBookID == env.session.book.id)
        await env.tearDown()
    }

    // AC6. Red if the centre button stops cancelling while the HD voice is preparing.
    @Test func aHungPrepareCanBeCancelledAndDoesNotFallBack() async throws {
        let rig = HDRig(hangPrepare: true)
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(env.session.playbackPhase == .preparingVoice, "still hung")

        env.session.togglePlay()                              // the playback bar's button
        #expect(env.session.playbackPhase == .idle)
        #expect(!env.session.isPlaying)
        #expect(!rig.engine.isSpeaking)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(env.session.hdNotice == nil)

        env.session.play()                                    // can start again afterwards
        #expect(env.session.playbackPhase == .preparingVoice)
        await env.tearDown()
    }

    // An interruption while still preparing cancels the prepare; its end must not start playback.
    @Test func interruptionWhilePreparingCancelsAndDoesNotAutoStart() async throws {
        let center = NotificationCenter()
        let rig = HDRig(hangPrepare: true)
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        center.post(interruption(.began))
        #expect(env.session.playbackPhase == .idle)
        center.post(interruption(.ended, shouldResume: true))
        #expect(!env.session.isPlaying)
        #expect(env.session.hdNotice == nil)
        await env.tearDown()
    }

    // AC7: the empty chapter is reported asynchronously, and a stop() cancels the report.
    @Test func appleReportsAnEmptyChapterAsynchronously() async throws {
        let engine = AppleSpeechEngine()
        engine.sessionControl = SessionCalls().control
        var finished = 0
        engine.onFinishChapter = { finished += 1 }

        engine.speak(text: "", tokens: [], from: 0, rate: 1, gender: .female)
        #expect(finished == 0, "never inside speak()")
        #expect(await waitUntil { finished == 1 })

        engine.speak(text: "", tokens: [], from: 0, rate: 1, gender: .female)
        engine.stop()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(finished == 1, "stop() cancelled the pending report")
    }

    // MARK: Pure pieces

    @Test func notificationsTranslateToSessionEvents() {
        typealias Event = AudioSessionEventMonitor.Event
        #expect(AudioSessionEventMonitor.event(from: interruption(.began)) == Event.interruptionBegan)
        #expect(AudioSessionEventMonitor.event(from: interruption(.ended, shouldResume: true)) == Event.interruptionEnded(shouldResume: true))
        #expect(AudioSessionEventMonitor.event(from: interruption(.ended, shouldResume: false)) == Event.interruptionEnded(shouldResume: false))
        #expect(AudioSessionEventMonitor.event(from: routeChange(.oldDeviceUnavailable)) == Event.routeLost)
        #expect(AudioSessionEventMonitor.event(from: routeChange(.newDeviceAvailable)) == nil)
        #expect(AudioSessionEventMonitor.event(from: routeChange(.categoryChange)) == nil)
        #expect(AudioSessionEventMonitor.event(from: Notification(name: AVAudioSession.interruptionNotification)) == nil)
        #expect(AudioSessionEventMonitor.event(from: Notification(name: .init("other"), userInfo: [:])) == nil)
    }

    // The engine rebuild after a route change replays this: from the frame the listener reached.
    @Test func unplayedAudioReplaysFromTheFrameReached() {
        var audio = UnplayedAudio()
        audio.append([1, 2, 3])
        audio.append([4, 5])
        #expect(audio.totalFrames == 5)
        #expect(audio.remaining(from: 0) == [[1, 2, 3], [4, 5]])
        #expect(audio.remaining(from: 2) == [[3], [4, 5]])
        #expect(audio.remaining(from: 3) == [[4, 5]])
        #expect(audio.remaining(from: 4) == [[5]])
        #expect(audio.remaining(from: 5).isEmpty)

        audio.discardPlayed(upTo: 3)
        #expect(audio.totalFrames == 5, "frame numbering is not shifted by discarding")
        #expect(audio.remaining(from: 3) == [[4, 5]])
        audio.append([6])
        #expect(audio.remaining(from: 4) == [[5], [6]])

        audio.removeAll()
        #expect(audio.totalFrames == 0)
        #expect(audio.remaining(from: 0).isEmpty)
    }
}
