import Testing
import Foundation
import AVFoundation
import FluidAudio
@testable import Cadence

// TASK-014 blind QA (Worf). Written from the ticket ACs and docs/FRD-narration.md NAR-5, not from
// the implementer's tests. Every test names the production change that turns it red.
//
// What this suite CAN show: the keep-alive is held only while narration is playing, is released on
// pause / stop / end of book / interruption / route loss / cancelled prepare, is never double-started
// or leaked across rapid transport churn, does not depend on the prosody enricher, and the trace
// log stays under its cap and carries no book text.
// What it CANNOT show: that iOS keeps a locked phone's process alive because a silent engine runs.
// That needs a locked physical device (AC1 root cause, AC2 ten-minute run).
//
// Fakes: `QAFakeBackend` stands in for the AVAudioEngine so no test touches audio hardware (an
// AVAudioEngine start on the simulator can block the main thread in the audio daemon).

// MARK: - Fakes and helpers

@MainActor
private final class QAFakeBackend: NarrationKeepAliveBackend {
    private(set) var starts = 0
    private(set) var stops = 0
    /// `start()` called while the backend already reports running: the keep-alive double-started.
    private(set) var doubleStarts = 0
    var failNextStart = false
    private(set) var isRunning = false
    let source = NSObject()
    var configurationChangeSource: AnyObject { source }

    struct Refused: Error {}
    func start() throws {
        if failNextStart { failNextStart = false; throw Refused() }
        if isRunning { doubleStarts += 1 }
        starts += 1
        isRunning = true
    }
    func stop() { stops += 1; isRunning = false }
    /// What the system does on a route change or interruption: stops the engine under us.
    func systemStopsEngine() { isRunning = false }
}

@MainActor
private func qaPostConfigurationChange(_ center: NotificationCenter, from source: AnyObject) {
    center.post(name: .AVAudioEngineConfigurationChange, object: source)
}

/// Polls the main actor until `condition` holds (the observer hops through `OperationQueue.main`).
@MainActor
private func qaWait(_ timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

/// Lets queued main-queue work run, for assertions that something did NOT happen.
@MainActor
private func qaSettle() async { try? await Task.sleep(for: .milliseconds(120)) }

@MainActor
private func qaEngine() -> (engine: AppleSpeechEngine, backend: QAFakeBackend) {
    let backend = QAFakeBackend()
    let engine = AppleSpeechEngine()
    engine.sessionControl = .init(activate: {}, deactivate: {})
    engine.keepAlive = NarrationKeepAlive(backend: backend, center: NotificationCenter())
    return (engine, backend)
}

private let qaText = "The captain walked slowly across the quiet deck. The sea was calm and grey. "
    + "Nobody spoke for a long while. Then the first bell rang out over the water. "
    + "She turned and looked back at the harbour lights fading behind them."

@MainActor
private func qaSpeak(_ engine: AppleSpeechEngine, text: String = qaText) {
    engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1, gender: .female)
}

private func qaInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) -> Notification {
    var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    if type == .ended {
        info[AVAudioSessionInterruptionOptionKey] = shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0
    }
    return Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
}

private func qaRouteChange(_ reason: AVAudioSession.RouteChangeReason) -> Notification {
    Notification(name: AVAudioSession.routeChangeNotification, object: nil,
                 userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
}

private func qaTraceURL() throws -> URL {
    try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)
        .appendingPathComponent("narration-trace.log")
}

private func qaTraceText() -> String {
    guard let url = try? qaTraceURL(), let data = try? Data(contentsOf: url) else { return "" }
    return String(decoding: data, as: UTF8.self)
}

/// Every `window`-word run of `text` (stepping `stride` words) that appears verbatim in `trace`.
private func qaLeakedWindows(of text: String, in trace: String, window: Int = 4, stride: Int = 3) -> [String] {
    let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
    guard words.count >= window else { return [] }
    var leaked: [String] = []
    var i = 0
    while i + window <= words.count {
        let run = words[i..<(i + window)].joined(separator: " ")
        if trace.contains(run) { leaked.append(run) }
        i += stride
    }
    return leaked
}

/// Arms a session's Apple engine with a fake keep-alive backend and a no-op audio session.
@MainActor
private func qaArm(_ env: HDReadingSessionTests.Env) -> QAFakeBackend {
    let backend = QAFakeBackend()
    env.session.appleEngine.sessionControl = .init(activate: {}, deactivate: {})
    env.session.appleEngine.keepAlive = NarrationKeepAlive(backend: backend, center: NotificationCenter())
    return backend
}

private final class QASynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] {
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
}

// MARK: - The keep-alive state machine (own fake backend)

@MainActor
struct QATask014KeepAliveTests {

    // OC-014-NOT-AT-INIT. Given a fresh keep-alive; when nothing has been asked of it; then no
    // audio I/O is running. Red if init (or the first config-change) starts the backend.
    @Test func constructionStartsNothingAndEndOnAFreshInstanceIsANoOp() {
        let backend = QAFakeBackend()
        let keepAlive = NarrationKeepAlive(backend: backend, center: NotificationCenter())
        #expect(!keepAlive.isWanted)
        #expect(!backend.isRunning)
        #expect(backend.starts == 0)
        keepAlive.end()                                  // boundary: end with no begin
        #expect(backend.stops == 0, "end() on an idle instance must not poke the backend")
        #expect(!keepAlive.isWanted)
    }

    // OC-014-RAPID. Given 50 rapid play/pause cycles; when each begin/end lands; then running always
    // equals wanted, never double-started, nothing left running. Red if end() skips backend.stop(),
    // or begin() drops its `!backend.isRunning` guard.
    @Test func fiftyRapidBeginEndCyclesNeverDoubleStartOrLeak() {
        let backend = QAFakeBackend()
        let keepAlive = NarrationKeepAlive(backend: backend, center: NotificationCenter())
        for cycle in 1...50 {
            keepAlive.begin()
            #expect(backend.isRunning, "cycle \(cycle): begin must run the backend")
            keepAlive.begin()                            // a redundant begin in the same cycle
            keepAlive.end()
            #expect(!backend.isRunning, "cycle \(cycle): end must stop the backend")
            #expect(!keepAlive.isWanted)
        }
        #expect(backend.starts == 50)
        #expect(backend.stops == 50)
        #expect(backend.doubleStarts == 0)
    }

    // OC-014-NO-RESTART-AFTER-END. Given narration ended and the system then reports a configuration
    // change; when the notification arrives; then the engine is NOT restarted (the app could not
    // suspend if it were). A control proves the observer works while wanted. Red if the
    // configuration-change handler restarts without checking isWanted.
    @Test func configurationChangeAfterEndDoesNotRestartButDoesWhileWanted() async {
        let backend = QAFakeBackend()
        let center = NotificationCenter()
        let keepAlive = NarrationKeepAlive(backend: backend, center: center)
        keepAlive.begin()
        keepAlive.end()
        #expect(!backend.isRunning)

        qaPostConfigurationChange(center, from: backend.source)
        await qaSettle()
        #expect(!backend.isRunning, "a config change after end() must leave the engine stopped")
        #expect(backend.starts == 1)

        // control: the same notification while wanted does restart
        keepAlive.begin()
        backend.systemStopsEngine()
        qaPostConfigurationChange(center, from: backend.source)
        #expect(await qaWait { backend.isRunning })
        #expect(backend.starts == 3)
    }

    // OC-014-SOURCE. Given another engine's configuration change; when it is posted; then ours is not
    // restarted. Red if the observer is registered with object: nil.
    @Test func aForeignEnginesConfigurationChangeIsIgnored() async {
        let backend = QAFakeBackend()
        let center = NotificationCenter()
        let keepAlive = NarrationKeepAlive(backend: backend, center: center)
        keepAlive.begin()
        backend.systemStopsEngine()
        qaPostConfigurationChange(center, from: NSObject())
        await qaSettle()
        #expect(!backend.isRunning)
        #expect(backend.starts == 1)

        qaPostConfigurationChange(center, from: backend.source)         // control: the right source
        #expect(await qaWait { backend.isRunning })
        #expect(backend.starts == 2)
    }

    // OC-014-RESTART-ONCE. Given the system stopped the engine while narration still wants it; when the
    // change fires (twice, the second after the restart); then exactly one restart, no double-start.
    // Red if the restart path drops the isRunning guard.
    @Test func wantedConfigurationChangeRestartsExactlyOnce() async {
        let backend = QAFakeBackend()
        let center = NotificationCenter()
        let keepAlive = NarrationKeepAlive(backend: backend, center: center)
        keepAlive.begin()
        backend.systemStopsEngine()
        qaPostConfigurationChange(center, from: backend.source)
        #expect(await qaWait { backend.isRunning })
        #expect(backend.starts == 2)

        qaPostConfigurationChange(center, from: backend.source)         // already running again
        await qaSettle()
        #expect(backend.starts == 2)
        #expect(backend.doubleStarts == 0)
        #expect(keepAlive.isWanted)
    }

    // OC-014-FAIL-SOFT. Given the engine refuses to start; when begin() runs; then no crash, still
    // wanted, and the next begin() retries and succeeds. Red if a failed start clears isWanted or the
    // error propagates.
    @Test func aFailedStartIsNonFatalAndTheNextBeginRetries() {
        let backend = QAFakeBackend()
        backend.failNextStart = true
        let keepAlive = NarrationKeepAlive(backend: backend, center: NotificationCenter())
        keepAlive.begin()
        #expect(!backend.isRunning)
        #expect(backend.starts == 0)
        #expect(keepAlive.isWanted, "narration still wants it; only the start failed")

        keepAlive.begin()                                                // e.g. resume()
        #expect(backend.isRunning)
        #expect(backend.starts == 1)
        keepAlive.end()
        #expect(!backend.isRunning)
    }

    // OC-014-END-AFTER-FAIL. Given a failed start; when narration ends; then wanted clears so a later
    // config change cannot restart it. Red if end() guards on backend.isRunning only.
    @Test func endAfterAFailedStartClearsWantedSoNothingRestartsLater() async {
        let backend = QAFakeBackend()
        let center = NotificationCenter()
        backend.failNextStart = true
        let keepAlive = NarrationKeepAlive(backend: backend, center: center)
        keepAlive.begin()
        keepAlive.end()
        #expect(!keepAlive.isWanted)
        qaPostConfigurationChange(center, from: backend.source)
        await qaSettle()
        #expect(!backend.isRunning)
        #expect(backend.starts == 0)
    }

    // OC-014-DEALLOC. Given the keep-alive is released while the engine is "stopped under it"; when a
    // configuration change then fires; then nothing crashes and nothing restarts. Red if the observer
    // captures self strongly (the instance would survive and restart) or is not removed.
    @Test func aReleasedKeepAliveIgnoresLaterConfigurationChanges() async {
        let backend = QAFakeBackend()
        let center = NotificationCenter()
        weak var weakKeepAlive: NarrationKeepAlive?
        do {
            let keepAlive = NarrationKeepAlive(backend: backend, center: center)
            weakKeepAlive = keepAlive
            keepAlive.begin()
        }
        #expect(weakKeepAlive == nil, "the observer must not keep the keep-alive alive")
        backend.systemStopsEngine()
        qaPostConfigurationChange(center, from: backend.source)
        await qaSettle()
        #expect(backend.starts == 1)
        #expect(!backend.isRunning)
    }
}

// MARK: - AppleSpeechEngine wiring (fake keep-alive backend, real engine)

@MainActor
struct QATask014AppleEngineWiringTests {

    // OC-014-NO-PROSODY. Given an Apple engine with no prosody enricher at all; when it speaks; then
    // the keep-alive runs. Red if begin() is made conditional on the enricher / prosody pass.
    @Test func speakingKeepsTheProcessAliveWithoutAnyProsodyEnricher() throws {
        let (engine, backend) = qaEngine()
        engine.enricher = nil
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil, "simulator has no system voice")
        qaSpeak(engine)
        #expect(backend.isRunning)
        #expect(backend.starts == 1)
        engine.stop()
        #expect(!backend.isRunning)
    }

    // OC-014-EMPTY. Given empty text; when speak() runs; then the keep-alive is never started (nothing
    // is playing). Red if begin() moves above the empty-sentences guard.
    @Test func speakingNothingNeverStartsTheKeepAlive() {
        let (engine, backend) = qaEngine()
        qaSpeak(engine, text: "")
        #expect(backend.starts == 0)
        #expect(!backend.isRunning)
        qaSpeak(engine, text: "   \n  ")
        #expect(backend.starts == 0)
    }

    // OC-014-PAUSE-RESUME. Given narration playing; when paused then resumed; then I/O is released on
    // pause and retaken on resume, once each. Red if pause() drops keepAlive.end() or resume()
    // drops keepAlive.begin().
    @Test func pauseReleasesAndResumeRetakesTheOutput() throws {
        let (engine, backend) = qaEngine()
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        qaSpeak(engine)
        #expect(backend.isRunning)
        engine.pause()
        #expect(!backend.isRunning, "paused narration must let the app suspend")
        #expect(backend.stops == 1)
        engine.resume()
        #expect(backend.isRunning)
        #expect(backend.starts == 2)
        #expect(backend.doubleStarts == 0)
        engine.stop()
    }

    // OC-014-STOP-DEACTIVATE. Given narration playing; when stop() / deactivateAudioSession() runs; then
    // released. Red if either drops its keepAlive.end().
    @Test func stopAndDeactivateEachReleaseTheOutput() throws {
        let (engine, backend) = qaEngine()
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        qaSpeak(engine)
        engine.stop()
        #expect(!backend.isRunning)

        qaSpeak(engine)
        #expect(backend.isRunning)
        engine.deactivateAudioSession()
        #expect(!backend.isRunning)
        #expect(backend.starts == 2)
        #expect(backend.stops == 2)
    }

    // OC-014-GAPLESS. Given narration playing; when speak() is called again 5 times (what a chapter
    // advance / seek does); then one start total, never released in between. Red if speak() calls
    // stop() (which ends the keep-alive) instead of resetQueue().
    @Test func repeatedSpeakKeepsOneStartAndNeverReleases() throws {
        let (engine, backend) = qaEngine()
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        for _ in 0..<5 { qaSpeak(engine) }
        #expect(backend.starts == 1)
        #expect(backend.stops == 0)
        #expect(backend.doubleStarts == 0)
        #expect(backend.isRunning)
        engine.stop()
    }

    // FINDING QA-014-m1 (Minor). speak()'s comment says the keep-alive also ends "below if there is
    // nothing to speak", but the empty-sentences path returns without ending it. Desired behavior is
    // asserted inside withKnownIssue: this stays green while the defect exists and goes red (telling
    // you to delete the wrapper) once it is fixed.
    @Test func speakingNothingAfterSpeakingShouldReleaseTheKeepAlive() throws {
        let (engine, backend) = qaEngine()
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        qaSpeak(engine)
        #expect(backend.isRunning)
        qaSpeak(engine, text: "")
        withKnownIssue("QA-014-m1: empty-sentences path in speak() never calls keepAlive.end()") {
            #expect(!backend.isRunning, "nothing is playing, so nothing should hold the process awake")
        }
        engine.stop()
    }

    // FINDING QA-014-m2 (Minor, unreachable through ReadingSession because isPaused guards it).
    // resume() after stop() begins the keep-alive with nothing queued and nothing to end it.
    @Test func resumeAfterStopShouldNotHoldTheProcessAwakeWithNothingQueued() throws {
        let (engine, backend) = qaEngine()
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        qaSpeak(engine)
        engine.stop()
        engine.resume()
        withKnownIssue("QA-014-m2: resume() begins the keep-alive without checking anything is queued") {
            #expect(!backend.isRunning)
        }
        engine.stop()
    }
}

// MARK: - Session-level policy (real ReadingSession, real Apple engine, fake backend)

extension HDReadingSessionTests {

    // OC-014-IDLE. Given a loaded session that was never played; when the lock-screen / UI send
    // pause, remotePause, stop; then the keep-alive never starts. Red if any of those paths calls begin().
    @Test func qa014AnIdleSessionNeverStartsTheKeepAlive() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.pause()
        env.session.remotePause()
        env.session.stopAudio()
        #expect(backend.starts == 0)
        #expect(!backend.isRunning)
        await env.tearDown()
    }

    // OC-014-PLAY-PAUSE. Given Play; when paused and played again; then held only while playing.
    // Red if session.pause() stops reaching the engine's pause, or play() stops reaching speak().
    @Test func qa014PlayHoldsPauseReleasesPlayRetakes() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        #expect(!backend.isRunning)
        env.session.play()
        #expect(backend.isRunning)
        env.session.pause()
        #expect(!backend.isRunning)
        env.session.play()
        #expect(backend.isRunning)
        #expect(backend.starts == 2)
        #expect(backend.doubleStarts == 0)
        await env.tearDown()
    }

    // OC-014-REMOTE. Given the lock-screen Pause/Play and a prepare cancelled before audio; then the
    // keep-alive follows. Red if cancelPrepare() stops calling engine.stop() (the keep-alive starts
    // in speak(), before any audio, so a cancelled prepare is the easy leak).
    @Test func qa014LockScreenPausePlayAndACancelledPrepareReleaseCorrectly() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()

        env.session.play()
        #expect(env.session.playbackPhase.isPreparing)
        env.session.remotePause()                          // cancels the prepare
        #expect(!backend.isRunning, "a cancelled prepare must not leave the process held awake")
        #expect(!env.session.isPlaying)

        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        env.session.remotePause()
        #expect(!backend.isRunning)
        env.session.remotePlay()                           // resume path (isPaused)
        #expect(backend.isRunning)
        #expect(backend.starts == 3)
        env.session.remotePlay()                           // already playing: no-op
        #expect(backend.starts == 3)
        #expect(backend.doubleStarts == 0)
        await env.tearDown()
    }

    // OC-014-INTERRUPT. Given a call interrupts; when it ends with / without shouldResume; then released
    // on began, retaken only with shouldResume. Red if the interruption path stops pausing the engine.
    @Test func qa014InterruptionReleasesAndOnlyShouldResumeRetakes() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        #expect(backend.isRunning)

        center.post(qaInterruption(.began))
        #expect(!backend.isRunning)
        center.post(qaInterruption(.ended, shouldResume: true))
        #expect(backend.isRunning)
        #expect(backend.starts == 2)

        center.post(qaInterruption(.began))
        #expect(!backend.isRunning)
        center.post(qaInterruption(.ended, shouldResume: false))
        #expect(!backend.isRunning, "no shouldResume: stay released so the app can suspend")
        #expect(backend.starts == 2)
        await env.tearDown()
    }

    // OC-014-ROUTE. Given headphones unplugged; then released, and a later interruption-ended with
    // shouldResume does not retake. Red if routeLost stops pausing or re-arms the resume flag.
    @Test func qa014RouteLossReleasesAndNeverRetakes() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        center.post(qaRouteChange(.oldDeviceUnavailable))
        #expect(!backend.isRunning)
        center.post(qaInterruption(.ended, shouldResume: true))
        #expect(!backend.isRunning)
        #expect(backend.starts == 1)
        await env.tearDown()
    }

    // OC-014-CHAPTER-ADVANCE. Given the engine finishes a non-final chapter; when the session advances
    // and speaks the next; then the keep-alive is never released in between (no suspend window).
    // Red if speak() uses stop() or the advance calls engine.stop().
    @Test func qa014NaturalChapterAdvanceNeverDropsTheKeepAlive() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        try #require(env.session.chapterCount >= 3)
        env.session.play()
        let chapter = env.session.chapterIndex
        env.session.appleEngine.onDidBeginAudio?()
        env.session.appleEngine.onFinishChapter?()
        #expect(env.session.chapterIndex == chapter + 1)
        #expect(env.session.isPlaying)
        #expect(backend.isRunning)
        #expect(backend.stops == 0, "gapless: no release between chapters")
        #expect(backend.starts == 1)
        #expect(backend.doubleStarts == 0)
        await env.tearDown()
    }

    // OC-014-END-OF-BOOK. Given the last chapter finishes; then playback ends and the keep-alive is
    // released. Red if advanceChapterAfterSpeech's final branch stops calling deactivateAudioSession().
    @Test func qa014EndOfBookReleasesTheKeepAlive() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        let last = env.session.chapterCount - 1
        try #require(last >= 2)
        env.session.goToChapter(last)
        env.session.play()
        try #require(backend.isRunning, "last chapter must be speakable for this test to mean anything")
        env.session.appleEngine.onDidBeginAudio?()
        env.session.appleEngine.onFinishChapter?()
        #expect(!env.session.isPlaying)
        #expect(!backend.isRunning, "end of book: nothing may hold the app awake")
        #expect(backend.starts == backend.stops)
        await env.tearDown()
    }

    // OC-014-STOP-AUDIO. Given playing; when stopAudio() (leaving the reader); then released.
    // Red if stopAudio stops reaching engine.stop()/deactivateAudioSession().
    @Test func qa014StopAudioReleasesTheKeepAlive() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(backend.isRunning)
        env.session.stopAudio()
        #expect(!backend.isRunning)
        #expect(backend.starts == 1)
        #expect(backend.stops == 1)
        await env.tearDown()
    }

    // OC-014-CHURN. Given 30 rapid seek / chapter / rate changes and pause-play flips while playing;
    // then the keep-alive stays held while playing, is never double-started, and at the end starts ==
    // stops (no leak). Red if any transport path begins without ending (or ends without begin()).
    @Test func qa014RapidSeekChapterRateAndPauseChurnNeitherLeaksNorDoubleStarts() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        try #require(env.session.chapterCount >= 3)
        env.session.play()
        for i in 0..<30 {
            switch i % 3 {
            case 0: env.session.seekToWord(10 + i)
            case 1: env.session.goToChapter(i % 2 == 0 ? 0 : 1)
            default: env.session.setSpeechRate(i % 2 == 0 ? 1.0 : 1.25)
            }
            #expect(backend.isRunning, "step \(i): still playing, so still held")
            if i % 5 == 4 {
                env.session.pause()
                #expect(!backend.isRunning, "step \(i): paused, so released")
                env.session.play()
                #expect(backend.isRunning)
            }
            #expect(backend.doubleStarts == 0, "step \(i)")
        }
        env.session.pause()
        #expect(!backend.isRunning)
        #expect(backend.starts == backend.stops, "every start was matched by a stop")
        await env.tearDown()
    }

    // OC-014-NAV-IDLE. Given a paused (then a never-played) session; when seek / chapter / rate / voice
    // change; then the keep-alive is never started (only playing narration may hold the process).
    // Red if any navigation path calls play() unconditionally.
    @Test func qa014NavigationWhilePausedOrIdleNeverStartsTheKeepAlive() async throws {
        let env = try Env(installModels: false, enabled: nil)
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        try #require(env.session.chapterCount >= 3)
        env.session.seekToWord(20)
        env.session.goToChapter(1)
        env.session.setSpeechRate(1.5)
        env.session.setVoice(.male)
        #expect(backend.starts == 0, "idle navigation")

        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        env.session.pause()
        let startsWhenPaused = backend.starts
        env.session.seekToWord(30)
        env.session.goToChapter(2)
        env.session.setSpeechRate(1.0)
        env.session.setVoice(.female)
        #expect(backend.starts == startsWhenPaused, "navigation while paused must not start it")
        #expect(!backend.isRunning)
        await env.tearDown()
    }

    // OC-014-HD-SEPARATE. Given HD voice playing (its own in-process output); then the Apple keep-alive
    // stays untouched through play / pause / resume. Red if HD playback routes through the Apple
    // engine's keep-alive (it would run silence next to real output).
    @Test func qa014HDPlaybackNeverTouchesTheAppleKeepAlive() async throws {
        let center = NotificationCenter()
        var config = PocketSpeechEngine.Configuration()
        config.prepareTimeout = 120
        config.synthTimeout = 10
        config.alignTimeout = 0.15
        config.tick = .milliseconds(5)
        config.backPressurePoll = .milliseconds(10)
        config.stallLimit = 600
        let output = InterruptionOutput()
        let hd = PocketSpeechEngine(synthesizer: QASynth(), aligner: nil, output: output, configuration: config)
        let env = try Env(installModels: true, enabled: true, notificationCenter: center, hdEngineFactory: { _ in hd })
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await qaWait(.seconds(10)) { env.session.playbackPhase == .playing }, "HD never started")
        env.session.pause()
        env.session.remotePlay()
        #expect(env.session.isPlaying)
        #expect(backend.starts == 0)
        #expect(backend.stops == 0)
        #expect(output.pauseCount == 1)
        #expect(output.resumeCount == 1)
        await env.tearDown()
    }

    // OC-014-HD-FALLBACK. Given HD fails to load and the session falls back to Apple; then the Apple
    // keep-alive starts with that fallback speak, and not before. Red if the fallback play() is not
    // routed through the Apple engine's speak().
    @Test func qa014FallbackToAppleFromAFailedHDLoadStartsTheKeepAlive() async throws {
        let output = InterruptionOutput()
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { store in
            PocketSpeechEngine(synthesizer: FluidPocketSynthesizer(directory: store.rootDirectory),
                               aligner: nil, output: output)
        })
        let backend = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        #expect(backend.starts == 0, "HD is preparing; Apple has not been asked to speak")
        #expect(await qaWait(.seconds(45)) { env.session.hdNotice != nil }, "HD never reported a failure")
        #expect(env.session.playbackPhase == .synthesizing)
        #expect(backend.isRunning, "fallback speaks on Apple, so the keep-alive must be held")
        #expect(backend.starts == 1)
        env.session.stopAudio()
        #expect(!backend.isRunning)
        await env.tearDown()
    }

    // OC-014-TRACE-NO-TEXT. Given a session that plays, pauses, resumes, seeks and stops; then no
    // 4-word run of the chapter text appears in the trace file. Red if any trace call interpolates
    // sentence / utterance / chapter text (the control test below proves the detector can fail).
    @Test func qa014NarrationTraceHoldsNoBookText() async throws {
        let env = try Env(installModels: false, enabled: nil)
        _ = qaArm(env)
        try await env.loadAndPickBigChapter()
        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        env.session.pause()
        env.session.play()
        env.session.seekToWord(25)
        env.session.setSpeechRate(1.25)
        env.session.stopAudio()
        let chapters = try #require(env.session.documentChapters)
        let text = chapters[env.session.chapterIndex].plainText
        let trace = qaTraceText()
        try #require(trace.contains("keepAlive"), "trace never recorded keep-alive events")
        #expect(qaLeakedWindows(of: text, in: trace).isEmpty, "chapter text leaked into narration-trace.log")
        await env.tearDown()
    }
}

// MARK: - Trace cap and the leak detector's own control

@MainActor
struct QATask014TraceTests {

    // OC-014-TRACE-CAP. Given 3000 records (~100 KB of events); when written; then the file never
    // exceeds the 64 KB cap by more than one line, keeps the NEWEST events, drops the oldest, and
    // starts on a whole line. Red if maxBytes grows, trimToNewerHalf is removed, or it cuts mid-line.
    @Test func traceLogStaysUnderItsCapKeepsTheNewestAndStartsOnALineBoundary() throws {
        let url = try qaTraceURL()
        for i in 0..<3000 { NarrationTrace.shared.record("QA014 cap probe \(String(format: "%04d", i))") }
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        #expect(size <= 64 * 1024 + 200, "trace is \(size) bytes")
        #expect(size > 1_000, "trace should hold recent history, not be wiped")
        let text = qaTraceText()
        #expect(text.contains("QA014 cap probe 2999"), "newest event must survive")
        #expect(!text.contains("QA014 cap probe 0000"), "oldest event must have been trimmed")
        let first = try #require(text.split(separator: "\n", omittingEmptySubsequences: true).first)
        #expect(first.range(of: #"^\d\d:\d\d:\d\d\.\d{3} "#, options: .regularExpression) != nil,
                "first line after a trim must be whole: \(first)")
    }

    // OC-014-TRACE-NO-TEXT (detector control). Given a trace line that DOES contain chapter words;
    // then the detector flags it, and a clean trace is not flagged. Proves the no-book-text test can fail.
    @Test func theBookTextDetectorFlagsLeaksAndPassesCleanTraces() {
        let text = "Nobody spoke for a long while. Then the first bell rang out over the water."
        let leaky = "12:00:00.000 didFinish sentence=Then the first bell rang out over\n"
        let clean = "12:00:00.000 didFinish spoken=3 produced=4/9 queued=1 synthSpeaking=true paused=false keepAlive=true\n"
        #expect(!qaLeakedWindows(of: text, in: leaky).isEmpty)
        #expect(qaLeakedWindows(of: text, in: clean).isEmpty)
        #expect(qaLeakedWindows(of: "too short", in: leaky).isEmpty)       // boundary: fewer words than a window
    }
}
