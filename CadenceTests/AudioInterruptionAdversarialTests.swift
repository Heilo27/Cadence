import Testing
import Foundation
import AVFoundation
import MediaPlayer
@testable import Cadence

// TASK-006 adversarial QA (Worf). Blind to the implementer's tests: each case below targets
// a way the interruption / route / lock-screen logic could be wrong that the happy path
// does not reach. Expected values are literals. Extends HDReadingSessionTests to share its
// serialization (the suite fakes one HD model folder and a set of UserDefaults keys).
//
// Needs a physical device (not provable here): a real AVAudioEngineConfigurationChange mid
// call, the rebuild's repeated/lost audio, and Bluetooth route flapping.

// MARK: - Stubs (private copies: the implementer's are file-private)

private final class QSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _synthCount = 0
    let hangPrepare: Bool
    init(hangPrepare: Bool = false) { self.hangPrepare = hangPrepare }
    var synthCount: Int { lock.withLock { _synthCount } }
    func prepare() async throws { if hangPrepare { try await Task.sleep(for: .seconds(120)) } }
    func synthesize(text: String, voice: String) async throws -> [Float] {
        lock.withLock { _synthCount += 1 }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
}

@MainActor
private final class QOutput: HDAudioOutput {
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

private final class QCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _activations = 0
    private var _deactivations = 0
    var activations: Int { lock.withLock { _activations } }
    var deactivations: Int { lock.withLock { _deactivations } }
    var control: AppleSpeechEngine.SessionControl {
        .init(activate: { [self] in lock.withLock { _activations += 1 } },
              deactivate: { [self] in lock.withLock { _deactivations += 1 } })
    }
}

@MainActor
private struct QRig {
    let synth: QSynth
    let output: QOutput
    let engine: PocketSpeechEngine
    init(hangPrepare: Bool = false) {
        synth = QSynth(hangPrepare: hangPrepare)
        output = QOutput()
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

private func qInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) -> Notification {
    var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    if type == .ended {
        info[AVAudioSessionInterruptionOptionKey] = shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0
    }
    return Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
}

private func qRoute(_ reason: AVAudioSession.RouteChangeReason) -> Notification {
    Notification(name: AVAudioSession.routeChangeNotification, object: nil,
                 userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
}

@MainActor
private func qWait(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

@MainActor
private func qAudioBegan(_ env: HDReadingSessionTests.Env) {
    env.session.appleEngine.onDidBeginAudio?()
}

/// Thread-safe recorder for the monitor tests.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AudioSessionEventMonitor.Event] = []
    private var _offMain = 0
    var events: [AudioSessionEventMonitor.Event] { lock.withLock { _events } }
    var offMainCount: Int { lock.withLock { _offMain } }
    func record(_ e: AudioSessionEventMonitor.Event, onMain: Bool) {
        lock.withLock { _events.append(e); if !onMain { _offMain += 1 } }
    }
}

// MARK: - Tests

extension HDReadingSessionTests {

    // OC-AC1-a. given: HD playing. when: began, began, ended(shouldResume). then: the output is
    // paused once and resumed once. Red if the second began re-pauses (pauseCount 2) or if the
    // flag is consumed twice and resume() runs on each ended.
    @Test func qaSecondInterruptionDuringTheFirstResumesExactlyOnce() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })

        center.post(qInterruption(.began))
        center.post(qInterruption(.began))
        #expect(rig.output.pauseCount == 1)
        #expect(!env.session.isPlaying)

        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 1)
        #expect(env.session.isPlaying)

        // A stray second "ended" (the system does send duplicates) must not resume again.
        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 1)
        #expect(rig.output.pauseCount == 1)
        #expect(env.session.hdNotice == nil)
        #expect(env.settings.lastFailure == nil)
        await env.tearDown()
    }

    // OC-AC1-b. given: playing, no interruption. when: ended(shouldResume) arrives out of the
    // blue. then: nothing is resumed (resume of a live engine would double-speak). Red if
    // `ended` resumes without the pausedByInterruption gate.
    @Test func qaStrayEndedWhilePlayingChangesNothing() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })

        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 0)
        #expect(rig.output.pauseCount == 0)
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // OC-AC1-c. given: user paused, interruption begins, user taps play DURING the interruption,
    // then ended(shouldResume). then: one resume total (the user's), not two. Red if ended
    // resumes on stale state.
    @Test func qaUserPlayDuringAnInterruptionIsNotResumedTwice() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        env.session.pause()
        center.post(qInterruption(.began))
        env.session.togglePlay()                               // user resumes mid-interruption
        #expect(rig.output.resumeCount == 1)
        #expect(env.session.isPlaying)

        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 1)
        #expect(rig.output.pauseCount == 1)
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // OC-AC1-e. given: an interruption paused playback and the listener resumed by hand, then
    // paused again on purpose. when: a later ended(shouldResume) arrives with no new began.
    // then: the listener's own pause is kept; nothing resumes. Red if the interruption flag
    // outlives the manual resume (a stale flag turns a user pause into an auto-resume).
    @Test func qaStaleInterruptionFlagNeverResumesALaterUserPause() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        center.post(qInterruption(.began))
        #expect(env.session.isPaused)
        env.session.togglePlay()                               // listener resumes by hand
        #expect(env.session.isPlaying)
        env.session.pause()                                    // and pauses again, on purpose
        #expect(env.session.isPaused)
        let resumesBefore = rig.output.resumeCount             // 1: the manual resume

        center.post(qInterruption(.ended, shouldResume: true))
        #expect(env.session.isPaused)
        #expect(!env.session.isPlaying)
        #expect(rig.output.resumeCount == resumesBefore)
        #expect(resumesBefore == 1)
        await env.tearDown()
    }

    // OC-AC1-d. given: paused by an interruption. when: the listener changes the speed (or jumps
    // chapter) before the call ends. then: ended(shouldResume) must not resume the stale buffer
    // or start playing. Red if the flag survives an engine.stop()/new buffer.
    @Test func qaNavigationDuringAnInterruptionCancelsTheAutomaticResume() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        qAudioBegan(env)
        center.post(qInterruption(.began))
        #expect(env.session.isPaused)

        env.session.setSpeechRate(1.5)
        center.post(qInterruption(.ended, shouldResume: true))
        #expect(!env.session.isPlaying)
        #expect(!env.session.isPaused)
        #expect(!env.session.appleEngine.paused)

        // Same for a chapter jump.
        env.session.play()
        qAudioBegan(env)
        center.post(qInterruption(.began))
        let before = env.session.chapterIndex
        env.session.goToChapter(before == 0 ? 1 : 0)
        center.post(qInterruption(.ended, shouldResume: true))
        #expect(!env.session.isPlaying)
        #expect(env.session.chapterIndex == (before == 0 ? 1 : 0))
        await env.tearDown()
    }

    // OC-AC1-e. given: HD preparing (hung). when: began (cancels), user taps Play (preparing
    // again), then ended(shouldResume). then: no engine resume() and still preparing. Red if
    // the cancel path leaves the resume flag armed.
    @Test func qaPlayAfterAnInterruptedPrepareIsNotHijackedByTheEnd() async throws {
        let center = NotificationCenter()
        let rig = QRig(hangPrepare: true)
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        center.post(qInterruption(.began))
        #expect(env.session.playbackPhase == .idle)
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)

        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 0)
        #expect(env.session.playbackPhase == .preparingVoice)
        #expect(env.session.hdNotice == nil)
        await env.tearDown()
    }

    // OC-AC1-f. given: Apple synthesizing (not yet audible). when: began, then the voice
    // reports "audio began" late. then: phase stays idle (no phantom playing state).
    // Red if onBegin loses its isPlaying guard.
    @Test func qaLateAudioBeganAfterAnInterruptionDoesNotRestoreThePlayingPhase() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)
        center.post(qInterruption(.began))
        #expect(env.session.playbackPhase == .idle)
        #expect(!env.session.isPlaying)

        qAudioBegan(env)
        #expect(env.session.playbackPhase == .idle)
        #expect(!env.session.isPlaying)
        await env.tearDown()
    }

    // OC-AC1-g. given: HD playing. when: repeated interruption cycles, some without shouldResume.
    // then: never a failure record, and the next play is HD again. Red if any interruption path
    // sets hdFellBack / lastFailure.
    @Test func qaRepeatedInterruptionsNeverRecordAnHDFailure() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })

        for i in 0..<4 {
            center.post(qInterruption(.began))
            center.post(qInterruption(.ended, shouldResume: i % 2 == 0))
            if !env.session.isPlaying { env.session.togglePlay() }
        }
        #expect(rig.output.pauseCount == 4)
        #expect(rig.output.resumeCount == 4)
        #expect(env.session.hdNotice == nil)
        #expect(env.settings.lastFailure == nil)
        #expect(env.settings.autoDisabledReason == nil)

        env.session.pause()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        await env.tearDown()
    }

    // OC-AC2-a. given: Apple playing. when: route events other than oldDeviceUnavailable.
    // then: all ignored. Boundary: every other documented reason.
    @Test func qaOnlyAnUnavailableOldDeviceStopsNarration() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        env.session.play()
        qAudioBegan(env)
        let reasons: [AVAudioSession.RouteChangeReason] = [
            .unknown, .newDeviceAvailable, .categoryChange, .override, .wakeFromSleep,
            .noSuitableRouteForCategory, .routeConfigurationChange,
        ]
        for r in reasons { center.post(qRoute(r)) }
        #expect(env.session.isPlaying)
        #expect(!env.session.appleEngine.paused)

        center.post(qRoute(.oldDeviceUnavailable))
        #expect(!env.session.isPlaying)
        #expect(env.session.appleEngine.paused)
        await env.tearDown()
    }

    // OC-AC2-b. given: nothing playing. when: oldDeviceUnavailable. then: stays idle, not
    // "paused" (a later Play must start, not resume). Red if routeLost lacks the isPlaying guard.
    @Test func qaRouteLossWhileIdleDoesNotMarkThePlayerPaused() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        try await env.loadAndPickBigChapter()
        center.post(qRoute(.oldDeviceUnavailable))
        #expect(!env.session.isPaused)
        #expect(!env.session.isPlaying)
        #expect(env.session.playbackPhase == .idle)
        await env.tearDown()
    }

    // OC-AC2-c. given: user-paused, then the headphones come out. when: ended(shouldResume) from
    // an unrelated call. then: stays paused (route loss never auto-plays).
    @Test func qaRouteLossWhileUserPausedThenCallEndStaysPaused() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        env.session.pause()
        center.post(qRoute(.oldDeviceUnavailable))
        center.post(qInterruption(.began))
        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 0)
        #expect(rig.output.pauseCount == 1, "the user's pause is the only pause")
        #expect(!env.session.isPlaying)
        await env.tearDown()
    }

    // OC-AC3-a. given: HD playing, then it fails. when: the output errors. then: Apple takes over
    // and the Apple engine activates the session (it never activated it itself before).
    @Test func qaAppleActivatesTheSessionAfterAnHDFailureFallback() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        let calls = QCalls()
        env.session.appleEngine.sessionControl = calls.control
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        let before = calls.activations

        rig.output.onError?("simulated engine failure")
        #expect(await qWait { env.session.hdNotice != nil })
        #expect(env.session.playbackPhase == .synthesizing)
        #expect(env.session.isPlaying)
        #expect(calls.activations == before + 1)
        await env.tearDown()
    }

    // OC-AC3-b. given: Apple played, stopAudio (reader closed). when: playing again (reader
    // reopened with the same session object). then: activation count rises by one; deactivation
    // happened exactly once. Red if speak() stops activating.
    @Test func qaAppleReactivatesAfterStopAudio() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let calls = QCalls()
        env.session.appleEngine.sessionControl = calls.control
        try await env.loadAndPickBigChapter()
        env.session.play()
        qAudioBegan(env)
        let activations = calls.activations
        let deactivations = calls.deactivations

        env.session.stopAudio()
        #expect(calls.deactivations == deactivations + 1)
        #expect(!env.session.isPlaying)

        env.session.play()
        #expect(calls.activations == activations + 1)
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // OC-AC3-c. given: Apple is current and no HD engine was ever built. when: deleteHDVoice.
    // then: nothing deactivates, playback continues. Boundary: nil hdEngine.
    @Test func qaDeletingTheHDVoiceWithNoEngineBuiltLeavesAppleSpeaking() async throws {
        let env = try Env(installModels: true, enabled: false)
        let calls = QCalls()
        env.session.appleEngine.sessionControl = calls.control
        try await env.loadAndPickBigChapter()
        env.session.play()
        qAudioBegan(env)
        let run = env.session.appleEngine.runID

        env.session.deleteHDVoice()
        #expect(calls.deactivations == 0)
        #expect(env.session.isPlaying)
        #expect(env.session.appleEngine.runID == run, "Apple kept speaking, not restarted")
        await env.tearDown()
    }

    // OC-AC3-d. given: HD paused by an interruption. when: the voice is deleted, then the call
    // ends. then: no HD fallback notice, not playing, no resume on the dead engine.
    @Test func qaDeletingTheHDVoiceWhilePausedByAnInterruptionDoesNotAutoPlayLater() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        center.post(qInterruption(.began))

        env.session.deleteHDVoice()
        center.post(qInterruption(.ended, shouldResume: true))
        #expect(rig.output.resumeCount == 0)
        #expect(!env.session.isPlaying)
        #expect(env.session.hdNotice == nil)
        #expect(env.settings.lastFailure == nil)
        await env.tearDown()
    }

    // OC-AC4-a. given: HD preparing (hung). when: lock-screen Pause, then lock-screen Play.
    // then: Pause cancels, Play starts a FRESH prepare (not a resume of nothing).
    @Test func qaLockScreenPauseWhilePreparingCancelsAndPlayStartsFresh() async throws {
        let rig = QRig(hangPrepare: true)
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)

        env.session.remotePause()
        #expect(env.session.playbackPhase == .idle)
        #expect(!env.session.isPlaying)
        #expect(!env.session.isPaused)

        env.session.remotePlay()
        #expect(env.session.playbackPhase == .preparingVoice)
        #expect(env.session.isPlaying)
        #expect(rig.output.resumeCount == 0)
        await env.tearDown()
    }

    // OC-AC4-b. given: HD playing. when: two lock-screen Pauses then two Plays. then: one pause
    // and one resume reach the output. Red if the second command is not idempotent.
    @Test func qaDuplicateRemoteCommandsAreIdempotent() async throws {
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })

        env.session.remotePause()
        env.session.remotePause()
        #expect(rig.output.pauseCount == 1)
        env.session.remotePlay()
        env.session.remotePlay()
        #expect(rig.output.resumeCount == 1)
        #expect(env.session.isPlaying)
        #expect(env.session.playbackPhase == .playing)
        await env.tearDown()
    }

    // OC-AC4-c. given: Apple. when: the play/pause toggle runs idle -> playing -> paused ->
    // playing. then: UI state (isPlaying / phase) and the engine agree at every step; the
    // second toggle-play is a resume (same runID).
    @Test func qaToggleKeepsUIAndEngineInStep() async throws {
        let env = try Env(installModels: false, enabled: nil)
        try await env.loadAndPickBigChapter()
        env.session.togglePlay()
        qAudioBegan(env)
        #expect(env.session.isPlaying)
        #expect(env.session.playbackPhase == .playing)
        let run = env.session.appleEngine.runID

        env.session.togglePlay()
        #expect(!env.session.isPlaying)
        #expect(env.session.isPaused)
        #expect(env.session.appleEngine.paused)

        env.session.togglePlay()
        #expect(env.session.isPlaying)
        #expect(!env.session.isPaused)
        #expect(!env.session.appleEngine.paused)
        #expect(env.session.appleEngine.runID == run)
        await env.tearDown()
    }

    // OC-AC4-d. given: playing. when: pause() called twice. then: second is a no-op on the
    // engine. Red if the isPlaying guard is dropped from pause().
    @Test func qaPausingTwiceReachesTheOutputOnce() async throws {
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        env.session.pause()
        env.session.pause()
        #expect(rig.output.pauseCount == 1)
        #expect(env.session.isPaused)
        await env.tearDown()
    }

    // OC-AC5-a. given: a chapter that is NOT the last finishes while playing. then: it advances
    // by exactly one, the session stays active, nothing is deactivated, the book stays claimed.
    // Negative twin of the end-of-book test; red if every chapter end tears the session down.
    @Test func qaMidBookChapterEndDoesNotReleaseTheSession() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let calls = QCalls()
        env.session.appleEngine.sessionControl = calls.control
        try await env.loadAndPickBigChapter()
        try #require(env.session.chapterIndex + 1 < env.session.chapterCount, "need a non-last chapter")
        env.session.play()
        let chapter = env.session.chapterIndex
        let deactivations = calls.deactivations

        env.session.appleEngine.onFinishChapter?()
        #expect(env.session.chapterIndex == chapter + 1)
        #expect(env.session.isPlaying)
        #expect(calls.deactivations == deactivations)
        #expect(env.library.prosodyPass.activeReadingBookID == env.session.book.id)
        await env.tearDown()
    }

    // OC-AC5-b. given: the last chapter ends while the HD voice is current. then: the HD output
    // (not only Apple) is deactivated exactly once and nothing keeps "playing".
    @Test func qaEndOfBookOnHDReleasesTheHDOutputSession() async throws {
        let center = NotificationCenter()
        let rig = QRig()
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.goToChapter(env.session.chapterCount - 1)
        env.session.play()
        #expect(await qWait { env.session.playbackPhase == .playing })
        let before = rig.output.deactivateCount

        rig.engine.onFinishChapter?()
        #expect(!env.session.isPlaying)
        #expect(env.session.playbackPhase == .idle)
        #expect(rig.output.deactivateCount == before + 1)
        #expect(env.library.prosodyPass.activeReadingBookID == nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        await env.tearDown()
    }

    // OC-AC5-c / TASK-001 regression. given: reading. then: play claims the book, pause keeps
    // the claim (the narration pass must keep yielding), stopAudio releases it.
    @Test func qaActiveBookClaimFollowsPlayPauseAndClose() async throws {
        let env = try Env(installModels: false, enabled: nil)
        try await env.loadAndPickBigChapter()
        #expect(env.library.prosodyPass.activeReadingBookID == env.session.book.id, "opening the reader claims the book")
        env.session.play()
        #expect(env.library.prosodyPass.activeReadingBookID == env.session.book.id)
        qAudioBegan(env)
        env.session.pause()
        #expect(env.library.prosodyPass.activeReadingBookID == env.session.book.id)
        env.session.stopAudio()
        #expect(env.library.prosodyPass.activeReadingBookID == nil)
        await env.tearDown()
    }

    // OC-AC7-a. The monitor delivers on the main thread even when the system posts from a
    // background thread, and delivers every event (none dropped, none duplicated).
    @Test func qaMonitorDeliversBackgroundPostsOnTheMainThread() async throws {
        let center = NotificationCenter()
        let monitor = AudioSessionEventMonitor(center: center)
        let log = EventLog()
        monitor.onEvent = { log.record($0, onMain: Thread.isMainThread) }

        await Task.detached {
            center.post(qInterruption(.began))
            center.post(qInterruption(.ended, shouldResume: true))
            center.post(qRoute(.oldDeviceUnavailable))
            center.post(qRoute(.newDeviceAvailable))     // ignored
        }.value
        #expect(await qWait { log.events.count == 3 })
        #expect(log.events == [.interruptionBegan, .interruptionEnded(shouldResume: true), .routeLost])
        #expect(log.offMainCount == 0)
        withExtendedLifetime(monitor) {}
    }

    // OC-AC7-b. Lifetime: a released monitor is freed while its NotificationCenter lives (no
    // retain cycle through the observer closures), and nothing is delivered afterwards. Red if
    // the observer closure captures self strongly (the center keeps it alive). Token removal in
    // deinit is NOT observable here (the weak capture already stops delivery), so a missing
    // removeObserver is only caught by code review.
    @Test func qaMonitorIsFreedAndStopsListeningWhenReleased() async throws {
        let center = NotificationCenter()
        let log = EventLog()
        weak var weakMonitor: AudioSessionEventMonitor?
        do {
            let monitor = AudioSessionEventMonitor(center: center)
            monitor.onEvent = { log.record($0, onMain: Thread.isMainThread) }
            weakMonitor = monitor
            center.post(qInterruption(.began))
            #expect(log.events == [.interruptionBegan])
        }
        #expect(weakMonitor == nil)
        center.post(qInterruption(.began))
        center.post(qRoute(.oldDeviceUnavailable))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(log.events == [.interruptionBegan], "nothing delivered after release")
    }

    // OC-AC7-c. Lifetime of the whole session: observers, remote commands and engines must
    // not keep a closed reader alive. Red if the session is retained by the monitor, the
    // engines' callbacks or the Now Playing wiring.
    @Test func qaReadingSessionIsReleasedAfterTheReaderCloses() async throws {
        let center = NotificationCenter()
        weak var weakSession: ReadingSession?
        do {
            let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
            try await env.loadAndPickBigChapter()
            env.session.play()
            qAudioBegan(env)
            weakSession = env.session
            await env.tearDown()
        }
        let freed = await qWait { weakSession == nil }
        #expect(freed)
        // After release, a posted interruption must be harmless.
        center.post(qInterruption(.began))
        center.post(qRoute(.oldDeviceUnavailable))
    }

    // OC-AC1-h. Translation boundaries: every malformed notification is ignored, never a crash.
    @Test func qaMalformedSystemNotificationsAreIgnored() {
        typealias M = AudioSessionEventMonitor
        // no userInfo / empty userInfo
        #expect(M.event(from: Notification(name: AVAudioSession.interruptionNotification)) == nil)
        #expect(M.event(from: Notification(name: AVAudioSession.routeChangeNotification)) == nil)
        #expect(M.event(from: Notification(name: AVAudioSession.interruptionNotification, userInfo: [:])) == nil)
        // unknown raw type
        let unknown = Notification(name: AVAudioSession.interruptionNotification,
                                   userInfo: [AVAudioSessionInterruptionTypeKey: UInt(99)])
        #expect(M.event(from: unknown) == nil)
        // wrong value type
        let wrongType = Notification(name: AVAudioSession.interruptionNotification,
                                     userInfo: [AVAudioSessionInterruptionTypeKey: "began"])
        #expect(M.event(from: wrongType) == nil)
        let unknownRoute = Notification(name: AVAudioSession.routeChangeNotification,
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: UInt(9999)])
        #expect(M.event(from: unknownRoute) == nil)
        // ended with the options key missing means "do not resume"
        let noOptions = Notification(name: AVAudioSession.interruptionNotification,
                                     userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        #expect(M.event(from: noOptions) == .interruptionEnded(shouldResume: false))
        // other options bits without shouldResume
        let otherBits = Notification(name: AVAudioSession.interruptionNotification,
                                     userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                                                AVAudioSessionInterruptionOptionKey: UInt(0xFE)])
        #expect(M.event(from: otherBits) == .interruptionEnded(shouldResume: false))
    }

    // OC-AC2-d. UnplayedAudio, exhaustively: for every played-frame offset in 0...(total+2), the
    // concatenation of remaining(from:) equals the flat source from that offset. This is the
    // no-lost-and-no-repeated-audio property of the engine rebuild, at the data layer.
    @Test func qaUnplayedAudioReplayIsExactAtEveryOffset() {
        var audio = UnplayedAudio()
        let flat: [Float] = (1...12).map(Float.init)
        audio.append(Array(flat[0..<3]))
        audio.append(Array(flat[3..<7]))
        audio.append(Array(flat[7..<12]))
        #expect(audio.totalFrames == 12)

        for played in 0...14 {
            let joined = audio.remaining(from: played).flatMap { $0 }
            let expected = played >= 12 ? [] : Array(flat[played...])
            #expect(joined == expected, "offset \(played)")
        }

        // Discarding never changes what a later offset replays.
        audio.discardPlayed(upTo: 7)
        for played in 7...14 {
            let joined = audio.remaining(from: played).flatMap { $0 }
            let expected = played >= 12 ? [] : Array(flat[played...])
            #expect(joined == expected, "after discard, offset \(played)")
        }
        #expect(audio.totalFrames == 12)

        // Empty chunks are harmless and a reset starts numbering again.
        audio.append([])
        #expect(audio.totalFrames == 12)
        audio.removeAll()
        #expect(audio.totalFrames == 0)
        audio.append([9])
        #expect(audio.remaining(from: 0) == [[9]])
    }
}

// MARK: - TASK-006 re-verification: the playback bar can cancel the interruption-retry loop

@MainActor
private final class QBusyOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var playedFrames: Int { 0 }
    private(set) var prepareAttempts = 0
    var refuse = true
    func prepare(sampleRate: Double) throws {
        prepareAttempts += 1
        if refuse {
            throw NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.isBusy.rawValue)
        }
    }
    func enqueue(_ samples: [Float]) {}
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() {}
    func deactivateAudioSession() {}
}

extension HDReadingSessionTests {

    // OC-RV-6. given: HD prepare refused by the system (a call is up) and retrying. when: the
    // lock-screen Pause arrives mid-retry. then: the session returns to idle, no failure is
    // recorded (no fall back to Apple), and the loop makes no further prepare attempt after the cancel.
    // Red if cancelPrepare() does not stop the engine's retry loop (attempts keep climbing) or if
    // the loop surfaces the cancel as a failure.
    @Test func qaThePlaybackBarCancelsAPrepareStuckBehindAnInterruption() async throws {
        let synth = QSynth()
        let output = QBusyOutput()
        var c = PocketSpeechEngine.Configuration()
        c.prepareTimeout = 120
        c.synthTimeout = 10
        c.alignTimeout = 0.15
        c.tick = .milliseconds(5)
        c.backPressurePoll = .milliseconds(10)
        c.interruptionRetry = .milliseconds(10)
        let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: output, configuration: c)
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qWait { output.prepareAttempts >= 3 })
        #expect(env.session.playbackPhase == .preparingVoice, "still preparing, not failed over")

        env.session.remotePause()
        #expect(env.session.playbackPhase == .idle)
        #expect(!env.session.isPlaying)
        let attempts = output.prepareAttempts
        try? await Task.sleep(for: .milliseconds(200))
        #expect(output.prepareAttempts == attempts, "the loop must be dead after the cancel")
        #expect(synth.synthCount == 0, "nothing synthesized while the system held the audio")
        #expect(env.settings.lastFailure == nil)
        await env.tearDown()
    }
}
