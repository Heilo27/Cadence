import Foundation
import Observation

/// User-defined pronunciation corrections. Each entry maps a written word/phrase
/// to how it should be SPOKEN — e.g. "Hermione" → "her my oh nee" — without
/// changing the text shown on screen. Applied as SSML `<sub alias="…">` before
/// synthesis, so it works with the neural voice and doesn't affect highlighting
/// (the displayed/tokenized text is unchanged).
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

    /// Rewrite a plain sentence, wrapping any matched words in SSML `<sub>`. Case-
    /// insensitive, whole-word matches only (so "Sam" doesn't hit "Samuel").
    /// Longer words are applied first so multi-word phrases win over their parts.
    func applySSML(to sentence: String) -> String {
        guard !entries.isEmpty else { return sentence }
        var result = sentence
        for entry in entries.sorted(by: { $0.word.count > $1.word.count }) {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: entry.word) + "\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            else { continue }
            let alias = xmlAttrEscape(entry.spokenAs)
            // Keep the original written word as the element's text (unused by the
            // synth, which speaks the alias), escaping it for XML safety.
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(
                in: result, range: range,
                withTemplate: "<sub alias=\"\(alias)\">$0</sub>")
        }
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
    /// remap [0,1,2,2,2,2].
    ///
    /// The source words are the chapter's (`layout`), never a re-tokenization of the sentence.
    /// `spokenSpans` places each spoken word in the returned text, one per `remap` entry.
    nonisolated static func substituteForSpeech(
        entries: [Entry], layout: WordLayout
    ) -> (text: String, remap: [Int], spokenSpans: [Range<Int>]) {
        // Longer phrases first so they win over their parts.
        let sorted = entries.sorted { $0.word.count > $1.word.count }
        guard !sorted.isEmpty, !layout.spans.isEmpty else {
            return (layout.text, Array(layout.spans.indices), layout.spans)
        }

        // Walk the source word-by-word, emitting either the original word or its respelling,
        // tracking the source offset for every emitted word.
        let units = Array(layout.text.utf16)
        func string(_ r: Range<Int>) -> String { String(decoding: units[r], as: UTF16.self) }

        var out: [UInt16] = []
        var remap: [Int] = []
        var spokenSpans: [Range<Int>] = []
        var cursor = 0

        for (offset, span) in layout.spans.enumerated() {
            let lo = max(span.lowerBound, cursor)
            let hi = max(span.upperBound, lo)
            // Emit the inter-word text (spaces, punctuation) verbatim.
            out += units[cursor..<lo]
            cursor = hi
            let word = string(lo..<hi)

            if let respelling = sorted.first(where: {
                $0.word.compare(word, options: .caseInsensitive) == .orderedSame
            })?.spokenAs {
                // Replace the written word with its respelling; every respelled
                // sub-word points back to this source offset.
                let base = out.count
                out += Array(respelling.utf16)
                let sub = WordLayout.retokenized(respelling).spans
                    .map { (base + $0.lowerBound)..<(base + $0.upperBound) }
                let spans = sub.isEmpty ? [base..<out.count] : sub
                remap.append(contentsOf: Array(repeating: offset, count: spans.count))
                spokenSpans.append(contentsOf: spans)
            } else {
                spokenSpans.append(out.count..<(out.count + hi - lo))
                remap.append(offset)
                out += units[lo..<hi]
            }
        }
        // Trailing text after the last word (final punctuation).
        out += units[cursor...]
        return (String(decoding: out, as: UTF16.self), remap, spokenSpans)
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
