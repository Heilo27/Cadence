import Foundation

/// Where the chapter's own words sit inside one piece of spoken text: the single tokenization.
///
/// `Tokenizer.tokenize` does not give the same words for a fragment as for the whole chapter
/// (a short string gains whitespace-only tokens around `?`, and "I'm" or "R.A.B." split in
/// two), so re-tokenizing a sentence or an SSML text to index it drifted the highlight off
/// `chapter.words`. A layout carries the chapter's words instead: UTF-16 spans into `text`,
/// one per chapter word, in order. Nothing that indexes words re-tokenizes a fragment.
struct WordLayout: Equatable, Sendable {
    /// The text the spans index.
    let text: String
    /// UTF-16 span of each chapter word inside `text`.
    let spans: [Range<Int>]

    /// A layout built by tokenizing `text` on its own. For text that is not a fragment of a
    /// chapter (hand-built sentences in tests); a real sentence always carries chapter spans.
    static func retokenized(_ text: String) -> WordLayout {
        WordLayout(text: text, spans: Tokenizer.tokenize(text).compactMap { token in
            let ns = NSRange(token.range, in: text)
            return ns.length > 0 ? ns.location..<(ns.location + ns.length) : nil
        })
    }

    /// The words as tokens of `content`: text that reads the same as `text` apart from
    /// whitespace (an SSML text content, where the pause shaper and tags change spacing).
    /// Nil when `content` does not line up, so a caller can refuse rather than guess.
    func tokens(in content: String) -> [WordToken]? {
        let t = Array(text.utf16), c = Array(content.utf16)
        // Each non-whitespace unit of `text`, matched in order to the next one of `content`.
        var contentOffset = [Int](repeating: -1, count: t.count)
        var ci = 0
        for (ti, unit) in t.enumerated() where !Self.isSpace(unit) {
            while ci < c.count, Self.isSpace(c[ci]) { ci += 1 }
            guard ci < c.count, c[ci] == unit else { return nil }
            contentOffset[ti] = ci
            ci += 1
        }
        guard !c[ci...].contains(where: { !Self.isSpace($0) }) else { return nil }
        return place(contentOffset, in: content, allowEmpty: false)
    }

    /// The words as tokens of speech text that `ProsodyGuard` accepted. The guard compares letters
    /// and digits only, ignoring case, so an enrichment may add, drop or change punctuation (a comma,
    /// a question mark, an apostrophe). Exact lining-up first (`tokens(in:)`); failing that, the
    /// letters and digits of `text` and `content` are matched one for one, and each chapter word
    /// covers the content from its first matched letter or digit to its last. Still the chapter's
    /// words, never a re-tokenization. Nil when the letters and digits differ (a real word change).
    func alignedTokens(in content: String) -> [WordToken]? {
        if let exact = tokens(in: content) { return exact }
        let t = Array(text.utf16), c = Array(content.utf16)
        let tSignificant = t.indices.filter { Self.key(t[$0]) != nil }
        let cSignificant = c.indices.filter { Self.key(c[$0]) != nil }
        guard tSignificant.count == cSignificant.count else { return nil }
        var contentOffset = [Int](repeating: -1, count: t.count)
        for (ti, ci) in zip(tSignificant, cSignificant) {
            guard Self.key(t[ti]) == Self.key(c[ci]) else { return nil }
            contentOffset[ti] = ci
        }
        return place(contentOffset, in: content, allowEmpty: true)
    }

    /// Lays the spans over `content`, given where each unit of `text` sits in it (-1: not matched).
    /// A word with no matched unit is an empty token at the cursor when `allowEmpty`, else a refusal.
    private func place(_ contentOffset: [Int], in content: String, allowEmpty: Bool) -> [WordToken]? {
        let utf16 = content.utf16
        var cursor = utf16.startIndex
        var cursorOffset = 0
        func index(at offset: Int) -> String.Index {
            cursor = utf16.index(cursor, offsetBy: offset - cursorOffset)
            cursorOffset = offset
            return cursor
        }
        var tokens: [WordToken] = []
        tokens.reserveCapacity(spans.count)
        for span in spans {
            guard span.lowerBound >= 0, span.upperBound <= contentOffset.count else { return nil }
            guard let first = span.first(where: { contentOffset[$0] >= 0 }),
                  let last = span.last(where: { contentOffset[$0] >= 0 }) else {
                guard allowEmpty else { return nil }
                let at = index(at: cursorOffset)
                tokens.append(WordToken(id: tokens.count, text: "", range: at..<at))
                continue
            }
            guard contentOffset[first] >= cursorOffset else { return nil }
            let lo = index(at: contentOffset[first])
            let hi = index(at: contentOffset[last] + 1)
            tokens.append(WordToken(id: tokens.count, text: String(content[lo..<hi]), range: lo..<hi))
        }
        return tokens
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        Unicode.Scalar(unit)?.properties.isWhitespace ?? false
    }

    /// A letter or digit, case-folded: what `ProsodyGuard` compares. Nil for anything else.
    private static func key(_ unit: UInt16) -> UInt16? {
        guard let scalar = Unicode.Scalar(unit),
              scalar.properties.isAlphabetic || scalar.properties.numericType != nil else { return nil }
        return scalar.properties.lowercaseMapping.utf16.first
    }
}
