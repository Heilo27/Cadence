import Foundation

/// What surrounds a sentence, handed to the model so its single emphasis choice fits the
/// scene ("I never said that" stresses a different word depending on who is speaking and
/// what was just said). The context is advisory input only: `ProsodyGuard` still validates
/// the model's output against the TARGET sentence alone, so context can never change which
/// words are spoken.
struct ProsodyContext: Equatable, Sendable {

    enum Kind: String, Equatable, Sendable {
        case narration, dialogue, mixed
    }

    /// The sentence before the target, nil at a chapter start or just after a scene break.
    var previous: String?
    /// The sentence after the target, nil at a chapter end or just before a scene break.
    var next: String?
    var kind: Kind

    /// No surroundings known (a lone sentence, or a caller that has none).
    static let standalone = ProsodyContext(previous: nil, next: nil, kind: .narration)

    /// The ONE place contexts are built, shared by the playback engine and the background
    /// pass so both prompt the model identically (the cache is keyed by sentence text alone,
    /// so the two paths must agree). `sentences` is ONE chapter, in order.
    static func build(_ sentences: [Sentence]) -> [ProsodyContext] {
        let scans = QuoteScanner.scan(sentences: sentences)
        return sentences.indices.map { i in
            // A scene break is a hard cut: the neighbour across it is a different scene.
            let previous = (i > 0 && sentences[i - 1].pauseAfter != .scene) ? sentences[i - 1].text : nil
            let next = (i + 1 < sentences.count && sentences[i].pauseAfter != .scene) ? sentences[i + 1].text : nil
            return ProsodyContext(previous: previous, next: next, kind: kind(of: scans[i]))
        }
    }

    static func kind(of scan: QuoteScanner.Scan) -> Kind {
        switch (scan.hasDialogueWords, scan.hasNarrationWords) {
        case (true, true): return .mixed
        case (true, false): return .dialogue
        case (false, _): return .narration
        }
    }

    /// Contexts for `spoken` (what the engine will actually say, possibly starting mid-chapter)
    /// taken from the WHOLE chapter's `whole` chunking, so a mid-chapter start still has the
    /// sentences before it as context. Matched by first token index; a spoken sentence with
    /// no counterpart (a partial first sentence after a mid-sentence start) falls back to the
    /// whole sentence that contains it, and failing that to `.standalone`.
    static func contexts(for spoken: [Sentence], within whole: [Sentence]) -> [ProsodyContext] {
        let all = build(whole)
        var byStart: [Int: Int] = [:]
        for (i, s) in whole.enumerated() { byStart[s.firstTokenIndex] = i }
        return spoken.map { s in
            if let i = byStart[s.firstTokenIndex] { return all[i] }
            if let i = whole.firstIndex(where: {
                $0.firstTokenIndex <= s.firstTokenIndex && s.firstTokenIndex < $0.firstTokenIndex + $0.tokenCount
            }) { return all[i] }
            return .standalone
        }
    }
}
