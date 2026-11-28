import Testing
import Foundation
@testable import Cadence

private final class CancelSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _events: [String] = []
    var shutdownDelay: Duration = .milliseconds(150)
    var prepareDelay: Duration = .zero

    var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
    private func log(_ e: String) { lock.lock(); _events.append(e); lock.unlock() }

    func prepare() async throws {
        log("prepare-begin")
        if prepareDelay > .zero { try? await Task.sleep(for: prepareDelay) }
        log("prepare-end")
    }

    func synthesize(text: String, voice: String) async throws -> [Float] {
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        return [Float](repeating: 0.3, count: Int(0.3 * Double(words) * sampleRate))
    }

    func shutdown() async {
        log("shutdown-begin")
        if shutdownDelay > .zero { try? await Task.sleep(for: shutdownDelay) }
        log("shutdown-end")
    }
}

@MainActor
private final class CancelOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    private var enqueued = 0
    private var played = 0
    var playedFrames: Int { played = min(played + 1_200, enqueued); return played }
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) { enqueued += samples.count }
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() { enqueued = 0; played = 0 }
    func deactivateAudioSession() {}
}

@MainActor
private final class CancelRecorder {
    var failures: [String] = []
    var finished = 0
}

@MainActor
private func makeEngine(_ synth: CancelSynth) -> (PocketSpeechEngine, CancelRecorder) {
    var c = PocketSpeechEngine.Configuration()
    c.prepareTimeout = 0.5
    c.synthTimeout = 0.5
    c.alignTimeout = 0.15
    c.tick = .milliseconds(5)
    c.backPressurePoll = .milliseconds(10)
    c.stallLimit = 1.0
    c.interruptionRetry = .milliseconds(10)
    let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: CancelOutput(), configuration: c)
    let rec = CancelRecorder()
    engine.onFailure = { rec.failures.append($0) }
    engine.onFinishChapter = { rec.finished += 1 }
    return (engine, rec)
}

private let sampleChapter = "One two three. Four five six."

@MainActor
private func say(_ engine: PocketSpeechEngine) {
    engine.speak(text: sampleChapter, tokens: Tokenizer.tokenize(sampleChapter), from: 0, rate: 1.0, gender: .female)
}

@MainActor
private func waitUntil(timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return cond()
}

@MainActor
private func settle(_ synth: CancelSynth, quiet: Duration = .milliseconds(600)) async {
    var last = synth.events.count
    var stableSince = ContinuousClock.now
    let deadline = ContinuousClock.now + .seconds(8)
    while ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
        let now = synth.events.count
        if now != last { last = now; stableSince = ContinuousClock.now }
        else if ContinuousClock.now - stableSince >= quiet { return }
    }
}

private final class RanFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _ran = false
    var ran: Bool { lock.lock(); defer { lock.unlock() }; return _ran }
    func set() { lock.lock(); _ran = true; lock.unlock() }
}

@Suite(.serialized)
struct WorfTask047WithFirstResultCancelTests {

    @Test func aCallerCancelledBeforeTheCallNeverStartsTheOperationAndThrowsCancellation() async {
        let flag = RanFlag()
        let task = Task { () -> String in
            while !Task.isCancelled { await Task.yield() }
            do {
                _ = try await withFirstResult(timeout: 1) { flag.set(); return 1 }
                return "returned"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "other: \(error)"
            }
        }
        task.cancel()
        let outcome = await task.value
        try? await Task.sleep(for: .milliseconds(150))
        #expect(outcome == "cancelled")
        #expect(flag.ran == false)
    }

    @Test func aCallerNotCancelledStillGetsTheOperationResult() async throws {
        let flag = RanFlag()
        let value = try await withFirstResult(timeout: 1) { flag.set(); return 7 }
        #expect(value == 7)
        #expect(flag.ran)
    }
}

@Suite(.serialized) @MainActor
struct WorfTask047CancelInterleaveTests {

    @Test func aCancelledWarmUpDoesNotLetALaterWarmUpStartASecondLoad() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(250)
        let (engine, rec) = makeEngine(synth)
        engine.warmUp()
        engine.releaseModels()
        engine.warmUp()
        try? await Task.sleep(for: .milliseconds(60))
        engine.warmUp()
        engine.warmUp()
        #expect(await waitUntil { engine.isWarm })
        await settle(synth)
        #expect(synth.events == ["shutdown-begin", "shutdown-end", "prepare-begin", "prepare-end"])
        #expect(engine.isWarm)
        #expect(rec.failures.isEmpty)
    }

    @Test func aWarmUpCancelledWhileItsLoadIsInFlightLeavesTheEngineColdAndSilent() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(20)
        synth.prepareDelay = .milliseconds(200)
        let (engine, rec) = makeEngine(synth)
        engine.warmUp()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(synth.events == ["prepare-begin"])
        engine.releaseModels()
        await settle(synth)
        #expect(engine.isWarm == false)
        #expect(rec.failures.isEmpty)
        #expect(synth.events.filter { $0 == "shutdown-begin" }.count == 1)
    }

    @Test func warmingAgainAfterACancelledInFlightLoadLoadsExactlyOnceMoreAndSurvives() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(20)
        synth.prepareDelay = .milliseconds(200)
        let (engine, rec) = makeEngine(synth)
        engine.warmUp()
        try? await Task.sleep(for: .milliseconds(50))
        engine.releaseModels()
        engine.warmUp()
        #expect(await waitUntil(timeout: 5) { engine.isWarm })
        await settle(synth)
        #expect(synth.events.filter { $0 == "prepare-begin" }.count == 2)
        #expect(engine.isWarm)
        #expect(rec.failures.isEmpty)
    }

    @Test func releasingWhileASpeakIsLoadingStopsItSilentlyAndLeavesTheEngineCold() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(20)
        synth.prepareDelay = .milliseconds(200)
        let (engine, rec) = makeEngine(synth)
        say(engine)
        #expect(await waitUntil { synth.events.contains("prepare-begin") })
        engine.releaseModels()
        await settle(synth)
        #expect(rec.finished == 0)
        #expect(rec.failures.isEmpty)
        #expect(engine.isSpeaking == false)
        #expect(engine.isWarm == false)
    }

    @Test func releaseSpeakReleaseSpeakLoadsOnceAfterBothReleasesAndFinishesOnce() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(120)
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        say(engine)
        engine.releaseModels()
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        await settle(synth)
        #expect(Array(synth.events.prefix(5)) == ["shutdown-begin", "shutdown-end", "shutdown-begin", "shutdown-end", "prepare-begin"])
        #expect(synth.events.filter { $0 == "prepare-begin" }.count == 1)
        #expect(rec.finished == 1)
        #expect(rec.failures.isEmpty)
    }

    @Test func aStoppedSpeakThenAWarmUpAfterARelease_onlyTheWarmUpLoads() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(150)
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        say(engine)
        engine.stop()
        engine.warmUp()
        #expect(await waitUntil { engine.isWarm })
        await settle(synth)
        #expect(synth.events == ["shutdown-begin", "shutdown-end", "prepare-begin", "prepare-end"])
        #expect(rec.finished == 0)
        #expect(rec.failures.isEmpty)
    }

    @Test func twentyRapidReleaseWarmUpPairsRunEveryReleaseInOrderAndLoadOnlyForTheLastWarmUp() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .milliseconds(10)
        let (engine, rec) = makeEngine(synth)
        for _ in 0..<20 {
            engine.releaseModels()
            engine.warmUp()
        }
        #expect(await waitUntil(timeout: 8) { engine.isWarm })
        await settle(synth)
        let expected = Array(repeating: ["shutdown-begin", "shutdown-end"], count: 20).flatMap { $0 } + ["prepare-begin", "prepare-end"]
        #expect(synth.events == expected)
        #expect(rec.failures.isEmpty)
    }

    @Test func aWarmUpThatTimesOutReportsOnceAndTheNextWarmUpIsNotBlocked() async {
        let synth = CancelSynth()
        synth.shutdownDelay = .zero
        synth.prepareDelay = .seconds(2)
        let (engine, rec) = makeEngine(synth)
        engine.warmUp()
        #expect(await waitUntil { rec.failures.count == 1 })
        #expect(engine.isWarm == false)
        engine.warmUp()
        #expect(await waitUntil { synth.events.filter { $0 == "prepare-begin" }.count == 2 })
        #expect(rec.failures.count == 1)
    }
}
