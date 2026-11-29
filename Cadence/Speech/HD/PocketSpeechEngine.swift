import Foundation
import UIKit

/// The HD engine (the default voice once its model is installed): Kyutai Pocket TTS audio played through `HDAudioOutput`,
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
/// and queueing audio plus the boundary silence (`PauseShaper.Timing`) until
/// `lookAheadSeconds` of playback are queued (never more than `maxLookAheadSentences`
/// sentences). A display task turns played frames into `onWord` callbacks.
@MainActor
final class PocketSpeechEngine: SpeechEngine {

    struct Configuration: Sendable {
        var prepareTimeout: TimeInterval = 180
        var synthTimeout: TimeInterval = 30
        var alignTimeout: TimeInterval = 3
        var lookAheadSeconds: TimeInterval = 15
        var maxLookAheadSentences = 24
        /// Silence joining the chunks of one long sentence.
        var chunkGap: TimeInterval = 0.08
        var tick: Duration = .milliseconds(40)
        var backPressurePoll: Duration = .milliseconds(150)
        /// Audio is queued but the played-frame counter has not moved for this long, or everything
        /// queued has played and synthesis has delivered nothing more for this long.
        var stallLimit: TimeInterval = 8
        /// How often a prepare the system refused because of an interruption is retried.
        var interruptionRetry: Duration = .seconds(1)
        var idleRelease: Duration = PocketSpeechEngine.idleReleaseDelay
    }

    nonisolated static let idleReleaseDelay: Duration = .seconds(60)

    // MARK: SpeechEngine

    var isAvailable: Bool { true }
    private(set) var isSpeaking = false
    var onWord: ((SpokenWord) -> Void)?
    var onFinishChapter: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onDidBeginAudio: (() -> Void)?

    /// A snapshot of the user's pronunciation corrections (set by the session, as for the Apple
    /// engine). The voice speaks the respelling; the highlight stays on the written word.
    var pronunciationEntries: [PronunciationLexicon.Entry] = []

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

    /// True once the models are loaded, so the next `speak` starts without the load wait.
    private(set) var isWarm = false
    /// Removes its observers when the engine goes away (a MainActor class cannot touch its own state in `deinit`).
    private let lifecycleObservers: ObserverBag
    private let notificationCenter: NotificationCenter
    private var warmTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Error>?
    private var idleReleased = false
    private var idleExpired = false
    private var synthesizingRun: Int?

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
    /// Tasks parked until playback resumes or the run ends. While paused nothing they poll for can
    /// change (the played-frame counter is frozen), so they sleep on this instead of waking every
    /// 40 / 150 ms (TASK-032).
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []
    private var didBegin = false
    private var rate = 1.0

    /// `isInBackground` answers where the app is right now; `notificationCenter` delivers the
    /// transitions. Both are injectable so the placement policy is testable without a device.
    init(synthesizer: PocketSynthesizing, aligner: WordAligning?, output: HDAudioOutput,
         configuration: Configuration = Configuration(),
         notificationCenter: NotificationCenter = .default,
         isInBackground: @MainActor () -> Bool = { UIApplication.shared.applicationState == .background }) {
        self.synthesizer = synthesizer
        self.aligner = aligner
        self.output = output
        self.config = configuration
        self.notificationCenter = notificationCenter
        self.lifecycleObservers = ObserverBag(center: notificationCenter)
        self.sampleRate = synthesizer.sampleRate
        output.onError = { [weak self] reason in
            guard let self else { return }
            self.fail(run: self.runID, reason: reason, trace: "audio output error")
        }
        synthesizer.setPlacement(.forApp(inBackground: isInBackground()))
        observePlacement()
        observeMemoryPressure()
    }

    /// iOS refuses GPU work from a backgrounded app (`HDComputePlacement`), so the models move to
    /// the CPU the moment the app leaves the foreground, ahead of the lock-screen sentences, and
    /// back when it returns. The lookahead audio already queued covers the swap.
    private func observePlacement() {
        let transitions: [(Notification.Name, HDComputePlacement)] = [
            (UIApplication.didEnterBackgroundNotification, .cpuOnly),
            (UIApplication.willEnterForegroundNotification, .gpu),
        ]
        for (name, placement) in transitions {
            lifecycleObservers.add(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [synthesizer] _ in
                synthesizer.setPlacement(placement)
                MainActor.assumeIsolated {
                    NarrationTrace.shared.record("hd placement \(placement)")
                }
            })
        }
    }

    private func observeMemoryPressure() {
        lifecycleObservers.add(notificationCenter.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [synthesizer] _ in
            Task { await synthesizer.releaseParkedModels() }
        })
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
        armIdleRelease()
    }

    func resume() {
        NarrationTrace.shared.record("hd resume")
        isPaused = false
        wakeResumeWaiters()
        cancelIdleRelease()
        if idleReleased, !producerDone { startReload(run: runID) }
        output.resume()
    }

    func stop() {
        runID += 1
        teardown()
    }

    /// Loads the models without opening the audio output or touching the audio session, so it
    /// is safe while the Apple voice is speaking. A failure is reported through `onFailure`
    /// (once), never swallowed. No-op when already warm or loading.
    func warmUp() {
        guard !isWarm, warmTask == nil else { return }
        let synth = synthesizer
        let timeout = config.prepareTimeout
        let pendingRelease = releaseTask
        NarrationTrace.shared.record("hd warm-up begin")
        warmTask = Task { [weak self] in
            do {
                await pendingRelease?.value
                try Task.checkCancellation()
                try await withFirstResult(timeout: timeout) { try await synth.prepare() }
                guard let self, !Task.isCancelled else { return }
                self.isWarm = true
                self.warmTask = nil
                NarrationTrace.shared.record("hd warm-up done")
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.warmTask = nil
                Log.speech.error("HD.warmUp failed: \(error.localizedDescription, privacy: .public)")
                NarrationTrace.shared.record("hd warm-up fail: \(error)")
                self.onFailure?("HD Voice: \(error)")
            }
        }
    }

    /// Stop and free the ~400 MB of models, but leave the shared audio session alone.
    /// Used when HD is not the engine in use (e.g. its voice was deleted while Apple is
    /// speaking): deactivating the session there would cut the other engine off.
    func releaseModels() {
        stop()
        shutdownModels()
    }

    private func shutdownModels() {
        warmTask?.cancel()
        warmTask = nil
        isWarm = false
        let synth = synthesizer
        let previous = releaseTask
        releaseTask = Task {
            await previous?.value
            await synth.shutdown()
        }
    }

    func deactivateAudioSession() {
        releaseModels()
        output.deactivateAudioSession()
    }

    private func armIdleRelease() {
        idleTask?.cancel()
        idleExpired = false
        guard isSpeaking else { idleTask = nil; return }
        let run = runID
        let delay = config.idleRelease
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.releaseWhileIdle(run: run)
        }
    }

    private func cancelIdleRelease() {
        idleTask?.cancel()
        idleTask = nil
        idleExpired = false
    }

    private func releaseWhileIdle(run: Int) async {
        if run == runID { idleExpired = true }
        while true {
            if Task.isCancelled { return }
            if let reload = reloadTask {
                _ = try? await reload.value
                if reloadTask != nil { return }
            } else if synthesizingRun == run {
                try? await Task.sleep(for: config.backPressurePoll)
            } else {
                break
            }
        }
        guard !Task.isCancelled else { return }
        releaseIfIdleDue(run: run)
    }

    private func releaseIfIdleDue(run: Int) {
        guard idleExpired, run == runID, isSpeaking, isPaused, !idleReleased else { return }
        idleExpired = false
        NarrationTrace.shared.record("hd idle release")
        idleReleased = true
        shutdownModels()
    }

    private func startReload(run: Int) {
        guard idleReleased, reloadTask == nil else { return }
        let synth = synthesizer
        let timeout = config.prepareTimeout
        let pendingRelease = releaseTask
        NarrationTrace.shared.record("hd idle reload begin")
        reloadTask = Task { [weak self] in
            await pendingRelease?.value
            try Task.checkCancellation()
            try await withFirstResult(timeout: timeout) { try await synth.prepare() }
            guard !Task.isCancelled else { throw CancellationError() }
            self?.modelsReloaded(run: run)
        }
    }

    private func modelsReloaded(run: Int) {
        guard run == runID, idleReleased else { return }
        isWarm = true
        idleReleased = false
        reloadTask = nil
        NarrationTrace.shared.record("hd idle reload done")
    }

    private func ensureModels(run: Int) async throws {
        while idleReleased, isPaused, isCurrent(run) { try await Task.sleep(for: config.backPressurePoll) }
        guard isCurrent(run) else { return }
        startReload(run: run)
        try await reloadTask?.value
    }

    // MARK: Producer

    private func produce(run: Int, text: String, tokens: [WordToken],
                         sentences: [Sentence], voice: String) async {
        do {
            try await prepareOutput(run: run)
            guard isCurrent(run) else { return }
            output.setPlaybackRate(rate)
            let synth = synthesizer
            await releaseTask?.value
            try Task.checkCancellation()
            guard isCurrent(run) else { return }
            synthesizingRun = run
            do {
                defer { if synthesizingRun == run { synthesizingRun = nil } }
                try await withFirstResult(timeout: config.prepareTimeout) { try await synth.prepare() }
            }
            isWarm = true
            guard isCurrent(run) else { return }
            releaseIfIdleDue(run: run)

            for sentence in sentences {
                try await waitForRoom(run: run)
                guard isCurrent(run) else { return }
                try await ensureModels(run: run)
                guard isCurrent(run) else { return }
                synthesizingRun = run
                defer { if synthesizingRun == run { synthesizingRun = nil } }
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

    /// Back-pressure: stay `lookAheadSeconds` of playback ahead, at most `maxLookAheadSentences` sentences.
    private func waitForRoom(run: Int) async throws {
        while isCurrent(run) {
            let played = output.playedFrames
            if hasRoom(played: played) { return }
            if isPaused {
                await waitUntilResumed()
                continue
            }
            try await Task.sleep(for: config.backPressurePoll)
        }
    }

    private func hasRoom(played: Int) -> Bool {
        let unfinished = sentenceEnds.filter { $0 > played }.count
        if unfinished == 0 { return true }
        if unfinished >= config.maxLookAheadSentences { return false }
        let playbackRate = SpeechTuning.clampedPlaybackRate(rate)
        let leadSeconds = Double(scheduledFrames - played) / (sampleRate * playbackRate)
        return leadSeconds < config.lookAheadSeconds
    }

    private func plan(_ sentence: Sentence, text: String, tokens: [WordToken],
                      voice: String) async throws -> PlannedSentence {
        let synth = synthesizer
        let sr = sampleRate
        var audio: [Float] = []
        let startedSynthesis = ContinuousClock.now
        // The voice speaks pronunciation respellings and honorifics ("Mr." -> "Mister"), from the
        // same tables as the system voice. The highlight stays on the written words (`tokens`).
        let spoken = SpokenForms.plain(layout: sentence.layout, entries: pronunciationEntries, honorifics: true)
        for (i, chunk) in PocketTextChunker.chunks(for: spoken.text).enumerated() {
            let raw = try await withFirstResult(timeout: config.synthTimeout) {
                try await synth.synthesize(text: chunk, voice: voice)
            }
            let valid = HDAudioEdges.clean(try HDAudioValidator.validate(samples: raw, sampleRate: sr, text: chunk),
                                           sampleRate: sr, text: chunk)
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
        var starvedSince: ContinuousClock.Instant?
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

            // Two clocks, one limit (NAR-8 AC5). A stuck player (audio queued, played counter frozen) and a
            // starved listener (nothing queued, synthesis late) each fail after `stallLimit`. Starvation has
            // its own clock because the player is idle by definition while it lasts, so the stuck-player
            // clock can never see it; only the 30 s synthesis timeout would, which is a long silence.
            if starved {
                starvedSince = starvedSince ?? .now
                if ContinuousClock.now - starvedSince! > .seconds(config.stallLimit) {
                    fail(run: run, reason: "HD Voice: synthesis could not keep up.", trace: "synthesis starved past stall limit")
                    return
                }
            } else {
                starvedSince = nil
            }

            if played != lastPlayed || isPaused || scheduledFrames <= played {
                lastPlayed = played
                lastProgress = .now
            } else if ContinuousClock.now - lastProgress > .seconds(config.stallLimit) {
                fail(run: run, reason: "HD Voice: playback stalled.", trace: "playback stalled")
                return
            }

            // Paused: the played counter is frozen and no word can arrive, so sleep until resume
            // instead of ticking. The stall clocks must restart, or a long pause would read as a stall.
            if isPaused {
                await waitUntilResumed()
                lastProgress = .now
                starvedSince = nil
            }
        }
    }

    private func waitUntilResumed() async {
        guard isPaused else { return }
        await withCheckedContinuation { resumeWaiters.append($0) }
    }

    private func wakeResumeWaiters() {
        guard !resumeWaiters.isEmpty else { return }
        let waiters = resumeWaiters
        resumeWaiters.removeAll()
        for w in waiters { w.resume() }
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
        cancelIdleRelease()
        reloadTask?.cancel()
        reloadTask = nil
        idleReleased = false
        synthesizingRun = nil
        producerTask?.cancel()
        displayTask?.cancel()
        producerTask = nil
        displayTask = nil
        output.stop()
        isSpeaking = false
        isPaused = false
        wakeResumeWaiters()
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

/// Owns notification observers and removes them on deinit, from any isolation.
private final class ObserverBag: @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []
    init(center: NotificationCenter) { self.center = center }
    func add(_ observer: NSObjectProtocol) { lock.withLock { observers.append(observer) } }
    deinit { for o in observers { center.removeObserver(o) } }
}
