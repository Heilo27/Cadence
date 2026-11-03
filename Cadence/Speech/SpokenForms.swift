import Foundation

/// The one table of honorifics and how they are SPOKEN.
///
/// The voice reads the period of "Mr." as a stop, so it pauses mid-name. The period never
/// reaches it: the honorific goes out as the word it stands for ("Mister Weasley"). Both
/// engines read this table (`SpokenForms`), so it is not copied anywhere.
enum Honorifics {
    /// Lowercase written stem (no period) to the word that is spoken. "St" is not here: it is
    /// Saint or Street depending on the sentence.
    nonisolated static let spoken: [String: String] = [
        "mr": "Mister", "mrs": "Missus", "ms": "Miz", "dr": "Doctor",
        "prof": "Professor", "messrs": "Messieurs", "drs": "Doctors", "mmes": "Mesdames",
    ]

    /// Stems that an ALL-CAPS word may be read as an honorific even without a period ("MR SMITH").
    private nonisolated static let capsWithoutPeriod: Set<String> = ["mr", "mrs", "messrs"]

    /// The spoken form of a written word, or nil when it is not an honorific. Title case ("Mr")
    /// always counts. ALL-CAPS ("MR") counts when a period follows it, or when it cannot be
    /// anything else ("MS" and "DR" with no period are an initialism or a file type). Lowercase
    /// never counts ("5 ms. later" is milliseconds).
    nonisolated static func spokenForm(of word: String, periodFollows: Bool) -> String? {
        let lower = word.lowercased()
        guard let form = spoken[lower] else { return nil }
        if word == lower.capitalized { return form }
        if word.count > 1, word == word.uppercased(),
           periodFollows || capsWithoutPeriod.contains(lower) { return form }
        return nil
    }
}

/// Rewrites the words of a sentence into the words the voice should say: pronunciation
/// respellings and honorifics. One implementation for both engines.
///
/// A rewrite replaces a written word with its spoken form AS PLAIN TEXT: `AVSpeechSynthesizer`
/// ignores SSML `<sub alias>` (the original text is spoken), so a respelling can only change how
/// a word sounds by being the text itself. Every spoken word keeps pointing back at the written
/// word it came from (`remap`), so the highlight stays on what the reader sees.
enum SpokenForms {
    /// What replaces one written word.
    struct Edit: Equatable, Sendable {
        var replacement: String
        /// The period right after the word is not spoken ("Mr." is "Mister", not "Mister.").
        var dropPeriod: Bool
    }

    struct Spoken: Sendable {
        let ssml: String
        /// The words, placed on the text content of `ssml`.
        let words: WordLayout
        /// One entry per word of `words`: the index of the written word it stands for.
        let remap: [Int]
    }

    private nonisolated static let period: UInt16 = 0x2E

    /// The edits for the words `spans` mark in `units`, by word index. A lexicon respelling wins over
    /// an honorific. The period after an honorific is dropped only when it sits right after the word
    /// and another word follows in the sentence (a sentence-final period may be the sentence's own).
    nonisolated static func edits(
        units: [UInt16], spans: [Range<Int>],
        entries: [PronunciationLexicon.Entry], honorifics: Bool
    ) -> [Int: Edit] {
        guard honorifics || !entries.isEmpty else { return [:] }
        var found: [Int: Edit] = [:]
        for (i, span) in spans.enumerated() where span.lowerBound < span.upperBound && span.upperBound <= units.count {
            let word = String(decoding: units[span], as: UTF16.self)
            if let respelling = PronunciationLexicon.spoken(for: word, entries: entries) {
                found[i] = Edit(replacement: respelling, dropPeriod: false)
                continue
            }
            guard honorifics else { continue }
            let periodFollows = span.upperBound < units.count && units[span.upperBound] == period
            if let form = Honorifics.spokenForm(of: word, periodFollows: periodFollows) {
                found[i] = Edit(replacement: form, dropPeriod: periodFollows && i + 1 < spans.count)
            }
        }
        return found
    }

    /// The text with `edits` applied, where each word now sits, and for every spoken word the written
    /// word (index into `spans`) it stands for. A respelling of N words maps all N to the one written word.
    nonisolated static func apply(
        units: [UInt16], spans: [Range<Int>], edits: [Int: Edit]
    ) -> (text: String, spans: [Range<Int>], remap: [Int]) {
        var out: [UInt16] = []
        var newSpans: [Range<Int>] = []
        var remap: [Int] = []
        var cursor = 0
        for (i, span) in spans.enumerated() {
            let lo = max(span.lowerBound, cursor)
            let hi = max(span.upperBound, lo)
            out += units[cursor..<lo]       // the text between words, verbatim
            cursor = hi
            if let edit = edits[i] {
                let base = out.count
                out += Array(edit.replacement.utf16)
                let placed = WordLayout.retokenized(edit.replacement).spans
                    .map { (base + $0.lowerBound)..<(base + $0.upperBound) }
                let spoken = placed.isEmpty ? [base..<out.count] : placed
                newSpans += spoken
                remap += Array(repeating: i, count: spoken.count)
                if edit.dropPeriod, cursor < units.count, units[cursor] == period { cursor += 1 }
            } else {
                newSpans.append(out.count..<(out.count + hi - lo))
                remap.append(i)
                out += units[lo..<hi]
            }
        }
        out += units[cursor...]
        return (String(decoding: out, as: UTF16.self), newSpans, remap)
    }

    /// Plain text for an engine that speaks the text itself (the HD voice, the lexicon path).
    /// `spokenWords` is the replacement by written word index; `periodDropped` the words whose period
    /// is gone, so a pause is not timed where none is spoken.
    nonisolated static func plain(
        layout: WordLayout, entries: [PronunciationLexicon.Entry], honorifics: Bool
    ) -> (text: String, spans: [Range<Int>], remap: [Int], spokenWords: [Int: String], periodDropped: Set<Int>) {
        let units = Array(layout.text.utf16)
        let found = edits(units: units, spans: layout.spans, entries: entries, honorifics: honorifics)
        guard !found.isEmpty else {
            return (layout.text, layout.spans, Array(layout.spans.indices), [:], [])
        }
        let applied = apply(units: units, spans: layout.spans, edits: found)
        return (applied.text, applied.spans, applied.remap,
                found.mapValues(\.replacement), Set(found.filter { $0.value.dropPeriod }.keys))
    }

    /// The SSML a synthesizer should be given: `ssml` (baked prosody, a dialogue piece or a plain
    /// wrap) with each lexicon word and honorific spoken as its spoken form, spliced into the text
    /// between the tags. Tags are never touched, so the prosody the guard accepted stays as it was.
    /// Returns `ssml` unchanged (identity remap) when nothing applies, or when a splice cannot be done
    /// safely (the words do not line up with the text, a tag cuts through the word, the result does
    /// not read as intended): never a guess.
    nonisolated static func speakable(
        ssml: String, words: WordLayout,
        entries: [PronunciationLexicon.Entry], honorifics: Bool
    ) -> Spoken {
        let unchanged = Spoken(ssml: ssml, words: words, remap: Array(words.spans.indices))
        // Cheap test on the written text first: most sentences have nothing to say differently.
        guard !edits(units: Array(words.text.utf16), spans: words.spans, entries: entries, honorifics: honorifics).isEmpty
        else { return unchanged }

        let content = SSMLOffsetMap.textContent(of: ssml)
        guard let tokens = words.alignedTokens(in: content) else { return unchanged }
        let contentUnits = Array(content.utf16)
        let contentSpans: [Range<Int>] = tokens.map {
            let ns = NSRange($0.range, in: content)
            return ns.location..<(ns.location + ns.length)
        }
        var wanted = edits(units: contentUnits, spans: contentSpans, entries: entries, honorifics: honorifics)
        guard !wanted.isEmpty else { return unchanged }

        let map = SSMLOffsetMap(source: ssml, words: words)
        var source = Array(ssml.utf16)
        var splices: [(range: Range<Int>, text: String)] = []
        for i in wanted.keys.sorted() {
            guard var edit = wanted[i] else { continue }
            let span = contentSpans[i]
            // A tag inside the word (`M<emphasis>r.`) cannot be replaced without cutting the tag.
            guard let range = map.sourceRange(ofContentUnits: span),
                  !source[range].contains(0x3C) else { wanted[i] = nil; continue }
            splices.append((range, ProsodyBaker.xmlEscape(edit.replacement)))
            if edit.dropPeriod {
                let dot = span.upperBound..<(span.upperBound + 1)
                if let dotRange = map.sourceRange(ofContentUnits: dot), source[dotRange] == [period] {
                    splices.append((dotRange, ""))
                } else {
                    edit.dropPeriod = false     // not a literal ".": keep it
                    wanted[i] = edit
                }
            }
        }
        guard !wanted.isEmpty else { return unchanged }

        for splice in splices.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            source.replaceSubrange(splice.range, with: Array(splice.text.utf16))
        }
        let spokenSsml = String(decoding: source, as: UTF16.self)
        let applied = apply(units: contentUnits, spans: contentSpans, edits: wanted)
        guard SSMLOffsetMap.textContent(of: spokenSsml) == applied.text else {
            Log.speech.error("SpokenForms: spliced SSML does not read as intended; speaking it unchanged")
            return unchanged
        }
        return Spoken(ssml: spokenSsml, words: WordLayout(text: applied.text, spans: applied.spans), remap: applied.remap)
    }
}
