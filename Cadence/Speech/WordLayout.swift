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
        var contentStart = [Int](repeating: -1, count: t.count)
        var contentEnd = [Int](repeating: -1, count: t.count)
        var ci = 0
        for (ti, unit) in t.enumerated() where !Self.isSpace(unit) {
            while ci < c.count, Self.isSpace(c[ci]) { ci += 1 }
            guard ci < c.count, c[ci] == unit else { return nil }
            contentStart[ti] = ci
            contentEnd[ti] = ci + 1
            ci += 1
        }
        guard !c[ci...].contains(where: { !Self.isSpace($0) }) else { return nil }
        return place(contentStart, contentEnd, in: content, allowEmpty: false)
    }

    /// The words as tokens of speech text that `ProsodyGuard` accepted. The guard compares letters
    /// and digits only, by Swift `String` equality after `lowercased()` (canonical equivalence: NFC
    /// equals NFD), so an enrichment may add, drop or change punctuation (a comma, a question mark,
    /// an apostrophe) or recompose an accent. Exact lining-up first (`tokens(in:)`); failing that, the
    /// letters, digits and accent marks of `text` and `content` are reduced to the same canonical
    /// keys (`keys(of:)`) and matched one for one, and each chapter word covers the content from its
    /// first matched key to its last. Still the chapter's words, never a re-tokenization. Nil when the
    /// keys differ (a real word change).
    func alignedTokens(in content: String) -> [WordToken]? {
        if let exact = tokens(in: content) { return exact }
        let t = Self.keys(of: text), c = Self.keys(of: content)
        guard t.count == c.count else { return nil }
        var contentStart = [Int](repeating: -1, count: text.utf16.count)
        var contentEnd = [Int](repeating: -1, count: text.utf16.count)
        for (tk, ck) in zip(t, c) {
            guard tk.scalar == ck.scalar else { return nil }
            // One chapter letter can map to a differently composed run in the content (and back), so a
            // unit takes the widest content range of every key it owns.
            for unit in tk.owner {
                contentStart[unit] = contentStart[unit] < 0 ? ck.owner.lowerBound : min(contentStart[unit], ck.owner.lowerBound)
                contentEnd[unit] = max(contentEnd[unit], ck.owner.upperBound)
            }
        }
        return place(contentStart, contentEnd, in: content, allowEmpty: true)
    }

    /// Lays the spans over `content`, given the content range each unit of `text` sits in
    /// (start -1: not matched). A word with no matched unit is an empty token at the cursor when
    /// `allowEmpty`, else a refusal.
    private func place(_ contentStart: [Int], _ contentEnd: [Int], in content: String, allowEmpty: Bool) -> [WordToken]? {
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
            guard span.lowerBound >= 0, span.upperBound <= contentStart.count else { return nil }
            guard let first = span.first(where: { contentStart[$0] >= 0 }),
                  let last = span.last(where: { contentStart[$0] >= 0 }) else {
                guard allowEmpty else { return nil }
                let at = index(at: cursorOffset)
                tokens.append(WordToken(id: tokens.count, text: "", range: at..<at))
                continue
            }
            guard contentStart[first] >= cursorOffset, contentEnd[last] >= contentStart[first] else { return nil }
            let lo = index(at: contentStart[first])
            let hi = index(at: contentEnd[last])
            tokens.append(WordToken(id: tokens.count, text: String(content[lo..<hi]), range: lo..<hi))
        }
        return tokens
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        Unicode.Scalar(unit)?.properties.isWhitespace ?? false
    }

    /// One scalar of a letter, digit or accent mark in its canonical form, with the UTF-16 range of the
    /// run it came from in the source string.
    private struct Key {
        let scalar: Unicode.Scalar
        let owner: Range<Int>
    }

    /// The canonical keys `ProsodyGuard` compares: every letter, digit and combining mark, lowercased
    /// and canonically decomposed (NFD), so a precomposed "\u{E9}" and "e" + U+0301 give the same keys
    /// while "\u{E9}" and "e" do not. Scalars, not UTF-16 units, so letters outside the BMP count.
    /// A base and the marks after it are normalized together (marks reorder within a run). Anything
    /// else (punctuation, spaces, symbols) has no key.
    private static func keys(of string: String) -> [Key] {
        var keys: [Key] = []
        var run = String.UnicodeScalarView()
        var runStart = 0
        var offset = 0
        func flush() {
            guard !run.isEmpty else { return }
            let canonical = String(run).lowercased().decomposedStringWithCanonicalMapping
            keys.append(contentsOf: canonical.unicodeScalars.map { Key(scalar: $0, owner: runStart..<offset) })
            run = String.UnicodeScalarView()
        }
        for scalar in string.unicodeScalars {
            let width = scalar.utf16.count
            if isMark(scalar) {
                if run.isEmpty { runStart = offset }
                run.append(scalar)
            } else if isLetterOrDigit(scalar) {
                flush()
                runStart = offset
                run.append(scalar)
            } else {
                flush()
            }
            offset += width
        }
        flush()
        return keys
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }
}
