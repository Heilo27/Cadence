import Foundation

/// Cuts a sentence into the pieces the engine speaks, so quoted dialogue can be read by a
/// second voice (opt-in; see `ReaderSettings.dialogueVoiceEnabled`). Quote detection lives in
/// `QuoteScanner`; this only decides where the voice changes.
///
/// Rules:
///  - A sentence that is all narration or all dialogue stays ONE piece (dialogue pieces are
///    flagged so the engine picks the dialogue voice).
///  - A mixed sentence (`"Come in," she said.`) splits at the quote marks. A segment with no
///    spoken word (a lone quote mark, a dash) is merged into its neighbour, so no utterance
///    is ever empty; neighbours of the same kind are then merged.
///  - Each piece knows how many word tokens it holds and where they start inside the
///    sentence (`firstTokenOffset`), so the highlight maps to the right global token.
///  - Words are the sentence's own chapter words (`Sentence.wordSpans`); a piece is never
///    tokenized on its own. If the piece word counts do not add up to the sentence's (or the
///    sentence carries no spans), or it is a partial first sentence after a mid-sentence start
///    whose quote state is unknown, the sentence is NOT split: one piece, spoken whole.
enum DialogueSplitter {

    struct Piece: Equatable {
        let text: String
        let isDialogue: Bool
        /// Word tokens in this piece.
        let tokenCount: Int
        /// Index of this piece's first word, relative to the sentence's first token.
        let firstTokenOffset: Int
        /// True for the last piece of its sentence (the sentence's pause and the
        /// "sentence finished" count belong to it).
        let endsSentence: Bool
        /// UTF-16 span inside `text` of each of this piece's chapter words (`tokenCount` of them).
        let wordSpans: [Range<Int>]

        var layout: WordLayout { WordLayout(text: text, spans: wordSpans) }
    }

    /// The sentence as one piece (the no-split path). Dialogue only when the whole sentence is
    /// quoted speech.
    static func unsplit(_ sentence: Sentence, scan: QuoteScanner.Scan?) -> Piece {
        let pure = scan.map { $0.hasDialogueWords && !$0.hasNarrationWords } ?? false
        return Piece(text: sentence.text, isDialogue: pure, tokenCount: sentence.tokenCount,
                     firstTokenOffset: 0, endsSentence: true, wordSpans: sentence.layout.spans)
    }

    /// Pieces for `sentence`, always at least one. `scan` is the sentence's quote scan from
    /// the whole chapter (nil = unknown, never split).
    static func pieces(for sentence: Sentence, scan: QuoteScanner.Scan?) -> [Piece] {
        let whole = unsplit(sentence, scan: scan)
        guard let scan, scan.hasDialogueWords, scan.hasNarrationWords else { return [whole] }

        // Merge wordless segments into neighbours and same-kind neighbours together.
        var merged: [(start: String.Index, end: String.Index, isDialogue: Bool)] = []
        var pendingStart: String.Index?
        for seg in scan.segments {
            if !seg.hasWords {
                if let last = merged.indices.last { merged[last].end = seg.range.upperBound }
                else if pendingStart == nil { pendingStart = seg.range.lowerBound }
                continue
            }
            if let last = merged.indices.last, merged[last].isDialogue == seg.isDialogue {
                merged[last].end = seg.range.upperBound
            } else {
                merged.append((pendingStart ?? seg.range.lowerBound, seg.range.upperBound, seg.isDialogue))
                pendingStart = nil
            }
        }
        guard merged.count > 1 else { return [whole] }

        let text = sentence.text
        let words = sentence.layout.spans
        guard words.count == sentence.tokenCount else { return [whole] }

        var result: [Piece] = []
        var offset = 0
        for (i, m) in merged.enumerated() {
            let pieceText = String(text[m.start..<m.end])
            // The words that start inside this piece, positioned from its own start.
            let lo = text.utf16.distance(from: text.startIndex, to: m.start)
            let hi = text.utf16.distance(from: text.startIndex, to: m.end)
            let spans = words.filter { $0.lowerBound >= lo && $0.lowerBound < hi }
                .map { ($0.lowerBound - lo)..<(min($0.upperBound, hi) - lo) }
            guard !spans.isEmpty else { return [whole] }
            result.append(Piece(text: pieceText, isDialogue: m.isDialogue, tokenCount: spans.count,
                                firstTokenOffset: offset, endsSentence: i == merged.count - 1,
                                wordSpans: spans))
            offset += spans.count
        }
        guard offset == sentence.tokenCount else { return [whole] }
        return result
    }

    /// Quote scans for the `spoken` sentences, taken from the WHOLE chapter's chunking (so
    /// quote state carried from earlier sentences is right even on a mid-chapter start).
    /// A spoken sentence that has no identical counterpart in `whole` (a partial first
    /// sentence) gets nil: its leading punctuation was dropped, the quote state would be
    /// guessed, so it is never split.
    static func scans(for spoken: [Sentence], within whole: [Sentence]) -> [QuoteScanner.Scan?] {
        let all = QuoteScanner.scan(sentences: whole)
        var byStart: [Int: Int] = [:]
        for (i, s) in whole.enumerated() { byStart[s.firstTokenIndex] = i }
        return spoken.map { s in
            guard let i = byStart[s.firstTokenIndex], whole[i].text == s.text else { return nil }
            return all[i]
        }
    }
}
