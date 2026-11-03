import Foundation

/// The ONE home for "does this period end a sentence?".
///
/// Three places used to decide this on their own and drifted: `SentenceChunker`
/// (where sentences are cut), `PauseShaper` (where the breath logic treats a word
/// as a pause point) and `WordTimingAligner` (how long a gap is weighted when
/// timing Pocket HD highlights). They all ask this type now.
///
/// Pure and dependency-free. It only looks at the word that carries the period and
/// the word that follows it.
enum SentenceBoundary {

    // MARK: Character classes

    /// Closing marks that may sit between a period and the next word (`Mr."`, `Dr.)`).
    static let closers: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]
    /// Opening marks that may sit before a word (`"Harry`, `(See`).
    static let openers: Set<Character> = ["\"", "'", "\u{201C}", "\u{2018}", "(", "["]

    // MARK: Abbreviation lists

    /// Abbreviations that never end a sentence on their own ("Mr. Smith", "St. Louis",
    /// "e.g. this"). The text before the final period, lowercased, with openers removed.
    static let alwaysContinue: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "mt", "prof", "capt", "col", "gen",
        "lt", "sgt", "rev", "hon", "vs", "fr", "gov", "pres", "sen", "rep", "mme", "mlle",
        "messrs", "mmes", "drs",
        "e.g", "i.e", "cf", "viz",
    ]

    /// Abbreviations that can end a sentence ("at 5 p.m. Harry left", "John Smith Jr. He
    /// left") but do not when the next word is lowercase ("at 5 p.m. on Monday",
    /// "fruit, nuts, etc. and", "John Smith Jr. met Anne").
    static let continueBeforeLowercase: Set<String> = ["etc", "a.m", "p.m", "jr", "sr"]

    /// Reference abbreviations that only mean something with a number after them ("Fig. 3",
    /// "Vol. 2", "pp. 12"). Before a digit the period never ends a sentence.
    static let continueBeforeDigit: Set<String> = [
        "fig", "figs", "no", "nos", "vol", "vols", "p", "pp", "ch", "sec", "art", "eq", "eqs", "pt",
    ]

    /// The members of `continueBeforeDigit` that are also ordinary words ("He said no. 5 men
    /// left."), so they only count when written with a capital ("No. 4").
    static let continueBeforeDigitCapitalised: Set<String> = ["no", "nos", "art"]

    /// Words that usually open a new sentence. After an initial ("Plan B. He left")
    /// one of these means the period was a real sentence end; any other capitalised
    /// word is read as the rest of a name ("J. K. Rowling").
    static let sentenceStarters: Set<String> = [
        "he", "she", "it", "they", "we", "i", "you", "the", "there", "then", "but", "and",
        "this", "that", "these", "those", "his", "her", "its", "their", "our", "my", "your",
        "a", "an", "in", "on", "at", "as", "if", "when", "while", "after", "before", "so",
        "yet", "or", "nor", "what", "who", "how", "why", "where", "which", "now", "just",
        "not", "no", "yes", "with", "for", "from", "by", "to", "of", "once", "still",
        "however", "later", "meanwhile", "suddenly", "finally", "perhaps", "maybe", "all",
        "some", "one", "every", "each", "both", "do", "did", "is", "was", "are", "were",
    ]

    // MARK: The decision

    /// True when the period that ends `word` belongs to an abbreviation and so does
    /// NOT end a sentence, given the word that follows it (`nil` = nothing follows).
    ///
    /// `word` is one whitespace-delimited word as written, openers and closers
    /// included ("(See", "Dr.)", `Mr."`). `next` likewise ("“Harry").
    static func isAbbreviationPeriod(word: String, next: String?) -> Bool {
        guard let body = abbreviationBody(of: word) else { return false }
        let lower = body.lowercased()

        if alwaysContinue.contains(lower) { return true }
        if continueBeforeDigit.contains(lower), startsWithDigit(next),
           !continueBeforeDigitCapitalised.contains(lower) || body.first?.isUppercase == true {
            return true
        }
        if continueBeforeLowercase.contains(lower) { return startsLowercase(next) }

        let initialShaped = isInitial(body) || isDottedAcronym(body)
        guard initialShaped else { return false }
        guard let next, let first = firstLetter(of: next) else { return false }
        if first.isLowercase { return true }
        guard first.isUppercase else { return false }
        // "I." is a pronoun far more often than an initial: only part of a name when
        // another initial follows ("I. M. Pei").
        if lower == "i" { return abbreviationBody(of: next).map(isInitial) ?? false }
        return !sentenceStarters.contains(leadingWord(of: next).lowercased())
    }

    /// True when the period that ends `word` does NOT end a sentence, given the word that
    /// follows it. This is the one question every consumer asks (chunker, pause shaper, HD gap
    /// weighting): an abbreviation period (`isAbbreviationPeriod`), or any period or ellipsis
    /// before a number ("Oct. 4", "ca. 1850", "She counted them. 4 men were there."), which
    /// Apple's splitter does not cut either. The one exception is the lowercase answer "no."
    /// ("He said no. 4 men left."), which ends the sentence.
    static func periodContinues(word: String, next: String?) -> Bool {
        let c = core(of: word)
        if c.hasSuffix("."), !c.hasSuffix(".."), startsWithDigit(next) {
            return !isAnswerNo(word)
        }
        return isAbbreviationPeriod(word: word, next: next)
    }

    /// Lowercase "no." (the answer), as opposed to the abbreviation "No." / "house no. 4".
    private static func isAnswerNo(_ word: String) -> Bool {
        abbreviationBody(of: word) == "no"
    }

    /// True when the first letter of `text` (openers skipped) is lowercase, i.e. the
    /// text before it did not really end.
    static func startsLowercase(_ text: String?) -> Bool {
        guard let text, let f = firstLetter(of: text) else { return false }
        return f.isLowercase
    }

    /// True when the first character of `text` (openers skipped) is a digit.
    static func startsWithDigit(_ text: String?) -> Bool {
        guard let text, let f = text.first(where: { !openers.contains($0) }) else { return false }
        return f.isNumber
    }

    /// Whitespace positions inside `text` where Apple's `.bySentences` kept two
    /// sentences together but the first ends in an initial-shaped period followed by
    /// a sentence starter ("So did I. He left.", "Plan B. He left."), or in an abbreviation
    /// that ends a sentence before a capital ("John Smith Jr. He left."), or in lowercase "no."
    /// before a digit ("He said no. 4 men left."). A period before a digit is otherwise never a
    /// sentence end here ("On Oct. 4", "ca. 1850"); the single exception trades "house no. 4"
    /// (wrongly cut) for the answer "no." (rightly cut). Each index is where the next sentence begins.
    static func missedSplitPoints(in text: String) -> [String.Index] {
        var points: [String.Index] = []
        var i = text.startIndex
        while i < text.endIndex {
            // Word start.
            guard !text[i].isWhitespace else { i = text.index(after: i); continue }
            var j = i
            while j < text.endIndex, !text[j].isWhitespace { j = text.index(after: j) }
            let word = String(text[i..<j])
            var k = j
            while k < text.endIndex, text[k].isWhitespace { k = text.index(after: k) }
            if k > j, k < text.endIndex {
                var e = k
                while e < text.endIndex, !text[e].isWhitespace { e = text.index(after: e) }
                let next = String(text[k..<e])
                if let body = abbreviationBody(of: word), !isAbbreviationPeriod(word: word, next: next) {
                    let startsSentence = firstLetter(of: next)?.isUppercase == true
                    if startsSentence,
                       isInitial(body) || isDottedAcronym(body) || continueBeforeLowercase.contains(body.lowercased()) {
                        points.append(k)
                    } else if isAnswerNo(word), startsWithDigit(next) {
                        // Lowercase "no." before a digit is the answer, not the abbreviation ("He said no.
                        // 4 men left."); capital "No. 4" is excluded by `isAbbreviationPeriod`. Apple does
                        // not split before a digit.
                        points.append(k)
                    }
                }
            }
            i = j
        }
        return points
    }

    // MARK: Hard breaks

    /// True when `text` holds a blank line (paragraph, heading). A lone newline is only
    /// source hard-wrapping and does not count.
    static func hasBlankLine<S: StringProtocol>(_ text: S) -> Bool {
        text.range(of: "\\n[ \\t]*\\n", options: .regularExpression) != nil
    }

    /// True when the text between two words is a boundary no abbreviation can bridge: a
    /// blank line or a scene break. The chunker always cuts there, so the aligner must
    /// weight such a gap as a sentence end too.
    static func isHardBreak<S: StringProtocol>(_ gap: S) -> Bool {
        hasBlankLine(gap) || gap.contains(HTMLText.sceneBreak)
    }

    // MARK: Word anatomy

    /// The word with trailing closers removed ("Mr.\"" -> "Mr.", "said;\"" -> "said;").
    static func core(of word: String) -> String {
        var s = Substring(word)
        while let l = s.last, closers.contains(l) { s = s.dropLast() }
        return String(s)
    }

    /// The letters before a single final period, openers removed: "Dr.)" -> "Dr",
    /// "(See" -> nil (no period), "R.A.B." -> "R.A.B", "wait..." -> nil, "." -> nil.
    private static func abbreviationBody(of word: String) -> String? {
        var c = Substring(core(of: word))
        guard c.last == "." else { return nil }
        c = c.dropLast()
        while let f = c.first, openers.contains(f) { c = c.dropFirst() }
        guard let last = c.last, last != ".", c.contains(where: \.isLetter) else { return nil }
        return String(c)
    }

    private static func isInitial(_ s: String) -> Bool {
        s.count == 1 && s.first!.isLetter && s.first!.isUppercase
    }

    /// "R.A.B" / "U.S" (the final period already removed). Not a.m./p.m. (lowercase).
    private static func isDottedAcronym(_ s: String) -> Bool {
        s.range(of: "^([A-Z]\\.)+[A-Z]$", options: .regularExpression) != nil
    }

    private static func firstLetter(of word: String) -> Character? {
        guard let f = word.first(where: { !openers.contains($0) }), f.isLetter else { return nil }
        return f
    }

    /// The first run of letters of a word, openers removed ("“Then," -> "Then").
    private static func leadingWord(of word: String) -> String {
        String(word.drop(while: { openers.contains($0) }).prefix(while: { $0.isLetter }))
    }
}
