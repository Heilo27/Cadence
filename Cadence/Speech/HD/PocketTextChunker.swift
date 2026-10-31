import Foundation

/// Splits one sentence into pieces small enough for Pocket TTS to speak with
/// stable prosody. The model reads best in chunks of roughly 40 tokens; longer
/// input drifts and is where the Kokoro predecessor produced bad durations.
///
/// Pure and dependency-free. Splitting prefers, in order: strong clause marks
/// (`;` `:` em dash), then commas, then plain word boundaries. A sentence that
/// already fits is returned whole, untouched. Chunks always concatenate back to
/// the original words in order, so nothing is dropped or reordered.
enum PocketTextChunker {
    static let targetTokens = 40

    /// Cheap SentencePiece-style estimate: about one token per four letters of
    /// each word (minimum one), plus one per punctuation mark. Deliberately a
    /// little high, so chunks err short rather than long.
    static func estimatedTokens(_ text: String) -> Int {
        var total = 0
        var wordLetters = 0
        func flushWord() {
            if wordLetters > 0 { total += max(1, (wordLetters + 3) / 4) }
            wordLetters = 0
        }
        for ch in text {
            if ch.isLetter || ch.isNumber {
                wordLetters += 1
            } else if ch.isWhitespace {
                flushWord()
            } else if ch == "'" || ch == "\u{2019}" {
                continue            // apostrophes stay inside the word
            } else {
                flushWord()
                total += 1          // punctuation
            }
        }
        flushWord()
        return total
    }

    static func chunks(for sentence: String, maxTokens: Int = targetTokens) -> [String] {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return split(trimmed, level: 0, maxTokens: maxTokens)
    }

    // MARK: - Splitting

    private enum Level: Int { case strong = 0, comma, word }

    private static func split(_ text: String, level: Int, maxTokens: Int) -> [String] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        if estimatedTokens(text) <= maxTokens { return [text] }
        guard let lvl = Level(rawValue: level) else { return [text] }   // one unsplittable word

        let segments = Self.segments(of: text, level: lvl)
        // This level found nothing to split on; try the next, finer one.
        if segments.count <= 1 { return split(text, level: level + 1, maxTokens: maxTokens) }

        var out: [String] = []
        var current = ""
        func flush() {
            let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { out.append(piece) }
            current = ""
        }
        for segment in segments {
            if estimatedTokens(segment) > maxTokens {
                // A single segment too big for one chunk: close what we have and
                // break the segment down at the next, finer level.
                flush()
                out.append(contentsOf: split(segment, level: level + 1, maxTokens: maxTokens))
            } else if current.isEmpty || estimatedTokens(current + segment) <= maxTokens {
                current += segment
            } else {
                flush()
                current = segment
            }
        }
        flush()
        return out
    }

    /// Break `text` into consecutive segments that end at a delimiter (the
    /// delimiter stays with the segment before it). Joining the segments gives
    /// back `text` exactly.
    private static func segments(of text: String, level: Level) -> [String] {
        let chars = Array(text)
        var result: [String] = []
        var start = 0
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            let atEndOrSpace = next == nil || next!.isWhitespace
            let isBreak: Bool
            switch level {
            case .strong:
                // Em dash splits anywhere; ; and : only when followed by space
                // (keeps "10:30" and "3;4" intact).
                isBreak = c == "\u{2014}" || ((c == ";" || c == ":") && atEndOrSpace)
            case .comma:
                isBreak = c == "," && atEndOrSpace
            case .word:
                isBreak = c.isWhitespace && next != nil && !next!.isWhitespace
            }
            if isBreak {
                result.append(String(chars[start...i]))
                start = i + 1
            }
            i += 1
        }
        if start < chars.count { result.append(String(chars[start...])) }
        return result
    }
}
