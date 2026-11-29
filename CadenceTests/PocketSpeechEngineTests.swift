import Testing
import Foundation
import AVFoundation
@testable import Cadence

// Engine-level tests: the real PocketSpeechEngine, with the synthesizer, recognizer and
// audio output replaced by stubs. Every failure must surface once, asynchronously, with a
// "HD Voice" reason, and leave the engine idle.

// MARK: - Stubs

private enum Behavior {
    case good
    case throwing
    case nan
    case silent
    case empty
    case hang
    /// The first sentence is delivered promptly, then every later request takes far longer than any
    /// stall limit but returns before `synthTimeout`: the listener hears a gap, not a hung call.
    case slowAfterFirst
    case strayPadded
    case pauseInside
}

private final class StubSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _voices: [String] = []
    private var _texts: [String] = []
    var behavior: Behavior
    var prepareBehavior: Behavior = .good
    /// How long `.slowAfterFirst` makes every request after the first take.
    var slowDelay: Duration = .seconds(5)
    var shutdownDelay: Duration = .zero
    private var _loaded = false
    private var isLoaded: Bool { lock.lock(); defer { lock.unlock() }; return _loaded }
    private func setLoaded(_ value: Bool) { lock.lock(); _loaded = value; lock.unlock() }
    private var _events: [String] = []
    var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
    private func log(_ event: String) { lock.lock(); _events.append(event); lock.unlock() }

    init(_ behavior: Behavior = .good) { self.behavior = behavior }

    var voices: [String] { lock.lock(); defer { lock.unlock() }; return _voices }
    var texts: [String] { lock.lock(); defer { lock.unlock() }; return _texts }

    struct Boom: Error, CustomStringConvertible { var description: String { "boom" } }

    private func record(text: String, voice: String) {
        lock.lock(); defer { lock.unlock() }
        _voices.append(voice); _texts.append(text)
    }

    func prepare() async throws {
        log("prepare")
        switch prepareBehavior {
        case .throwing: throw Boom()
        case .hang: try await Task.sleep(for: .seconds(60))
        default: break
        }
        setLoaded(true)
    }

    func synthesize(text: String, voice: String) async throws -> [Float] {
        guard isLoaded else { throw Boom() }
        record(text: text, voice: voice)
        if case .slowAfterFirst = behavior, texts.count > 1 { try await Task.sleep(for: slowDelay) }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        switch behavior {
        case .good, .slowAfterFirst:
            return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
        case .strayPadded:
            func burst(_ seconds: Double) -> [Float] {
                (0..<Int(seconds * sampleRate)).map { i in i == 0 ? 0.4 : Float(sin(Double(i) * 0.31)) * 0.3 }
            }
            func quiet(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * sampleRate)) }
            let speech = (0..<n).map { i in Float(sin(Double(i) * 0.05)) * 0.5 }
            return burst(0.2) + quiet(0.25) + speech + quiet(0.24) + burst(0.15)
        case .pauseInside:
            func burst(_ seconds: Double) -> [Float] {
                (0..<Int(seconds * sampleRate)).map { i in Float(sin(Double(i) * 0.05)) * 0.5 }
            }
            return burst(0.25) + [Float](repeating: 0, count: Int(0.2 * sampleRate)) + burst(0.3)
        case .throwing: throw Boom()
        case .nan:
            var a = [Float](repeating: 0.5, count: n); a[n / 2] = .nan; return a
        case .silent: return [Float](repeating: 0, count: n)
        case .empty: return []
        case .hang:
            try await Task.sleep(for: .seconds(60))
            return []
        }
    }

    func shutdown() async {
        log("shutdown-begin")
        setLoaded(false)
        if shutdownDelay > .zero { try? await Task.sleep(for: shutdownDelay) }
        log("shutdown-end")
    }
}

private struct StubAligner: WordAligning {
    enum Mode { case nilResult, fewer, more, hang }
    let mode: Mode
    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]? {
        switch mode {
        case .nilResult: return nil
        case .fewer: return [RecognizedWord(text: "zzz", start: 0.1, end: 0.2)]
        case .more: return (0..<40).map { RecognizedWord(text: "extra\($0)", start: Double($0) * 0.01, end: Double($0) * 0.01 + 0.005) }
        case .hang:
            try? await Task.sleep(for: .seconds(60))
            return nil
        }
    }
}

@MainActor
private final class StubOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var autoAdvance = true
    var step = 1_200
    private var enqueued = 0
    private var played = 0
    private(set) var buffers: [[Float]] = []
    private var paused = false
    private(set) var stopCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var preparedRates: [Double] = []
    private(set) var playbackRates: [Double] = []
    var prepareError: Error?
    /// Errors thrown by the next `prepare` calls, one each, before it starts succeeding.
    var prepareErrorQueue: [Error] = []
    private(set) var prepareAttempts = 0

    /// How many times the engine has polled the played-frame counter (TASK-032: none while paused).
    private(set) var playedReads = 0

    var playedFrames: Int {
        playedReads += 1
        if autoAdvance, !paused { played = min(played + step, enqueued) }
        return played
    }
    func prepare(sampleRate: Double) throws {
        prepareAttempts += 1
        if !prepareErrorQueue.isEmpty { throw prepareErrorQueue.removeFirst() }
        if let prepareError { throw prepareError }
        preparedRates.append(sampleRate)
    }
    func enqueue(_ samples: [Float]) { enqueued += samples.count; buffers.append(samples) }
    func setPlaybackRate(_ rate: Double) { playbackRates.append(rate) }
    func pause() { pauseCount += 1; paused = true }
    func resume() { resumeCount += 1; paused = false }
    func stop() { stopCount += 1; enqueued = 0; played = 0; paused = false }
    func deactivateAudioSession() {}
    var queuedFrames: Int { enqueued }
}

@MainActor
private final class Recorder {
    var words: [SpokenWord] = []
    var failures: [String] = []
    var finished = 0
    var began = 0
}

private func fastConfig() -> PocketSpeechEngine.Configuration {
    var c = PocketSpeechEngine.Configuration()
    c.prepareTimeout = 0.3
    c.synthTimeout = 0.3
    c.alignTimeout = 0.15
    c.tick = .milliseconds(5)
    c.backPressurePoll = .milliseconds(10)
    c.stallLimit = 0.3
    c.interruptionRetry = .milliseconds(10)
    return c
}

@MainActor
private func makeEngine(_ synth: StubSynth, aligner: WordAligning? = nil, output: StubOutput,
                        config: PocketSpeechEngine.Configuration = fastConfig()) -> (PocketSpeechEngine, Recorder) {
    let engine = PocketSpeechEngine(synthesizer: synth, aligner: aligner, output: output, configuration: config)
    let rec = Recorder()
    engine.onWord = { rec.words.append($0) }
    engine.onFailure = { rec.failures.append($0) }
    engine.onFinishChapter = { rec.finished += 1 }
    engine.onDidBeginAudio = { rec.began += 1 }
    return (engine, rec)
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

private let chapter = "One two three. Four five six."

// MARK: - Tests

@Suite(.serialized) @MainActor
struct PocketSpeechEngineTests {

    @Test func happyPathReportsEveryWordInOrderThenFinishes() async {
        // given a working stack, when speaking a two-sentence chapter from token 0
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        let tokens = Tokenizer.tokenize(chapter)
        engine.speak(text: chapter, tokens: tokens, from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        // then: all 6 words reported in order, no failures, engine idle
        #expect(rec.words.map(\.tokenIndex) == [0, 1, 2, 3, 4, 5])
        #expect(rec.failures.isEmpty)
        #expect(rec.began == 1)
        #expect(engine.isSpeaking == false)
        #expect(out.preparedRates == [24_000])
    }

    @Test func startingMidChapterNeverReportsEarlierWords() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        let tokens = Tokenizer.tokenize(chapter)
        engine.speak(text: chapter, tokens: tokens, from: 3, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words.map(\.tokenIndex) == [3, 4, 5])
        #expect(synth.texts == ["Four five six."])   // earlier sentence never synthesized
    }

    @Test func emptyChapterFinishesAsynchronouslyWithoutTouchingTheSynthesizer() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: "", tokens: [], from: 0, rate: 1.0, gender: .female)
        #expect(rec.finished == 0, "reported inside speak(): the caller would re-enter speak() for a run of empty chapters")
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.isEmpty)
        #expect(synth.texts.isEmpty)
        #expect(engine.isSpeaking == false)
    }

    @Test func stopRightAfterAnEmptyChapterCancelsItsFinish() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: "", tokens: [], from: 0, rate: 1.0, gender: .female)
        engine.stop()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rec.finished == 0)
    }

    @Test func startIndexPastEndFinishesWithoutFailure() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        let tokens = Tokenizer.tokenize(chapter)
        engine.speak(text: chapter, tokens: tokens, from: tokens.count, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.isEmpty)
        #expect(synth.texts.isEmpty)
    }

    @Test func genderSelectsOnlyTheAllowlistedVoices() async {
        for (gender, expected) in [(VoiceGender.female, "caro_davy"), (.male, "peter_yearsley")] {
            let synth = StubSynth(), out = StubOutput()
            let (engine, rec) = makeEngine(synth, output: out)
            engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1.0, gender: gender)
            #expect(await waitUntil { rec.finished == 1 })
            #expect(synth.voices.count == 2)
            #expect(Set(synth.voices) == [expected])
        }
    }

    @Test func rateIsAppliedToTheOutputAtStart() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1.5, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(out.playbackRates.first == 1.5)
    }

    @Test func pauseAndResumeReachTheOutput() {
        let synth = StubSynth(.hang), out = StubOutput()
        let (engine, _) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        engine.pause()
        engine.resume()
        #expect(out.pauseCount == 1)
        #expect(out.resumeCount == 1)
        engine.stop()
    }

    @Test func pausedEngineDoesNotPollAndResumesWithoutFalseStall() async {
        // Six sentences, nothing playing: the producer fills its look-ahead and parks, the display
        // task has nothing to show. Paused, neither may keep waking (battery), and a pause longer
        // than the stall limit must not read as a stalled player on resume.
        let long = "One two. Three four. Five six. Seven eight. Nine ten. Eleven twelve."
        let synth = StubSynth(), out = StubOutput()
        out.autoAdvance = false
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: long, tokens: Tokenizer.tokenize(long), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.began == 1 && synth.texts.count >= 3 })
        engine.pause()
        try? await Task.sleep(for: .milliseconds(50))       // let in-flight ticks drain
        let before = out.playedReads
        try? await Task.sleep(for: .milliseconds(600))       // twice the 0.3 s stall limit
        let polledWhilePaused = out.playedReads - before
        print("PAUSED-POLLS reads_in_600ms=\(polledWhilePaused)")
        #expect(polledWhilePaused <= 2, "polled \(polledWhilePaused) times while paused")
        #expect(rec.failures.isEmpty)
        engine.resume()
        out.autoAdvance = true
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.isEmpty, "\(rec.failures)")
    }

    @Test func aSpeakRightAfterAReleaseWaitsForTheShutdownBeforeLoadingModels() async {
        let synth = StubSynth(), out = StubOutput()
        synth.shutdownDelay = .milliseconds(120)
        let (engine, rec) = makeEngine(synth, output: out)
        engine.releaseModels()
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.isEmpty)
        let events = synth.events
        let shutdownEnd = events.firstIndex(of: "shutdown-end")
        let prepare = events.firstIndex(of: "prepare")
        #expect(shutdownEnd != nil && prepare != nil && shutdownEnd! < prepare!, "got \(events)")
    }

    @Test func aWarmUpRightAfterAReleaseWaitsForTheShutdownBeforeLoadingModels() async {
        let synth = StubSynth(), out = StubOutput()
        synth.shutdownDelay = .milliseconds(120)
        let (engine, _) = makeEngine(synth, output: out)
        engine.releaseModels()
        engine.warmUp()
        #expect(await waitUntil { engine.isWarm })
        let events = synth.events
        let shutdownEnd = events.firstIndex(of: "shutdown-end")
        let prepare = events.firstIndex(of: "prepare")
        #expect(shutdownEnd != nil && prepare != nil && shutdownEnd! < prepare!, "got \(events)")
    }

    // MARK: failure contract

    private func assertSingleAsyncFailure(_ behavior: Behavior, reasonContains: String,
                                          sourceLocation: SourceLocation = #_sourceLocation) async {
        let synth = StubSynth(behavior), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        // never synchronous inside speak()
        #expect(rec.failures.isEmpty, sourceLocation: sourceLocation)
        #expect(await waitUntil { !rec.failures.isEmpty }, sourceLocation: sourceLocation)
        try? await Task.sleep(for: .milliseconds(150))   // a second report would land here
        #expect(rec.failures.count == 1, sourceLocation: sourceLocation)
        #expect(rec.failures.first?.hasPrefix("HD Voice: ") == true, sourceLocation: sourceLocation)
        #expect(rec.failures.first?.contains(reasonContains) == true,
                "got \(rec.failures)", sourceLocation: sourceLocation)
        #expect(rec.finished == 0, sourceLocation: sourceLocation)         // must not claim the chapter ended
        #expect(engine.isSpeaking == false, sourceLocation: sourceLocation)
        #expect(out.stopCount >= 1, sourceLocation: sourceLocation)        // output torn down
    }

    @Test func synthesizerErrorFailsOnceWithItsReason() async { await assertSingleAsyncFailure(.throwing, reasonContains: "boom") }
    @Test func nanAudioFailsBeforeReachingThePlayer() async { await assertSingleAsyncFailure(.nan, reasonContains: "NaN") }
    @Test func silentAudioFails() async { await assertSingleAsyncFailure(.silent, reasonContains: "silence") }
    @Test func emptyAudioFails() async { await assertSingleAsyncFailure(.empty, reasonContains: "no audio") }
    @Test func hungSynthesizerFailsByTimeout() async { await assertSingleAsyncFailure(.hang, reasonContains: "timed out") }

    @Test func badAudioIsNeverEnqueued() async {
        let synth = StubSynth(.nan), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { !rec.failures.isEmpty })
        #expect(rec.began == 0)
        #expect(rec.words.isEmpty)
    }

    @Test func prepareFailureAndPrepareHangBothFail() async {
        for mode in [Behavior.throwing, .hang] {
            let synth = StubSynth(); synth.prepareBehavior = mode
            let out = StubOutput()
            let (engine, rec) = makeEngine(synth, output: out)
            engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
            #expect(await waitUntil { !rec.failures.isEmpty })
            #expect(rec.failures.count == 1)
            #expect(synth.texts.isEmpty)   // never synthesized after a failed load
        }
    }

    @Test func outputPrepareFailureFails() async {
        struct NoRoute: Error, CustomStringConvertible { var description: String { "no route" } }
        let synth = StubSynth(), out = StubOutput()
        out.prepareError = NoRoute()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { !rec.failures.isEmpty })
        #expect(rec.failures == ["HD Voice: no route"])
        #expect(synth.texts.isEmpty)
    }

    // An interruption never causes an HD fallback: a prepare the system refuses because
    // another app holds the audio (a call, Siri) waits for it to end instead of failing.
    @Test func outputPrepareRefusedByAnInterruptionWaitsAndThenPlays() async {
        for code in [AVAudioSession.ErrorCode.insufficientPriority, .cannotInterruptOthers, .isBusy] {
            let synth = StubSynth(), out = StubOutput()
            out.prepareErrorQueue = Array(repeating: NSError(domain: NSOSStatusErrorDomain, code: code.rawValue), count: 3)
            let (engine, rec) = makeEngine(synth, output: out)
            engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
            #expect(await waitUntil { rec.finished == 1 })
            #expect(rec.failures.isEmpty)
            #expect(out.prepareAttempts == 4)
            #expect(out.preparedRates == [24_000])
            #expect(rec.words.map(\.tokenIndex) == [0, 1, 2, 3, 4, 5])
        }
    }

    @Test func nothingIsSynthesizedWhileTheInterruptionLasts() async {
        let synth = StubSynth(), out = StubOutput()
        out.prepareError = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.isBusy.rawValue)
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { out.prepareAttempts >= 3 })
        #expect(rec.failures.isEmpty)
        #expect(synth.texts.isEmpty)
        #expect(engine.isSpeaking)
        // The listener gives up (or an interruption ends the run some other way): it stops cleanly.
        engine.stop()
        let attempts = out.prepareAttempts
        try? await Task.sleep(for: .milliseconds(100))
        #expect(out.prepareAttempts <= attempts + 1, "the retry loop ends with the run")
        #expect(rec.failures.isEmpty)
    }

    @Test func outputErrorMidPlaybackFailsExactlyOnce() async {
        let synth = StubSynth(.hang), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out, config: {
            var c = fastConfig(); c.synthTimeout = 30; return c }())
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        out.onError?("route lost")
        out.onError?("route lost again")
        #expect(await waitUntil { !rec.failures.isEmpty })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rec.failures == ["route lost"])
        #expect(engine.isSpeaking == false)
    }

    @Test func outputErrorAfterStopIsIgnored() async {
        let synth = StubSynth(.hang), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        engine.stop()
        out.onError?("late")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rec.failures.isEmpty)
    }

    @Test func stalledPlaybackFailsAsStalled() async {
        let synth = StubSynth(), out = StubOutput()
        out.autoAdvance = false     // audio queued, played counter never moves
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { !rec.failures.isEmpty })
        #expect(rec.failures == ["HD Voice: playback stalled."])
        #expect(rec.finished == 0)
    }

    // NAR-8 AC5: the listener is waiting on synthesis (everything queued has played, the producer
    // delivers nothing). That is bounded by the 8 s stall limit, not by the 30 s synth timeout, so
    // the engine fails and the session falls back to the Apple voice.
    @Test func starvationFailsAtTheStallLimitNotTheSynthTimeout() async {
        let synth = StubSynth(.slowAfterFirst), out = StubOutput()
        var config = fastConfig()
        config.stallLimit = 0.3
        config.synthTimeout = 30                       // far above the stall limit
        let (engine, rec) = makeEngine(synth, output: out, config: config)
        let started = ContinuousClock.now
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil(timeout: 3) { !rec.failures.isEmpty })
        let elapsed = ContinuousClock.now - started
        #expect(rec.failures.count == 1)
        #expect((rec.failures.first ?? "").contains("HD Voice"))
        #expect(elapsed < .seconds(2))
        #expect(rec.finished == 0)
    }

    @Test func aSlowSentenceUnderTheStallLimitDoesNotFail() async {
        let synth = StubSynth(.slowAfterFirst), out = StubOutput()
        synth.slowDelay = .milliseconds(100)
        var config = fastConfig()
        config.stallLimit = 1.0
        config.synthTimeout = 30
        let (engine, rec) = makeEngine(synth, output: out, config: config)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.isEmpty)
    }

    @Test func stoppingBeforeFailureSuppressesIt() async {
        let synth = StubSynth(.throwing), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        engine.stop()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(rec.failures.isEmpty)
        #expect(rec.finished == 0)
    }

    @Test func engineIsReusableAfterAFailure() async {
        let synth = StubSynth(.throwing), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        let tokens = Tokenizer.tokenize(chapter)
        engine.speak(text: chapter, tokens: tokens, from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.failures.count == 1 })
        synth.behavior = .good
        engine.speak(text: chapter, tokens: tokens, from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.count == 1)
        #expect(rec.words.map(\.tokenIndex) == [0, 1, 2, 3, 4, 5])
    }

    // MARK: alignment fallbacks keep every word highlighted

    @Test func unusableAlignerResultsFallBackToProportionalTiming() async {
        for mode in [StubAligner.Mode.nilResult, .fewer, .more, .hang] {
            let synth = StubSynth(), out = StubOutput()
            let (engine, rec) = makeEngine(synth, aligner: StubAligner(mode: mode), output: out)
            engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
            #expect(await waitUntil { rec.finished == 1 }, "aligner mode \(mode)")
            #expect(rec.words.map(\.tokenIndex) == [0, 1, 2, 3, 4, 5], "aligner mode \(mode)")
            #expect(rec.failures.isEmpty, "aligner mode \(mode)")
        }
    }

    @Test func longSentenceIsSynthesizedInBoundedChunksWithAllWordsHighlighted() async {
        let long = (0..<120).map { "w\($0 % 7)" }.joined(separator: " ") + "."
        let synth = StubSynth(), out = StubOutput()
        out.step = 20_000
        var cfg = fastConfig(); cfg.synthTimeout = 5; cfg.stallLimit = 5
        let (engine, rec) = makeEngine(synth, output: out, config: cfg)
        let tokens = Tokenizer.tokenize(long)
        engine.speak(text: long, tokens: tokens, from: 0, rate: 1, gender: .female)
        #expect(await waitUntil(timeout: 10) { rec.finished == 1 })
        #expect(synth.texts.count > 1)
        for t in synth.texts { #expect(PocketTextChunker.estimatedTokens(t) <= PocketTextChunker.targetTokens) }
        #expect(synth.texts.joined(separator: " ").split(separator: " ").count == 120)
        #expect(rec.failures.isEmpty)
        // indices never go backwards
        let idx = rec.words.map(\.tokenIndex)
        #expect(idx == idx.sorted())
        #expect(idx.last == 119)
    }
}

// MARK: - TASK-006 re-verification (Worf, adversarial)

extension PocketSpeechEngineTests {

    private static let busy = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.isBusy.rawValue)

    // OC-RV-5a. given: a prepare refused for an interruption, retrying every 30 s. when: stop().
    // then: the retry loop ends and releases the engine at once (no sleeping Task left holding
    // it), and nothing more is attempted. Red if the sleep is not cancelled / the loop ignores the stop.
    @Test func stopEndsTheInterruptionRetryLoopAndReleasesTheEngine() async {
        let synth = StubSynth(), out = StubOutput()
        out.prepareError = Self.busy
        var cfg = fastConfig(); cfg.interruptionRetry = .seconds(30)
        var engine: PocketSpeechEngine?
        var recorder: Recorder?
        do { let made = makeEngine(synth, output: out, config: cfg); engine = made.0; recorder = made.1 }
        weak var weakEngine = engine
        engine?.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { out.prepareAttempts == 1 })
        #expect(engine?.isSpeaking == true)

        engine?.stop()
        engine = nil
        #expect(await waitUntil(timeout: 3) { weakEngine == nil }, "a leaked retry Task would keep the engine alive")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(out.prepareAttempts == 1)
        #expect(recorder?.failures.isEmpty == true)
        #expect(recorder?.finished == 0)
    }

    // OC-RV-5b. given: chapter A stuck in the retry loop. when: the reader moves to chapter B
    // (speak again) and the system lets go. then: only B plays, A's loop makes no further prepare
    // attempt, no failure. Red if the old run's loop survives the new speak().
    @Test func aChapterChangeEndsTheOldRetryLoop() async {
        let synth = StubSynth(), out = StubOutput()
        out.prepareError = Self.busy
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: "Alpha beta gamma.", tokens: Tokenizer.tokenize("Alpha beta gamma."), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { out.prepareAttempts >= 3 })

        out.prepareError = nil
        let b = "Delta epsilon zeta."
        engine.speak(text: b, tokens: Tokenizer.tokenize(b), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        let attempts = out.prepareAttempts
        try? await Task.sleep(for: .milliseconds(150))
        #expect(out.prepareAttempts == attempts, "the abandoned run must not keep calling prepare")
        #expect(out.preparedRates == [24_000], "exactly one successful prepare: chapter B's")
        #expect(synth.texts == ["Delta epsilon zeta."])
        #expect(rec.failures.isEmpty)
        #expect(rec.finished == 1)
    }

    // OC-RV-5c. given: interruption refusals followed by a genuine error. then: HD still fails once,
    // with the HD reason, after exactly those attempts; nothing synthesized. Red if the loop
    // swallows non-interruption errors (waits forever) or fails on the interruption ones.
    @Test func aGenuinePrepareErrorStillFallsBackEvenAfterInterruptionRefusals() async {
        let synth = StubSynth(), out = StubOutput()
        out.prepareErrorQueue = [Self.busy, Self.busy, NSError(domain: NSOSStatusErrorDomain, code: -10868)]
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.failures.count == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rec.failures.count == 1)
        #expect(rec.failures.first?.hasPrefix("HD Voice") == true)
        #expect(out.prepareAttempts == 3)
        #expect(synth.texts.isEmpty)
        #expect(engine.isSpeaking == false)
        #expect(rec.finished == 0)
    }

    // OC-RV-5d. given: the very first prepare fails with a genuine error. then: one attempt, one failure.
    @Test func aGenuinePrepareErrorOnTheFirstAttemptFailsImmediately() async {
        let synth = StubSynth(), out = StubOutput()
        out.prepareError = HDOutputError.badFormat
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1, gender: .female)
        #expect(await waitUntil { rec.failures.count == 1 })
        #expect(out.prepareAttempts == 1)
        #expect(rec.failures.count == 1)
    }
}

// TASK-012: the HD voice is sent the spoken honorific, while every word is still reported on the written token.
extension PocketSpeechEngineTests {
    @Test func honorificsReachTheSynthesizerAsWordsAndTheHighlightStaysOnTheWrittenToken() async {
        let text = "He met Mr. Weasley and Dr. Smith. It was fine."
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(synth.texts == ["He met Mister Weasley and Doctor Smith.", "It was fine."])
        #expect(rec.words.map(\.tokenIndex) == Array(0..<10))
        #expect(rec.failures.isEmpty)
    }
}

// TASK-040: the HD voice speaks the user's pronunciation corrections (it was sent an empty lexicon).
extension PocketSpeechEngineTests {
    /// Red if: the HD engine stops passing its lexicon snapshot to SpokenForms (the written word is synthesized).
    @Test func pronunciationRespellingsReachTheSynthesizerAndTheHighlightStaysOnTheWrittenToken() async {
        let text = "Hermione waved. It was fine."
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.pronunciationEntries = [PronunciationLexicon.Entry(word: "Hermione", spokenAs: "her my oh nee")]
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(synth.texts == ["her my oh nee waved.", "It was fine."])
        #expect(rec.words.map(\.tokenIndex) == Array(0..<5))
        #expect(rec.failures.isEmpty)
    }
}

extension PocketSpeechEngineTests {
    private static func audibleRuns(_ buffer: [Float], rate: Double) -> Int {
        let window = Int(0.01 * rate)
        var runs = 0
        var quietWindows = Int.max
        var index = 0
        while index < buffer.count {
            let end = min(buffer.count, index + window)
            let peak = buffer[index..<end].reduce(Float(0)) { max($0, abs($1)) }
            if peak > 0.05 {
                if quietWindows >= 10 { runs += 1 }
                quietWindows = 0
            } else if quietWindows != Int.max {
                quietWindows += 1
            }
            index = end
        }
        return runs
    }

    @Test func aStrayBurstAroundAShortSentenceNeverReachesTheSpeakersAndTheHighlightStaysInOrder() async {
        let text = "Chapter thirty two. Four five six."
        let synth = StubSynth(.strayPadded), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(out.buffers.count == 2)
        for buffer in out.buffers {
            #expect(Self.audibleRuns(buffer, rate: 24_000) == 1)
        }
        #expect(rec.words.map(\.tokenIndex) == Array(0..<6))
        #expect(rec.failures.isEmpty)
    }

    @Test func everySentenceBufferStartsAndEndsOnASilentSample() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: chapter, tokens: Tokenizer.tokenize(chapter), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(out.buffers.count == 2)
        for buffer in out.buffers {
            #expect(abs(buffer[0]) < 0.01)
            let lastSound = buffer.lastIndex { $0 != 0 }
            #expect(lastSound != nil)
            if let lastSound { #expect(abs(buffer[lastSound]) < 0.01) }
        }
    }

    @Test func aRealPauseInsideAShortSentenceIsKept() async {
        let text = "Yes, sir."
        let synth = StubSynth(.pauseInside), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(out.buffers.count == 1)
        #expect(Self.audibleRuns(out.buffers[0], rate: 24_000) == 2)
        #expect(rec.words.map(\.tokenIndex) == [0, 1])
    }
}

private final class RecordingAligner: WordAligning, @unchecked Sendable {
    private let lock = NSLock()
    private var _received: [[Float]] = []
    var received: [[Float]] { lock.withLock { _received } }
    private func store(_ samples: [Float]) { lock.withLock { _received.append(samples) } }
    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]? {
        store(samples)
        return nil
    }
}

extension PocketSpeechEngineTests {
    @Test func afterTrimmingASentenceStillEndsWithTheSixtyMillisecondTailPlusTheFullSentencePause() async {
        let text = "Chapter thirty two. Four five six."
        let synth = StubSynth(.strayPadded), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out)
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(out.buffers.count == 2)
        let first = out.buffers[0]
        let lastLoud = first.lastIndex { abs($0) > 0.001 } ?? -1
        let trailing = first.count - 1 - lastLoud
        #expect(trailing >= Int(0.60 * 24_000) && trailing <= Int(0.62 * 24_000))
    }

    @Test func theRecognizerHearsTheTrimmedAudioSoWordTimesLineUpWithWhatIsPlayed() async {
        let text = "Chapter thirty two. Four five six."
        let synth = StubSynth(.strayPadded), out = StubOutput(), aligner = RecordingAligner()
        let (engine, rec) = makeEngine(synth, aligner: aligner, output: out)
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(out.buffers.count == 2)
        #expect(aligner.received.count == 2)
        for (heard, played) in zip(aligner.received, out.buffers) {
            #expect(heard.count + 13_200 == played.count)
            #expect(Array(played.prefix(heard.count)) == heard)
            let firstLoud = heard.firstIndex { abs($0) > 0.05 } ?? -1
            #expect(firstLoud >= 400 && firstLoud <= 1_200)
        }
    }

    @Test func aSilentGapBetweenRealWordsUnderTheStrayGapNeverShiftsWordOrder() async {
        let text = "Yes, sir."
        let synth = StubSynth(.pauseInside), out = StubOutput(), aligner = RecordingAligner()
        let (engine, rec) = makeEngine(synth, aligner: aligner, output: out)
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.words.map(\.tokenIndex) == [0, 1])
        #expect(aligner.received.count == 1)
        #expect(aligner.received[0].count >= 17_500 && aligner.received[0].count <= 18_000)
    }
}

extension PocketSpeechEngineTests {
    private static let longChapter = "One two. Three four. Five six. Seven eight. Nine ten. Eleven twelve."

    private func idleConfig(_ delay: Duration = .milliseconds(80)) -> PocketSpeechEngine.Configuration {
        var c = fastConfig()
        c.idleRelease = delay
        c.maxLookAheadSentences = 3
        return c
    }

    private func shutdownCount(_ synth: StubSynth) -> Int { synth.events.filter { $0 == "shutdown-end" }.count }

    @Test func aLongPauseFreesTheModelsAndKeepsTheRun() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out, config: idleConfig())
        engine.speak(text: Self.longChapter, tokens: Tokenizer.tokenize(Self.longChapter), from: 0, rate: 1.0, gender: .female)
        let stopsBeforePause = out.stopCount
        engine.pause()
        #expect(await waitUntil { shutdownCount(synth) == 1 })
        #expect(engine.isSpeaking)
        #expect(engine.isWarm == false)
        #expect(rec.failures.isEmpty)
        #expect(out.stopCount == stopsBeforePause, "the idle release must not stop the output: position and queued audio stay")
    }

    @Test func resumingAfterTheIdleReleaseReloadsAndFinishesEveryWordOnce() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out, config: idleConfig())
        let tokens = Tokenizer.tokenize(Self.longChapter)
        engine.speak(text: Self.longChapter, tokens: tokens, from: 0, rate: 1.0, gender: .female)
        engine.pause()
        #expect(await waitUntil { shutdownCount(synth) == 1 })
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        #expect(rec.failures.isEmpty)
        #expect(rec.words.map(\.tokenIndex) == Array(0..<tokens.count))
        #expect(synth.texts.count == 6)
        let events = synth.events
        let shutdownEnd = events.firstIndex(of: "shutdown-end")
        let reload = events.lastIndex(of: "prepare")
        #expect(shutdownEnd != nil && reload != nil && shutdownEnd! < reload!, "got \(events)")
        #expect(engine.isWarm)
    }

    @Test func resumingBeforeTheDelayKeepsTheModelsLoaded() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out, config: idleConfig(.milliseconds(300)))
        engine.speak(text: Self.longChapter, tokens: Tokenizer.tokenize(Self.longChapter), from: 0, rate: 1.0, gender: .female)
        engine.pause()
        try? await Task.sleep(for: .milliseconds(100))
        engine.resume()
        #expect(await waitUntil { rec.finished == 1 })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(shutdownCount(synth) == 0)
        #expect(synth.events.filter { $0 == "prepare" }.count == 1)
    }

    @Test func stopCancelsThePendingIdleRelease() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, _) = makeEngine(synth, output: out, config: idleConfig(.milliseconds(150)))
        engine.speak(text: Self.longChapter, tokens: Tokenizer.tokenize(Self.longChapter), from: 0, rate: 1.0, gender: .female)
        engine.pause()
        engine.stop()
        try? await Task.sleep(for: .milliseconds(350))
        #expect(shutdownCount(synth) == 0)
    }

    @Test func speakCancelsThePendingIdleRelease() async {
        let synth = StubSynth(), out = StubOutput()
        let (engine, rec) = makeEngine(synth, output: out, config: idleConfig(.milliseconds(150)))
        let tokens = Tokenizer.tokenize(Self.longChapter)
        engine.speak(text: Self.longChapter, tokens: tokens, from: 0, rate: 1.0, gender: .female)
        engine.pause()
        engine.speak(text: Self.longChapter, tokens: tokens, from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { rec.finished == 1 })
        try? await Task.sleep(for: .milliseconds(350))
        #expect(shutdownCount(synth) == 0)
        #expect(rec.failures.isEmpty)
    }

    @Test func theIdleReleaseWaitsForASynthesisInFlight() async {
        let synth = StubSynth(.slowAfterFirst), out = StubOutput()
        synth.slowDelay = .milliseconds(200)
        var cfg = idleConfig(.milliseconds(40))
        cfg.synthTimeout = 2
        let (engine, rec) = makeEngine(synth, output: out, config: cfg)
        engine.speak(text: Self.longChapter, tokens: Tokenizer.tokenize(Self.longChapter), from: 0, rate: 1.0, gender: .female)
        #expect(await waitUntil { synth.texts.count == 2 })
        engine.pause()
        #expect(await waitUntil { shutdownCount(synth) == 1 })
        engine.resume()
        #expect(await waitUntil(timeout: 10) { rec.finished == 1 })
        #expect(rec.failures.isEmpty)
    }
}
