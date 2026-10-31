import Foundation

/// Finds the quoted speech (dialogue) inside sentences. The ONE home for what counts as a
/// quotation: `ProsodyContext` (so the model knows a character is speaking) and
/// `DialogueSplitter` (so the dialogue voice can read the quoted part) both ask here.
///
/// What it understands:
///  - curly double quotes (open U+201C, close U+201D) and straight `"`, which toggle;
///  - a quote that spans SEVERAL sentences (`"I came. I saw. I left," he said.`): the state
///    carries from one sentence to the next;
///  - the state RESETS after a paragraph or scene boundary (`resetsAfter`), because fiction
///    that continues a speech across paragraphs re-opens the quote, and a stray unclosed
///    quote must never leak into the rest of the chapter.
///
/// What it deliberately does not do: single quotes. `'` and U+2019 are apostrophes far more
/// often than quotation marks, so single-quote dialogue (common in British typesetting) is
/// read as narration. That is the safe direction: the narrator's voice, the old behaviour.
enum QuoteScanner {

    /// A run of a sentence that is either inside quotes or outside them. A dialogue segment
    /// includes its own quote marks; they carry no spoken words.
    struct Segment: Equatable {
        let range: Range<String.Index>
        let isDialogue: Bool
        /// True when the segment contains at least one letter or digit (a spoken word).
        let hasWords: Bool
    }

    struct Scan: Equatable {
        let segments: [Segment]
        /// The quote is still open at the end of the text (it continues into the next sentence).
        let endsInQuote: Bool

        var hasDialogueWords: Bool { segments.contains { $0.isDialogue && $0.hasWords } }
        var hasNarrationWords: Bool { segments.contains { !$0.isDialogue && $0.hasWords } }
    }

    private static let curlyOpen: Character = "\u{201C}"
    private static let curlyClose: Character = "\u{201D}"
    private static let straight: Character = "\""

    /// Scan one text. `startingInQuote` is the carried state from the previous sentence.
    static func scan(_ text: String, startingInQuote: Bool = false) -> Scan {
        var segments: [Segment] = []
        var inQuote = startingInQuote
        var segStart = text.startIndex

        func emit(_ end: String.Index) {
            guard segStart < end else { return }
            let range = segStart..<end
            segments.append(Segment(range: range, isDialogue: inQuote,
                                    hasWords: text[range].contains { $0.isLetter || $0.isNumber }))
        }

        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            let next = text.index(after: i)
            let opens = ch == curlyOpen || (ch == straight && !inQuote)
            let closes = ch == curlyClose || (ch == straight && inQuote)
            if opens, !inQuote {
                emit(i)                       // narration up to the quote mark
                inQuote = true
                segStart = i                  // the dialogue segment owns its opening mark
            } else if closes, inQuote {
                emit(next)                    // dialogue through its closing mark
                inQuote = false
                segStart = next
            }
            // A second opener while already inside a quote, or a closer with nothing open,
            // changes nothing: the state stays as it was.
            i = next
        }
        emit(text.endIndex)
        return Scan(segments: segments, endsInQuote: inQuote)
    }

    /// Whether quote state is discarded after a sentence ending in this boundary.
    static func resetsAfter(_ boundary: PauseShaper.Boundary) -> Bool {
        boundary == .paragraph || boundary == .scene
    }

    /// Scan a whole chapter's sentences in order, carrying the quote state between them and
    /// resetting it at paragraph and scene boundaries. One `Scan` per sentence, same order.
    static func scan(sentences: [Sentence]) -> [Scan] {
        var inQuote = false
        var scans: [Scan] = []
        scans.reserveCapacity(sentences.count)
        for sentence in sentences {
            let s = scan(sentence.text, startingInQuote: inQuote)
            scans.append(s)
            inQuote = resetsAfter(sentence.pauseAfter) ? false : s.endsInQuote
        }
        return scans
    }
}
