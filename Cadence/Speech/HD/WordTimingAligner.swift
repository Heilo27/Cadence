import Foundation

/// One word of a sentence as the reader tokenized it, plus how much silence the
/// punctuation after it implies (in syllable-equivalents). Used only to weight
/// time when no recognizer timestamp is available for the word.
struct TimedToken: Equatable {
    let text: String
    let pauseAfter: Double

    /// Pause weight for the text between one word and the next ("," ";" "." ...).
    /// `before` / `after` are the two tokens' own text, so a period that belongs to
    /// an abbreviation or an initial ("Mr. Weasley", "J. K. Rowling", "R.A.B.") adds no
    /// pause (`SentenceBoundary` decides, the same as the chunker and the shaper).
    static func pauseWeight(forGap gap: Substring, before: String, after: String) -> Double {
        // The period glued to the first word: `Mr.` / `Mr."`, then the opener of the next.
        let glued = gap.prefix(while: { !$0.isWhitespace })
        let rest = gap.dropFirst(glued.count).drop(while: { $0.isWhitespace })
        let periodIsInWord = glued.hasPrefix(".") && !glued.hasPrefix("..")
            && !SentenceBoundary.isHardBreak(gap)   // the chunker always cuts at a paragraph or scene break
            && (gap.count == glued.count   // "R" "." "A": no space, mid-word
                || SentenceBoundary.isAbbreviationPeriod(word: before + glued, next: rest + after))
        var weight = 0.0
        var seenPeriod = false
        for ch in gap {
            switch ch {
            case ",": weight = max(weight, 0.7)
            case ";", ":", "\u{2014}", "\u{2013}": weight = max(weight, 1.0)
            case ".":
                if !(periodIsInWord && !seenPeriod) { weight = max(weight, 1.5) }
                seenPeriod = true
            case "!", "?", "\u{2026}": weight = max(weight, 1.5)
            default: break
            }
        }
        return weight
    }
}

/// A word the speech recognizer heard, with its time in the sentence audio.
struct RecognizedWord: Equatable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

/// When a sentence token is spoken, in seconds from the start of its audio.
struct WordSpan: Equatable {
    let start: TimeInterval
    let end: TimeInterval
}

/// Maps the reader's sentence tokens onto real timestamps.
///
/// Pocket TTS gives audio but no word timings, so highlight timing comes from
/// running the audio back through the on-device recognizer and matching what it
/// heard to the words we asked it to say. The match is a normalized, fuzzy
/// longest-common-subsequence: numbers, hyphenation and mis-heard words will not
/// match, and that is fine. Words between two matched anchors are placed by
/// syllable weight inside the gap. If fewer than half the words matched the
/// result is untrustworthy and we return nil, so the caller uses the plain
/// proportional estimate instead.
enum WordTimingAligner {
    static let minimumMatchRatio = 0.5

    static func align(tokens: [TimedToken], recognized: [RecognizedWord],
                      duration: TimeInterval) -> [WordSpan]? {
        guard !tokens.isEmpty, !recognized.isEmpty, duration > 0 else { return nil }

        let want = tokens.map { normalize($0.text) }
        let heard = recognized.map { normalize($0.text) }
        let pairs = lcsPairs(want, heard)
        let eligible = want.filter { !$0.isEmpty }.count
        guard eligible > 0, Double(pairs.count) / Double(eligible) >= minimumMatchRatio else { return nil }

        // Anchors: token index -> recognized timing, forced monotonic in time.
        var anchorStart = [Int: TimeInterval]()
        var anchorEnd = [Int: TimeInterval]()
        var clock = 0.0
        for (t, r) in pairs {
            let s = min(max(recognized[r].start, clock), duration)
            let e = min(max(recognized[r].end, s), duration)
            anchorStart[t] = s
            anchorEnd[t] = e
            clock = s
        }

        var spans = [WordSpan?](repeating: nil, count: tokens.count)
        for (t, s) in anchorStart { spans[t] = WordSpan(start: s, end: anchorEnd[t] ?? s) }

        // Fill each run of unmatched tokens between two anchors by weight.
        var i = 0
        while i < tokens.count {
            if spans[i] != nil { i += 1; continue }
            var j = i
            while j < tokens.count, spans[j] == nil { j += 1 }
            // Overlapping recognized words can put the previous anchor's end after the
            // next anchor's start. Clamp the gap into [previous start, next start] so
            // starts never go backwards and durations never go negative.
            let prevStart = i > 0 ? (spans[i - 1]?.start ?? 0) : 0
            let gapEnd = max(j < tokens.count ? (spans[j]?.start ?? duration) : duration, prevStart)
            let gapStart = min(max(i > 0 ? (spans[i - 1]?.end ?? 0) : 0, prevStart), gapEnd)
            let filled = distribute(Array(tokens[i..<j]), from: gapStart, to: gapEnd)
            for (k, span) in filled.enumerated() { spans[i + k] = span }
            i = j
        }
        return spans.map { $0 ?? WordSpan(start: duration, end: duration) }
    }

    /// Fallback when alignment is unavailable: spread all tokens across the whole
    /// duration by syllable and punctuation weight.
    static func proportional(tokens: [TimedToken], duration: TimeInterval) -> [WordSpan] {
        distribute(tokens, from: 0, to: max(duration, 0))
    }

    // MARK: - Weighted placement

    private static func distribute(_ tokens: [TimedToken], from lo: TimeInterval,
                                   to hi: TimeInterval) -> [WordSpan] {
        guard !tokens.isEmpty else { return [] }
        let weights = tokens.map { Double(syllables(in: $0.text)) + $0.pauseAfter }
        let total = weights.reduce(0, +)
        guard total > 0 else { return tokens.map { _ in WordSpan(start: lo, end: lo) } }
        var spans: [WordSpan] = []
        var cursor = lo
        for (token, w) in zip(tokens, weights) {
            let end = cursor + (hi - lo) * (w / total)
            // The pause belongs after the word: the word itself ends before it.
            let speechEnd = cursor + (end - cursor) * (Double(syllables(in: token.text)) / max(w, 0.0001))
            spans.append(WordSpan(start: cursor, end: speechEnd))
            cursor = end
        }
        return spans
    }

    /// Vowel-group count, minimum 1. Crude but monotonic with spoken length,
    /// which is all the weighting needs.
    static func syllables(in word: String) -> Int {
        let vowels = Set("aeiouyAEIOUY")
        var count = 0
        var inGroup = false
        for ch in word {
            if vowels.contains(ch) {
                if !inGroup { count += 1 }
                inGroup = true
            } else {
                inGroup = false
            }
        }
        // Silent trailing "e" ("make") is not a syllable unless it is the only one.
        if count > 1, word.lowercased().hasSuffix("e"), !word.lowercased().hasSuffix("le") { count -= 1 }
        return max(1, count)
    }

    // MARK: - Matching

    /// Lowercase, strip accents, keep letters and digits only.
    static func normalize(_ word: String) -> String {
        let folded = word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func fuzzyEqual(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return false }
        if a == b { return true }
        let longest = max(a.count, b.count)
        guard longest >= 4 else { return false }
        return editDistance(Array(a), Array(b)) <= longest / 4
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = cur
        }
        return prev[b.count]
    }

    /// Longest common subsequence under `fuzzyEqual`; returns (token, heard) index pairs.
    private static func lcsPairs(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        let n = a.count, m = b.count
        var dp = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = fuzzyEqual(a[i], b[j])
                    ? dp[i + 1][j + 1] + 1
                    : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n, j < m {
            if fuzzyEqual(a[i], b[j]) && dp[i][j] == dp[i + 1][j + 1] + 1 {
                pairs.append((i, j)); i += 1; j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }
}
