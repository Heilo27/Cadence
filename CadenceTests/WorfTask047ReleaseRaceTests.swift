import Testing
import Foundation
@testable import Cadence

private final class WorfSynth: PocketSynthesizing, @unchecked Sendable {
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
private final class WorfOutput: HDAudioOutput {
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
private final class WorfRecorder {
    var failures: [String] = []
    var finished = 0
}

@MainActor
private func makeEngine(_ synth: WorfSynth) -> (PocketSpeechEngine, WorfRecorder) {
    var c = PocketSpeechEngine.Configuration()
    c.prepareTimeout = 0.5
    c.synthTimeout = 0.5
    c.alignTimeout = 0.15
    c.tick = .milliseconds(5)
    c.backPressurePoll = .milliseconds(10)
    c.stallLimit = 1.0
    c.interruptionRetry = .milliseconds(10)
    let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: WorfOutput(), configuration: c)
    let rec = WorfRecorder()
    engine.onFailure = { rec.failures.append($0) }
    engine.onFinishChapter = { rec.finished += 1 }
    return (engine, rec)
}

private let chapter = "One two three. Four five six."

@MainActor
private func say(_ engine: PocketSpeechEngine) {
    engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1.0, gender: .female)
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
private func settle(_ synth: WorfSynth, quiet: Duration = .milliseconds(500)) async {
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

private func overlapViolations(_ events: [String]) -> [String] {
    var violations: [String] = []
    var shutdownActive = false
    for (i, e) in events.enumerated() {
        switch e {
        case "shutdown-begin":
            if shutdownActive { violations.append("#\(i) shutdown began while another shutdown was running") }
            shutdownActive = true
        case "shutdown-end":
            shutdownActive = false
        case "prepare-begin":
            if shutdownActive { violations.append("#\(i) prepare began while a shutdown was running") }
        default: break
        }
    }
    return violations
}

@Suite(.serialized) @MainActor
struct WorfTask047ReleaseRaceTests {

    @Test func speakingRightAfterReleaseLoadsOnlyAfterTheReleaseFinished() async {
        let synth = WorfSynth()
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(Array(synth.events.prefix(3)) == ["shutdown-begin", "shutdown-end", "prepare-begin"])
        #expect(rec.failures.isEmpty)
        #expect(synth.events.filter { $0 == "shutdown-begin" }.count == 1)
    }

    @Test func warmingUpRightAfterReleaseLoadsOnlyAfterTheReleaseFinishedAndTheNewLoadSurvives() async {
        let synth = WorfSynth()
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        engine.warmUp()
        #expect(await waitUntil { engine.isWarm })
        #expect(synth.events == ["shutdown-begin", "shutdown-end", "prepare-begin", "prepare-end"])
        #expect(rec.failures.isEmpty)
    }

    @Test func deactivatingTheSessionThenSpeakingDoesNotLoadDuringTheTeardown() async {
        let synth = WorfSynth()
        let (engine, rec) = makeEngine(synth)
        engine.deactivateAudioSession()
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(Array(synth.events.prefix(3)) == ["shutdown-begin", "shutdown-end", "prepare-begin"])
    }

    @Test func backToBackReleasesRunOneAfterTheOtherNeverOverlapped() async {
        let synth = WorfSynth()
        let (engine, _) = makeEngine(synth)
        engine.releaseModels()
        engine.releaseModels()
        engine.releaseModels()
        await settle(synth)
        #expect(synth.events == ["shutdown-begin", "shutdown-end", "shutdown-begin", "shutdown-end",
                                 "shutdown-begin", "shutdown-end"])
    }

    @Test func releasesThenSpeakWaitsForEveryQueuedRelease() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(100)
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        engine.releaseModels()
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(Array(synth.events.prefix(5)) == ["shutdown-begin", "shutdown-end", "shutdown-begin", "shutdown-end", "prepare-begin"])
    }

    @Test func stoppingWhileTheReleaseIsStillRunningNeverLoadsTheModels() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(200)
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        say(engine)
        engine.stop()
        await settle(synth, quiet: .milliseconds(600))
        #expect(synth.events == ["shutdown-begin", "shutdown-end"])
        #expect(rec.finished == 0)
        #expect(rec.failures.isEmpty)
        #expect(engine.isSpeaking == false)
    }

    @Test func aSupersededSpeakWaitingOnTheReleaseNeverLoadsTheModelsOnItsBehalf() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(200)
        let (engine, rec) = makeEngine(synth)
        engine.releaseModels()
        say(engine)
        say(engine)
        #expect(await waitUntil { rec.finished == 1 })
        await settle(synth)
        #expect(synth.events.filter { $0 == "prepare-begin" }.count == 1)
        #expect(overlapViolations(synth.events).isEmpty)
        #expect(rec.finished == 1)
    }

    @Test func releasingAgainWhileASpeakWaitsOnTheFirstReleaseNeverLoadsTheModels() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(200)
        let (engine, _) = makeEngine(synth)
        engine.releaseModels()
        say(engine)
        engine.releaseModels()
        await settle(synth, quiet: .milliseconds(600))
        #expect(synth.events == ["shutdown-begin", "shutdown-end", "shutdown-begin", "shutdown-end"])
    }

    @Test func aWarmUpCancelledByALaterReleaseNeverLoadsTheModelsItWasCancelledFor() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(200)
        let (engine, _) = makeEngine(synth)
        engine.releaseModels()
        engine.warmUp()
        engine.releaseModels()
        await settle(synth, quiet: .milliseconds(700))
        #expect(synth.events.filter { $0 == "prepare-begin" }.isEmpty,
                "a warm-up cancelled by a release still loaded the models: \(synth.events)")
        #expect(engine.isWarm == false)
    }

    @Test func aWarmUpCancelledByALaterReleaseNeverOverlapsTheSecondShutdown() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(200)
        synth.prepareDelay = .milliseconds(80)
        let (engine, _) = makeEngine(synth)
        engine.releaseModels()
        engine.warmUp()
        engine.releaseModels()
        await settle(synth, quiet: .milliseconds(700))
        let events = synth.events
        let lastShutdownEnd = events.lastIndex(of: "shutdown-end") ?? -1
        let loadsAfterFinalRelease = events.enumerated().filter { $0.element == "prepare-begin" && $0.offset > lastShutdownEnd }
        #expect(loadsAfterFinalRelease.isEmpty, "models were loaded after the final release finished: \(events)")
    }

    @Test func interleavedReleaseWarmUpAndSpeakNeverOverlapTeardownWithLoad() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(60)
        synth.prepareDelay = .milliseconds(30)
        let (engine, rec) = makeEngine(synth)
        engine.warmUp()
        engine.releaseModels()
        engine.warmUp()
        engine.releaseModels()
        say(engine)
        engine.releaseModels()
        engine.warmUp()
        engine.releaseModels()
        await settle(synth, quiet: .milliseconds(800))
        #expect(overlapViolations(synth.events).isEmpty, "\(overlapViolations(synth.events))")
        #expect(synth.events.filter { $0 == "shutdown-begin" }.count == 4)
        #expect(synth.events.filter { $0 == "shutdown-end" }.count == 4)
        #expect(rec.failures.isEmpty)
    }

    @Test func afterAnyInterleavingTheLastLoadRequestedIsTheOneThatSurvives() async {
        let synth = WorfSynth()
        synth.shutdownDelay = .milliseconds(60)
        synth.prepareDelay = .milliseconds(30)
        let (engine, rec) = makeEngine(synth)
        engine.warmUp()
        engine.releaseModels()
        engine.warmUp()
        engine.releaseModels()
        engine.warmUp()
        #expect(await waitUntil { engine.isWarm })
        await settle(synth)
        let events = synth.events
        let lastShutdownEnd = events.lastIndex(of: "shutdown-end") ?? -1
        let lastPrepareEnd = events.lastIndex(of: "prepare-end") ?? -1
        #expect(lastPrepareEnd > lastShutdownEnd, "the surviving load finished before the last release: \(events)")
        #expect(engine.isWarm)
        #expect(rec.failures.isEmpty)
        #expect(overlapViolations(events).isEmpty)
    }

    @Test func releaseWithNothingLoadedAndNoFollowUpStillShutsDownExactlyOnce() async {
        let synth = WorfSynth()
        let (engine, _) = makeEngine(synth)
        engine.releaseModels()
        await settle(synth)
        #expect(synth.events == ["shutdown-begin", "shutdown-end"])
        #expect(engine.isWarm == false)
    }
}
