import Testing
import Foundation
@testable import Cadence

private final class ProdSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _events: [String] = []
    private var _loaded = false
    private var _prepareCalls = 0
    var synthDelay: Duration = .zero
    var shutdownDelay: Duration = .milliseconds(20)

    var events: [String] { lock.withLock { _events } }
    var loaded: Bool { lock.withLock { _loaded } }
    var prepareCalls: Int { lock.withLock { _prepareCalls } }
    func count(_ e: String) -> Int { events.filter { $0 == e }.count }
    func began() -> [String] { events.filter { $0.hasPrefix("synth-begin:") } }
    func ended() -> [String] { events.filter { $0.hasPrefix("synth-end:") } }
    private func log(_ e: String) { lock.withLock { _events.append(e) } }

    func prepare() async throws {
        lock.withLock { _prepareCalls += 1 }
        log("prepare-begin")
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
private final class ProdOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    private var enqueued = 0
    private var played = 0
    private var reads = 0
    private var readsAtLastTick = 0
    private var pump: Task<Void, Never>?
    private(set) var paused = false
    private(set) var maxLeadFrames = 0
    var playedFrames: Int {
        reads += 1
        return played
    }
    func prepare(sampleRate: Double) throws {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                guard let self else { return }
                if self.reads > self.readsAtLastTick {
                    self.readsAtLastTick = self.reads
                    if !self.paused { self.played = min(self.played + 1_200, self.enqueued) }
                }
            }
        }
    }
    func enqueue(_ samples: [Float]) {
        enqueued += samples.count
        maxLeadFrames = max(maxLeadFrames, enqueued - played)
    }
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
private final class ProdRecorder {
    var words: [Int] = []
    var failures: [String] = []
    var finished = 0
}

private let wordsPerSentence = 8
private let sentenceCount = 40
private let totalWords = wordsPerSentence * sentenceCount

private func longChapter() -> String {
    let letters = Array("abcdefghijklmnopqrstuvwxyz")
    func word(_ i: Int) -> String { String([Character(letters[(i / 26) % 26].uppercased()), letters[i % 26], "x"]) }
    return (0..<sentenceCount).map { s in
        (0..<wordsPerSentence).map { word(s * wordsPerSentence + $0) }.joined(separator: " ") + "."
    }.joined(separator: " ")
}

@MainActor
private func make(_ synth: ProdSynth, idle: Duration) -> (PocketSpeechEngine, ProdRecorder, ProdOutput) {
    var c = PocketSpeechEngine.Configuration()
    c.prepareTimeout = 2
    c.synthTimeout = 2
    c.alignTimeout = 0.15
    c.tick = .milliseconds(5)
    c.backPressurePoll = .milliseconds(10)
    c.stallLimit = 2.0
    c.interruptionRetry = .milliseconds(10)
    c.idleRelease = idle
    let output = ProdOutput()
    let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: output, configuration: c)
    let rec = ProdRecorder()
    engine.onWord = { rec.words.append($0.tokenIndex) }
    engine.onFailure = { rec.failures.append($0) }
    engine.onFinishChapter = { rec.finished += 1 }
    return (engine, rec, output)
}

@MainActor
private func say(_ engine: PocketSpeechEngine, _ text: String, rate: Double = 1.0) {
    engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: rate, gender: .female)
}

@MainActor
private func waitUntil(timeout: TimeInterval = 30, _ cond: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return cond()
}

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

private let sentenceFrames = Int(0.3 * Double(wordsPerSentence) * 24_000.0)
private let gapAllowanceFrames = 24_000
private let ceilingFrames = 15 * 24_000 + sentenceFrames + gapAllowanceFrames
private let fastCeilingFrames = Int(15.0 * 1.5 * 24_000.0) + sentenceFrames + gapAllowanceFrames
private let threeSentenceFrames = 3 * sentenceFrames

@Suite(.serialized) @MainActor
struct QATask054ProductionConfigIdleTests {

    @Test func theDefaultConfigurationIsFifteenSecondsAndTwentyFourSentences() {
        let c = PocketSpeechEngine.Configuration()
        #expect(c.lookAheadSeconds == 15)
        #expect(c.maxLookAheadSentences == 24)
    }

    @Test func idleReleaseAndReloadWorkWithTheProducerParkedAtTheFifteenSecondCeiling() async {
        let synth = ProdSynth()
        let (engine, rec, output) = make(synth, idle: .milliseconds(250))
        say(engine, longChapter())
        #expect(await waitUntil { synth.ended().count >= 8 && rec.words.count >= 16 })
        engine.pause()
        let beganAtPause = synth.began().count
        let wordsAtPause = rec.words
        #expect(beganAtPause > 3)
        #expect(beganAtPause < sentenceCount)
        #expect(output.maxLeadFrames > threeSentenceFrames, "lead \(output.maxLeadFrames) began \(beganAtPause) words \(wordsAtPause.count)")
        #expect(output.maxLeadFrames <= ceilingFrames, "lead \(output.maxLeadFrames) ceiling \(ceilingFrames)")
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        #expect(engine.isWarm == false)
        #expect(synth.loaded == false)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(rec.words == wordsAtPause)
        #expect(synth.began().count == beganAtPause)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(0..<totalWords))
        #expect(rec.failures.isEmpty)
        #expect(synth.count("shutdown-begin") == 1)
        #expect(synth.prepareCalls == 2, "prep \(synth.prepareCalls) \(synth.events.filter { !$0.hasPrefix("synth-") })")
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(synth.count("synth-LOST-MODELS") == 0)
        #expect(synth.began().count == sentenceCount, "began \(synth.began().count)")
        #expect(Set(synth.began()).count == sentenceCount, "uniq \(Set(synth.began()).count) \(synth.began().prefix(3))")
        #expect(output.maxLeadFrames <= ceilingFrames, "lead \(output.maxLeadFrames) ceiling \(ceilingFrames)")
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func idleReleaseWithASynthesisInFlightAtPauseStillReloadsAndFinishesEveryWordOnce() async {
        let synth = ProdSynth()
        synth.synthDelay = .milliseconds(150)
        let (engine, rec, output) = make(synth, idle: .milliseconds(200))
        say(engine, longChapter())
        #expect(await waitUntil { synth.ended().count >= 4 && synth.began().count > synth.ended().count })
        let inFlightAtPause = synth.began().count - synth.ended().count
        engine.pause()
        #expect(inFlightAtPause == 1)
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        let beganAtRelease = synth.began().count
        #expect(beganAtRelease < sentenceCount)
        #expect(synth.ended().count == beganAtRelease)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(0..<totalWords))
        #expect(rec.failures.isEmpty)
        #expect(synth.prepareCalls == 2, "prep \(synth.prepareCalls) \(synth.events.filter { !$0.hasPrefix("synth-") })")
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(synth.count("synth-LOST-MODELS") == 0)
        #expect(Set(synth.began()).count == sentenceCount, "uniq \(Set(synth.began()).count) \(synth.began().prefix(3))")
        #expect(synth.began().count == sentenceCount, "began \(synth.began().count)")
        #expect(output.maxLeadFrames <= ceilingFrames, "lead \(output.maxLeadFrames) ceiling \(ceilingFrames)")
        #expect(overlapViolations(synth.events).isEmpty)
    }

    @Test func theBufferedLeadScalesWithPlaybackRateAndStaysUnderItsCeiling() async {
        let synth = ProdSynth()
        let (engine, rec, output) = make(synth, idle: .seconds(60))
        say(engine, longChapter(), rate: 1.5)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(0..<totalWords))
        #expect(output.maxLeadFrames > ceilingFrames, "lead \(output.maxLeadFrames) normal ceiling \(ceilingFrames)")
        #expect(output.maxLeadFrames <= fastCeilingFrames, "lead \(output.maxLeadFrames) fast ceiling \(fastCeilingFrames)")
        #expect(rec.failures.isEmpty)
    }

    @Test func aPauseShorterThanTheIdleDelayKeepsTheModelsAndNeverReloads() async {
        let synth = ProdSynth()
        let (engine, rec, _) = make(synth, idle: .seconds(60))
        say(engine, longChapter())
        #expect(await waitUntil { rec.words.count >= 16 })
        engine.pause()
        try? await Task.sleep(for: .milliseconds(300))
        let beganDuringPause = synth.began().count
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(0..<totalWords))
        #expect(beganDuringPause < sentenceCount)
        #expect(synth.prepareCalls == 1)
        #expect(synth.count("shutdown-begin") == 0)
        #expect(synth.began().count == sentenceCount, "began \(synth.began().count)")
        #expect(rec.failures.isEmpty)
    }

    @Test func pausingAfterTheProducerIsDoneReleasesButResumeDoesNotReloadAndTheTailIsStillRead() async {
        let synth = ProdSynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(200))
        let text = "Aa bb cc dd. Ee ff gg hh. Ii jj kk ll."
        say(engine, text)
        #expect(await waitUntil { synth.ended().count == 3 && rec.words.count >= 2 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        let wordsAtPause = rec.words
        #expect(wordsAtPause.count < 12)
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(0..<12))
        #expect(synth.prepareCalls == 1)
        #expect(synth.began().count == 3)
        #expect(rec.failures.isEmpty)
    }

    @Test func stopAfterAnIdleReleaseThenSpeakAgainReloadsOnceAndReadsTheWholeChapterFresh() async {
        let synth = ProdSynth()
        let (engine, rec, _) = make(synth, idle: .milliseconds(200))
        let text = longChapter()
        say(engine, text)
        #expect(await waitUntil { rec.words.count >= 16 && synth.ended().count >= 8 })
        engine.pause()
        #expect(await waitUntil { synth.count("shutdown-end") == 1 })
        engine.stop()
        rec.words.removeAll()
        rec.finished = 0
        say(engine, text)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words == Array(0..<totalWords))
        #expect(rec.failures.isEmpty)
        #expect(synth.prepareCalls == 2, "prep \(synth.prepareCalls) \(synth.events.filter { !$0.hasPrefix("synth-") })")
        #expect(synth.count("synth-NOT-LOADED") == 0)
        #expect(overlapViolations(synth.events).isEmpty)
    }
}
