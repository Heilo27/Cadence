import Foundation

/// Pure, dependency-free verification logic for prosody enrichment.
///
/// This is the safety core that makes it acceptable to let a hallucination-prone
/// on-device model touch an author's text. It is deliberately separated from the
/// model call so it can be unit-tested exhaustively with no device or framework.
///
/// The contract the model must satisfy: its output may differ from the input
/// ONLY by inserted SSML markup (`<break/>`, `<emphasis>…</emphasis>`,
/// `<prosody>…</prosody>`). Every readable word, in order, must be preserved
/// exactly. If not, the enrichment is rejected and the original is spoken.
enum ProsodyGuard {
    /// The only tags the enricher is allowed to introduce. Anything else is
    /// treated as tampering and fails verification.
    static let allowedTags: Set<String> = ["break", "emphasis", "prosody", "speak", "s", "p"]

    /// True when `enriched` is a valid annotation of `original`: identical words
    /// in identical order, differing only by allowed inserted markup.
    static func isValidAnnotation(original: String, enriched: String) -> Bool {
        // 1. Reject any disallowed tag outright.
        guard onlyAllowedTags(in: enriched) else { return false }
        // 2. The stripped, normalized word streams must match exactly.
        return words(stripping: enriched) == words(of: original)
    }

    /// Return the text safe to speak: the enrichment if valid, else the original.
    static func safeText(original: String, enriched: String?) -> (text: String, enriched: Bool) {
        if let enriched, isValidAnnotation(original: original, enriched: enriched) {
            return (enriched, true)
        }
        return (original, false)
    }

    // MARK: Internals

    static func onlyAllowedTags(in s: String) -> Bool {
        let pattern = "</?([a-zA-Z][a-zA-Z0-9]*)(\\s[^>]*)?/?>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(s.startIndex..., in: s)
        var ok = true
        regex.enumerateMatches(in: s, range: range) { match, _, stop in
            guard let match, let tagRange = Range(match.range(at: 1), in: s) else { return }
            let tag = s[tagRange].lowercased()
            if !allowedTags.contains(tag) { ok = false; stop.pointee = true }
        }
        return ok
    }

    /// Word stream of raw text (no markup expected).
    static func words(of s: String) -> [String] {
        tokenizeWords(s)
    }

    /// Word stream after removing all tags from marked-up text.
    static func words(stripping markedUp: String) -> [String] {
        let noTags = markedUp.replacingOccurrences(
            of: "<[^>]+>", with: " ", options: .regularExpression)
        return tokenizeWords(noTags)
    }

    /// Lowercased, punctuation-insensitive word tokens. We compare on letters and
    /// digits only so that a model inserting markup adjacent to punctuation
    /// (e.g. a break before a period) doesn't trip a false mismatch, while any
    /// actual word change is still caught.
    private static func tokenizeWords(_ s: String) -> [String] {
        var result: [String] = []
        s.enumerateSubstrings(in: s.startIndex..<s.endIndex,
                              options: [.byWords, .localized]) { sub, _, _, _ in
            if let sub, !sub.isEmpty { result.append(sub.lowercased()) }
        }
        return result
    }
}
