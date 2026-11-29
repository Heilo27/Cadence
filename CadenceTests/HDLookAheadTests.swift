import Testing
import Foundation
@testable import Cadence

@MainActor
private final class ClockedOutput: HDAudioOutput {
    static let timeScale = 10.0
    var onError: ((String) -> Void)?
    let sampleRate = 24_000.0
    var frozen = false
    private(set) var buffers: [[Float]] = []
    private(set) var enqueuedFrames = 0
    private(set) var underruns = 0
    private(set) var gapSeconds = 0.0
    private(set) var starveAt: [Int] = []
    private var playhead = 0.0
    private var started = false
    private var starved = false
    private var rate = 1.0
    private var lastSync = ContinuousClock.now

    var queuedSeconds: Double { Double(enqueuedFrames) / sampleRate }

    private func sync() {
        let now = ContinuousClock.now
        let elapsed = lastSync.duration(to: now)
        lastSync = now
        guard started, !frozen, !starved else { return }
        let seconds = (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * Self.timeScale
        let target = playhead + seconds * sampleRate * rate
        if target >= Double(enqueuedFrames) {
            gapSeconds += (target - Double(enqueuedFrames)) / (sampleRate * rate)
            playhead = Double(enqueuedFrames)
            starved = true
        } else {
            playhead = target
        }
    }

    var playedFrames: Int {
        sync()
        return Int(playhead)
    }

    func prepare(sampleRate: Double) throws {}

    func enqueue(_ samples: [Float]) {
        sync()
        if starved {
            underruns += 1
            starveAt.append(buffers.count)
            starved = false
        }
        started = true
        buffers.append(samples)
        enqueuedFrames += samples.count
    }

    func setPlaybackRate(_ rate: Double) { sync(); self.rate = rate }
    func pause() {}
    func resume() {}
    func stop() {}
    func deactivateAudioSession() {}
}

private struct ClockedSynth: PocketSynthesizing {
    let sampleRate = 24_000.0
    let realtimeFactor: Double

    func prepare() async throws {}

    func synthesize(text: String, voice: String) async throws -> [Float] {
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        let virtualSeconds = Double(n) / sampleRate / realtimeFactor
        try await Task.sleep(for: .seconds(virtualSeconds / ClockedOutput.timeScale))
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }

    func shutdown() async {}
}

@MainActor
private final class Outcome {
    var finished = false
    var failures: [String] = []
}

private func config() -> PocketSpeechEngine.Configuration {
    var c = PocketSpeechEngine.Configuration()
    c.tick = .milliseconds(5)
    c.backPressurePoll = .milliseconds(5)
    c.stallLimit = 60
    return c
}

private func sentence(words: Int, tag: String = "alpha") -> String {
    (0..<words).map { $0 == 0 ? tag.capitalized : tag }.joined(separator: " ") + "."
}

private func chapterText(shortBefore: Int, longWords: Int, shortAfter: Int) -> String {
    let short = sentence(words: 9)
    let long = sentence(words: longWords, tag: "bravo")
    return (Array(repeating: short, count: shortBefore) + [long] + Array(repeating: short, count: shortAfter))
        .joined(separator: " ")
}

@MainActor
private func waitUntil(timeout: TimeInterval = 20, _ cond: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return cond()
}

@Suite(.serialized) @MainActor
struct HDLookAheadTests {

    private func start(text: String, rate: Double, frozen: Bool = false,
                       configuration: PocketSpeechEngine.Configuration = config()) -> (ClockedOutput, PocketSpeechEngine, Outcome) {
        let out = ClockedOutput()
        out.frozen = frozen
        let engine = PocketSpeechEngine(synthesizer: ClockedSynth(realtimeFactor: 3), aligner: nil,
                                        output: out, configuration: configuration)
        let outcome = Outcome()
        engine.onFinishChapter = { outcome.finished = true }
        engine.onFailure = { outcome.failures.append($0) }
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: rate, gender: .female)
        return (out, engine, outcome)
    }

    @Test func aLongSentenceAfterShortOnesDoesNotUnderrun() async {
        let text = chapterText(shortBefore: 20, longWords: 83, shortAfter: 4)
        let (out, engine, outcome) = start(text: text, rate: 1.0)
        #expect(await waitUntil(timeout: 60) { outcome.finished })
        #expect(outcome.failures.isEmpty)
        #expect(out.underruns == 0, "underran \(out.underruns) times, \(out.gapSeconds) s of silence at \(out.starveAt) of \(out.buffers.count)")
        engine.stop()
    }

    @Test func aLongSentenceAfterShortOnesDoesNotUnderrunAtFasterSpeed() async {
        let text = chapterText(shortBefore: 20, longWords: 83, shortAfter: 4)
        let (out, engine, outcome) = start(text: text, rate: 1.5)
        #expect(await waitUntil(timeout: 60) { outcome.finished })
        #expect(outcome.failures.isEmpty)
        #expect(out.underruns == 0, "underran \(out.underruns) times, \(out.gapSeconds) s of silence at \(out.starveAt) of \(out.buffers.count)")
        engine.stop()
    }

    @Test func queuedAudioIsBoundedByTheSecondsCeiling() async {
        let text = Array(repeating: sentence(words: 9), count: 40).joined(separator: " ")
        let (out, engine, _) = start(text: text, rate: 1.0, frozen: true)
        let ceiling = config().lookAheadSeconds
        #expect(await waitUntil { out.queuedSeconds >= ceiling })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(out.queuedSeconds >= ceiling)
        #expect(out.queuedSeconds < ceiling + 5, "queued \(out.queuedSeconds) s")
        #expect(out.buffers.count < 40)
        engine.stop()
    }

    @Test func queuedAudioIsBoundedBySentenceCeilingForTinySentences() async {
        let text = Array(repeating: "Hi.", count: 60).joined(separator: " ")
        var c = config()
        c.maxLookAheadSentences = 4
        let (out, engine, _) = start(text: text, rate: 1.0, frozen: true, configuration: c)
        #expect(await waitUntil { out.buffers.count >= 4 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(out.buffers.count == 4)
        #expect(out.queuedSeconds < c.lookAheadSeconds)
        engine.stop()
    }

    @Test func fasterSpeedQueuesMoreAudioForTheSamePlaybackSeconds() async {
        let text = Array(repeating: sentence(words: 9), count: 60).joined(separator: " ")
        let (slow, slowEngine, _) = start(text: text, rate: 1.0, frozen: true)
        let (fast, fastEngine, _) = start(text: text, rate: 1.5, frozen: true)
        #expect(await waitUntil { slow.queuedSeconds >= 15 && fast.queuedSeconds >= 22 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(slow.queuedSeconds < 20, "slow queued \(slow.queuedSeconds) s")
        #expect(fast.queuedSeconds >= 22, "fast queued \(fast.queuedSeconds) s")
        slowEngine.stop()
        fastEngine.stop()
    }

    @Test func lookAheadDepthAtAnOutOfRangeRateMatchesTheNearestOfferedSpeed() async {
        let text = Array(repeating: sentence(words: 9), count: 60).joined(separator: " ")
        let (atCap, capEngine, _) = start(text: text, rate: 1.5, frozen: true)
        let (above, aboveEngine, _) = start(text: text, rate: 3.0, frozen: true)
        let (atFloor, floorEngine, _) = start(text: text, rate: 0.7, frozen: true)
        let (below, belowEngine, _) = start(text: text, rate: 0.3, frozen: true)
        #expect(await waitUntil { atCap.queuedSeconds >= 22 && above.queuedSeconds >= 22 && atFloor.queuedSeconds >= 10 && below.queuedSeconds >= 10 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(above.buffers.count == atCap.buffers.count, "3.0x queued \(above.buffers.count), 1.5x queued \(atCap.buffers.count)")
        #expect(below.buffers.count == atFloor.buffers.count, "0.3x queued \(below.buffers.count), 0.7x queued \(atFloor.buffers.count)")
        #expect(atCap.buffers.count > atFloor.buffers.count)
        capEngine.stop()
        aboveEngine.stop()
        floorEngine.stop()
        belowEngine.stop()
    }
}
