import Foundation

/// Splits chapter text into word tokens carrying their character ranges.
///
/// We use a linguistic word enumerator rather than a naive whitespace split so
/// that highlighting lands on real words (handling punctuation, contractions,
/// and non-Latin scripts correctly), which matters because the Apple speech
/// engine reports spoken ranges the same way.
enum Tokenizer {
    static func tokenize(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var index = 0
        text.enumerateSubstrings(
            in: text.startIndex..<text.endIndex,
            options: [.byWords, .localized]
        ) { substring, range, _, _ in
            guard let substring, !substring.isEmpty else { return }
            tokens.append(WordToken(id: index, text: substring, range: range))
            index += 1
        }
        return tokens
    }

    /// Find the token whose range contains (or starts at) a given character
    /// offset — used to map a speech callback's NSRange to our token index.
    static func tokenIndex(for characterOffset: Int, in text: String, tokens: [WordToken]) -> Int? {
        guard let targetIndex = text.index(
            text.startIndex, offsetBy: characterOffset, limitedBy: text.endIndex
        ) else { return nil }
        // Binary search would be nicer; linear is fine for chapter-sized text and
        // keeps this readable. Tokens are sorted by position.
        return tokens.firstIndex { $0.range.contains(targetIndex) || $0.range.lowerBound == targetIndex }
    }
}
