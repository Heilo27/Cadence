import Foundation
import Observation

/// User-defined pronunciation corrections. Each entry maps a written word/phrase
/// to how it should be SPOKEN — e.g. "Hermione" → "her my oh nee" — without
/// changing the text shown on screen. An entry for a word also covers its plural and
/// possessive forms. Spoken by splicing the respelling into the text the voice reads
/// (`SpokenForms`); `AVSpeechSynthesizer` ignores SSML `<sub alias>`. Highlighting stays on
/// the written word.
///
/// Persisted app-wide (a corrected name should read right in every book).
@MainActor
@Observable
final class PronunciationLexicon {
    struct Entry: Codable, Identifiable, Equatable {
        var id = UUID()
        var word: String       // as written, e.g. "Hermione"
        var spokenAs: String   // phonetic respelling, e.g. "her my oh nee"
    }

    private(set) var entries: [Entry] = []

    private static let key = "pronunciationLexicon"

    init() { load() }

    // MARK: Editing

    func add(word: String, spokenAs: String) {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = spokenAs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !s.isEmpty else { return }
        // Replace an existing entry for the same word (case-insensitive).
        entries.removeAll { $0.word.lowercased() == w.lowercased() }
        entries.append(Entry(word: w, spokenAs: s))
        entries.sort { $0.word.lowercased() < $1.word.lowercased() }
        save()
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        save()
    }

    // MARK: Application

    /// Endings an entry also covers: plural, possessive, plural possessive ("Weasleys", "Weasley's",
    /// "Weasley\u{2019}s", "Weasleys'", "Weasleys\u{2019}").
    private nonisolated static let suffixes: Set<String> = ["s", "'s", "\u{2019}s", "s'", "s\u{2019}"]

    /// How `word` should be spoken: the entry's respelling for an exact (case-insensitive) match, else
    /// the longest entry the word is that entry plus one of `suffixes`, with the suffix as written
    /// ("Weasleys" with Weasley as "wee zlee" is "wee zlees"). A longer explicit entry beats the
    /// suffix of a shorter one: with Weasleys as "wizzles" too, "Weasleys\u{2019}" is "wizzles\u{2019}". nil for any other word, so "Sam" does not
    /// hit "Samuel" and "Weasleyish" is left alone.
    nonisolated static func spoken(for word: String, entries: [Entry]) -> String? {
        guard !entries.isEmpty, !word.isEmpty else { return nil }
        if let exact = entries.first(where: { $0.word.compare(word, options: .caseInsensitive) == .orderedSame }) {
            return exact.spokenAs
        }
        for entry in entries.sorted(by: { $0.word.count > $1.word.count }) where word.count > entry.word.count {
            let stem = String(word.prefix(entry.word.count))
            guard stem.compare(entry.word, options: .caseInsensitive) == .orderedSame else { continue }
            let remainder = String(word.dropFirst(entry.word.count))
            if suffixes.contains(remainder.lowercased()) { return entry.spokenAs + remainder }
            // An entry that already ends in "s" (an explicit plural) takes the bare possessive apostrophe.
            if entry.word.lowercased().hasSuffix("s"), apostrophes.contains(remainder) {
                return entry.spokenAs + remainder
            }
        }
        return nil
    }

    /// The possessive mark alone, which an entry already ending in "s" takes ("Weasleys\u{2019}").
    private nonisolated static let apostrophes: Set<String> = ["'", "\u{2019}"]

    /// Rewrite a plain sentence, wrapping any matched words in SSML `<sub>`. Case-insensitive, whole
    /// words (with the plural and possessive forms of `spoken(for:)`), so "Sam" doesn't hit "Samuel".
    /// One pass over the sentence, longer words first, so a phrase wins over its parts and an alias
    /// that was just written is never matched again.
    func applySSML(to sentence: String) -> String {
        guard !entries.isEmpty else { return sentence }
        let alternatives = entries.sorted { $0.word.count > $1.word.count }
            .map { NSRegularExpression.escapedPattern(for: $0.word) }
            .joined(separator: "|")
        // The word, an optional plural/possessive ending, then no further word characters (and no
        // apostrophe-and-letter, which would be a contraction like "Sam'll").
        let pattern = "\\b(?:" + alternatives + ")(?:['\u{2019}]?s|s['\u{2019}])?(?!\\w)(?!['\u{2019}]\\w)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return sentence }
        let ns = sentence as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: sentence, range: NSRange(location: 0, length: ns.length)) {
            let matched = ns.substring(with: match.range)
            guard let alias = Self.spoken(for: matched, entries: entries) else { continue }
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            // Keep the original written word as the element's text.
            result += "<sub alias=\"\(xmlAttrEscape(alias))\">\(matched)</sub>"
            last = match.range.location + match.range.length
        }
        result += ns.substring(from: last)
        return result
    }

    /// Substitute matched words with their spoken respelling as PLAIN TEXT (not
    /// SSML `<sub>`, which `AVSpeechSynthesizer` silently ignores). Returns the
    /// rewritten sentence the synthesizer should actually speak, plus a token
    /// remap: `remap[i]` is the SOURCE word-token offset that spoken word-token
    /// `i` belongs to. A respelling of N words all point back to the single
    /// source word they replaced, so word highlighting stays aligned.
    ///
    /// Example: source "I met Hermione." (tokens I=0, met=1, Hermione=2) with
    /// Hermione→"her my oh nee" yields spoken "I met her my oh nee." and
    /// remap [0,1,2,2,2,2,3] (the final period is not a word).
    ///
    /// The source words are the chapter's (`layout`), never a re-tokenization of the sentence.
    /// `spokenSpans` places each spoken word in the returned text, one per `remap` entry.
    nonisolated static func substituteForSpeech(
        entries: [Entry], layout: WordLayout
    ) -> (text: String, remap: [Int], spokenSpans: [Range<Int>]) {
        let r = SpokenForms.plain(layout: layout, entries: entries, honorifics: false)
        return (r.text, r.remap, r.spans)
    }

    /// The same for a sentence that is not a chapter fragment (tests, ad-hoc text): its words are
    /// found by tokenizing it on its own.
    nonisolated static func substituteForSpeech(
        entries: [Entry], sentence: String
    ) -> (text: String, remap: [Int]) {
        let r = substituteForSpeech(entries: entries, layout: .retokenized(sentence))
        return (r.text, r.remap)
    }

    /// True if the sentence contains any lexicon word (so callers can skip work).
    func hasMatches(in sentence: String) -> Bool {
        guard !entries.isEmpty else { return false }
        let lower = sentence.lowercased()
        return entries.contains { lower.contains($0.word.lowercased()) }
    }

    // MARK: Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        entries = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    private func xmlAttrEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
