import Testing
import Foundation
import AVFoundation
@testable import Cadence

/// `AVAudioEngineHDOutput` driven through a fake playback backend: the frame arithmetic
/// and the rebuild policy for a system that takes the audio engine away (route change,
/// interruption). The real engine is device-only; these cover everything above it.

/// A player node the test can wind forward. Models what the real one does that matters here:
/// a configuration change drops the engine AND the player's queue and clock; `stopPlayer`
/// discards the queue and restarts the clock at zero; `play` on a stopped engine is illegal.
@MainActor
private final class FakeBackend: HDPlaybackBackend {
    var isGraphBuilt = false
    var isEngineRunning = false
    var configurationChangeSource: AnyObject { self }

    private(set) var scheduled: [[Float]] = []
    private var started = false
    private var halted = false
    private var clock: Int?
    var startError: Error?
    /// QA TASK-009: the start numbered N (1-based, counting every attempt) succeeds despite `startError`.
    var succeedOnStart: Int?
    var activateError: Error?
    private(set) var startCount = 0
    private(set) var activateCount = 0
    private(set) var playCount = 0
    private(set) var playWithEngineDown = 0

    var scheduledFrames: Int { scheduled.reduce(0) { $0 + $1.count } }
    var scheduledSamples: [Float] { scheduled.flatMap { $0 } }
    var playerFrames: Int? { isEngineRunning && started ? clock : nil }

    /// The listener hears `frames` more frames.
    func advance(_ frames: Int) {
        precondition(started && !halted && isEngineRunning, "audio only advances while playing")
        clock = (clock ?? 0) + frames
    }

    /// The system stops the engine: the player's queue and clock go with it.
    func engineDown() {
        isEngineRunning = false
        started = false
        halted = false
        clock = nil
        scheduled = []
    }

    func activateSession() throws { activateCount += 1; if let activateError { throw activateError } }
    func deactivateSession() throws {}
    func buildGraph(sampleRate: Double) throws { isGraphBuilt = true }
    func startEngine() throws {
        startCount += 1
        if let startError, succeedOnStart != startCount { throw startError }
        isEngineRunning = true
    }
    func stopEngine() { isEngineRunning = false }
    func schedule(_ samples: [Float]) { scheduled.append(samples) }
    func playPlayer() {
        playCount += 1
        if !isEngineRunning { playWithEngineDown += 1 }
        started = true; halted = false
        if clock == nil { clock = 0 }
    }
    func pausePlayer() { halted = true }
    func stopPlayer() { started = false; halted = false; clock = nil; scheduled = [] }
    func setRate(_ rate: Float) {}
}

/// Counts removals so a leaked observer is visible (the centre exposes no observer count).
private final class CountingCenter: NotificationCenter, @unchecked Sendable {
    nonisolated(unsafe) var removed = 0
    override func removeObserver(_ observer: Any) { removed += 1; super.removeObserver(observer) }
}

/// A clock the test moves by hand, so the retry window is exercised without waiting seconds.
@MainActor
private final class FakeTime {
    var instant = ContinuousClock.now
    func advance(_ by: Duration) { instant = instant.advanced(by: by) }
}

@MainActor
private final class Rig {
    let backend = FakeBackend()
    let center: NotificationCenter
    let output: AVAudioEngineHDOutput
    var errors: [String] = []
    let time = FakeTime()

    /// The retry window runs on `time` (never moves unless the test advances it), so the default
    /// window is effectively unlimited; pass a real `retryWindow` to use the clock instead.
    init(center: NotificationCenter = NotificationCenter(),
         retryDelay: Duration = .seconds(1), retryWindow: Duration = .seconds(5)) throws {
        self.center = center
        let time = time
        output = AVAudioEngineHDOutput(backend: backend, notificationCenter: center,
                                       restartRetryDelay: retryDelay, restartRetryWindow: retryWindow,
                                       now: { time.instant })
        output.onError = { [unowned self] in errors.append($0) }
        try output.prepare(sampleRate: 24_000)
    }

    /// Source frames numbered by position, so a rebuilt queue shows exactly which frames it holds.
    static func ramp(_ from: Int, _ count: Int) -> [Float] { (from..<from + count).map(Float.init) }

    func postInterruption(began: Bool) {
        let type: AVAudioSession.InterruptionType = began ? .began : .ended
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    func postConfigurationChange() {
        center.post(name: .AVAudioEngineConfigurationChange, object: backend)
    }
}

@MainActor private func waitUntil(timeout: TimeInterval = 3, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while !cond() && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    return cond()
}

private let interruptionError = NSError(domain: NSOSStatusErrorDomain,
                                        code: AVAudioSession.ErrorCode.insufficientPriority.rawValue)
private let genuineError = NSError(domain: NSOSStatusErrorDomain, code: -10868)

@Suite(.serialized) @MainActor
struct HDAudioOutputTests {

    // MARK: Backlog arithmetic

    @Test func unplayedAudioSlicesAtTheFrameAndDropsWhatHasPlayed() {
        var u = UnplayedAudio()
        u.append(Rig.ramp(0, 100))
        u.append(Rig.ramp(100, 100))
        u.append(Rig.ramp(200, 100))
        #expect(u.totalFrames == 300)
        #expect(u.remaining(from: 0).map(\.count) == [100, 100, 100])
        #expect(u.remaining(from: 100).map(\.count) == [100, 100], "a segment that ended exactly at the frame is fully played")
        let mid = u.remaining(from: 150)
        #expect(mid.map(\.count) == [50, 100])
        #expect(mid[0].first == 150 && mid[0].last == 199)
        #expect(u.remaining(from: 300).isEmpty)
        u.discardPlayed(upTo: 120)
        #expect(u.remaining(from: 0).map(\.count) == [100, 100], "only fully played segments are forgotten")
        u.removeAll()
        #expect(u.totalFrames == 0 && u.remaining(from: 0).isEmpty)
    }

    // MARK: Position tracking

    @Test func playedFramesFollowTheClockAndNeverExceedWhatWasEnqueued() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(400)
        #expect(r.output.playedFrames == 400)
        r.backend.advance(5000)
        #expect(r.output.playedFrames == 1000)
    }

    @Test func anUnderrunReanchorsSoLaterAudioIsNotCountedAsPlayed() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(1500)                       // 500 frames of silence after the audio ran out
        #expect(r.output.playedFrames == 1000)
        r.output.enqueue(Rig.ramp(1000, 500))         // next sentence arrives late
        r.backend.advance(200)
        #expect(r.output.playedFrames == 1200)
    }

    // MARK: Rebuild: nothing repeated, nothing skipped

    @Test func aRebuildContinuesAtTheFrameTheListenerReached() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.output.enqueue(Rig.ramp(1000, 1000))
        r.backend.advance(1500)
        #expect(r.output.playedFrames == 1500)
        r.backend.engineDown()

        r.output.rebuildEngine()

        #expect(r.backend.scheduledSamples == Rig.ramp(1500, 500), "exactly the unplayed tail: no repeat, no gap")
        #expect(r.backend.playWithEngineDown == 0)
        r.backend.advance(200)
        #expect(r.output.playedFrames == 1700, "the new clock starts at the resume frame")
        r.backend.advance(5000)
        #expect(r.output.playedFrames == 2000)
        #expect(r.errors.isEmpty)
    }

    @Test func theResumeFrameIsTheLastPositionReadBeforeTheEngineStopped() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 2000))
        r.backend.advance(700)
        #expect(r.output.playedFrames == 700)        // the display loop's last poll
        r.backend.engineDown()                       // the clock is gone by the time we hear about it

        r.output.rebuildEngine()

        #expect(r.backend.scheduledSamples == Rig.ramp(700, 1300))
    }

    @Test func pausingCapturesThePositionBeforeAnInterruptionCanTakeTheEngine() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 2000))
        r.backend.advance(600)                       // no poll since the audio started
        r.output.pause()
        r.backend.engineDown()

        r.output.resume()

        #expect(r.backend.scheduledSamples == Rig.ramp(600, 1400))
        #expect(r.backend.playWithEngineDown == 0)
        r.backend.advance(100)
        #expect(r.output.playedFrames == 700)
    }

    @Test func aRebuildAfterEverythingPlayedLeavesTheOutputReadyForTheNextSentence() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(1000)
        #expect(r.output.playedFrames == 1000)
        r.backend.engineDown()

        r.output.rebuildEngine()
        #expect(r.backend.scheduledFrames == 0)
        #expect(r.output.playedFrames == 1000, "the finished sentence stays finished")

        let playsBefore = r.backend.playCount
        r.output.enqueue(Rig.ramp(1000, 500))        // the producer's next sentence
        #expect(r.backend.playCount == playsBefore + 1, "the player must be started again, not assumed running")
        #expect(r.backend.scheduledSamples == Rig.ramp(1000, 500))
        r.backend.advance(300)
        #expect(r.output.playedFrames == 1300)
        #expect(r.backend.playWithEngineDown == 0)
    }

    // MARK: Rebuild policy

    @Test func aConfigurationChangeWhilePausedDoesNotRestartTheEngine() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        r.output.pause()
        r.backend.engineDown()
        let starts = r.backend.startCount, activations = r.backend.activateCount

        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))

        #expect(r.backend.startCount == starts && r.backend.activateCount == activations, "paused: nothing may restart")
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.isEmpty)

        r.output.resume()                            // deferred rebuild runs now
        #expect(r.backend.startCount == starts + 1)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.errors.isEmpty)
    }

    @Test func aConfigurationChangeDuringAnInterruptionWaitsForItsEnd() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames                    // the display loop's poll, before the engine goes

        r.postInterruption(began: true)
        try? await Task.sleep(for: .milliseconds(150))
        r.backend.engineDown()
        let starts = r.backend.startCount
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == starts, "interrupted: the engine must stay down")
        #expect(r.errors.isEmpty)

        r.postInterruption(began: false)
        #expect(await waitUntil { r.backend.startCount == starts + 1 })
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700), "not paused by the session, so it carries on")
        #expect(r.errors.isEmpty)
    }

    @Test func aRestartRefusedBecauseOfAnInterruptionIsNeverReportedAsAFailure() throws {
        for refusal in [AVAudioSession.ErrorCode.insufficientPriority, .cannotInterruptOthers, .isBusy] {
            let r = try Rig()
            r.output.enqueue(Rig.ramp(0, 1000))
            r.backend.advance(300)
            _ = r.output.playedFrames                // the display loop's poll, before the engine goes
            r.backend.engineDown()
            r.backend.startError = NSError(domain: NSOSStatusErrorDomain, code: refusal.rawValue)

            r.output.rebuildEngine()                 // the change landed before we heard the interruption began

            #expect(r.errors.isEmpty, "\(refusal) is the system saying 'busy', not a dead engine")
            r.backend.startError = nil
            r.output.resume()                        // the next resume retries
            #expect(r.backend.isEngineRunning)
            #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
            #expect(r.errors.isEmpty)
        }
    }

    @Test func aSessionActivationRefusedBecauseOfAnInterruptionIsNeverReportedAsAFailure() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames                    // the display loop's poll, before the engine goes
        r.backend.engineDown()
        r.backend.activateError = interruptionError

        r.output.rebuildEngine()
        #expect(r.errors.isEmpty)

        r.backend.activateError = nil
        r.output.resume()
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
    }

    @Test func aRestartFailureWithNoInterruptionToBlameIsStillReported() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.backend.startError = genuineError

        r.output.rebuildEngine()

        #expect(r.errors.count == 1, "a genuinely dead engine is the one case that falls back to Apple")
    }

    @Test func aFailedRestartKeepsThePositionForTheRetry() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames                    // the display loop's poll, before the engine goes
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.output.rebuildEngine()
        #expect(r.output.playedFrames == 300)
        r.backend.startError = nil
        r.output.rebuildEngine()
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
    }

    // MARK: Observer lifetime

    @Test func releasingTheOutputRemovesItsObservers() throws {
        let center = CountingCenter()
        var r: Rig? = try Rig(center: center)
        #expect(r != nil && center.removed == 0)
        // `Rig` owns the output; dropping the rig drops the output.
        r = nil
        #expect(center.removed == 2, "both the configuration-change and the interruption observer")
    }
}

// MARK: - TASK-006 re-verification (Worf, adversarial)

extension HDAudioOutputTests {

    // OC-RV-1a. given: engine lost while paused (config change), then resume() twice and a late
    // interruption-end. when: each fires. then: the deferred rebuild ran on the FIRST resume only
    // (one start, tail scheduled once, not doubled). Red if `needsRebuild` is not cleared on
    // success (the second resume restarts and the tail changes) or the interruption-end rebuilds again.
    @Test func aDeferredRebuildRunsOnResumeExactlyOnce() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        r.output.pause()
        r.backend.engineDown()
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        let starts = r.backend.startCount

        r.output.resume()
        #expect(r.backend.startCount == starts + 1)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))

        r.output.resume()                              // lock-screen Play pressed twice
        r.postInterruption(began: false)               // a late end-of-interruption
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == starts + 1, "no second restart")
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700), "the tail is not scheduled twice")
        #expect(r.errors.isEmpty)
    }

    // OC-RV-1b. given: paused, then an interruption begins, the engine is lost, the interruption
    // ends. when: ended arrives. then: still no restart (the user's pause holds); resume() restarts
    // once. Red if interruptionChanged ignores `paused` (it would start audio under a user pause).
    @Test func theEndOfAnInterruptionNeverRestartsAnEngineTheUserPaused() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        r.output.pause()
        r.postInterruption(began: true)
        r.backend.engineDown()
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        let starts = r.backend.startCount

        r.postInterruption(began: false)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == starts, "paused by the user: the interruption ending must not restart")
        #expect(r.backend.playWithEngineDown == 0)

        r.output.resume()
        #expect(r.backend.startCount == starts + 1)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
    }

    // OC-RV-2a. given: interrupted, engine lost, TWO configuration changes during the deferral.
    // when: the interruption ends, then the engine is lost again later. then: exactly one restart
    // for the first loss, carrying on from 300; a later loss rebuilds again from the NEW position.
    // Red if repeated changes queue several restarts or the later loss is swallowed.
    @Test func configurationChangesDuringADeferredRebuildCollapseIntoOne() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames
        r.postInterruption(began: true)
        try? await Task.sleep(for: .milliseconds(100))
        r.backend.engineDown()
        let starts = r.backend.startCount
        r.postConfigurationChange()
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == starts)

        r.postInterruption(began: false)
        #expect(await waitUntil { r.backend.startCount == starts + 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.backend.startCount == starts + 1, "one restart for two changes")
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))

        r.backend.advance(100)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == starts + 2 })
        #expect(r.backend.scheduledSamples == Rig.ramp(400, 600), "later loss resumes from the new position")
        #expect(r.errors.isEmpty)
    }

    // OC-RV-2b. given: a restart refused by the system, then a fresh configuration change.
    // then: the change retries and recovers from the kept position, with nothing reported.
    @Test func aConfigurationChangeAfterARefusedRestartRecovers() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.errors.isEmpty)
        #expect(r.backend.isEngineRunning == false)

        r.backend.startError = nil
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.errors.isEmpty)
    }

    // RV-m2. The interruption codes only mean "someone else holds the audio" in the OSStatus domain.
    @Test func anInterruptionCodeInAnotherDomainIsNotAnInterruption() {
        let code = AVAudioSession.ErrorCode.insufficientPriority.rawValue
        #expect(AVAudioEngineHDOutput.isInterruptionError(NSError(domain: NSOSStatusErrorDomain, code: code)))
        #expect(!AVAudioEngineHDOutput.isInterruptionError(NSError(domain: NSCocoaErrorDomain, code: code)))
        #expect(!AVAudioEngineHDOutput.isInterruptionError(NSError(domain: "com.example.other", code: code)))
    }

    // RV-m1. given: a restart refused like an interruption, but no `.began` ever arrived (nothing will
    // post an end), then the system lets go. then: the output retries on its own and resumes at the kept frame.
    @Test func aRefusedRestartWithNoInterruptionNotificationRetriesByItself() async throws {
        let r = try Rig(retryDelay: .milliseconds(20))
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.isEmpty, "still retrying, not yet a failure")

        r.backend.startError = nil
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.errors.isEmpty)
    }

    // RV-m1 / TASK-009 (time-based budget). given: the refusal never clears. then: it does not stay silent
    // until a watchdog; once 5 s have passed since the first refusal it reports once, which is what makes the session fall back to Apple.
    @Test func aRefusalThatNeverClearsFallsBackAfterTheRetryWindow() async throws {
        let r = try Rig(retryDelay: .milliseconds(10))
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.errors.isEmpty, "inside the window it keeps retrying")
        r.time.advance(.seconds(5))
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(r.errors.count == 1, "reported once, then the retries stop")
    }

    // RV-m1. An interruption that really began holds the retry: nothing restarts until it ends.
    @Test func theRetryWaitsOutARealInterruption() async throws {
        let r = try Rig(retryDelay: .milliseconds(10))
        r.output.enqueue(Rig.ramp(0, 1000))
        r.postInterruption(began: true)
        r.backend.engineDown()
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.isEmpty)
        r.postInterruption(began: false)
        #expect(await waitUntil { r.backend.isEngineRunning })
    }

    // OC-RV-3a. given: 2000 frames enqueued as two 1000-frame sentences, listener at p, engine lost.
    // when: rebuilt. then: exactly frames p..<2000 are scheduled, once. Boundaries 0, 1, 999, 1000
    // (a sentence edge), 1001, 1999, 2000. Red on any off-by-one in the resume frame or slicing.
    @Test func rebuildSchedulesExactlyTheUnplayedTailAtEveryBoundary() throws {
        for p in [0, 1, 999, 1000, 1001, 1999, 2000] {
            let r = try Rig()
            r.output.enqueue(Rig.ramp(0, 1000))
            r.output.enqueue(Rig.ramp(1000, 1000))
            if p > 0 { r.backend.advance(p) }
            #expect(r.output.playedFrames == p, "p=\(p)")
            r.backend.engineDown()

            r.output.rebuildEngine()

            #expect(r.backend.scheduledSamples == Rig.ramp(p, 2000 - p), "p=\(p)")
            #expect(r.backend.playWithEngineDown == 0, "p=\(p)")
            #expect(r.output.playedFrames == p, "p=\(p): position survives the rebuild")
            if p == 1000 { #expect(r.backend.scheduled.map(\.count) == [1000], "no empty or partial leading chunk") }
            if p < 2000 {
                r.backend.advance(1)
                #expect(r.output.playedFrames == p + 1, "p=\(p): new clock counts from the resume frame")
            } else {
                let plays = r.backend.playCount
                r.output.enqueue(Rig.ramp(2000, 100))
                #expect(r.backend.playCount == plays + 1, "all-played: the next sentence restarts the player")
                #expect(r.backend.scheduledSamples == Rig.ramp(2000, 100))
            }
            #expect(r.errors.isEmpty, "p=\(p)")
        }
    }

    // OC-RV-3b. given: a rebuild, then another config change with no progress. then: the tail is
    // rescheduled from the same frame, never appended twice.
    @Test func rebuildingTwiceWithoutProgressDoesNotDuplicateTheTail() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.output.rebuildEngine()
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        r.output.rebuildEngine()
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.output.playedFrames == 300)
    }

    // OC-RV-3c. given: nothing was ever enqueued. when: rebuilt (and resumed). then: nothing is
    // scheduled or played, no error; the first sentence afterwards starts the player.
    @Test func rebuildingWithNothingEnqueuedSchedulesNothingAndStaysReady() throws {
        let r = try Rig()
        r.backend.engineDown()
        r.output.rebuildEngine()
        r.output.resume()
        #expect(r.backend.scheduledFrames == 0)
        #expect(r.backend.playCount == 0)
        #expect(r.errors.isEmpty)
        r.output.enqueue(Rig.ramp(0, 500))
        #expect(r.backend.playCount == 1)
        #expect(r.backend.scheduledSamples == Rig.ramp(0, 500))
    }

    // OC-RV-3d. given: paused with everything played, engine lost. when: resume. then: no replay
    // of the finished audio and the player is not started on an empty queue.
    @Test func resumingAfterEverythingPlayedNeverReplaysIt() throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(1000)
        r.output.pause()
        r.backend.engineDown()
        let plays = r.backend.playCount
        r.output.resume()
        #expect(r.backend.scheduledFrames == 0)
        #expect(r.backend.playCount == plays)
        #expect(r.output.playedFrames == 1000)
    }

    // MARK: Observer lifetime

    // OC-RV-4a. given: an output that was never prepared (no engine started, no observers).
    // when: released. then: deinit does not crash, frees the output, removes nothing.
    @Test func releasingAnOutputThatWasNeverStartedIsSafe() {
        let center = CountingCenter()
        var out: AVAudioEngineHDOutput? = AVAudioEngineHDOutput(backend: FakeBackend(), notificationCenter: center)
        weak var weakOut = out
        out = nil
        #expect(weakOut == nil)
        #expect(center.removed == 0)
    }

    // OC-RV-4b. given: prepare failed at engine start (observers never installed). when: released.
    // then: safe, nothing removed.
    @Test func releasingAnOutputWhosePrepareFailedIsSafe() {
        let center = CountingCenter()
        let backend = FakeBackend()
        backend.startError = genuineError
        var out: AVAudioEngineHDOutput? = AVAudioEngineHDOutput(backend: backend, notificationCenter: center)
        #expect((try? out?.prepare(sampleRate: 24_000)) == nil)
        out = nil
        #expect(center.removed == 0)
    }

    // OC-RV-4c. given: prepared, then the session deactivated, then released. then: each observer
    // removed once (2), not again from deinit. Red if removeObservers forgets to empty the list.
    @Test func deactivatingThenReleasingRemovesEachObserverOnce() throws {
        let center = CountingCenter()
        var r: Rig? = try Rig(center: center)
        r?.output.deactivateAudioSession()
        #expect(center.removed == 2)
        r = nil
        #expect(center.removed == 2)
    }

    // OC-RV-4d. given: a configuration change is posted and the output is released before the main
    // queue delivers it. then: no crash and the dead output restarts nothing.
    @Test func aNotificationInFlightWhenTheOutputIsReleasedDoesNothing() async throws {
        let center = NotificationCenter()
        let backend = FakeBackend()
        var out: AVAudioEngineHDOutput? = AVAudioEngineHDOutput(backend: backend, notificationCenter: center)
        try out?.prepare(sampleRate: 24_000)
        out?.enqueue(Rig.ramp(0, 100))
        backend.engineDown()
        let starts = backend.startCount
        center.post(name: .AVAudioEngineConfigurationChange, object: backend)
        out = nil
        try? await Task.sleep(for: .milliseconds(150))
        #expect(backend.startCount == starts)
    }

    // OC-RV-4e. given: an interruption began and the session was torn down before it ended.
    // when: a new prepare. then: the stale "interrupted" is gone, so a configuration change
    // rebuilds at once. Red if installObservers stops resetting `interrupted`.
    @Test func aNewPrepareForgetsAnInterruptionThatNeverEnded() async throws {
        let r = try Rig()
        r.postInterruption(began: true)
        try? await Task.sleep(for: .milliseconds(100))
        r.output.deactivateAudioSession()
        try r.output.prepare(sampleRate: 24_000)
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(200)
        _ = r.output.playedFrames
        r.backend.engineDown()
        let starts = r.backend.startCount
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == starts + 1 })
        #expect(r.backend.scheduledSamples == Rig.ramp(200, 800))
    }

    // OC-RV-4f. given: a malformed interruption notification (no type). then: ignored, so a
    // configuration change still rebuilds immediately.
    @Test func aMalformedInterruptionNotificationDoesNotDeferRebuilds() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(200)
        _ = r.output.playedFrames
        r.center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: nil)
        r.center.post(name: AVAudioSession.interruptionNotification, object: nil,
                      userInfo: [AVAudioSessionInterruptionTypeKey: UInt(99)])
        try? await Task.sleep(for: .milliseconds(100))
        r.backend.engineDown()
        let starts = r.backend.startCount
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == starts + 1 })
        #expect(r.backend.scheduledSamples == Rig.ramp(200, 800))
    }
}


// MARK: - TASK-009 adversarial QA (Worf): restart retry bounds, cancel paths, domain check

extension HDAudioOutputTests {

    private func downWithRefusal(_ r: Rig, _ error: Error = interruptionError) {
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.backend.startError = error
    }

    // OC-T9-I1a (reworked for the time-based budget, Friday 2026-11-01). given: a refusal that never clears.
    // then: it keeps asking for as long as the 5 s window is open, however many starts that takes, then reports
    // ONCE and makes no start after the report. Red if: the budget is a count again, or the report repeats.
    @Test func persistentRefusalRetriesUntilTheWindowClosesThenReportsOnce() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount >= base + 12 }, "more starts than any count budget allowed")
        #expect(r.errors.isEmpty, "the window is still open")
        r.time.advance(.seconds(5))
        #expect(await waitUntil { !r.errors.isEmpty })
        let after = r.backend.startCount
        try? await Task.sleep(for: .milliseconds(120))
        #expect(r.backend.startCount == after, "no start after the report")
        #expect(r.errors.count == 1)
        #expect(r.errors.first?.hasPrefix("Audio engine would not restart") == true)
    }

    // OC-T9-I1b. Success late in the window: nothing reported, tail rebuilt from the kept frame.
    @Test func successLateInTheWindowReportsNothing() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount >= base + 3 })
        r.time.advance(.milliseconds(4_900))
        r.backend.startError = nil
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.errors.isEmpty)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
    }

    // OC-T9-I1c. The window closed before the system let go: the refusal is reported and the later success
    // is never tried. Red if: a refusal at or past the window still schedules another start.
    @Test func successAfterTheWindowClosedIsTooLate() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount >= base + 2 })
        r.time.advance(.seconds(5))
        #expect(await waitUntil { !r.errors.isEmpty })
        r.backend.startError = nil
        let after = r.backend.startCount
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.backend.startCount == after)
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.count == 1)
    }

    // OC-T9-I1d. A zero window: the first refusal is reported at once, with no timer.
    @Test func zeroWindowReportsTheFirstRefusalImmediately() async throws {
        let r = try Rig(retryDelay: .milliseconds(5), retryWindow: .zero)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.backend.startCount == base + 1)
        #expect(r.errors.count == 1)
    }

    // OC-T9-I2a. given: the interruption code in a NON-OSStatus domain, from a real rebuild. then: reported at once
    // (one start, one report, no retry). Red if: `isInterruptionError` drops the domain test.
    @Test(arguments: [NSCocoaErrorDomain, NSPOSIXErrorDomain, "com.example.audio"])
    func sameCodeInAnotherDomainIsReportedNotRetried(domain: String) async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r, NSError(domain: domain, code: AVAudioSession.ErrorCode.insufficientPriority.rawValue))
        r.postConfigurationChange()
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.backend.startCount == base + 1)
        #expect(r.errors.count == 1)
    }

    // OC-T9-I2b. Each of the three codes in OSStatus is an interruption; a neighbouring code is not.
    @Test func exactlyTheThreeCodesInOSStatusAreInterruptions() {
        for code in [AVAudioSession.ErrorCode.insufficientPriority, .cannotInterruptOthers, .isBusy] {
            #expect(AVAudioEngineHDOutput.isInterruptionError(NSError(domain: NSOSStatusErrorDomain, code: code.rawValue)), "\(code)")
        }
        for code in [AVAudioSession.ErrorCode.cannotStartPlaying, .badParam, .sessionNotActive, .siriIsRecording] {
            #expect(!AVAudioEngineHDOutput.isInterruptionError(NSError(domain: NSOSStatusErrorDomain, code: code.rawValue)), "\(code)")
        }
        #expect(!AVAudioEngineHDOutput.isInterruptionError(NSError(domain: NSOSStatusErrorDomain, code: 0)))
        #expect(!AVAudioEngineHDOutput.isInterruptionError(NSError(domain: NSOSStatusErrorDomain, code: -10868)))
    }

    // OC-T9-I2c. A genuine error DURING a retry sequence is reported at that moment, not after the budget.
    @Test func aGenuineErrorMidSequenceIsReportedAtOnce() async throws {
        let r = try Rig(retryDelay: .milliseconds(30))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == base + 1 }, "the first refused rebuild")
        r.backend.startError = genuineError
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(120))
        #expect(r.backend.startCount == base + 2)
        #expect(r.errors.count == 1)
    }

    // OC-T9-I3a. `.began` while a retry is waiting: no start until `.ended`, then exactly one.
    @Test func interruptionBeganDuringTheWaitHoldsEveryStart() async throws {
        let r = try Rig(retryDelay: .milliseconds(30))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == base + 1 }, "the first refused rebuild")
        r.postInterruption(began: true)
        r.backend.startError = nil
        try? await Task.sleep(for: .milliseconds(200))
        #expect(r.backend.startCount == base + 1, "the retry fired during the interruption and started the engine")
        #expect(r.errors.isEmpty)
        r.postInterruption(began: false)
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.backend.startCount == base + 2)
    }

    // OC-T9-I3b. `stop()` during the wait: the pending retry never starts the engine, and a later refusal gets a
    // fresh window (4 s since the first refusal, `stop()`, 4 s more: 8 s in all, but 4 s in the new run).
    @Test func stopDuringTheWaitCancelsTheRetryAndResetsTheWindow() async throws {
        let r = try Rig(retryDelay: .milliseconds(40))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == base + 1 }, "the first refused rebuild")
        r.time.advance(.seconds(4))
        r.output.stop()
        r.backend.startError = nil
        try? await Task.sleep(for: .milliseconds(200))
        #expect(r.backend.startCount == base + 1, "a cancelled retry started the engine")
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.isEmpty)
        r.time.advance(.seconds(4))
        r.output.enqueue(Rig.ramp(0, 500))
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.errors.isEmpty, "the window started again after stop()")
        r.output.stop()
    }

    // OC-T9-I3c. The output is released during the wait: the retry task must not keep it alive or start anything.
    // Red if: the retry task captures `self` strongly. (Dropping only the `deinit` cancel is unobservable: the
    // weak capture already turns the woken task into a no-op, so that mutation is equivalent.)
    @Test func deinitDuringTheWaitCancelsTheRetry() async throws {
        let backend: FakeBackend
        let base: Int
        weak var weakOutput: AVAudioEngineHDOutput?
        do {
            let r = try Rig(retryDelay: .milliseconds(30))
            base = r.backend.startCount
            backend = r.backend
            downWithRefusal(r)
            r.postConfigurationChange()
            #expect(await waitUntil { backend.startCount == base + 1 }, "the first refused rebuild")
            weakOutput = r.output
        }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(weakOutput == nil, "the retry task retained the output")
        #expect(backend.startCount == base + 1, "a retry started the engine after the output was released")
    }

    // OC-T9-I3d. Pause during the wait: the retry fires but defers; resume does the rebuild once.
    @Test func pauseDuringTheWaitDefersTheRetryUntilResume() async throws {
        let r = try Rig(retryDelay: .milliseconds(30))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == base + 1 }, "the first refused rebuild")
        r.output.pause()
        r.backend.startError = nil
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == base + 1)
        #expect(r.errors.isEmpty)
        r.output.resume()
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.backend.startCount == base + 2)
    }

    // OC-T9-I4 (reworked, Friday 2026-11-01). A burst of configuration changes during a refusal: each tries a
    // restart, but only one timer is ever pending and the burst does not use up the budget.
    @Test func aConfigurationChangeBurstSpawnsNoExtraTimersAndDoesNotFallBack() async throws {
        let r = try Rig(retryDelay: .seconds(30))
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        for _ in 0..<20 { r.postConfigurationChange() }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == base + 20)
        #expect(r.errors.isEmpty, "a burst inside the window must not fall back to Apple")
        r.output.stop()
    }

    // OC-T9-I4b. Past the window, the next refusal reports once (not once per notification), and a burst that
    // follows starts a fresh window instead of reporting again.
    @Test func afterTheWindowOneReportThenAFreshWindow() async throws {
        let r = try Rig(retryDelay: .seconds(30))
        downWithRefusal(r)
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(50))
        r.time.advance(.seconds(5))
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.errors.count == 1)
        for _ in 0..<3 { r.postConfigurationChange() }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.errors.count == 1, "the burst after a report is a new window")
        r.output.stop()
    }

    // TASK-009 minor. The window is time since the FIRST refusal, so slow refusals add up to a report.
    // Red if: the window restarts on each refusal.
    @Test func slowRefusalsAddUpToAReport() async throws {
        let r = try Rig(retryDelay: .seconds(30))
        downWithRefusal(r)
        for _ in 0..<6 {
            r.postConfigurationChange()
            try? await Task.sleep(for: .milliseconds(30))
            r.time.advance(.seconds(1))
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.errors.count == 1, "the sixth change lands 5 s after the first refusal")
        r.output.stop()
    }

    // TASK-009 minor. An interruption begin or end clears the refusal history: the system's mood has changed, so
    // the next refusal opens a new 5 s window. 4 s, interruption, 4 s more (8 s since the first refusal).
    @Test func anInterruptionBeginAndEndStartAFreshWindow() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        downWithRefusal(r)
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(40))
        r.time.advance(.seconds(4))
        r.postInterruption(began: true)
        try? await Task.sleep(for: .milliseconds(30))
        r.time.advance(.seconds(4))
        r.postInterruption(began: false)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.errors.isEmpty, "the refusal after the interruption is a new window")
        #expect(r.backend.isEngineRunning == false)
        r.output.stop()
    }

    // The same, with only an `.ended` (no `.began` seen): the end alone clears the history.
    @Test func anInterruptionEndAloneStartsAFreshWindow() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        downWithRefusal(r)
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(40))
        r.time.advance(.seconds(4))
        r.postInterruption(began: false)
        try? await Task.sleep(for: .milliseconds(40))
        r.time.advance(.seconds(4))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.errors.isEmpty, "4 s since the refusal that followed the end, not 8 s since the first")
        r.output.stop()
    }

    // TASK-009 minor. A rebuild a configuration change queued before `stop()` must not run after it: it would
    // start the engine and re-activate the audio session of an output that was just stopped or deactivated.
    @Test func stopCancelsARebuildQueuedByAConfigurationChange() async throws {
        let r = try Rig()
        let base = r.backend.startCount
        let activations = r.backend.activateCount
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.postConfigurationChange()
        r.output.stop()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(r.backend.startCount == base, "the queued rebuild started the engine after stop()")
        #expect(r.backend.activateCount == activations, "the queued rebuild re-activated the session after stop()")
    }

    // The stop must not poison the output: a prepare after it works, and later changes rebuild again.
    @Test func aConfigurationChangeAfterStopAndPrepareStillRebuilds() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.output.stop()
        try r.output.prepare(sampleRate: 24_000)
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(200)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.backend.scheduledSamples == Rig.ramp(200, 800))
    }
}

// MARK: - TASK-039: an interruption the system never ended

/// Device trace 2026-11-12: an interruption began, iOS never sent `.ended`, the listener pressed play.
/// The output's own `interrupted` flag was still set, so the rebuild was deferred forever and the
/// watchdog failed the session ("playback stalled"). An explicit resume takes the audio back.
extension HDAudioOutputTests {

    /// The session pauses on `.began`; the system then takes the engine away. No `.ended` follows.
    private func unendedInterruption(_ r: Rig) {
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        r.postInterruption(began: true)
        r.output.pause()
        r.backend.engineDown()
    }

    // AC1. given: began, pause, engine lost, no ended. when: resume. then: the engine restarts and
    // the unplayed tail plays from the paused frame; nothing is reported.
    @Test func resumeAfterAnInterruptionThatNeverEndedRebuildsAndPlaysFromThePausedFrame() async throws {
        let r = try Rig()
        unendedInterruption(r)
        try? await Task.sleep(for: .milliseconds(50))   // the notification hops to the main actor
        let starts = r.backend.startCount

        r.output.resume()

        #expect(r.backend.startCount == starts + 1, "resume must restart the engine")
        #expect(r.backend.isEngineRunning)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700), "continues at the paused word, nothing repeated or lost")
        #expect(r.backend.playWithEngineDown == 0)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.errors.isEmpty, "no stall failure, no fallback")
    }

    // AC1 (ordering). given: the interruption-began notification lands AFTER the pause, as the
    // system may deliver it. then: the same.
    @Test func resumeAfterAnUnendedInterruptionWorksWhenTheNotificationLandsAfterThePause() async throws {
        let r = try Rig()
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        r.output.pause()
        r.postInterruption(began: true)
        try? await Task.sleep(for: .milliseconds(50))
        r.backend.engineDown()
        let starts = r.backend.startCount

        r.output.resume()

        #expect(r.backend.startCount == starts + 1)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.errors.isEmpty)
    }

    // AC1. A real `.ended` after the user already resumed must not disturb the running engine.
    @Test func aLateEndedAfterTheResumeLeavesThePlayingEngineAlone() async throws {
        let r = try Rig()
        unendedInterruption(r)
        try? await Task.sleep(for: .milliseconds(50))
        r.output.resume()
        let starts = r.backend.startCount

        r.postInterruption(began: false)
        try? await Task.sleep(for: .milliseconds(150))

        #expect(r.backend.startCount == starts, "nothing left to rebuild")
        #expect(r.errors.isEmpty)
    }

    // AC2. given: the same, but the system still refuses the session on that resume. then: nothing is
    // reported while the retry window is open; the retry recovers by itself once the system lets go.
    @Test func aRefusalOnTheResumeAfterAnUnendedInterruptionRetriesInsteadOfWaitingSilently() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        unendedInterruption(r)
        try? await Task.sleep(for: .milliseconds(50))
        r.backend.activateError = interruptionError
        let activations = r.backend.activateCount

        r.output.resume()
        #expect(await waitUntil { r.backend.activateCount >= activations + 3 }, "must keep asking, not park until a watchdog")
        #expect(r.errors.isEmpty, "the window is still open")
        #expect(r.backend.isEngineRunning == false)

        r.backend.activateError = nil
        let starts = r.backend.startCount
        #expect(await waitUntil { r.backend.startCount == starts + 1 })
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.errors.isEmpty)
    }

    // AC2. given: a refusal that never clears. then: one report once the window closes, and no more asks.
    @Test func aRefusalThatNeverClearsAfterAnUnendedInterruptionReportsOnceWhenTheWindowCloses() async throws {
        let r = try Rig(retryDelay: .milliseconds(5))
        unendedInterruption(r)
        try? await Task.sleep(for: .milliseconds(50))
        r.backend.activateError = interruptionError

        r.output.resume()
        #expect(r.errors.isEmpty)
        r.time.advance(.seconds(5))
        #expect(await waitUntil { !r.errors.isEmpty })
        let after = r.backend.activateCount
        try? await Task.sleep(for: .milliseconds(120))
        #expect(r.backend.activateCount == after, "no ask after the report")
        #expect(r.errors.count == 1)
        #expect(r.errors.first?.hasPrefix("Audio engine would not restart") == true)
    }

    // AC3. given: began (never ended), paused, then a configuration change. then: still nothing
    // restarts behind the listener; the deferred rebuild runs on resume.
    @Test func aConfigurationChangeWhilePausedAfterAnUnendedInterruptionStaysDeferredToResume() async throws {
        let r = try Rig()
        unendedInterruption(r)
        try? await Task.sleep(for: .milliseconds(50))
        let starts = r.backend.startCount, activations = r.backend.activateCount

        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == starts && r.backend.activateCount == activations, "paused: nothing may restart")
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.isEmpty)

        r.output.resume()
        #expect(r.backend.startCount == starts + 1)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
        #expect(r.errors.isEmpty)
    }

    // The deferral is unchanged for a live interruption the listener has not resumed from.
    @Test func aConfigurationChangeDuringAnInterruptionStillWaitsWhenNobodyResumes() async throws {
        let r = try Rig()
        unendedInterruption(r)
        try? await Task.sleep(for: .milliseconds(50))
        let starts = r.backend.startCount
        r.postConfigurationChange()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == starts)
    }
}
