import Foundation
import AVFoundation
import UIKit

/// Streaming, prosody-aware speech backend built on `AVSpeechSynthesizer`.
///
/// The chapter is spoken as a QUEUE of per-sentence utterances rather than one
/// giant utterance. A background producer enriches sentences with SSML prosody a
/// few ahead of playback (like buffering a video stream) and enqueues them; once
/// the buffer is deep enough, enrichment and playback run concurrently. This is
/// what makes prosody usable — the first word plays in ~1s instead of after a
/// whole-chapter pass.
///
/// Each enqueued utterance carries its sentence's base token index, so the
/// synthesizer's `willSpeakRangeOfSpeechString` (reported against the utterance's
/// stripped text) maps cleanly back to global token indices for word highlighting.
protocol SpeechSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    var delegate: (any AVSpeechSynthesizerDelegate)? { get set }
    func speak(_ utterance: AVSpeechUtterance)
    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool
    @discardableResult func continueSpeaking() -> Bool
}

extension AVSpeechSynthesizer: SpeechSynthesizing {}

@MainActor
final class AppleSpeechEngine: NSObject, SpeechEngine {
    var synth: any SpeechSynthesizing {
        didSet {
            oldValue.delegate = nil
            synth.delegate = self
        }
    }

    /// Per-utterance context for range→token mapping and lifecycle callbacks.
    final class UtteranceContext {
        let baseTokenIndex: Int      // global token index of this sentence's first word
        let strippedText: String     // the spoken (tag-free) text
        let localTokens: [WordToken] // tokens of strippedText, local indices
        let isLast: Bool
        /// Maps each SPOKEN word-token index to a SOURCE word-token offset. Identity
        /// (`[0,1,2,…]`) for normal sentences; when a pronunciation respelling
        /// expands one written word into several spoken words, all of them map back
        /// to that one source offset so the on-screen highlight stays on the word.
        let remap: [Int]
        /// False for every piece of a split sentence except the last, so the "sentences
        /// finished" count (which drives the look-ahead buffer) still counts SENTENCES.
        let endsSentence: Bool
        /// Reads `willSpeakRange` offsets of an SSML utterance, which index the SSML SOURCE
        /// (tags and entities included), not `strippedText`. nil for plain-text utterances,
        /// whose ranges do index `strippedText`.
        let ssmlMap: SSMLOffsetMap?
        /// `words` places the chapter's own words in the spoken text. It is required: the text is
        /// never tokenized on its own, because that drifts off the chapter's words.
        init(baseTokenIndex: Int, strippedText: String, isLast: Bool, remap: [Int]? = nil,
             endsSentence: Bool = true, ssmlSource: String? = nil, words: WordLayout) {
            self.endsSentence = endsSentence
            self.ssmlMap = ssmlSource.map { SSMLOffsetMap(source: $0, words: words) }
            self.baseTokenIndex = baseTokenIndex
            self.strippedText = strippedText
            let toks: [WordToken]
            if let placed = words.alignedTokens(in: strippedText) {
                toks = placed
            } else {
                assertionFailure("UtteranceContext: the sentence's words do not line up with the spoken text")
                Log.speech.error("UtteranceContext: \(words.spans.count) chapter words do not line up with the spoken text; highlighting none")
                toks = []
            }
            self.localTokens = toks
            self.isLast = isLast
            self.remap = remap ?? Array(0..<toks.count)
        }
    }
    private var contexts: [ObjectIdentifier: UtteranceContext] = [:]

    /// The prosody enricher (set by the session). When nil, everything is spoken plain.
    var enricher: ProsodyEnricher?

    /// A snapshot of the user's pronunciation corrections (set by the session when
    /// a book is opened). AVSpeech ignores SSML `<sub>`/`<phoneme>`, so corrections
    /// are applied by substituting the respelling into the spoken text — see
    /// `enqueue` and `SpokenForms`, which do it on top of whatever prosody the
    /// sentence has. A plain-value snapshot keeps the synchronous producer off the
    /// `@MainActor` lexicon.
    var pronunciationEntries: [PronunciationLexicon.Entry]?

    /// The second voice for quoted dialogue. nil (the default) = OFF: every sentence is one
    /// utterance in the narrator's voice, exactly as before. Read at `speak()` time.
    var dialogueVoice: AVSpeechSynthesisVoice?
    /// How many sentences to keep queued ahead of the one being spoken.
    private let lookAhead = 4

    private var sentences: [Sentence] = []
    /// One per entry of `sentences`: neighbours + narration/dialogue kind for the model prompt.
    private var prosodyContexts: [ProsodyContext] = []
    /// One per entry of `sentences` when `dialogueVoice` is set (nil entry = never split).
    private var dialogueScans: [QuoteScanner.Scan?] = []
    private var chapterText: String = ""
    private var produceCursor = 0          // next sentence to enrich+enqueue
    private var currentGender: VoiceGender = .female
    private var baseRate: Double = 1.0
    private(set) var runID = 0               // invalidates stale producer tasks on stop; speak() bumps it, resume() does not

    var onWord: ((SpokenWord) -> Void)?
    var onFinishChapter: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onDidBeginAudio: (() -> Void)?
    /// Fired when a sentence finishes and another follows in this chapter, with the token the
    /// next sentence starts at. The reader uses it to hand over to the HD voice on a sentence
    /// boundary. Not fired for the last sentence (`onFinishChapter` covers that) or while paused.
    var onSentenceFinished: ((_ nextTokenIndex: Int) -> Void)?
    private var didBegin = false

    var isAvailable: Bool { true }
    var isSpeaking: Bool { synth.isSpeaking }

    /// How this engine takes and gives up the shared audio session. A seam so tests can
    /// see when it happens; production uses `.system`.
    struct SessionControl: Sendable {
        var activate: @Sendable () throws -> Void
        var deactivate: @Sendable () throws -> Void

        /// Route audio as a PRIMARY playback app so we own the lock-screen / Control
        /// Center "Now Playing" slot. `.duckOthers` was demoting us to a secondary
        /// sound (ducking others but never taking the now-playing slot), which is why
        /// no lock-screen controls appeared. Plain `.playback` + `.spokenAudio` makes
        /// us the active audio app and keeps playing with the screen locked.
        static let system = SessionControl(
            activate: {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio)
                do { try session.setActive(true) }
                catch { RemoteDiagnostics.sessionActivation(active: true, error: error); throw error }
                RemoteDiagnostics.sessionActivation(active: true, error: nil)
            },
            deactivate: {
                do { try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation]) }
                catch { RemoteDiagnostics.sessionActivation(active: false, error: error); throw error }
                RemoteDiagnostics.sessionActivation(active: false, error: nil)
            })
    }
    var sessionControl: SessionControl

    /// Keeps the app's audio I/O alive while narration plays, so iOS does not suspend the
    /// app (and with it the `didFinish` refill below) with the screen locked. See the type's
    /// doc comment. A seam for tests; production uses the silent-engine default.
    var keepAlive: NarrationKeepAlive

    // Removed from `deinit`, which is nonisolated (same pattern as `AudioSessionEventMonitor`).
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    init(synth: any SpeechSynthesizing = AVSpeechSynthesizer(),
         sessionControl: SessionControl = .system,
         keepAlive: NarrationKeepAlive = NarrationKeepAlive()) {
        self.synth = synth
        self.sessionControl = sessionControl
        self.keepAlive = keepAlive
        super.init()
        synth.delegate = self
        activateAudioSession()
        traceAppLifecycle()
    }

    deinit {
        for observer in lifecycleObservers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Foreground/background transitions next to the queue state, so a locked-phone run's
    /// trace shows whether the app was suspended while the queue drained.
    private func traceAppLifecycle() {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    NarrationTrace.shared.record("app \(name.rawValue) \(self.queueState)")
                }
            })
        }
    }

    /// One-line queue snapshot for the trace: no text, counters only.
    private var queueState: String {
        "spoken=\(spokenCount) produced=\(produceCursor)/\(sentences.count) queued=\(contexts.count) "
            + "synthSpeaking=\(synth.isSpeaking) paused=\(paused) keepAlive=\(keepAlive.isWanted)"
    }

    /// Take the shared audio session. Called before every `speak` and `resume`, because
    /// the session is inactive after `deactivateAudioSession()`, after an interruption
    /// (call, Siri, alarm), and after the HD engine released it. Failure is logged, not
    /// fatal: the synthesizer may still be able to speak.
    private func activateAudioSession() {
        do { try sessionControl.activate() }
        catch { Log.speech.error("AppleSpeech: audio session activation failed: \(error.localizedDescription, privacy: .public)") }
    }

    func speak(text: String, tokens: [WordToken], from startTokenIndex: Int,
               rate: Double, gender: VoiceGender) {
        // Not `stop()`: chapter-to-chapter and seek restarts must not drop the keep-alive, or a
        // locked phone has a window to suspend in. It ends in `stop()`, `pause()` and
        // `deactivateAudioSession()`, and below if there is nothing to speak.
        resetQueue()
        activateAudioSession()
        didBegin = false
        currentGender = gender
        baseRate = rate
        chapterText = text

        Log.speech.notice("\(Self.installedVoicesSummary(), privacy: .public)")
        guard let picked = Self.resolveVoice(for: gender) else {
            Log.speech.error("AppleSpeech: no voice for \(gender.rawValue, privacy: .public)")
            keepAlive.end()
            onFailure?("No system voice available for \(gender.displayName).")
            return
        }
        Log.speech.notice("PICKED voice=\(picked.name, privacy: .public) quality=\(picked.quality.rank) id=\(picked.identifier, privacy: .public)")

        // Context for the model always comes from the WHOLE chapter, even on a mid-chapter
        // start, so the first spoken sentence still knows what came before it.
        let whole = SentenceChunker.sentences(text: text, tokens: tokens, from: 0)
        sentences = startTokenIndex == 0
            ? whole : SentenceChunker.sentences(text: text, tokens: tokens, from: startTokenIndex)
        prosodyContexts = ProsodyContext.contexts(for: sentences, within: whole)
        dialogueScans = dialogueVoice == nil ? [] : DialogueSplitter.scans(for: sentences, within: whole)
        guard !sentences.isEmpty else {
            // Nothing to say. Report it asynchronously like the HD engine does, so the
            // caller never sees `onFinishChapter` re-enter `speak` (a run of empty
            // chapters would otherwise recurse), and a `stop()` right after cancels it.
            keepAlive.end()
            let emptyRun = runID
            Task { @MainActor [weak self] in
                guard let self, self.runID == emptyRun else { return }
                self.onFinishChapter?()
            }
            return
        }
        produceCursor = 0
        runID += 1
        let myRun = runID
        keepAlive.begin()
        NarrationTrace.shared.record("speak sentences=\(sentences.count) fromToken=\(startTokenIndex)")
        Log.speech.notice("AppleSpeech.stream — \(self.sentences.count) sentences from token \(startTokenIndex), rate=\(rate)")

        fillBuffer(upTo: lookAhead, run: myRun)
    }

    /// True while a producer loop is running, so the per-finish top-up doesn't
    /// spawn a second concurrent producer that races on `produceCursor` at the
    /// `await` suspension points (which double-enqueues sentences).
    private var isProducing = false

    /// True while paused. While paused the producer stops enqueuing and the
    /// per-finish refill is suppressed, so audio can't roll on after the tap.
    private(set) var paused = false

    /// Enrich and enqueue sentences until we're `depth` ahead of the current
    /// playback point (or the chapter ends). Called at start and each time an
    /// utterance finishes, so the buffer stays full.
    private func fillBuffer(upTo depth: Int, run: Int) {
        guard !isProducing, !paused else { return }
        isProducing = true
        defer { isProducing = false }
        let before = produceCursor
        defer { if produceCursor != before { NarrationTrace.shared.record("fill +\(produceCursor - before) \(queueState)") } }
        while run == runID, !paused, produceCursor < sentences.count,
              (produceCursor - spokenCount) < depth {
            let index = produceCursor
            let sentence = sentences[index]
            let isLast = (index == sentences.count - 1)

            if let dialogueVoice,
                      case let pieces = DialogueSplitter.pieces(for: sentence, scan: scanFor(index)),
                      pieces.count > 1 {
                // Mixed narration + dialogue: one utterance per piece, each in its voice.
                // Pieces are spoken plain (the cached emphasis is for the whole sentence).
                for piece in pieces {
                    enqueue(ssml: ProsodyEnricher.wrap(piece.text),
                            baseTokenIndex: sentence.firstTokenIndex + piece.firstTokenOffset,
                            isLast: isLast && piece.endsSentence,
                            boundary: piece.endsSentence ? sentence.pauseAfter : .none,
                            voice: piece.isDialogue ? dialogueVoice : nil,
                            endsSentence: piece.endsSentence, words: piece.layout)
                }
            } else {
                // Non-blocking: use enriched SSML if it's already cached, else speak
                // the plain sentence NOW and warm the cache in the background. We
                // never block the queue on the on-device model, so playback can't
                // starve and stutter, and we never cancel an in-flight model call.
                // (Scene-break dinkus lines carry no word tokens, so SentenceChunker
                // never emits them — silent by construction, never spoken aloud.)
                let context = index < prosodyContexts.count ? prosodyContexts[index] : .standalone
                let ssml = enricher?.enrichSentenceNonBlocking(sentence.text, context: context).text
                    ?? ProsodyEnricher.wrap(sentence.text)
                let voice = dialogueVoice.flatMap { v in
                    DialogueSplitter.unsplit(sentence, scan: scanFor(index)).isDialogue ? v : nil }
                enqueue(ssml: ssml, baseTokenIndex: sentence.firstTokenIndex, isLast: isLast,
                        boundary: sentence.pauseAfter, voice: voice, words: sentence.layout)
            }
            produceCursor += 1
        }
    }

    /// Count of sentences that have finished speaking, tracked via didFinish.
    private var spokenCount = 0

    private func scanFor(_ index: Int) -> QuoteScanner.Scan? {
        index < dialogueScans.count ? dialogueScans[index] : nil
    }

    private func enqueue(ssml: String, baseTokenIndex: Int, isLast: Bool,
                         boundary: PauseShaper.Boundary,
                         voice: AVSpeechSynthesisVoice? = nil, endsSentence: Bool = true,
                         words: WordLayout) {
        // Honorifics ("Mr." -> "Mister") and pronunciation respellings are spliced into the text
        // the voice reads, on top of whatever SSML this sentence has (baked prosody, a dialogue
        // piece, or plain). The highlight maps back to the written words through `spoken.remap`.
        let spoken = SpokenForms.speakable(ssml: ssml, words: words,
                                           entries: pronunciationEntries ?? [], honorifics: true)
        // The pause after this sentence is its post-utterance delay (PauseShaper.Boundary).
        let built = SpeechTuning.build(ssml: spoken.ssml, gender: currentGender,
                                       rateMultiplier: baseRate, boundary: boundary,
                                       voice: voice)
        let utterance = built.utterance

        let stripped = utterance.speechString
        contexts[ObjectIdentifier(utterance)] = UtteranceContext(
            baseTokenIndex: baseTokenIndex, strippedText: stripped, isLast: isLast, remap: spoken.remap,
            endsSentence: endsSentence, ssmlSource: built.ssmlSource, words: spoken.words)
        synth.speak(utterance)
    }

    func pause() {
        paused = true                          // stop the producer refilling the queue
        synth.pauseSpeaking(at: .immediate)    // halt current audio now
        keepAlive.end()                        // paused: let the app suspend
        NarrationTrace.shared.record("pause \(queueState)")
    }
    func resume() {
        paused = false
        activateAudioSession()
        keepAlive.begin()
        NarrationTrace.shared.record("resume \(queueState)")
        synth.continueSpeaking()
        // Top the buffer back up in case it drained while paused.
        fillBuffer(upTo: lookAhead, run: runID)
    }
    func stop() {
        resetQueue()
        keepAlive.end()
        NarrationTrace.shared.record("stop")
    }

    /// Drops everything queued and invalidates in-flight producers, leaving the keep-alive as is.
    private func resetQueue() {
        runID += 1                       // invalidate any in-flight producer
        paused = false
        sentences = []
        dialogueScans = []
        contexts.removeAll()
        spokenCount = 0
        produceCursor = 0
        synth.stopSpeaking(at: .immediate)
    }

    func deactivateAudioSession() {
        keepAlive.end()
        do { try sessionControl.deactivate() }
        catch { Log.speech.error("AppleSpeech: audio session deactivation failed: \(error.localizedDescription, privacy: .public)") }
    }

    // MARK: Voice selection

    /// Describes the best available voice for a gender, so the UI can tell the
    /// user whether they're hearing a premium neural voice or a flat compact one
    /// — and prompt them to download the good one if it's missing.
    struct VoiceInfo {
        let name: String
        let quality: AVSpeechSynthesisVoiceQuality
        var qualityLabel: String {
            switch quality {
            case .premium: "Premium (neural)"
            case .enhanced: "Enhanced (neural)"
            case .default: "Compact"
            @unknown default: "Unknown"
            }
        }
        /// True when a higher-quality neural voice could be downloaded to improve this.
        var canImprove: Bool { quality == .default }
    }

    static func voiceInfo(for gender: VoiceGender) -> VoiceInfo? {
        guard let v = resolveVoice(for: gender) else { return nil }
        return VoiceInfo(name: v.name, quality: v.quality)
    }

    /// Whether ANY installed English voice is neural (premium/enhanced).
    static var hasNeuralVoiceInstalled: Bool { installedNeuralVoiceCount > 0 }

    /// How many installed English voices are neural (enhanced/premium) — for the
    /// diagnostic badge, to confirm the user's download actually landed.
    static var installedNeuralVoiceCount: Int {
        SpeechTuning.allVoices()
            .filter { $0.language.hasPrefix("en") }
            .filter { $0.quality == .premium || $0.quality == .enhanced }
            .count
    }

    /// DEBUG: every installed English voice with its quality, so we can see what
    /// iOS actually reports vs. what we pick. Logged once and shown in the badge.
    static func installedVoicesSummary() -> String {
        let voices = SpeechTuning.allVoices().filter { $0.language.hasPrefix("en") }
        let byQuality = voices.map { "\($0.name)[\($0.quality.rank == 3 ? "P" : $0.quality.rank == 2 ? "E" : "C")]" }
        return "\(voices.count) en voices: \(byQuality.joined(separator: ", "))"
    }

    /// Voice choice and rate mapping live in `SpeechTuning` (single home, shared
    /// with the PauseLab harness); these forward so callers and tests are unchanged.
    static func resolveVoice(for gender: VoiceGender) -> AVSpeechSynthesisVoice? {
        SpeechTuning.resolveVoice(for: gender)
    }
    static func mapRate(_ multiplier: Double) -> Float { SpeechTuning.mapRate(multiplier) }
}

extension AppleSpeechEngine: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.didBegin else { return }
            self.didBegin = true
            self.onDidBeginAudio?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        // Derive the Sendable key here (non-isolated) so we don't send the
        // non-Sendable utterance across the actor hop.
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in
            if !self.didBegin { self.didBegin = true; self.onDidBeginAudio?() }
            guard let ctx = self.contexts[key],
                  let global = Self.globalToken(forNSRange: characterRange, in: ctx) else { return }
            self.onWord?(SpokenWord(tokenIndex: global))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in
            let ctx = self.contexts.removeValue(forKey: key)
            if ctx?.endsSentence ?? true { self.spokenCount += 1 }
            NarrationTrace.shared.record("didFinish \(self.queueState)")
            // Don't refill the buffer while paused — otherwise a queued utterance
            // finishing mid-pause would enqueue more and playback rolls on.
            if !self.paused {
                self.fillBuffer(upTo: self.lookAhead, run: self.runID)
            }
            if ctx?.isLast == true {
                self.onFinishChapter?()
            } else if ctx?.endsSentence == true, !self.paused, self.spokenCount < self.sentences.count {
                self.onSentenceFinished?(self.sentences[self.spokenCount].firstTokenIndex)
            }
        }
    }

    /// Map a `willSpeakRange` character range to a global chapter token index using the
    /// sentence's base offset.
    ///
    /// For an SSML utterance the range indexes the SSML SOURCE (the string handed to
    /// `AVSpeechUtterance(ssmlRepresentation:)`, tags and entities included), NOT
    /// `speechString`, so it goes through `ctx.ssmlMap`. For a plain-text utterance it indexes
    /// `ctx.strippedText` directly.
    static func globalToken(forNSRange range: NSRange, in ctx: UtteranceContext) -> Int? {
        let localIdx: Int
        if let map = ctx.ssmlMap {
            guard let idx = map.tokenIndex(forSourceRange: range) else { return nil }
            localIdx = idx
        } else {
            guard let swiftRange = Range(range, in: ctx.strippedText) else { return nil }
            let start = swiftRange.lowerBound
            guard let idx = ctx.localTokens.firstIndex(where: {
                $0.range.contains(start) || $0.range.lowerBound == start
            }) else { return nil }
            localIdx = idx
        }
        // Translate the spoken-token index through the remap so a respelled word
        // (several spoken tokens) highlights the one written word it stands for.
        let sourceOffset = (localIdx < ctx.remap.count) ? ctx.remap[localIdx] : localIdx
        return ctx.baseTokenIndex + sourceOffset
    }
}
