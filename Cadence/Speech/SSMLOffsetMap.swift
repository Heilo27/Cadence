import Foundation

/// Maps a character offset in an SSML SOURCE string to the spoken word it falls in.
///
/// Why: for an utterance built from SSML, `willSpeakRangeOfSpeechString` reports ranges into
/// the SSML source (tags and entities included), NOT into `utterance.speechString`. A bare
/// `<speak>` shifts every range by 7, the soft-voice `<prosody ...>` wrapper by 29 and more,
/// and each mid-sentence `<emphasis>` / `<break/>` / `&amp;` shifts the words after it, so
/// reading the range against the tag-free text highlighted the wrong word (a few words ahead
/// and drifting). This map reads the source the same way the synthesizer does and answers
/// "which word starts here".
///
/// Offsets are UTF-16 (NSRange). The words are the chapter's own (`WordLayout`, taken from
/// `chapter.words`) placed on the source's text content (tags dropped, entities decoded), so
/// they line up with the tokens of the text the reader highlights. A layout is required: the
/// content is never tokenized on its own.
struct SSMLOffsetMap {
    /// The text content: tags removed, entities decoded. NBSP and curly quotes are kept.
    let text: String
    /// The words of `text`, in order.
    let tokens: [WordToken]
    /// Per token: the SOURCE offset where it starts, and where it ends (exclusive).
    private let tokenSourceStart: [Int]
    private let tokenSourceEnd: [Int]
    /// Per UTF-16 unit of `text`: the SOURCE span it came from.
    private let unitStart: [Int]
    private let unitEnd: [Int]

    /// `words` are the sentence's chapter words, placed on the text content of `source`. They are
    /// required: nothing here tokenizes the text on its own, because that drifts off `chapter.words`.
    init(source: String, words: WordLayout) {
        let (text, unitStart, unitEnd, offset) = Self.decode(source)
        // The chapter's words must line up with this content. If they do not (SSML whose text
        // drifted from its sentence) nothing is guessed: no word is mapped, so no highlight moves.
        let tokens: [WordToken]
        if let placed = words.alignedTokens(in: text) {
            tokens = placed
        } else {
            assertionFailure("SSMLOffsetMap: the sentence's words do not line up with its SSML text content")
            Log.speech.error("SSMLOffsetMap: \(words.spans.count) chapter words do not line up with the SSML text content; mapping none")
            tokens = []
        }
        var starts: [Int] = []
        var ends: [Int] = []
        for token in tokens {
            let ns = NSRange(token.range, in: text)
            guard ns.length > 0, ns.location < unitStart.count else { starts.append(offset); ends.append(offset); continue }
            starts.append(unitStart[ns.location])
            ends.append(unitEnd[ns.location + ns.length - 1])
        }
        self.text = text
        self.tokens = tokens
        self.tokenSourceStart = starts
        self.tokenSourceEnd = ends
        self.unitStart = unitStart
        self.unitEnd = unitEnd
    }

    /// The text content of an SSML source: tags removed, entities decoded.
    static func textContent(of source: String) -> String { decode(source).text }

    /// Reads the source the way the synthesizer does. Returns the text content, per UTF-16 unit of
    /// it the source span it came from, and the source's UTF-16 length.
    private static func decode(_ source: String) -> (text: String, unitStart: [Int], unitEnd: [Int], length: Int) {
        var content = String.UnicodeScalarView()
        // Per UTF-16 unit of `content`: the source span it came from.
        var unitStart: [Int] = []
        var unitEnd: [Int] = []

        let scalars = Array(source.unicodeScalars)
        var offset = 0            // UTF-16 offset into the source
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "<" {
                // A tag (`<speak>`, `<break time="1s"/>`, `</prosody>`): no text. A literal `<`
                // is always written `&lt;`, so the next `>` closes it.
                var j = i
                var len = 0
                var closed = false
                while j < scalars.count {
                    len += scalars[j].utf16.count
                    if scalars[j] == ">" { closed = true; break }
                    j += 1
                }
                if closed { offset += len; i = j + 1; continue }
                // Unterminated: treat the `<` as text.
            }
            if s == "&", let (decoded, consumed, length) = Self.entity(at: i, in: scalars) {
                content.append(decoded)
                for _ in 0..<decoded.utf16.count { unitStart.append(offset); unitEnd.append(offset + length) }
                offset += length
                i += consumed
                continue
            }
            content.append(s)
            let width = s.utf16.count
            for _ in 0..<width { unitStart.append(offset); unitEnd.append(offset + width) }
            offset += width
            i += 1
        }

        return (String(content), unitStart, unitEnd, offset)
    }

    /// Index (into `tokens`) of the word the SOURCE offset falls in, or nil when it falls in
    /// no word (markup, whitespace, or a symbol such as `&amp;` that is spoken but is not a
    /// word to highlight). nil leaves the highlight where it is rather than jumping ahead.
    func tokenIndex(forSourceOffset offset: Int) -> Int? {
        tokenSourceStart.indices.first { tokenSourceStart[$0] <= offset && offset < tokenSourceEnd[$0] }
    }

    /// The word a synthesizer range covers: the first word overlapping `[location, location+length)`.
    /// A range may begin on punctuation before the word (a curly quote), so overlap, not the start
    /// offset alone, decides. Ranges over markup or `&amp;` overlap no word and answer nil.
    func tokenIndex(forSourceRange range: NSRange) -> Int? {
        // A synthesizer can report NSNotFound; adding to it overflows and traps.
        guard range.location != NSNotFound, range.location >= 0 else { return nil }
        let (end, overflow) = range.location.addingReportingOverflow(max(range.length, 1))
        guard !overflow else { return nil }
        return tokenSourceStart.indices.first { tokenSourceStart[$0] < end && range.location < tokenSourceEnd[$0] }
    }

    /// The SOURCE span that produced a run of the text content's UTF-16 units (tags between them
    /// included). nil for an empty or out-of-range run.
    func sourceRange(ofContentUnits units: Range<Int>) -> Range<Int>? {
        guard !units.isEmpty, units.lowerBound >= 0, units.upperBound <= unitStart.count else { return nil }
        return unitStart[units.lowerBound]..<unitEnd[units.upperBound - 1]
    }

    /// Source offset where word `index` starts (for tests and diagnostics).
    func sourceStart(ofToken index: Int) -> Int? {
        tokenSourceStart.indices.contains(index) ? tokenSourceStart[index] : nil
    }

    /// Decode the XML character reference that starts at `scalars[at]` (a `&`). Returns the
    /// character, how many scalars the reference spans, and its UTF-16 length in the source.
    private static func entity(at start: Int, in scalars: [Unicode.Scalar]) -> (Unicode.Scalar, Int, Int)? {
        var j = start + 1
        var body = ""
        while j < scalars.count, j - start <= 10, scalars[j] != ";" {
            body.unicodeScalars.append(scalars[j])
            j += 1
        }
        guard j < scalars.count, scalars[j] == ";", !body.isEmpty else { return nil }
        let decoded: Unicode.Scalar?
        switch body {
        case "amp": decoded = "&"
        case "lt": decoded = "<"
        case "gt": decoded = ">"
        case "quot": decoded = "\""
        case "apos": decoded = "'"
        default:
            if body.hasPrefix("#x") || body.hasPrefix("#X") {
                decoded = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init)
            } else if body.hasPrefix("#") {
                decoded = UInt32(body.dropFirst(1), radix: 10).flatMap(Unicode.Scalar.init)
            } else {
                decoded = nil
            }
        }
        guard let decoded else { return nil }
        let consumed = j - start + 1
        let length = scalars[start...j].reduce(0) { $0 + $1.utf16.count }
        return (decoded, consumed, length)
    }
}
