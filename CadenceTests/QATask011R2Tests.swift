import Testing
import Foundation
@testable import Cadence

// QA (Worf) round 2 for TASK-011, diff f6b0c59..459bc05 (WordLayout.alignedTokens).
// Question: for every change ProsodyGuard accepts, does the alignment put each spoken word on the
// chapter word it came from, or refuse? Oracle: literal word lists and the perturbation's own
// bookkeeping (where it wrote each word), never the production aligner. Mutations that turn these red:
//   OC-R2-1  alignedTokens compares the wrong letters / shifts a word on punctuation   -> matrix + book perturbation
//   OC-R2-2  key() stops case-folding or drops digits                                  -> matrix
//   OC-R2-3  the aligner accepts text whose letters differ                             -> refusal cases
//   OC-R2-4  engine callback index off by one after alignment                          -> perturbation (globalToken)

private func lay(_ text: String, _ words: [String]) -> WordLayout {
    let u = Array(text.utf16)
    var from = 0
    var spans: [Range<Int>] = []
    for word in words {
        let w = Array(word.utf16)
        var i = from
        while i + w.count <= u.count, Array(u[i..<(i + w.count)]) != w { i += 1 }
        precondition(i + w.count <= u.count, "fixture word \(word) not in text")
        spans.append(i..<(i + w.count))
        from = i + w.count
    }
    return WordLayout(text: text, spans: spans)
}

/// Letters and digits, case-folded: the thing a spoken word must still equal the chapter word in.
private func fold(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

// MARK: - 1. Guard-accepted changes, literal matrix, through the real SSML consumer

@MainActor
@Suite struct QA11R2GuardMatrix {
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String, chapter: String, words: [String], speech: String, spoken: [String]
        var testDescription: String { name }
    }

    nonisolated static let cases: [Case] = [
        Case(name: "comma added, question mark moved, case changed, break tag",
             chapter: "He said, \u{201C}I\u{2019}m sorry?\u{201D} Yes.", words: ["He", "said", "I\u{2019}m", "sorry", "Yes"],
             speech: "<speak>He said <break time=\"200ms\"/>I\u{2019}m sorry, yes!</speak>",
             spoken: ["He", "said", "I\u{2019}m", "sorry", "yes"]),
        Case(name: "punctuation removed entirely",
             chapter: "Wait, what? No.", words: ["Wait", "what", "No"],
             speech: "<speak>Wait what No</speak>", spoken: ["Wait", "what", "No"]),
        Case(name: "case: lower, upper, emphasis around a word",
             chapter: "Yes sir. Quite so.", words: ["Yes", "sir", "Quite", "so"],
             speech: "<speak>yes <emphasis level=\"strong\">SIR</emphasis>. QUITE so.</speak>",
             spoken: ["yes", "SIR", "QUITE", "so"]),
        Case(name: "tags hard against punctuation",
             chapter: "Wait, what? No.", words: ["Wait", "what", "No"],
             speech: "<speak>Wait<break time=\"300ms\"/>, what<emphasis level=\"strong\">?</emphasis> No<break/>.</speak>",
             spoken: ["Wait", "what", "No"]),
        Case(name: "em dash to comma",
             chapter: "He ran\u{2014}fast, then\u{2014}stop.", words: ["He", "ran", "fast", "then", "stop"],
             speech: "<speak>He ran, fast, then, stop.</speak>", spoken: ["He", "ran", "fast", "then", "stop"]),
        Case(name: "em dash to space",
             chapter: "He ran\u{2014}fast.", words: ["He", "ran", "fast"],
             speech: "<speak>He ran fast.</speak>", spoken: ["He", "ran", "fast"]),
        Case(name: "em dash to ellipsis",
             chapter: "He ran\u{2014}fast.", words: ["He", "ran", "fast"],
             speech: "<speak>He ran... fast.</speak>", spoken: ["He", "ran", "fast"]),
        Case(name: "ellipsis character to three dots",
             chapter: "Well\u{2026} maybe.", words: ["Well", "maybe"],
             speech: "<speak>Well... maybe.</speak>", spoken: ["Well", "maybe"]),
        Case(name: "three dots to ellipsis character, tag between",
             chapter: "Well... maybe.", words: ["Well", "maybe"],
             speech: "<speak>Well\u{2026}<break time=\"400ms\"/> maybe.</speak>", spoken: ["Well", "maybe"]),
        Case(name: "ellipsis dropped",
             chapter: "Well... maybe.", words: ["Well", "maybe"],
             speech: "<speak>Well maybe</speak>", spoken: ["Well", "maybe"]),
        Case(name: "curly quotes to straight",
             chapter: "\u{201C}Hi,\u{201D} he said. \u{201C}Bye.\u{201D}", words: ["Hi", "he", "said", "Bye"],
             speech: "<speak>\"Hi,\" he said. \"Bye.\"</speak>", spoken: ["Hi", "he", "said", "Bye"]),
        Case(name: "straight quotes to curly, single quotes added",
             chapter: "\"Hi,\" he said.", words: ["Hi", "he", "said"],
             speech: "<speak>\u{2018}\u{201C}Hi,\u{201D}\u{2019} he said.</speak>", spoken: ["Hi", "he", "said"]),
        Case(name: "hyphen between words becomes a space",
             chapter: "A well-known man.", words: ["A", "well", "known", "man"],
             speech: "<speak>A well known man.</speak>", spoken: ["A", "well", "known", "man"]),
        Case(name: "hyphen between words kept, punctuation elsewhere changed",
             chapter: "A well-known man, said Mr. Smith.", words: ["A", "well", "known", "man", "said", "Mr", "Smith"],
             speech: "<speak>A well-known man said Mr Smith!</speak>", spoken: ["A", "well", "known", "man", "said", "Mr", "Smith"]),
        Case(name: "digits next to punctuation",
             chapter: "Chapter 12, page 3.", words: ["Chapter", "12", "page", "3"],
             speech: "<speak>Chapter 12 page 3?</speak>", spoken: ["Chapter", "12", "page", "3"]),
    ]

    @Test(arguments: cases)
    func everyGuardAcceptedChangeKeepsEachSpokenWordOnItsChapterWord(c: Case) {
        // given speech text the guard accepts
        #expect(ProsodyGuard.isValidAnnotation(original: c.chapter, enriched: c.speech), "guard must accept \(c.name)")
        // when mapped through the real SSML consumer (aligned first: a refusal there would assertionFailure the test host)
        let layout = lay(c.chapter, c.words)
        guard layout.alignedTokens(in: SSMLOffsetMap.textContent(of: c.speech)) != nil else {
            Issue.record("aligner refused guard-accepted text: \(c.name)"); return
        }
        let map = SSMLOffsetMap(source: c.speech, words: layout)
        // then word k is the k-th spoken word, found at the source offset where it was written
        #expect(map.tokens.map(\.text) == c.spoken)
        #expect(map.tokens.map(\.id) == Array(0..<c.spoken.count))
        let src = c.speech as NSString
        var from = 0
        for (k, word) in c.spoken.enumerated() {
            let r = src.range(of: word, options: [], range: NSRange(location: from, length: src.length - from))
            #expect(r.location != NSNotFound)
            #expect(map.tokenIndex(forSourceOffset: r.location) == k, "\(word) at \(r.location)")
            from = r.location + r.length
        }
    }

    // The guard compares whole words (apostrophe and hyphen included) so it refuses these; the aligner
    // must not need them, but if the guard ever relaxed, the aligner still maps them to the right word.
    @Test func apostropheAndHyphenEditsAreRefusedByTheGuardAndStillAlignCorrectly() {
        let apos = lay("I\u{2019}m here", ["I\u{2019}m", "here"])
        #expect(!ProsodyGuard.isValidAnnotation(original: "I\u{2019}m here", enriched: "<speak>I'm here</speak>"))
        #expect(!ProsodyGuard.isValidAnnotation(original: "I\u{2019}m here", enriched: "<speak>Im here</speak>"))
        #expect(apos.alignedTokens(in: "I'm here")?.map(\.text) == ["I'm", "here"])
        #expect(apos.alignedTokens(in: "Im here")?.map(\.text) == ["Im", "here"])
        let hyph = lay("to-day is", ["to", "day", "is"])
        #expect(!ProsodyGuard.isValidAnnotation(original: "today is", enriched: "<speak>to-day is</speak>"))
        #expect(!ProsodyGuard.isValidAnnotation(original: "to-day is", enriched: "<speak>today is</speak>"))
        // "today" has one chapter word where "to-day" has two: the letters line up, the words are the chapter's
        #expect(hyph.alignedTokens(in: "today is")?.count == 3)
    }

    @Test func lettersThatDifferAreRefusedNotMapped() {
        let l = lay("Wait, what? No.", ["Wait", "what", "No"])
        #expect(l.alignedTokens(in: "Wait, that? No.") == nil)
        #expect(l.alignedTokens(in: "Wait, what? Nope.") == nil)
        #expect(l.alignedTokens(in: "Wait, what?") == nil)
        #expect(l.alignedTokens(in: "Wait, what? No. No.") == nil)
        #expect(!ProsodyGuard.isValidAnnotation(original: "Wait, what? No.", enriched: "<speak>Wait, that? No.</speak>"))
    }
}

// MARK: - 2. Case folding and Unicode: what the guard accepts vs what the aligner does

@Suite struct QA11R2UnicodeFold {
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String, chapter: String, words: [String], speech: String
        var testDescription: String { name }
    }

    /// Texts the guard accepts (checked below) in the awkward corners of case folding.
    static let guardAccepted: [Case] = [
        Case(name: "U+0130 to i + combining dot", chapter: "\u{0130}stanbul is", words: ["\u{0130}stanbul", "is"], speech: "i\u{0307}stanbul is"),
        Case(name: "i + combining dot to U+0130", chapter: "i\u{0307}stanbul is", words: ["i\u{0307}stanbul", "is"], speech: "\u{0130}stanbul is"),
        Case(name: "sharp s capital to small", chapter: "Stra\u{00DF}e is", words: ["Stra\u{00DF}e", "is"], speech: "STRA\u{1E9E}E is"),
        Case(name: "ligature kept, other case changed", chapter: "\u{FB01}ne day", words: ["\u{FB01}ne", "day"], speech: "\u{FB01}ne Day"),
        Case(name: "greek upper to lower, no final sigma", chapter: "\u{039F}\u{0394}\u{03A5}\u{03A3}\u{03A3}\u{0395}\u{03A5}\u{03A3} ran", words: ["\u{039F}\u{0394}\u{03A5}\u{03A3}\u{03A3}\u{0395}\u{03A5}\u{03A3}", "ran"], speech: "\u{03BF}\u{03B4}\u{03C5}\u{03C3}\u{03C3}\u{03B5}\u{03C5}\u{03C3} ran"),
        Case(name: "greek tonos capital", chapter: "\u{03AC} ab", words: ["\u{03AC}", "ab"], speech: "\u{0386} ab"),
        Case(name: "titlecase digraph", chapter: "\u{01C5} ab", words: ["\u{01C5}", "ab"], speech: "\u{01C6} ab"),
        Case(name: "georgian mtavruli", chapter: "\u{10D0} ab", words: ["\u{10D0}", "ab"], speech: "\u{1C90} ab"),
        Case(name: "cherokee", chapter: "\u{13A0} ab", words: ["\u{13A0}", "ab"], speech: "\u{AB70} ab"),
        Case(name: "kelvin sign", chapter: "K ab", words: ["K", "ab"], speech: "\u{212A} ab"),
        Case(name: "arabic-indic digits + punctuation", chapter: "\u{0663} cats", words: ["\u{0663}", "cats"], speech: "\u{0663} cats."),
        Case(name: "circled digit + punctuation", chapter: "\u{2460} cup", words: ["\u{2460}", "cup"], speech: "\u{2460} cup,"),
        Case(name: "emoji dropped", chapter: "Hi \u{1F600} ok", words: ["Hi", "ok"], speech: "Hi ok"),
        Case(name: "emoji added", chapter: "Hi ok", words: ["Hi", "ok"], speech: "Hi \u{1F600} ok"),
        Case(name: "NBSP for a space", chapter: "a b", words: ["a", "b"], speech: "a\u{00A0}b"),
        Case(name: "pre-composed hangul", chapter: "\u{D55C} \u{AE00}", words: ["\u{D55C}", "\u{AE00}"], speech: "\u{D55C} \u{AE00}."),
    ]

    @Test(arguments: guardAccepted)
    func guardAcceptedAndAlignedToTheRightWords(c: Case) {
        // given text the guard accepts, when aligned, then every token is the chapter word (letters and digits, case-folded) or the alignment refuses
        #expect(ProsodyGuard.isValidAnnotation(original: c.chapter, enriched: "<speak>\(c.speech)</speak>"), "guard must accept \(c.name)")
        let tokens = lay(c.chapter, c.words).alignedTokens(in: c.speech)
        #expect(tokens != nil, "\(c.name): refused")
        #expect(tokens?.map { fold($0.text) } == c.words.map(fold), "\(c.name): \(String(describing: tokens?.map(\.text)))")
        #expect(tokens?.map { fold($0.text) }.allSatisfy { !$0.isEmpty } == true)
    }

    /// Invariant over everything below: a guard-accepted text is never MIS-mapped. It may be refused
    /// (nil) or mapped to the right words; a wrong or empty word for a word that has letters is a defect.
    static let guardAcceptedHazards: [Case] = [
        // Canonical equivalence: Swift's String == treats these as equal, the aligner compares scalars.
        Case(name: "NFC chapter, NFD speech", chapter: "caf\u{00E9} open", words: ["caf\u{00E9}", "open"], speech: "cafe\u{0301} open"),
        Case(name: "NFD chapter, NFC speech", chapter: "cafe\u{0301} open", words: ["cafe\u{0301}", "open"], speech: "caf\u{00E9} open"),
        Case(name: "hangul syllable vs jamo", chapter: "\u{D55C} \u{AE00}", words: ["\u{D55C}", "\u{AE00}"], speech: "\u{1112}\u{1161}\u{11AB} \u{AE00}"),
        Case(name: "e + dot above vs precomposed", chapter: "e\u{0307} ab", words: ["e\u{0307}", "ab"], speech: "\u{0117} ab"),
    ]

    /// Non-BMP letters: key() only sees UTF-16 units that are scalars, so surrogate pairs are invisible.
    nonisolated static let nonBMP: [Case] = [
        Case(name: "deseret capital to small", chapter: "\u{10400}\u{10401} ran", words: ["\u{10400}\u{10401}", "ran"], speech: "\u{10428}\u{10429} ran"),
        Case(name: "math bold word + punctuation", chapter: "\u{1D400}\u{1D401} ran", words: ["\u{1D400}\u{1D401}", "ran"], speech: "\u{1D400}\u{1D401} ran,"),
        Case(name: "CJK extension B ideograph + punctuation", chapter: "\u{20BB7} ran", words: ["\u{20BB7}", "ran"], speech: "\u{20BB7}, ran"),
    ]

    @Test(arguments: nonBMP)
    func nonBMPWordsAreNeverMisMappedButGoEmpty(c: Case) {
        #expect(ProsodyGuard.isValidAnnotation(original: c.chapter, enriched: "<speak>\(c.speech)</speak>"), "guard must accept \(c.name)")
        guard let tokens = lay(c.chapter, c.words).alignedTokens(in: c.speech) else { return }
        // never a WRONG word: the following word keeps its place, the non-BMP word is empty (no highlight)
        #expect(tokens.count == c.words.count)
        #expect(tokens.last?.text == "ran")
        withKnownIssue("TASK-011 R2: all-non-BMP word yields an empty token (never highlighted)") {
            #expect(tokens.first?.text.isEmpty == false)
        }
    }

    @Test(arguments: guardAcceptedHazards)
    func guardAcceptedTextIsNeverMisMapped(c: Case) {
        #expect(ProsodyGuard.isValidAnnotation(original: c.chapter, enriched: "<speak>\(c.speech)</speak>"), "guard must accept \(c.name)")
        guard let tokens = lay(c.chapter, c.words).alignedTokens(in: c.speech) else { return }   // a refusal is safe here
        // not refused: then it must be right, word for word, and no word with letters may come back empty
        #expect(tokens.count == c.words.count)
        for (t, w) in zip(tokens, c.words) {
            #expect(t.text.isEmpty == false, "\(c.name): word \(w.debugDescription) came back empty")
        }
    }

    // Confirmed defects (known issues): the guard accepts, the aligner cannot place the words.
    // When fixed these stop recording and Swift Testing flags the stale marker: remove it then.
    @Test func canonicallyEquivalentSpeechTextShouldAlignNotRefuse() {
        let nfc = lay("caf\u{00E9} open", ["caf\u{00E9}", "open"])
        withKnownIssue("TASK-011 R2: guard accepts NFC/NFD speech text, aligner refuses, so the sentence loses its highlight (and assertionFailure traps a Debug build)") {
            #expect(nfc.alignedTokens(in: "cafe\u{0301} open")?.map(\.text) == ["cafe\u{0301}", "open"])
        }
        let nfd = lay("cafe\u{0301} open", ["cafe\u{0301}", "open"])
        withKnownIssue("TASK-011 R2: NFD chapter, NFC speech text") {
            #expect(nfd.alignedTokens(in: "caf\u{00E9} open")?.map(\.text) == ["caf\u{00E9}", "open"])
        }
    }

    @Test func wordsOfNonBMPLettersShouldKeepTheirTokenNotGoEmpty() {
        let l = lay("\u{10400}\u{10401} ran", ["\u{10400}\u{10401}", "ran"])
        withKnownIssue("TASK-011 R2: key() skips surrogate pairs, so an all-non-BMP word becomes an empty token (never highlighted)") {
            #expect(l.alignedTokens(in: "\u{10428}\u{10429} ran")?.map(\.text) == ["\u{10428}\u{10429}", "ran"])
        }
    }

    // The aligner must not accept what the guard rejects when the difference is a real letter change in the BMP.
    @Test func realLetterChangesInOtherScriptsAreRefused() {
        let greek = lay("\u{03B1}\u{03B2}\u{03B3} ab", ["\u{03B1}\u{03B2}\u{03B3}", "ab"])
        #expect(greek.alignedTokens(in: "\u{03B1}\u{03B2}\u{03B4} ab") == nil)
        let digits = lay("3 cats", ["3", "cats"])
        #expect(digits.alignedTokens(in: "4 cats") == nil)
        #expect(digits.alignedTokens(in: "\u{0663} cats") == nil)       // Arabic-indic three is not 3
        #expect(digits.alignedTokens(in: "\u{FF13} cats") == nil)       // fullwidth three is not 3
        let sigma = lay("\u{03BF}\u{03B4}\u{03C5}\u{03C3}\u{03C3}\u{03B5}\u{03C5}\u{03C2} ran", ["\u{03BF}\u{03B4}\u{03C5}\u{03C3}\u{03C3}\u{03B5}\u{03C5}\u{03C2}", "ran"])
        #expect(sigma.alignedTokens(in: "\u{039F}\u{0394}\u{03A5}\u{03A3}\u{03A3}\u{0395}\u{03A5}\u{03A3} ran") == nil)  // final sigma vs capital: guard refuses too
        #expect(!ProsodyGuard.isValidAnnotation(original: "\u{03BF}\u{03B4}\u{03C5}\u{03C3}\u{03C3}\u{03B5}\u{03C5}\u{03C2} ran",
                                                enriched: "<speak>\u{039F}\u{0394}\u{03A5}\u{03A3}\u{03A3}\u{0395}\u{03A5}\u{03A3} ran</speak>"))
    }
}

// MARK: - 3. Plain-text utterance path (no SSML source)

@MainActor
@Suite struct QA11R2PlainPath {
    @Test func aDroppedSymbolWordDoesNotStealTheNextWordsHighlight() {
        // given a chapter word with no letters ("?") that the speech text dropped, spoken as plain text
        let l = lay("a ? b", ["a", "?", "b"])
        let ctx = AppleSpeechEngine.UtteranceContext(baseTokenIndex: 10, strippedText: "a b", isLast: false, words: l)
        #expect(ctx.localTokens.count == 3)
        // when the synthesizer reports "b" (location 2), then chapter word 12 is highlighted
        #expect(AppleSpeechEngine.globalToken(forNSRange: NSRange(location: 2, length: 1), in: ctx) == 12)
        #expect(AppleSpeechEngine.globalToken(forNSRange: NSRange(location: 0, length: 1), in: ctx) == 10)
    }

    @Test func punctuationChangedPlainTextStillIndexesTheChapterWords() {
        let l = lay("He said, \u{201C}yes.\u{201D} Go on.", ["He", "said", "yes", "Go", "on"])
        let ctx = AppleSpeechEngine.UtteranceContext(baseTokenIndex: 100, strippedText: "He said yes! Go on", isLast: false, words: l)
        let starts = [0, 3, 8, 13, 16]    // literal offsets of He, said, yes, Go, on in the spoken text
        for (k, at) in starts.enumerated() {
            #expect(AppleSpeechEngine.globalToken(forNSRange: NSRange(location: at, length: 1), in: ctx) == 100 + k)
        }
    }
}

// MARK: - 4. Real books: perturb every sentence the way a bake may, guard must accept, aligner must agree

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@MainActor
enum Perturb {
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// A gap between two chapter words (whitespace and punctuation), rewritten the ways the guard tolerates.
    static func gap(_ g: String, heavy: Bool, _ rng: inout SplitMix) -> String {
        var out = ""
        for ch in g {
            if ch.isWhitespace { out.append(ch); continue }
            switch Int.random(in: 0..<(heavy ? 9 : 4), using: &rng) {
            case 0: out.append(ch)                                   // keep
            case 1: break                                            // drop
            case 2:                                                  // swap within its family
                switch ch {
                case "\u{201C}", "\u{201D}": out.append("\"")
                case "\"": out.append(Bool.random(using: &rng) ? "\u{201C}" : "\u{201D}")
                case "\u{2018}", "\u{2019}": out.append("'")
                case "'": out.append("\u{2019}")
                case "\u{2014}", "\u{2013}": out.append([", ", " ", "... ", "\u{2026} ", " - "].randomElement(using: &rng)!)
                case "\u{2026}": out.append(["...", ",", "", "."].randomElement(using: &rng)!)
                case ".": out.append([",", "!", "?", ";"].randomElement(using: &rng)!)
                case ",": out.append([".", ";", ""].randomElement(using: &rng)!)
                default: out.append(ch)
                }
            default: out.append(ch)
            }
            if heavy, Int.random(in: 0..<6, using: &rng) == 0 { out += [",", ".", "?", "!", ";", ":", "\u{2026}"].randomElement(using: &rng)! }
            if heavy, Int.random(in: 0..<8, using: &rng) == 0 { out += "<break time=\"250ms\"/>" }
        }
        // The words must stay apart: if the original gap had something between them, keep something.
        if !g.isEmpty, !out.contains(where: { $0.isWhitespace }) , !out.contains(where: { ",;:!?".contains($0) }) { out += " " }
        return out
    }

    static func word(_ w: String, heavy: Bool, _ rng: inout SplitMix) -> String {
        switch Int.random(in: 0..<(heavy ? 6 : 3), using: &rng) {
        case 0: return w
        case 1: return w.lowercased()
        case 2: return w.uppercased()
        case 3: return w.prefix(1).uppercased() + w.dropFirst().lowercased()
        case 4: return w.replacingOccurrences(of: "\u{2019}", with: "'")     // apostrophe: guard decides
        default: return w
        }
    }
}

@MainActor
@Suite struct QA11R2RealBooks {
    struct Tally { var tried = 0, accepted = 0, rejected = 0, refused = 0, words = 0 }

    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func guardAcceptedPerturbationsMapEverySpokenWordToItsChapterWord(url: URL) throws {
        // given every sentence of every chapter, perturbed by guard-tolerated punctuation, case and tag edits
        var rng = SplitMix(state: UInt64(truncatingIfNeeded: url.lastPathComponent.hashValue) &+ 0x5EED)
        var tally = Tally()
        var misMapped: [String] = [], refused: [String] = []
        for chapter in try QA11.chapters(url) {
            let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            for s in sentences {
                let units = Array(s.text.utf16)
                func str(_ r: Range<Int>) -> String { String(decoding: units[r], as: UTF16.self) }
                let want = chapter.words[s.firstTokenIndex..<(s.firstTokenIndex + s.tokenCount)].map(\.text)
                for heavy in [false, true] {
                    tally.tried += 1
                    var src = "<speak>"
                    var starts: [Int] = [], spoken: [String] = []
                    var cursor = 0
                    for span in s.wordSpans {
                        src += Perturb.esc(Perturb.gap(str(cursor..<span.lowerBound), heavy: heavy, &rng))
                        let w = Perturb.word(str(span), heavy: heavy, &rng)
                        let emph = heavy && Int.random(in: 0..<5, using: &rng) == 0
                        if emph { src += "<emphasis level=\"moderate\">" }
                        starts.append(src.utf16.count)
                        spoken.append(w)
                        src += Perturb.esc(w)
                        if emph { src += "</emphasis>" }
                        cursor = span.upperBound
                    }
                    src += Perturb.esc(Perturb.gap(str(cursor..<units.count), heavy: heavy, &rng)) + "</speak>"
                    // when the guard accepts it (the only texts that reach the aligner in production)
                    guard ProsodyGuard.isValidAnnotation(original: s.text, enriched: src) else { tally.rejected += 1; continue }
                    tally.accepted += 1
                    let content = SSMLOffsetMap.textContent(of: src)
                    // (aligning directly first: a refusal in the consumers would assertionFailure the test host)
                    guard s.layout.alignedTokens(in: content) != nil else {
                        tally.refused += 1
                        if refused.count < 5 { refused.append("\(s.text.debugDescription) -> \(src.debugDescription)") }
                        continue
                    }
                    let map = SSMLOffsetMap(source: src, words: s.layout)
                    let ctx = AppleSpeechEngine.UtteranceContext(baseTokenIndex: s.firstTokenIndex, strippedText: content, isLast: false,
                                                                 ssmlSource: src, words: s.layout)
                    tally.words += want.count
                    // then each aligned token is the chapter word (letters/digits, case-folded) ...
                    if map.tokens.count != want.count || zip(map.tokens, want).contains(where: { fold($0.text) != fold($1) }) {
                        if misMapped.count < 5 { misMapped.append("count \(map.tokens.count)/\(want.count) \(s.text.debugDescription) -> \(src.debugDescription)") }
                        continue
                    }
                    // ... and the word the synthesizer reports at the first letter of each spoken word is that chapter word,
                    // both in the map and at the engine callback (global chapter index)
                    for k in 0..<want.count {
                        let lead = Array(spoken[k].utf16).firstIndex { u in Unicode.Scalar(u).map { $0.properties.isAlphabetic || $0.properties.numericType != nil } ?? false } ?? 0
                        let at = starts[k] + lead
                        let viaMap = map.tokenIndex(forSourceOffset: at)
                        let viaEngine = AppleSpeechEngine.globalToken(forNSRange: NSRange(location: at, length: 1), in: ctx)
                        if viaMap != k || viaEngine != s.firstTokenIndex + k {
                            if misMapped.count < 5 { misMapped.append("word \(k) \(spoken[k].debugDescription) map \(String(describing: viaMap)) engine \(String(describing: viaEngine)) want \(s.firstTokenIndex + k): \(src.debugDescription)") }
                            break
                        }
                    }
                }
            }
        }
        // not vacuous: most perturbations must be ones the guard accepts, or the test proves nothing
        #expect(tally.tried > 1000)
        #expect(tally.accepted * 10 >= tally.tried * 6, "only \(tally.accepted) of \(tally.tried) perturbations accepted by the guard (\(tally.rejected) rejected)")
        #expect(tally.words > 10_000)
        #expect(misMapped.isEmpty, "\(url.lastPathComponent): mis-mapped, first: \(misMapped)")
        #expect(refused.isEmpty, "\(url.lastPathComponent): \(tally.refused) guard-accepted texts refused by the aligner, first: \(refused)")
    }

    // Exposure check for the two known gaps (canonical equivalence, non-BMP letters) in the shipped corpus.
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func corpusTextIsFreeOfWhatTheAlignerCannotPlace(url: URL) throws {
        var nonNFC = 0, nonBMPLetters = 0
        for chapter in try QA11.chapters(url) {
            let t = chapter.plainText
            if t != t.precomposedStringWithCanonicalMapping { nonNFC += 1 }
            if t.unicodeScalars.contains(where: { $0.value > 0xFFFF && ($0.properties.isAlphabetic || $0.properties.numericType != nil) }) { nonBMPLetters += 1 }
        }
        #expect(nonNFC == 0, "\(url.lastPathComponent): \(nonNFC) chapters hold decomposed text")
        #expect(nonBMPLetters == 0, "\(url.lastPathComponent): \(nonBMPLetters) chapters hold non-BMP letters")
    }
}
