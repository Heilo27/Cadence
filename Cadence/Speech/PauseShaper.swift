import Foundation

/// The ONE home for how long Cadence pauses, and where.
///
/// Measured finding (Tools/PauseLab, Apple compact voice): the synthesizer already
/// pauses ~210 ms at a comma and ~200 ms at an em-dash, and an explicit `<break>`
/// REPLACES that natural pause rather than adding to it. So model-authored breaks
/// can only (a) shorten a pause that was already right, (b) land mid-phrase, or
/// (c) stack on the delay between utterances. Pauses are therefore deterministic:
///
///  - every `<break>` the model wrote is dropped (it may still emphasise words);
///  - this file re-inserts breaks only where the engine's natural pause is off
///    target (semicolon/colon, ellipsis) and a short breath inside long run-ons;
///  - the pause AFTER a sentence / paragraph / scene is an utterance delay
///    (`SpeechTuning`), read from `Timing`, never an SSML break.
///
/// Pure and dependency-free, like `ProsodyGuard`. It only ever ADDS `<break>`
/// (an allowed tag) and removes `<break>`; it never touches a word, so
/// `ProsodyGuard`'s word-fidelity contract still holds on its output.
enum PauseShaper {

    /// Every pause length the reader uses. Milliseconds for in-sentence SSML
    /// breaks, seconds for the utterance delays after a sentence/paragraph/scene.
    enum Timing {
        static let semicolonColonMS = 330
        static let ellipsisMS = 420
        static let breathMS = 160
        /// TOTAL silence wanted at each boundary (centre of the PauseLab target band).
        static let sentenceTarget: TimeInterval = 0.55
        static let paragraphTarget: TimeInterval = 0.80
        static let sceneTarget: TimeInterval = 1.20
        /// Silence the engine leaves between two queued utterances when no delay is
        /// set: the synthesized audio's own trailing silence (Samantha compact, 194-214
        /// ms across 48 utterances; lead-in under 10 ms) and nothing from queueing
        /// (didFinish to didStart about 1 ms on the iOS 26.5 simulator). Measured by
        /// PauseLab; the tail is voice-dependent, so a different voice shifts it.
        static let queueGap: TimeInterval = 0.205
        /// A non-zero `postUtteranceDelay` costs a fixed extra before it counts:
        /// measured on the iOS 26.5 simulator (willSpeak/didFinish timing, 6 queued
        /// utterances, delays 0.15...0.9 s), added silence = delay + 0.23 s (+-0.02).
        /// DEVICE UNMEASURED (docs/DEV-NOTES.md "Pause gap and soft voice").
        static let delayOverhead: TimeInterval = 0.23

        /// The utterance delay that makes the silence at a boundary equal `target`.
        static func delay(forTarget target: TimeInterval) -> TimeInterval {
            let d = target - queueGap - delayOverhead
            return d > 0 ? d : 0
        }
    }

    /// What follows a spoken sentence. Derived by `SentenceChunker` from the text
    /// between this sentence and the next.
    enum Boundary: Equatable {
        /// The text has no terminal punctuation here (a fragment or heading with
        /// nothing after it): no pause is invented.
        case none
        case sentence, paragraph, scene

        /// Utterance post-delay that brings the boundary to its target total silence.
        var delay: TimeInterval {
            switch self {
            case .none: return 0
            case .sentence: return Timing.delay(forTarget: Timing.sentenceTarget)
            case .paragraph: return Timing.delay(forTarget: Timing.paragraphTarget)
            case .scene: return Timing.delay(forTarget: Timing.sceneTarget)
            }
        }
    }

    /// A stretch of this many words with no punctuation pause gets one breath.
    static let breathWordThreshold = 14
    /// Never place a breath this close to either end of a run.
    static let breathMargin = 5

    /// Words a breath may precede (clause openers).
    static let breathBefore: Set<String> = [
        "and", "but", "or", "so", "because", "while", "when", "which", "that", "who",
        "where", "although", "though", "until", "if", "as", "then", "before", "after",
        "whose", "whom", "since", "unless", "whether", "yet",
    ]

    /// Normalise one `<speak>` document's pauses. Input may be plain
    /// (`<speak>text</speak>`) or model output; returns the same words with
    /// canonical breaks.
    static func shape(_ ssml: String) -> String {
        var pieces = tokenize(stripBreaks(ssml))
        insertPunctuationBreaks(&pieces)
        insertBreaths(&pieces)
        return pieces.map(\.text).joined()
    }

    // MARK: Pieces

    enum Kind { case tag, space, word }
    struct Piece { var kind: Kind; var text: String }

    private static let pieceRegex = try! NSRegularExpression(pattern: "<[^>]*>|\\s+|[^\\s<]+")
    private static let breakRegex = try! NSRegularExpression(pattern: "<break\\b[^>]*/?>", options: [.caseInsensitive])

    /// Remove every `<break .../>` and the doubled space it leaves behind.
    static func stripBreaks(_ s: String) -> String {
        let range = NSRange(s.startIndex..., in: s)
        var out = breakRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        return out
    }

    private static func tokenize(_ s: String) -> [Piece] {
        let range = NSRange(s.startIndex..., in: s)
        return pieceRegex.matches(in: s, range: range).compactMap { m in
            guard let r = Range(m.range, in: s) else { return nil }
            let t = String(s[r])
            if t.hasPrefix("<") { return Piece(kind: .tag, text: t) }
            if t.first!.isWhitespace { return Piece(kind: .space, text: t) }
            return Piece(kind: .word, text: t)
        }
    }

    private static func breakTag(_ ms: Int) -> Piece { Piece(kind: .tag, text: "<break time=\"\(ms)ms\"/>") }

    /// The word with trailing quotes/brackets removed ("said;\"" -> "said;").
    private static func core(_ w: String) -> String { SentenceBoundary.core(of: w) }

    private static func isEntity(_ w: String) -> Bool {
        w.range(of: "^&[A-Za-z#0-9]+;$", options: .regularExpression) != nil
    }

    // MARK: Punctuation breaks

    private static func insertPunctuationBreaks(_ pieces: inout [Piece]) {
        var out: [Piece] = []
        for (i, p) in pieces.enumerated() {
            out.append(p)
            guard p.kind == .word, !isEntity(p.text) else { continue }
            // Only break BETWEEN words: something must follow in the document.
            guard pieces[(i + 1)...].contains(where: { $0.kind == .word }) else { continue }
            let c = core(p.text)
            if c.hasSuffix("\u{2026}") || c.hasSuffix("...") {
                out.append(breakTag(Timing.ellipsisMS))
            } else if c.hasSuffix(";") || c.hasSuffix(":") {
                out.append(breakTag(Timing.semicolonColonMS))
            }
        }
        pieces = out
    }

    // MARK: Breaths in long run-ons

    /// True when speaking this word is followed by an audible pause already.
    /// `next` is the word after it: a period that belongs to an abbreviation
    /// ("Mr.", "J.", "p.m.") is not a pause (`SentenceBoundary` decides).
    private static func endsPause(_ w: String, next: String?) -> Bool {
        let c = core(w)
        guard let last = c.last else { return false }
        if last == ".", SentenceBoundary.isAbbreviationPeriod(word: w, next: next) { return false }
        if ",;:.!?\u{2026}\u{2014}\u{2013}".contains(last) { return true }
        return w.contains("\u{2014}")   // "gate—and" pauses mid-token
    }

    private static func insertBreaths(_ pieces: inout [Piece]) {
        // Indices (into pieces) of word pieces, split into runs at pause points
        // (and at inserted breaks).
        var runs: [[Int]] = []
        var cur: [Int] = []
        for (i, p) in pieces.enumerated() {
            if p.kind == .tag, p.text.hasPrefix("<break") { if !cur.isEmpty { runs.append(cur); cur = [] }; continue }
            guard p.kind == .word else { continue }
            if isEntity(p.text) && cur.isEmpty { /* lone entity counts as a word */ }
            cur.append(i)
            let next = pieces[(i + 1)...].first(where: { $0.kind == .word })?.text
            if endsPause(p.text, next: next) { runs.append(cur); cur = [] }
        }
        if !cur.isEmpty { runs.append(cur) }

        var insertBefore: [Int] = []
        func split(_ run: ArraySlice<Int>) {
            guard run.count >= breathWordThreshold else { return }
            let lo = run.startIndex + breathMargin, hi = run.endIndex - breathMargin
            guard lo < hi else { return }
            let mid = (run.startIndex + run.endIndex) / 2
            // A period inside a run belongs to an abbreviation (a real end would have split the
            // run), and a breath straight after one sounds like a stumble.
            let candidates = (lo..<hi).filter {
                breathBefore.contains(core(pieces[run[$0]].text).lowercased())
                    && !core(pieces[run[$0 - 1]].text).hasSuffix(".")
            }
            guard let best = candidates.min(by: { abs($0 - mid) < abs($1 - mid) }) else { return }
            insertBefore.append(run[best])
            split(run[run.startIndex..<best])
            split(run[best..<run.endIndex])
        }
        for r in runs { split(r[...]) }

        for idx in insertBefore.sorted(by: >) {
            pieces.insert(breakTag(Timing.breathMS), at: idx)
        }
    }
}
