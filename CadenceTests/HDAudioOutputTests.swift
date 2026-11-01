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

@MainActor
private final class Rig {
    let backend = FakeBackend()
    let center: NotificationCenter
    let output: AVAudioEngineHDOutput
    var errors: [String] = []

    init(center: NotificationCenter = NotificationCenter(),
         retryDelay: Duration = .seconds(1), maxRetries: Int = 5) throws {
        self.center = center
        output = AVAudioEngineHDOutput(backend: backend, notificationCenter: center,
                                       restartRetryDelay: retryDelay, maxRestartRetries: maxRetries)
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

    // RV-m1. given: the refusal never clears. then: it does not stay silent until a watchdog; after the
    // bounded retries it reports once, which is what makes the session fall back to Apple.
    @Test func aRefusalThatNeverClearsFallsBackAfterBoundedRetries() async throws {
        let r = try Rig(retryDelay: .milliseconds(10), maxRetries: 3)
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(r.errors.count == 1, "reported once, then the retries stop")
    }

    // RV-m1. An interruption that really began holds the retry: nothing restarts until it ends.
    @Test func theRetryWaitsOutARealInterruption() async throws {
        let r = try Rig(retryDelay: .milliseconds(10), maxRetries: 3)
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

    // OC-T9-I1a. given: a refusal that never clears, 5 retries allowed. then: 1 initial start + exactly 5 retries,
    // ONE report, and no start after it. Red if: the budget is off by one either way or the report repeats.
    @Test func persistentRefusalMakesExactlyOnePlusFiveStartsAndOneReport() async throws {
        let r = try Rig(retryDelay: .milliseconds(5), maxRetries: 5)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(120))
        #expect(r.backend.startCount == base + 6)
        #expect(r.errors.count == 1)
        #expect(r.errors.first?.hasPrefix("Audio engine would not restart") == true)
    }

    // OC-T9-I1b. Success on the last allowed retry (start #6): nothing reported, tail rebuilt from the kept frame.
    @Test func successOnTheLastRetryReportsNothing() async throws {
        let r = try Rig(retryDelay: .milliseconds(5), maxRetries: 5)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        r.output.enqueue(Rig.ramp(0, 1000))
        r.backend.advance(300)
        _ = r.output.playedFrames
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.backend.succeedOnStart = base + 6
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.isEngineRunning })
        #expect(r.backend.startCount == base + 6)
        #expect(r.errors.isEmpty)
        #expect(r.backend.scheduledSamples == Rig.ramp(300, 700))
    }

    // OC-T9-I1c. Success would have come on start #7, one past the budget: it is reported and #7 is never tried.
    @Test func successOneStartPastTheBudgetIsTooLate() async throws {
        let r = try Rig(retryDelay: .milliseconds(5), maxRetries: 5)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.backend.succeedOnStart = base + 7
        r.postConfigurationChange()
        #expect(await waitUntil { !r.errors.isEmpty })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.backend.startCount == base + 6)
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.count == 1)
    }

    // OC-T9-I1d. maxRetries 0: the first refusal is reported at once, with no timer.
    @Test func zeroRetriesReportsTheFirstRefusalImmediately() async throws {
        let r = try Rig(retryDelay: .milliseconds(5), maxRetries: 0)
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
        let r = try Rig(retryDelay: .milliseconds(5), maxRetries: 5)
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
        let r = try Rig(retryDelay: .milliseconds(30), maxRetries: 5)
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
        let r = try Rig(retryDelay: .milliseconds(30), maxRetries: 5)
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

    // OC-T9-I3b. `stop()` during the wait: the pending retry never starts the engine, and a later refusal gets a fresh budget.
    @Test func stopDuringTheWaitCancelsTheRetryAndResetsTheBudget() async throws {
        let r = try Rig(retryDelay: .milliseconds(40), maxRetries: 2)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        r.postConfigurationChange()
        #expect(await waitUntil { r.backend.startCount == base + 1 }, "the first refused rebuild")
        r.output.stop()
        r.backend.startError = nil
        try? await Task.sleep(for: .milliseconds(200))
        #expect(r.backend.startCount == base + 1, "a cancelled retry started the engine")
        #expect(r.backend.isEngineRunning == false)
        #expect(r.errors.isEmpty)
        // Fresh budget: a new persistent refusal takes 1 rebuild + 2 retries again, not fewer.
        let mid = r.backend.startCount
        r.output.enqueue(Rig.ramp(0, 500))
        r.backend.engineDown()
        r.backend.startError = interruptionError
        r.postConfigurationChange()
        #expect(await waitUntil { !r.errors.isEmpty })
        #expect(r.backend.startCount == mid + 3)
        #expect(r.errors.count == 1)
    }

    // OC-T9-I3c. The output is released during the wait: the retry task must not keep it alive or start anything.
    // Red if: the retry task captures `self` strongly. (Dropping only the `deinit` cancel is unobservable: the
    // weak capture already turns the woken task into a no-op, so that mutation is equivalent.)
    @Test func deinitDuringTheWaitCancelsTheRetry() async throws {
        let backend: FakeBackend
        let base: Int
        weak var weakOutput: AVAudioEngineHDOutput?
        do {
            let r = try Rig(retryDelay: .milliseconds(30), maxRetries: 5)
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
        let r = try Rig(retryDelay: .milliseconds(30), maxRetries: 5)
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

    // OC-T9-I4. A configuration-change storm during a refusal: only one timer is ever pending, so with a long delay
    // the starts equal the notifications and nothing runs away on its own. (Each notification spends one retry.)
    @Test func aConfigurationChangeStormSpawnsNoExtraTimers() async throws {
        let r = try Rig(retryDelay: .seconds(30), maxRetries: 5)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        for _ in 0..<4 { r.postConfigurationChange() }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.backend.startCount == base + 4)
        #expect(r.errors.isEmpty)
        r.output.stop()
    }

    // OC-T9-I4b. A storm of config changes past the budget reports once per exhausted budget, never per notification.
    @Test func aLongStormReportsOnceNotPerNotification() async throws {
        let r = try Rig(retryDelay: .seconds(30), maxRetries: 5)
        let base = r.backend.startCount  // the prepare() start; everything below is counted after it
        downWithRefusal(r)
        for _ in 0..<6 { r.postConfigurationChange() }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(r.errors.count == 1)
        #expect(r.backend.startCount == base + 6)
    }
}
