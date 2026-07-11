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
