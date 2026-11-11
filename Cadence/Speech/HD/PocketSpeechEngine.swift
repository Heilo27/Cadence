import Foundation

/// The opt-in HD engine: Kyutai Pocket TTS audio played through `HDAudioOutput`,
/// with word highlighting driven by how many frames have really been played.
///
/// Contract with the rest of the app:
///  - Any problem (model load, synthesis error, timeout, NaN/garbage audio, output
///    failure, stalled playback) calls `onFailure` exactly once per `speak`, after
///    tearing the run down. The caller then continues on another engine. This
///    engine never goes silent without saying so.
///  - An interruption (call, Siri) is not a failure: a prepare the system refuses for that
///    reason is retried until it succeeds or the run is stopped. HD never falls back for it.
///  - Failures are always delivered asynchronously, never inside `speak`.
///  - Core ML ignores task cancellation, so every native call is raced against a
///    timeout (`withFirstResult`); an abandoned call is simply left to finish.
///
/// Pipeline: a producer task walks the chapter sentence by sentence, synthesizing
/// each in short chunks, validating the audio, working out where each word falls,
/// and queueing audio plus the boundary silence (`PauseShaper.Timing`) at most
/// `lookAheadSentences` ahead of playback. A display task turns played frames
/// into `onWord` callbacks.
@MainActor
final class PocketSpeechEngine: SpeechEngine {

    struct Configuration: Sendable {
        var prepareTimeout: TimeInterval = 180
        var synthTimeout: TimeInterval = 30
        var alignTimeout: TimeInterval = 3
        var lookAheadSentences = 3
        /// Silence joining the chunks of one long sentence.
        var chunkGap: TimeInterval = 0.08
        var tick: Duration = .milliseconds(40)
        var backPressurePoll: Duration = .milliseconds(150)
        /// Audio is queued but the played-frame counter has not moved for this long.
        var stallLimit: TimeInterval = 8
        /// How often a prepare the system refused because of an interruption is retried.
        var interruptionRetry: Duration = .seconds(1)
    }

    // MARK: SpeechEngine

    var isAvailable: Bool { true }
    private(set) var isSpeaking = false
    var onWord: ((SpokenWord) -> Void)?
    var onFinishChapter: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onDidBeginAudio: (() -> Void)?

    // MARK: State

    private struct Mark {
        let frame: Int
        let word: SpokenWord
    }

    private struct PlannedSentence {
        var samples: [Float]
        /// Word start offsets in frames relative to the start of `samples`.
        var words: [(frame: Int, word: SpokenWord)]
    }

    private let synthesizer: PocketSynthesizing
    private let aligner: WordAligning?
    private let output: HDAudioOutput
    private let config: Configuration
    private let sampleRate: Double

    private var runID = 0
    private var failed = false
    private var producerTask: Task<Void, Never>?
    private var displayTask: Task<Void, Never>?

    private var marks: [Mark] = []
    private var markCursor = 0
    private var lastReportedMark = -1
    private var scheduledFrames = 0
    private var sentenceEnds: [Int] = []
    private var producerDone = false
    private var isPaused = false
    private var didBegin = false
    private var rate = 1.0

    init(synthesizer: PocketSynthesizing, aligner: WordAligning?, output: HDAudioOutput,
         configuration: Configuration = Configuration()) {
        self.synthesizer = synthesizer
        self.aligner = aligner
        self.output = output
        self.config = configuration
        self.sampleRate = synthesizer.sampleRate
        output.onError = { [weak self] reason in
            guard let self else { return }
            self.fail(run: self.runID, reason: reason, trace: "audio output error")
        }
    }

    // MARK: Control

    func speak(text: String, tokens: [WordToken], from startTokenIndex: Int,
               rate: Double, gender: VoiceGender) {
        stop()
        let sentences = SentenceChunker.sentences(text: text, tokens: tokens, from: startTokenIndex)
        guard !sentences.isEmpty else {
            // Nothing to say. Report it asynchronously, like the Apple engine, so the caller
            // never sees `onFinishChapter` re-enter `speak` (a run of empty chapters would
            // otherwise recurse), and a `stop()` right after cancels it.
            runID += 1
            let emptyRun = runID
            Task { @MainActor [weak self] in
                guard let self, self.runID == emptyRun else { return }
                self.onFinishChapter?()
            }
            return
        }

        runID += 1
        let run = runID
        failed = false
        self.rate = rate
        isSpeaking = true
        Log.speech.notice("HD.stream: \(sentences.count) sentences from token \(startTokenIndex), rate=\(rate)")
        NarrationTrace.shared.record("hd speak sentences=\(sentences.count) rate=\(rate)")

        let voice = HDVoiceSettings.voice(for: gender)
        producerTask = Task { [weak self] in
            await self?.produce(run: run, text: text, tokens: tokens, sentences: sentences, voice: voice)
        }
        displayTask = Task { [weak self] in
            await self?.display(run: run)
        }
    }

    func pause() {
        NarrationTrace.shared.record("hd pause played=\(output.playedFrames) scheduled=\(scheduledFrames)")
        isPaused = true
        output.pause()
    }

    func resume() {
        NarrationTrace.shared.record("hd resume")
        isPaused = false
        output.resume()
    }

    func stop() {
        runID += 1
        teardown()
    }

    /// Stop and free the ~400 MB of models, but leave the shared audio session alone.
    /// Used when HD is not the engine in use (e.g. its voice was deleted while Apple is
    /// speaking): deactivating the session there would cut the other engine off.
    func releaseModels() {
        stop()
        let synth = synthesizer
        Task { await synth.shutdown() }
    }

    func deactivateAudioSession() {
        releaseModels()
        output.deactivateAudioSession()
    }

    // MARK: Producer

    private func produce(run: Int, text: String, tokens: [WordToken],
                         sentences: [Sentence], voice: String) async {
        do {
            try await prepareOutput(run: run)
            guard isCurrent(run) else { return }
            output.setPlaybackRate(rate)
            let synth = synthesizer
            try await withFirstResult(timeout: config.prepareTimeout) { try await synth.prepare() }
            guard isCurrent(run) else { return }

            for sentence in sentences {
                try await waitForRoom(run: run)
                guard isCurrent(run) else { return }
                let planned = try await plan(sentence, text: text, tokens: tokens, voice: voice)
                guard isCurrent(run) else { return }
                commit(planned)
            }
            producerDone = true
        } catch is CancellationError {
            return
        } catch {
            fail(run: run, reason: "HD Voice: \(error)", trace: NarrationTrace.describe(error))
        }
    }

    /// Opens the audio output. While another app holds the audio (a call, Siri) the system
    /// refuses the session; that is an interruption, not an HD failure, so wait it out and
    /// try again instead of calling `fail` (which would drop the listener to the Apple voice).
    /// Any other error still throws. Ends quietly when the run is stopped or replaced.
    private func prepareOutput(run: Int) async throws {
        while true {
            do {
                try output.prepare(sampleRate: sampleRate)
                return
            } catch {
                guard AVAudioEngineHDOutput.isInterruptionError(error) else { throw error }
                Log.speech.notice("HD.stream: audio is interrupted, waiting to start: \(error.localizedDescription, privacy: .public)")
                try await Task.sleep(for: config.interruptionRetry)
                guard isCurrent(run) else { return }
            }
        }
    }

    /// Back-pressure: stay at most `lookAheadSentences` sentences ahead of playback.
    private func waitForRoom(run: Int) async throws {
        while isCurrent(run) {
            let played = output.playedFrames
            let unfinished = sentenceEnds.filter { $0 > played }.count
            if unfinished < config.lookAheadSentences { return }
            try await Task.sleep(for: config.backPressurePoll)
        }
    }

    private func plan(_ sentence: Sentence, text: String, tokens: [WordToken],
                      voice: String) async throws -> PlannedSentence {
        let synth = synthesizer
        let sr = sampleRate
        var audio: [Float] = []
        let startedSynthesis = ContinuousClock.now
        // The voice speaks honorifics as words ("Mr." -> "Mister"), from the same table as the
        // system voice. The highlight stays on the written words (`tokens`).
        let spoken = SpokenForms.plain(layout: sentence.layout, entries: [], honorifics: true)
        for (i, chunk) in PocketTextChunker.chunks(for: spoken.text).enumerated() {
            let raw = try await withFirstResult(timeout: config.synthTimeout) {
                try await synth.synthesize(text: chunk, voice: voice)
            }
            let valid = try HDAudioValidator.validate(samples: raw, sampleRate: sr, text: chunk)
            if i > 0 { audio.append(contentsOf: Self.silence(config.chunkGap, rate: sr)) }
            audio.append(contentsOf: valid)
        }

        var words: [(frame: Int, word: SpokenWord)] = []
        if !audio.isEmpty {
            let lo = min(max(sentence.firstTokenIndex, 0), tokens.count)
            let hi = min(sentence.firstTokenIndex + sentence.tokenCount, tokens.count)
            let slice = Array(tokens[lo..<hi])
            if !slice.isEmpty {
                let timed = Self.timedTokens(slice, in: text, spokenWords: spoken.spokenWords,
                                             periodDropped: spoken.periodDropped)
                let duration = Double(audio.count) / sr
                let spans = await alignedSpans(timed, audio: audio, duration: duration)
                var previous = 0
                for i in slice.indices {
                    let frame = max(previous, min(Int(spans[i].start * sr), audio.count))
                    previous = frame
                    words.append((frame, SpokenWord(tokenIndex: lo + i)))
                }
            }
        }
        audio.append(contentsOf: Self.silence(Self.gap(after: sentence.pauseAfter), rate: sr))
        // Throughput evidence for a locked run: synthesis slower than the audio it makes is an underrun.
        let spent = startedSynthesis.duration(to: .now)
        let spentSeconds = Double(spent.components.seconds) + Double(spent.components.attoseconds) / 1e18
        NarrationTrace.shared.record(String(format: "hd planned synth=%.1fs audio=%.1fs lead=%.1fs", spentSeconds,
                                            Double(audio.count) / sr,
                                            Double(scheduledFrames - output.playedFrames) / sr))
        return PlannedSentence(samples: audio, words: words)
    }

    /// Recognizer-based timing when it works, proportional estimate when it does not.
    private func alignedSpans(_ timed: [TimedToken], audio: [Float], duration: TimeInterval) async -> [WordSpan] {
        if let aligner {
            let sr = sampleRate
            let recognized = (try? await withFirstResult(timeout: config.alignTimeout) {
                await aligner.recognize(samples: audio, sampleRate: sr)
            }) ?? nil
            if let recognized,
               let spans = WordTimingAligner.align(tokens: timed, recognized: recognized, duration: duration) {
                return spans
            }
        }
        return WordTimingAligner.proportional(tokens: timed, duration: duration)
    }

    private func commit(_ planned: PlannedSentence) {
        let base = scheduledFrames
        for w in planned.words { marks.append(Mark(frame: base + w.frame, word: w.word)) }
        output.enqueue(planned.samples)
        scheduledFrames += planned.samples.count
        sentenceEnds.append(scheduledFrames)
        if !didBegin {
            didBegin = true
            onDidBeginAudio?()
        }
    }

    // MARK: Display

    private func display(run: Int) async {
        var lastPlayed = -1
        var lastProgress = ContinuousClock.now
        var underrunReported = false
        while isCurrent(run) {
            try? await Task.sleep(for: config.tick)
            guard isCurrent(run) else { return }
            let played = output.playedFrames

            if didBegin {
                while markCursor < marks.count, marks[markCursor].frame <= played { markCursor += 1 }
                let current = markCursor - 1
                if current >= 0, current != lastReportedMark {
                    lastReportedMark = current
                    onWord?(marks[current].word)
                }
            }

            if producerDone, played >= scheduledFrames {
                finish(run: run)
                return
            }

            // Everything queued has played and the producer has not delivered more: the listener hears a gap.
            let starved = didBegin && !producerDone && !isPaused && played >= scheduledFrames
            if starved != underrunReported {
                underrunReported = starved
                NarrationTrace.shared.record(starved ? "hd underrun: playback is waiting on synthesis" : "hd underrun over")
            }

            if played != lastPlayed || isPaused || scheduledFrames <= played {
                lastPlayed = played
                lastProgress = .now
            } else if ContinuousClock.now - lastProgress > .seconds(config.stallLimit) {
                fail(run: run, reason: "HD Voice: playback stalled.", trace: "playback stalled")
                return
            }
        }
    }

    // MARK: Completion and failure

    private func isCurrent(_ run: Int) -> Bool { run == runID && !failed && !Task.isCancelled }

    private func finish(run: Int) {
        guard run == runID, !failed else { return }
        NarrationTrace.shared.record("hd finish chapter")
        teardown()
        onFinishChapter?()
    }

    /// Reports failure at most once per run, after tearing the run down. `reason` goes to the
    /// user and the OS log; the trace gets only `trace` (an error type/code, never error text).
    private func fail(run: Int, reason: String, trace: String) {
        guard run == runID, !failed, isSpeaking else { return }
        failed = true
        Log.speech.error("HD.fail: \(reason, privacy: .public)")
        NarrationTrace.shared.record("hd fail: \(trace)")
        teardown()
        onFailure?(reason)
    }

    private func teardown() {
        producerTask?.cancel()
        displayTask?.cancel()
        producerTask = nil
        displayTask = nil
        output.stop()
        isSpeaking = false
        isPaused = false
        didBegin = false
        producerDone = false
        marks.removeAll()
        markCursor = 0
        lastReportedMark = -1
        scheduledFrames = 0
        sentenceEnds.removeAll()
    }

    // MARK: Helpers

    private static func silence(_ seconds: TimeInterval, rate: Double) -> [Float] {
        seconds > 0 ? [Float](repeating: 0, count: Int(seconds * rate)) : []
    }

    /// Total silence wanted after a sentence, from the shared prosody timing table.
    private static func gap(after boundary: PauseShaper.Boundary) -> TimeInterval {
        switch boundary {
        case .none: return 0
        case .sentence: return PauseShaper.Timing.sentenceTarget
        case .paragraph: return PauseShaper.Timing.paragraphTarget
        case .scene: return PauseShaper.Timing.sceneTarget
        }
    }

    /// What the aligner listens for: each written word as it is spoken (`spokenWords`, by index in the
    /// slice) and no pause after a word whose period is not spoken.
    private static func timedTokens(_ slice: [WordToken], in text: String,
                                    spokenWords: [Int: String], periodDropped: Set<Int>) -> [TimedToken] {
        slice.enumerated().map { i, token in
            var weight = 0.0
            if i + 1 < slice.count, !periodDropped.contains(i),
               token.range.upperBound <= slice[i + 1].range.lowerBound {
                weight = TimedToken.pauseWeight(forGap: text[token.range.upperBound..<slice[i + 1].range.lowerBound],
                                                before: token.text, after: slice[i + 1].text)
            }
            return TimedToken(text: spokenWords[i] ?? token.text, pauseAfter: weight)
        }
    }
}
