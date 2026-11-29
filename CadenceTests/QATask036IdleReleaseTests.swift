import Testing
import Foundation
@testable import Cadence

private final class QASynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _events: [String] = []
    private var _loaded = false
    private var _prepareCalls = 0
    var prepareDelay: Duration = .zero
    var synthDelay: Duration = .zero
    var shutdownDelay: Duration = .milliseconds(20)
    var failPrepareFromCall: Int?

    var events: [String] { lock.withLock { _events } }
    var loaded: Bool { lock.withLock { _loaded } }
    var prepareCalls: Int { lock.withLock { _prepareCalls } }
    func count(_ e: String) -> Int { events.filter { $0 == e }.count }
    private func log(_ e: String) { lock.withLock { _events.append(e) } }

    func prepare() async throws {
        let n = lock.withLock { () -> Int in _prepareCalls += 1; return _prepareCalls }
        log("prepare-begin")
        if prepareDelay > .zero { try? await Task.sleep(for: prepareDelay) }
        if let f = failPrepareFromCall, n >= f {
            log("prepare-fail")
            throw HDSynthesisError.notPrepared
        }
        lock.withLock { _loaded = true }
        log("prepare-end")
    }

    func synthesize(text: String, voice: String) async throws -> [Float] {
        guard loaded else { log("synth-NOT-LOADED"); throw HDSynthesisError.notPrepared }
        log("synth-begin:\(text)")
        if synthDelay > .zero { try? await Task.sleep(for: synthDelay) }
        guard loaded else { log("synth-LOST-MODELS"); throw HDSynthesisError.notPrepared }
        log("synth-end:\(text)")
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        return [Float](repeating: 0.3, count: Int(0.3 * Double(words) * sampleRate))
    }

    func shutdown() async {
        lock.withLock { _loaded = false }
        log("shutdown-begin")
        if shutdownDelay > .zero { try? await Task.sleep(for: shutdownDelay) }
        log("shutdown-end")
    }
}

@MainActor
private final class QAOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    private var enqueued = 0
    private var played = 0
    private var reads = 0
    private var readsAtLastTick = 0
    private var pump: Task<Void, Never>?
    private(set) var paused = false
    private(set) var ticks = 0
    var playedFrames: Int {
        reads += 1
        return played
    }
    func tick(frames: Int = 1_200) {
        guard !paused else { return }
        played = min(played + frames, enqueued)
        ticks += 1
    }
    func prepare(sampleRate: Double) throws {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                guard let self else { return }
                if self.reads > self.readsAtLastTick {
                    self.readsAtLastTick = self.reads
                    self.tick()
                }
            }
        }
    }
    func enqueue(_ samples: [Float]) { enqueued += samples.count }
    func setPlaybackRate(_ rate: Double) {}
    func pause() { paused = true }
    func resume() { paused = false }
    func stop() {
        pump?.cancel()
        pump = nil
        enqueued = 0
        played = 0
        readsAtLastTick = 0
        paused = false
    }
    func deactivateAudioSession() {}
}

@MainActor
private final class QARecorder {
    var words: [Int] = []
    var failures: [String] = []
    var finished = 0
}

private let chapter = "Alpha bravo charlie delta. Echo foxtrot golf hotel. India juliet kilo lima. Mike november oscar papa. "
    + "Quebec romeo sierra tango. Uniform victor whiskey xray. Yankee zulu amber blue. Coral dune ember frost."
private let shortChapter = "One two. Three four."

@MainActor
private func make(_ synth: QASynth, idle: Duration = .milliseconds(250),
                  stall: TimeInterval = 1.0) -> (PocketSpeechEngine, QARecorder, QAOutput) {
    var c = PocketSpeechEngine.Configuration()
    c.prepareTimeout = 2
    c.synthTimeout = 2
    c.alignTimeout = 0.15
    c.tick = .milliseconds(5)
    c.backPressurePoll = .milliseconds(10)
    c.stallLimit = stall
    c.interruptionRetry = .milliseconds(10)
    c.idleRelease = idle
    c.maxLookAheadSentences = 3
    let output = QAOutput()
    let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: output, configuration: c)
    let rec = QARecorder()
    engine.onWord = { rec.words.append($0.tokenIndex) }
    engine.onFailure = { rec.failures.append($0) }
    engine.onFinishChapter = { rec.finished += 1 }
    return (engine, rec, output)
}

@MainActor
private func say(_ engine: PocketSpeechEngine, _ text: String = chapter, from: Int = 0) {
    engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: from, rate: 1.0, gender: .female)
}

@MainActor
private func waitUntil(timeout: TimeInterval = 8, _ cond: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return cond()
}

private func sleep(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

private func overlapViolations(_ events: [String]) -> [String] {
    var violations: [String] = []
    var shutdownActive = false
    for (i, e) in events.enumerated() {
        switch e {
        case "shutdown-begin":
            if shutdownActive { violations.append("#\(i) overlapping shutdowns") }
            shutdownActive = true
        case "shutdown-end": shutdownActive = false
        case "prepare-begin": if shutdownActive { violations.append("#\(i) prepare during shutdown") }
        default: break
        }
    }
    return violations
}

private let allWords = Array(0..<32)

@Suite(.serialized) @MainActor
struct QATask036IdleReleaseTests {

    @Test func defaultsAreTheSixtySecondNamedConstant() {
        #expect(PocketSpeechEngine.idleReleaseDelay == .seconds(60))
        #expect(PocketSpeechEngine.Configuration().idleRelease == .seconds(60))
    }

    @Test func pauseWaitPastDelayResumeReadsEveryWordExactlyOnceAndReloadsOnce() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth)
        say(engine)
        #expect(await waitUntil { rec.words.count >= 6 })
        engine.pause()
        let wordsAtPause = rec.words
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        #expect(engine.isWarm == false)
        #expect(synth.loaded == false)
        await sleep(100)
        #expect(rec.words == wordsAtPause)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
        #expect(rec.failures.isEmpty)
        #expect(synth.count("shutdown-begin") == 1)
        #expect(synth.prepareCalls == 2)
        #expect(synth.count("synth-NOT-LOADED") == 0)
        let began = synth.events.filter { $0.hasPrefix("synth-begin:") }
        #expect(began.count == 8)
        #expect(Set(began).count == 8)
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func releaseWaitsForSynthesisInFlightAndThatSentenceIsStillPlayed() async {
        let synth = QASynth()
        synth.synthDelay = .milliseconds(500)
        let (engine, rec, _) = make(synth, idle: .milliseconds(100))
        say(engine)
        #expect(await waitUntil { synth.events.contains { $0.hasPrefix("synth-begin:") } })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-begin") == 1 })
        let evs = synth.events
        let endIdx = evs.firstIndex { $0.hasPrefix("synth-end:") }
        let shutIdx = evs.firstIndex(of: "shutdown-begin")
        #expect(endIdx != nil && shutIdx != nil && endIdx! < shutIdx!)
        #expect(synth.count("synth-LOST-MODELS") == 0)
        #expect(rec.failures.isEmpty)
        synth.synthDelay = .zero
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
        #expect(rec.failures.isEmpty)
    }

    @Test func resumingBeforeTheDelayKeepsTheModelsAndEveryRepeatedCycleReadsEachWordOnce() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(300))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 2 })
        for _ in 0..<8 {
            engine.pause()
            await sleep(60)
            engine.resume()
            await sleep(30)
        }
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(synth.prepareCalls == 1)
        #expect(rec.failures.isEmpty)
    }

    @Test func repeatedReleaseAndReloadCyclesNeverSkipOrRepeatAWord() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(80))
        say(engine)
        for cycle in 1...3 {
            #expect(await waitUntil { rec.words.count >= cycle * 5 })
            engine.pause()
            #expect(await waitUntil { synth.count("shutdown-end") == cycle })
            engine.resume()
        }
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
        #expect(rec.failures.isEmpty)
        #expect(synth.count("shutdown-begin") == 3)
        #expect(synth.prepareCalls == 4)
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func aStaleCountdownFromAnEarlierPauseCannotReleaseALaterPause() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(500))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 2 })
        engine.pause()
        await sleep(300)
        engine.resume()
        engine.pause()
        await sleep(300)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
    }

    @Test func stopBeforeTheDelayCancelsTheCountdownAndTheNextRunIsNotReleased() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(300))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 2 })
        engine.pause()
        await sleep(100)
        engine.stop()
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(synth.count("shutdown-begin") == 0)
        #expect(Array(rec.words.suffix(32)) == allWords, "\(rec.words)")
        #expect(rec.failures.isEmpty)
        await sleep(500)
        #expect(synth.count("shutdown-begin") == 0)
    }

    @Test func speakOrSeekRightAfterTheReleaseReloadsAndStartsAtTheNewWord() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(80))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 3 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        rec.words.removeAll()
        say(engine, from: 16)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(16..<32))
        #expect(rec.failures.isEmpty)
        #expect(synth.prepareCalls == 2)
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func speakingAtTheMomentTheDelayExpiresNeverFailsAcrossManyOffsets() async {
        for offsetMs in [40, 60, 75, 80, 85, 90, 100, 130] {
            let synth = QASynth()
            let (engine, rec, _) = make(synth, idle: .milliseconds(80))
            say(engine)
            #expect(await waitUntil { rec.words.count >= 3 })
            engine.pause()
            await sleep(offsetMs)
            rec.words.removeAll()
            say(engine, from: 8)
            #expect(await waitUntil { rec.finished == 1 })
            #expect(rec.words == Array(8..<32), "offset \(offsetMs) \(rec.words)")
            #expect(rec.failures.isEmpty, "offset \(offsetMs)")
            #expect(synth.count("synth-NOT-LOADED") == 0, "offset \(offsetMs)")
            #expect(overlapViolations(synth.events).isEmpty, "offset \(offsetMs)")
        }
    }

    @Test func resumingAtTheMomentTheDelayExpiresNeverLosesOrRepeatsAWord() async {
        for offsetMs in [40, 70, 80, 90, 120] {
            let synth = QASynth()
            let (engine, rec, _) = make(synth, idle: .milliseconds(80))
            say(engine)
            #expect(await waitUntil { rec.words.count >= 3 })
            engine.pause()
            await sleep(offsetMs)
            engine.resume()
            #expect(await waitUntil { rec.finished == 1 })
            #expect(rec.words == allWords, "offset \(offsetMs) \(rec.words)")
            #expect(rec.failures.isEmpty, "offset \(offsetMs)")
            #expect(synth.count("synth-NOT-LOADED") == 0, "offset \(offsetMs)")
            #expect(overlapViolations(synth.events).isEmpty, "offset \(offsetMs)")
        }
    }

    @Test func explicitReleaseModelsRacingTheCountdownReleasesOnceAndNeverOverlaps() async {
        for offsetMs in [40, 70, 80, 90, 120] {
            let synth = QASynth()
            let (engine, rec, _) = make(synth, idle: .milliseconds(80))
            say(engine)
            #expect(await waitUntil { rec.words.count >= 3 })
            engine.pause()
            await sleep(offsetMs)
            engine.releaseModels()
            await sleep(300)
            #expect(overlapViolations(synth.events).isEmpty, "offset \(offsetMs)")
            #expect(rec.failures.isEmpty, "offset \(offsetMs)")
            let shutdowns = synth.count("shutdown-begin")
            #expect(shutdowns >= 1 && shutdowns <= 2, "offset \(offsetMs) shutdowns \(shutdowns)")
            #expect(engine.isSpeaking == false)
            rec.words.removeAll()
            say(engine)
            #expect(await waitUntil { rec.finished == 1 })
            #expect(rec.words == allWords, "offset \(offsetMs) \(rec.words)")
            #expect(rec.failures.isEmpty, "offset \(offsetMs)")
            #expect(synth.count("synth-NOT-LOADED") == 0, "offset \(offsetMs)")
        }
    }

    @Test func warmUpWhileReleasedAndPausedThenResumeStillPlaysEveryWordOnce() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(80))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 5 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        engine.warmUp()
        await sleep(100)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
        #expect(rec.failures.isEmpty)
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func deactivatingTheSessionWithTheCountdownPendingReleasesExactlyOnceNoLateSecondRelease() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(100))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 3 })
        engine.pause()
        await sleep(30)
        engine.deactivateAudioSession()
        await sleep(400)
        #expect(synth.count("shutdown-begin") == 1)
        #expect(engine.isSpeaking == false)
        #expect(rec.failures.isEmpty)
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        await sleep(300)
        #expect(synth.count("shutdown-begin") == 1)
    }

    @Test func aReloadThatFailsOnResumeReportsOneFailureAndNeverHangs() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(80))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 5 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        synth.failPrepareFromCall = 2
        engine.resume()
        #expect(await waitUntil { rec.failures.count >= 1 })
        await sleep(300)
        #expect(rec.failures.count == 1)
        #expect(rec.finished == 0)
        #expect(engine.isSpeaking == false)
    }

    @Test func pausingAgainWhileTheReloadIsStillRunningReleasesAfterItAndStillCompletes() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(80))
        say(engine)
        #expect(await waitUntil { rec.words.count >= 4 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        synth.prepareDelay = .milliseconds(300)
        engine.resume()
        await sleep(20)
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 2 })
        let evs = synth.events
        let lastPrepEnd = evs.lastIndex(of: "prepare-end")!
        let secondShutdown = evs.lastIndex(of: "shutdown-begin")!
        #expect(lastPrepEnd < secondShutdown)
        synth.prepareDelay = .zero
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords)
        #expect(rec.failures.isEmpty)
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func pausedAfterEverySentenceIsSynthesizedReleasesAndResumeNeedsNoReload() async {
        let synth = QASynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(80))
        say(engine, shortChapter)
        #expect(await waitUntil { synth.events.filter { $0.hasPrefix("synth-end:") }.count == 2 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == [0, 1, 2, 3])
        #expect(rec.failures.isEmpty)
        #expect(synth.prepareCalls == 1)
    }

    @Test func pausedBeforeTheFirstSentenceIsPlayedReleasesAndResumePlaysFromTheStart() async {
        let synth = QASynth()
        synth.prepareDelay = .milliseconds(150)
        let (engine, rec, _) = make(synth, idle: .milliseconds(40))
        say(engine)
        engine.pause()
        await sleep(400)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords, "\(rec.words)")
        #expect(rec.failures.isEmpty)
        #expect(synth.count("synth-NOT-LOADED") == 0)
    }

    @Test func theDelayExpiringInsideTheInitialPrepareNeverLeavesModelsLoadedWhilePausedAndResumeReadsEveryWordOnce() async {
        let synth = QASynth()
        synth.prepareDelay = .milliseconds(250)
        let (engine, rec, _) = make(synth, idle: .milliseconds(60))
        say(engine)
        #expect(await waitUntil { synth.count("prepare-begin") == 1 })
        engine.pause()
        #expect(await waitUntil { synth.count("prepare-end") >= 1 })
        await sleep(400)
        #expect(rec.words.isEmpty)
        #expect(synth.loaded == false, "models stay resident while paused after the delay already expired; events \(synth.events)")
        #expect(overlapViolations(synth.events).isEmpty)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords, "\(rec.words)")
        #expect(rec.failures.isEmpty)
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(synth.count("synth-LOST-MODELS") == 0)
    }

    @Test func pauseWithNothingSpeakingNeverArmsARelease() async {
        let synth = QASynth()
        let (engine, _, _) = make(synth, idle: .milliseconds(30))
        engine.pause()
        await sleep(200)
        #expect(synth.count("shutdown-begin") == 0)
    }


    @Test func resumingInsideTheInitialPrepareAfterTheDelayExpiredKeepsTheModelsAndNeverReloads() async {
        let synth = QASynth()
        synth.prepareDelay = .milliseconds(300)
        let (engine, rec, _) = make(synth, idle: .milliseconds(50))
        say(engine)
        #expect(await waitUntil { synth.count("prepare-begin") == 1 })
        engine.pause()
        await sleep(150)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords, "\(rec.words)")
        #expect(rec.failures.isEmpty)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(synth.prepareCalls == 1)
        #expect(synth.count("synth-NOT-LOADED") == 0)
    }

    @Test func stoppingInsideThePrepareAfterTheDelayExpiredNeverReleasesTheNextReading() async {
        let synth = QASynth()
        synth.prepareDelay = .milliseconds(250)
        let (engine, rec, _) = make(synth, idle: .milliseconds(50))
        say(engine)
        #expect(await waitUntil { synth.count("prepare-begin") == 1 })
        engine.pause()
        await sleep(120)
        engine.stop()
        #expect(await waitUntil { synth.count("prepare-end") == 1 })
        await sleep(200)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(rec.words.isEmpty)
        synth.prepareDelay = .zero
        say(engine, shortChapter)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == [0, 1, 2, 3], "\(rec.words)")
        #expect(rec.failures.isEmpty)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(synth.count("synth-NOT-LOADED") == 0)
    }

    @Test func repeatedPauseResumeCyclesInsideTheInitialPrepareNeverReleaseOrReload() async {
        let synth = QASynth()
        synth.prepareDelay = .milliseconds(700)
        let (engine, rec, _) = make(synth, idle: .milliseconds(50))
        say(engine)
        #expect(await waitUntil { synth.count("prepare-begin") == 1 })
        for _ in 0..<5 {
            engine.pause()
            await sleep(90)
            engine.resume()
            await sleep(10)
        }
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords, "\(rec.words)")
        #expect(rec.failures.isEmpty)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(synth.prepareCalls == 1)
    }

    @Test func releaseAtTheEndOfTheInitialPrepareSynthesizesNothingWhilePausedAndReloadsExactlyOncePerRelease() async {
        let synth = QASynth()
        synth.prepareDelay = .milliseconds(250)
        let (engine, rec, _) = make(synth, idle: .milliseconds(50))
        say(engine)
        #expect(await waitUntil { synth.count("prepare-begin") == 1 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        await sleep(300)
        #expect(synth.events.filter { $0.hasPrefix("synth-begin:") }.isEmpty, "\(synth.events)")
        #expect(rec.words.isEmpty)
        engine.resume()
        #expect(await waitUntil { synth.prepareCalls == 2 })
        #expect(await waitUntil { rec.words.count >= 6 })
        engine.pause()
        let atSecondPause = rec.words
        #expect(await waitUntil { synth.count("shutdown-end") == 2 })
        let began = synth.events.filter { $0.hasPrefix("synth-begin:") }.count
        await sleep(300)
        #expect(synth.events.filter { $0.hasPrefix("synth-begin:") }.count == began)
        #expect(rec.words == atSecondPause)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == allWords, "\(rec.words)")
        #expect(rec.failures.isEmpty)
        #expect(synth.prepareCalls == 3)
        #expect(synth.count("shutdown-begin") == 2)
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func resumingAtEveryOffsetAroundTheEndOfTheInitialPrepareReloadsOncePerReleaseAndReadsEveryWordOnce() async {
        for offset in [150, 220, 245, 255, 280, 400] {
            let synth = QASynth()
            synth.prepareDelay = .milliseconds(250)
            let (engine, rec, _) = make(synth, idle: .milliseconds(50))
            say(engine)
            #expect(await waitUntil { synth.count("prepare-begin") == 1 })
            engine.pause()
            await sleep(offset)
            engine.resume()
            #expect(await waitUntil { rec.finished == 1 }, "offset \(offset)")
            #expect(rec.words == allWords, "offset \(offset): \(rec.words)")
            #expect(rec.failures.isEmpty, "offset \(offset)")
            let releases = synth.count("shutdown-begin")
            #expect(releases <= 1, "offset \(offset)")
            #expect(synth.prepareCalls == 1 + releases, "offset \(offset): \(synth.events)")
            #expect(synth.count("synth-NOT-LOADED") == 0, "offset \(offset)")
            #expect(synth.count("synth-LOST-MODELS") == 0, "offset \(offset)")
            #expect(overlapViolations(synth.events).isEmpty, "offset \(offset)")
        }
    }
}
