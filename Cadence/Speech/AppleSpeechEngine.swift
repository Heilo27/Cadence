import Foundation
import AVFoundation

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
@MainActor
final class AppleSpeechEngine: NSObject, SpeechEngine {
    private let synth = AVSpeechSynthesizer()

    /// Per-utterance context for range→token mapping and lifecycle callbacks.
    private final class UtteranceContext {
        let baseTokenIndex: Int      // global token index of this sentence's first word
        let strippedText: String     // the spoken (tag-free) text
        let localTokens: [WordToken] // tokens of strippedText, local indices
        let isLast: Bool
        init(baseTokenIndex: Int, strippedText: String, isLast: Bool) {
            self.baseTokenIndex = baseTokenIndex
            self.strippedText = strippedText
            self.localTokens = Tokenizer.tokenize(strippedText)
            self.isLast = isLast
        }
    }
    private var contexts: [ObjectIdentifier: UtteranceContext] = [:]

    /// The prosody enricher (set by the session). When nil, everything is spoken plain.
    var enricher: ProsodyEnricher?
    /// How many sentences to keep enriched ahead of the one being spoken.
    private let lookAhead = 3
    /// Deadline for enriching the very FIRST sentence before we give up and speak
    /// it plain — keeps first-audio snappy while still trying for full prosody.
    private let firstSentenceDeadline: TimeInterval = 1.5

    private var sentences: [Sentence] = []
    private var chapterText: String = ""
    private var produceCursor = 0          // next sentence to enrich+enqueue
    private var currentGender: VoiceGender = .female
    private var baseRate: Double = 1.0
    private var runID = 0                    // invalidates stale producer tasks on stop

    var onWord: ((SpokenWord) -> Void)?
    var onFinishChapter: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onDidBeginAudio: (() -> Void)?
    private var didBegin = false

    var isAvailable: Bool { true }
    var isSpeaking: Bool { synth.isSpeaking }

    override init() {
        super.init()
        synth.delegate = self
        configureAudioSession()
    }

    /// Route audio as a PRIMARY playback app so we own the lock-screen / Control
    /// Center "Now Playing" slot. `.duckOthers` was demoting us to a secondary
    /// sound (ducking others but never taking the now-playing slot), which is why
    /// no lock-screen controls appeared. Plain `.playback` + `.spokenAudio` makes
    /// us the active audio app and keeps playing with the screen locked.
    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
    }

    func speak(text: String, tokens: [WordToken], from startTokenIndex: Int,
               rate: Double, gender: VoiceGender) {
        stop()
        didBegin = false
        currentGender = gender
        baseRate = rate
        chapterText = text

        Log.speech.notice("\(Self.installedVoicesSummary(), privacy: .public)")
        guard let picked = Self.resolveVoice(for: gender) else {
            Log.speech.error("AppleSpeech: no voice for \(gender.rawValue, privacy: .public)")
            onFailure?("No system voice available for \(gender.displayName).")
            return
        }
        Log.speech.notice("PICKED voice=\(picked.name, privacy: .public) quality=\(picked.quality.rank) id=\(picked.identifier, privacy: .public)")

        sentences = SentenceChunker.sentences(text: text, tokens: tokens, from: startTokenIndex)
        guard !sentences.isEmpty else { onFinishChapter?(); return }
        produceCursor = 0
        runID += 1
        let myRun = runID
        Log.speech.notice("AppleSpeech.stream — \(self.sentences.count) sentences from token \(startTokenIndex), rate=\(rate)")

        Task { await self.fillBuffer(upTo: lookAhead, run: myRun, isFirstBatch: true) }
    }

    /// True while a producer loop is running, so the per-finish top-up doesn't
    /// spawn a second concurrent producer that races on `produceCursor` at the
    /// `await` suspension points (which double-enqueues sentences).
    private var isProducing = false

    /// True while paused. While paused the producer stops enqueuing and the
    /// per-finish refill is suppressed, so audio can't roll on after the tap.
    private var paused = false

    /// Enrich and enqueue sentences until we're `depth` ahead of the current
    /// playback point (or the chapter ends). Called at start and each time an
    /// utterance finishes, so the buffer stays full.
    private func fillBuffer(upTo depth: Int, run: Int, isFirstBatch: Bool) async {
        guard !isProducing, !paused else { return }
        isProducing = true
        defer { isProducing = false }
        while run == runID, !paused, produceCursor < sentences.count,
              (produceCursor - spokenCount) < depth {
            let index = produceCursor
            let sentence = sentences[index]
            let isFirst = (index == 0)
            let isLast = (index == sentences.count - 1)

            let ssml: String
            if let enricher {
                if isFirst {
                    // First sentence: race enrichment against a short deadline so
                    // playback starts fast even if the model is slow/cold.
                    ssml = await withDeadline(firstSentenceDeadline) {
                        await enricher.enrichSentence(sentence.text).text
                    } ?? ProsodyEnricher.wrap(sentence.text)
                } else {
                    ssml = await enricher.enrichSentence(sentence.text).text
                }
            } else {
                ssml = ProsodyEnricher.wrap(sentence.text)
            }
            guard run == runID else { return }   // stopped while awaiting
            enqueue(ssml: ssml, baseTokenIndex: sentence.firstTokenIndex, isLast: isLast)
            produceCursor += 1
        }
    }

    /// Count of sentences that have finished speaking, tracked via didFinish.
    private var spokenCount = 0

    private func enqueue(ssml: String, baseTokenIndex: Int, isLast: Bool) {
        let utterance: AVSpeechUtterance
        if let u = AVSpeechUtterance(ssmlRepresentation: ssml) {
            utterance = u
        } else {
            // Malformed SSML → fall back to the stripped plain text for this sentence.
            let plain = ssml.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            utterance = AVSpeechUtterance(string: plain)
        }
        utterance.voice = Self.resolveVoice(for: currentGender)
        utterance.rate = Self.mapRate(baseRate)
        utterance.pitchMultiplier = currentGender == .male ? 0.94 : 1.03
        utterance.postUtteranceDelay = 0.0

        let stripped = utterance.speechString
        contexts[ObjectIdentifier(utterance)] = UtteranceContext(
            baseTokenIndex: baseTokenIndex, strippedText: stripped, isLast: isLast)
        synth.speak(utterance)
    }

    func pause() {
        paused = true                          // stop the producer refilling the queue
        synth.pauseSpeaking(at: .immediate)    // halt current audio now
    }
    func resume() {
        paused = false
        synth.continueSpeaking()
        // Top the buffer back up in case it drained while paused.
        let run = runID
        Task { await self.fillBuffer(upTo: self.lookAhead, run: run, isFirstBatch: false) }
    }
    func stop() {
        runID += 1                       // invalidate any in-flight producer
        paused = false
        sentences = []
        contexts.removeAll()
        spokenCount = 0
        produceCursor = 0
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }
    func setRate(_ rate: Double) { baseRate = rate }

    func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Run `work` but give up (return nil) after `seconds`. Used to bound the
    /// first-sentence enrichment wait.
    private func withDeadline<T: Sendable>(_ seconds: TimeInterval,
                                           _ work: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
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
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .filter { $0.quality == .premium || $0.quality == .enhanced }
            .count
    }

    /// DEBUG: every installed English voice with its quality, so we can see what
    /// iOS actually reports vs. what we pick. Logged once and shown in the badge.
    static func installedVoicesSummary() -> String {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        let byQuality = voices.map { "\($0.name)[\($0.quality.rank == 3 ? "P" : $0.quality.rank == 2 ? "E" : "C")]" }
        return "\(voices.count) en voices: \(byQuality.joined(separator: ", "))"
    }

    /// Pick the best-sounding installed voice. QUALITY WINS over gender: a premium
    /// neural voice of either gender beats a compact voice of the requested gender,
    /// because naturalness is the whole point. Within the same quality tier we then
    /// prefer the requested gender.
    static func resolveVoice(for gender: VoiceGender) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        guard !voices.isEmpty else { return AVSpeechSynthesisVoice(language: "en-US") }
        let wanted: AVSpeechSynthesisVoiceGender = gender == .male ? .male : .female

        return voices.max { a, b in
            // Primary: higher quality wins.
            if a.quality.rank != b.quality.rank { return a.quality.rank < b.quality.rank }
            // Tie-break: requested gender wins.
            let aG = (a.gender == wanted) ? 1 : 0
            let bG = (b.gender == wanted) ? 1 : 0
            if aG != bG { return aG < bG }
            // Final tie-break: prefer a US voice for consistency.
            let aUS = a.language == "en-US" ? 1 : 0
            let bUS = b.language == "en-US" ? 1 : 0
            return aUS < bUS
        }
    }

    /// Map a human speaking-rate multiplier (0.5×…3×) onto AVSpeech's rate scale.
    ///
    /// The old `default × multiplier` was wrong: `defaultSpeechRate` (~0.5) times
    /// anything ≥1 lands at or above `maximumSpeechRate`, so every fast setting
    /// clamped to the same ceiling and sounded identical. Instead we interpolate
    /// piecewise through the REAL device range:
    ///   0.5×…1× → min…default,   1×…3× → default…max.
    /// This spreads the multipliers across the actual usable band so each step
    /// audibly changes speed.
    static func mapRate(_ multiplier: Double) -> Float {
        let minR = Double(AVSpeechUtteranceMinimumSpeechRate)
        let defR = Double(AVSpeechUtteranceDefaultSpeechRate)
        let maxR = Double(AVSpeechUtteranceMaximumSpeechRate)
        let m = max(0.5, min(3.0, multiplier))
        let rate: Double
        if m <= 1.0 {
            // 0.5 → min, 1.0 → default
            let t = (m - 0.5) / 0.5
            rate = minR + (defR - minR) * t
        } else {
            // 1.0 → default, 3.0 → max
            let t = (m - 1.0) / 2.0
            rate = defR + (maxR - defR) * t
        }
        return Float(rate)
    }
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
            let lower = characterRange.location
            let upper = characterRange.location + characterRange.length
            self.onWord?(SpokenWord(tokenIndex: global, characterRange: lower..<upper))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in
            let ctx = self.contexts.removeValue(forKey: key)
            self.spokenCount += 1
            // Don't refill the buffer while paused — otherwise a queued utterance
            // finishing mid-pause would enqueue more and playback rolls on.
            if !self.paused {
                let run = self.runID
                Task { await self.fillBuffer(upTo: self.lookAhead, run: run, isFirstBatch: false) }
            }
            if ctx?.isLast == true { self.onFinishChapter?() }
        }
    }

    /// Map an utterance-local spoken range to a global chapter token index using
    /// the sentence's base offset. Ranges from an SSML utterance are reported
    /// against the stripped text, which is exactly what `ctx.strippedText`/
    /// `ctx.localTokens` are tokenized from.
    private static func globalToken(forNSRange range: NSRange, in ctx: UtteranceContext) -> Int? {
        guard let swiftRange = Range(range, in: ctx.strippedText) else { return nil }
        let start = swiftRange.lowerBound
        guard let localIdx = ctx.localTokens.firstIndex(where: {
            $0.range.contains(start) || $0.range.lowerBound == start
        }) else { return nil }
        return ctx.baseTokenIndex + localIdx
    }
}

private extension AVSpeechSynthesisVoiceQuality {
    var rank: Int {
        switch self {
        case .premium: return 3
        case .enhanced: return 2
        case .default: return 1
        @unknown default: return 0
        }
    }
}
