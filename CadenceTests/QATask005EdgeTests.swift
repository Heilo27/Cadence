import Testing
import Foundation
@testable import Cadence

// TASK-005 adversarial QA (Worf). Written blind against the ticket's 8 ACs, not against
// SpeechEdgeTests. Expected values are literals; each test names the change that turns it red.

@MainActor
struct QATask005EdgeTests {

    private func sentences(_ text: String, from: Int = 0) -> [Sentence] {
        SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: from)
    }
    private func chunks(_ text: String, from: Int = 0) -> [String] {
        sentences(text, from: from).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    private func weight(_ gap: String, _ before: String, _ after: String) -> Double {
        TimedToken.pauseWeight(forGap: Substring(gap), before: before, after: after)
    }
    private func shaped(_ body: String) -> String { PauseShaper.shape("<speak>\(body)</speak>") }
    private func squash(_ s: String) -> String { s.filter { !$0.isWhitespace } }

    private static let lq = "\u{201C}", rq = "\u{201D}", lsq = "\u{2018}", rsq = "\u{2019}"

    // MARK: AC1 / AC2 - openers, nesting, single quotes, lone marks

    /// OC-QA5-01 (AC1). Red if: `openerStart` is removed / returns `start`, or the opener scan is
    /// limited to double quotes.
    /// given text opening on a mark / when chunked from token 0 / then the mark stays in chunk 0.
    @Test(arguments: [
        ("\u{201C}Come in,\u{201D} she said. He left.", ["\u{201C}Come in,\u{201D} she said.", "He left."]),
        ("\"Come in,\" she said. He left.", ["\"Come in,\" she said.", "He left."]),
        ("\u{2018}Come in,\u{2019} she said. He left.", ["\u{2018}Come in,\u{2019} she said.", "He left."]),
        ("'Tis the night. He left.", ["'Tis the night.", "He left."]),
        ("(See page two. He left.", ["(See page two.", "He left."]),
        ("[Note] He left. She ran.", ["[Note] He left.", "She ran."]),
    ])
    func openingMarksAreKept(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// OC-QA5-02 (AC1). Red if: a start token glued to `'em` loses its apostrophe, or two stacked
    /// openers (`("`) are only partly recovered.
    @Test func midChapterStartRecoversStackedAndApostropheOpeners() {
        #expect(chunks("Take 'em all, he said.", from: 1) == ["'em all, he said."])
        #expect(chunks("He said (\"Go now.\") She went.", from: 2) == ["(\"Go now.\")", "She went."])
    }

    /// OC-QA5-03 (AC1). Red if: the opener is recovered from the middle of a word or across a space.
    /// Negative: the start word has no opener glued to it.
    @Test func noOpenerIsInventedWhenNoneIsGlued() {
        #expect(chunks("He said \"hello\" and left.", from: 3) == ["and left."])
        #expect(chunks("Rock'n'roll is loud. He left.", from: 0) == ["Rock'n'roll is loud.", "He left."])
    }

    /// OC-QA5-04 (AC1). Red if: a paragraph that opens on a straight quote is not scanned as
    /// dialogue (first sentence) or its closer leaks the state into the next sentence.
    @Test func straightQuoteParagraphOpenerScansAsDialogueAndDoesNotLeak() {
        let list = sentences("He left.\n\n\"No,\" she said. He ran.")
        let scans = QuoteScanner.scan(sentences: list)
        #expect(list.count == 3)
        #expect(!scans[0].hasDialogueWords)
        #expect(scans[1].hasDialogueWords)
        #expect(!scans[1].endsInQuote)
        #expect(!scans[2].hasDialogueWords)
    }

    /// OC-QA5-05 (AC1). Same as above for a chunk started mid-chapter AT the first word of a quote.
    /// Red if: the start slice drops the straight quote so the closing mark reads as an opener.
    @Test func startAtFirstWordOfAStraightQuoteIsDialogueThenNarration() {
        let list = sentences("He left. \"No,\" she said. He ran.", from: 2)
        let scans = QuoteScanner.scan(sentences: list)
        #expect(list.map(\.firstTokenIndex) == [2, 5])
        #expect(scans[0].hasDialogueWords)
        #expect(!scans[1].hasDialogueWords)
    }

    /// OC-QA5-06 (AC1). Known limit probe: an opener preceded by an em dash (`He said—"Go."`).
    /// Red if: the opener is dropped when the start token sits right after an em dash.
    @Test func openerAfterAnEmDashIsKept() {
        let text = "He said\u{2014}\"Go now.\" She went."
        #expect(chunks(text, from: 2) == ["\"Go now.\"", "She went."])
        // and the consequence it used to have: the orphaned closing mark read as an OPENER and leaked dialogue into the next sentence
        let scans = QuoteScanner.scan(sentences: sentences(text, from: 2))
        #expect(!scans[1].hasDialogueWords)
    }

    /// An opener glued to a letter is inside a word (rock'n'roll style), not an opener: it must still be left alone.
    @Test func aMarkInsideAWordIsNotTakenAsAnOpener() {
        // tokens: They sang rock n roll. Starting at "n", the mark before it is glued to the letter k: part of the word.
        #expect(chunks("They sang rock\"n\"roll all night.", from: 3) == ["n\"roll all night."])
    }

    /// OC-QA5-06b (AC3/AC5). Lowercase "no." before a digit ends the sentence for the aligner (1.5) but the
    /// chunker keeps "He said no. 4 men left." as ONE sentence (Apple does not split before a digit, and
    /// `missedSplitPoints` only looks for a capital). Red when the two agree.
    @Test func lowercaseNoBeforeDigitChunkerAndAlignerDisagree() {
        #expect(chunks("He said no. 4 men left.") == ["He said no.", "4 men left."])
        #expect(weight(". ", "no", "4") == 1.5)
    }

    /// The rule behind D2 keeps its limits: an abbreviation and an ellipsis before a digit are not sentence ends.
    @Test func aDigitAfterAnAbbreviationOrEllipsisDoesNotSplit() {
        #expect(chunks("See Dr. 4 men left.") == ["See Dr. 4 men left."])
        #expect(chunks("He waited... 4 men left.") == ["He waited... 4 men left."])
    }

    /// OC-QA5-07 (AC2). Nested quotes, apostrophes and lone marks: nothing spoken may disappear
    /// and token bookkeeping must stay contiguous.
    /// Red if: any punctuation-only fragment is dropped, or a count drifts from the tokenizer.
    @Test(arguments: [
        "\u{201C}Come in,\u{201D} she said. \u{201C}Now.\u{201D}\n\n(Sit.)\n\nHe left.",
        "'Tis the night. 'Twas late. He left.",
        "\u{201C}Take 'em,\u{201D} he said. \u{2018}No,\u{2019} she said.",
        "(See page two. He left.",
        "He said, \u{201C}She said, \u{2018}Go.\u{2019} I went.\u{201D} Then he left.",
        "He left.\n\n\u{201C}\n\nShe ran.\n\n\u{201D}",
        "He left.\n\n(\n\nShe ran.\n\n)",
        "He left. \u{201D} She ran.",
        "See Fig. 3. Mr. Smith Jr. He left.\n\n\"Yes,\" he said.",
    ])
    func nothingSpokenIsLostAndTokenCountsStayContiguous(text: String) {
        let list = sentences(text)
        let tokens = Tokenizer.tokenize(text)
        #expect(squash(list.map(\.text).joined()) == squash(text), "text lost")
        #expect(list.map(\.tokenCount).reduce(0, +) == tokens.count)
        var expectedFirst = 0
        for s in list {
            #expect(s.firstTokenIndex == expectedFirst)
            #expect(s.tokenCount == Tokenizer.tokenize(s.text).count)
            expectedFirst += s.tokenCount
        }
    }

    /// OC-QA5-08 (AC2). A lone opener keeps going to the NEXT sentence, a lone closer to the PREVIOUS.
    /// Red if: the two directions are swapped.
    @Test func loneOpenerTravelsForwardAndLoneCloserBackward() {
        let a = chunks("He left.\n\n\u{201C}\n\nShe ran.")
        #expect(a.count == 2)
        #expect(a[0] == "He left.")
        #expect(a[1].hasPrefix("\u{201C}") && a[1].hasSuffix("She ran."))
        let b = chunks("He left.\n\n\u{201D}\n\nShe ran.")
        #expect(b.count == 2)
        #expect(b[0].hasPrefix("He left.") && b[0].hasSuffix("\u{201D}"))
        #expect(b[1] == "She ran.")
    }

    /// OC-QA5-09 (AC2). Negative: a scene-break glyph alone is still not spoken or kept.
    @Test func sceneBreakGlyphIsStillDropped() {
        let list = sentences("He left.\n\n\u{2042}\n\nShe ran.")
        #expect(list.count == 2)
        #expect(!list.map(\.text).joined().contains("\u{2042}"))
        #expect(list[0].pauseAfter == .scene)
    }

    /// OC-QA5-10 (AC2). Boundary: empty / mark-only / out-of-range inputs must not trap or invent text.
    @Test func degenerateInputs() {
        #expect(sentences("").isEmpty)
        #expect(SentenceChunker.sentences(text: "He left.", tokens: Tokenizer.tokenize("He left."), from: 2).isEmpty)
        #expect(SentenceChunker.sentences(text: "He left.", tokens: Tokenizer.tokenize("He left."), from: -1).isEmpty)
        #expect(sentences("\u{201C}\u{201D}").isEmpty)
        #expect(chunks("Hi") == ["Hi"])
    }

    // MARK: AC3 - abbreviation before a digit

    /// OC-QA5-11 (AC3). Red if: `continueBeforeDigit` is emptied or loses an entry.
    @Test(arguments: [
        ("Fig.", "3"), ("Figs.", "3"), ("FIG.", "3"), ("fig.", "3.2"), ("No.", "4"), ("Nos.", "4"),
        ("Vol.", "2"), ("vol.", "2"), ("pp.", "12"), ("p.", "5"), ("(Fig.", "3"), ("Fig.", "(3)"),
        ("Fig.", "\u{201C}3"), ("Ch.", "7"), ("Sec.", "2"), ("Eq.", "9"),
    ])
    func digitAbbreviationsDoNotEnd(word: String, next: String) {
        #expect(SentenceBoundary.isAbbreviationPeriod(word: word, next: next), "\(word) \(next)")
    }

    /// OC-QA5-12 (AC3). Red if: the digit rule over-reaches (non-digit next, lowercase "no.", nothing next,
    /// a plain word, a number carrying the period).
    @Test(arguments: [
        ("Fig.", "three"), ("Fig.", "Three"), ("No.", "She"), ("no.", "5"), ("no.", "4"), ("said.", "5"),
        ("ten.", "5"), ("Fig.", ""), ("1.", "5"), ("art.", "5"),
    ])
    func digitRuleDoesNotOverReach(word: String, next: String) {
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: word, next: next.isEmpty ? nil : next), "\(word) \(next)")
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: word, next: nil))
    }

    /// OC-QA5-13 (AC3). Through the whole chunker, including real ends that must still split.
    /// Red if: a digit abbreviation splits, or "He said no." / "It was No. 1." stop ending a sentence.
    @Test(arguments: [
        ("See Fig. 3 for more. He left.", ["See Fig. 3 for more.", "He left."]),
        ("As in No. 4 here. He left.", ["As in No. 4 here.", "He left."]),
        ("Read Vol. 2 now. He left.", ["Read Vol. 2 now.", "He left."]),
        ("See pp. 12 to 14. He left.", ["See pp. 12 to 14.", "He left."]),
        ("He said no. She left.", ["He said no.", "She left."]),
        ("It was No. 1. He left.", ["It was No. 1.", "He left."]),
        ("She answered No. He left.", ["She answered No.", "He left."]),
        ("See Fig. 3.\n\nHe left.", ["See Fig. 3.", "He left."]),
    ])
    func chunkerDigitAbbreviations(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// OC-QA5-14 (AC3). The shaper and the aligner reach the same answer as the chunker for the digit rule.
    @Test func shaperAndAlignerAgreeOnDigitRule() {
        #expect(weight(". ", "Fig", "3") == 0)
        #expect(weight(". ", "No", "4") == 0)
        #expect(weight(". ", "no", "4") == 1.5)
        #expect(weight(". ", "Fig", "three") == 1.5)
        // A period before a digit never ends a sentence (the chunker joins it too), except lowercase "no.".
        #expect(weight(". ", "ten", "5") == 0)
    }

    // MARK: AC4 - Jr. / Sr.

    /// OC-QA5-15 (AC4). Red if: jr/sr return to `alwaysContinue`, or the capital check regresses.
    @Test(arguments: [
        ("John Smith Jr. He left.", ["John Smith Jr.", "He left."]),
        ("John Smith Sr. He left.", ["John Smith Sr.", "He left."]),
        ("John Smith Jr. met Anne. He left.", ["John Smith Jr. met Anne.", "He left."]),
        ("He went to St. Mungo's. He left.", ["He went to St. Mungo's.", "He left."]),
        ("Mr. Smith Jr., who left, was kind. He ran.", ["Mr. Smith Jr., who left, was kind.", "He ran."]),
        ("John Smith Jr.'s car broke. He left.", ["John Smith Jr.'s car broke.", "He left."]),
        ("(John Smith Jr.) He left.", ["(John Smith Jr.)", "He left."]),
        ("Dr. Smith Jr. arrived. He left.", ["Dr. Smith Jr. arrived.", "He left."]),
        ("Mrs. Dursley was proud. He left.", ["Mrs. Dursley was proud.", "He left."]),
    ])
    func suffixes(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// OC-QA5-16 (AC4). Unit level, with closers and quotes after the period.
    @Test func suffixUnitDecisions() {
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "Jr.", next: "He"))
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "Jr.", next: "\u{201C}Hello,\u{201D}"))
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "Jr.\u{201D}", next: "He"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "Jr.", next: "met"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "Jr.\u{201D}", next: "met"))
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "Sr.", next: nil))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "St.", next: "Mungo's"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "Mrs.", next: "Dursley"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "Mr.", next: "Smith"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "Dr.", next: "Who"))
    }

    // MARK: AC5 - aligner and chunker agree on boundaries

    /// OC-QA5-17 (AC5). Property: for every pair of consecutive chunker sentences the aligner weighs the
    /// gap between their tokens as a sentence end (1.5), and for every gap INSIDE a sentence it does not.
    /// Red if: the aligner treats a paragraph/scene break after an abbreviation as part of the word, or
    /// calls a mid-sentence abbreviation gap an end.
    @Test(arguments: [
        "She saw Mr.\n\nHe left. Then Dr.\n\nShe ran.",
        "See Fig.\n\n3 is large. Read Vol.\n\n2 now.",
        "He is John Smith Jr.\n\nHe left. They met St. Mungo's friends.",
        "It was etc.\n\n\u{2042}\n\nHe left.",
        "See Fig. 3 for more. John Smith Jr. He left. Mr. Smith ran.",
        "Mrs. Dursley, of number four, was proud. He left.",
        "She said no. Then left. It was No. 1. Then Jr. met Anne.",
    ])
    func alignerAndChunkerAgreeAtEveryGap(text: String) {
        let tokens = Tokenizer.tokenize(text)
        let list = sentences(text)
        var ends = Set<Int>()   // token index that ends a chunker sentence
        for s in list { ends.insert(s.firstTokenIndex + s.tokenCount - 1) }
        for i in 0..<(tokens.count - 1) {
            let gap = text[tokens[i].range.upperBound..<tokens[i + 1].range.lowerBound]
            let w = weight(String(gap), tokens[i].text, tokens[i + 1].text)
            let isChunkEnd = ends.contains(i)
            let hasTerminal = gap.contains(where: { ".!?\u{2026}".contains($0) })
            if isChunkEnd && hasTerminal {
                #expect(w == 1.5, "chunker ends a sentence after '\(tokens[i].text)' but aligner weight is \(w); gap=\(gap.debugDescription)")
            } else if !isChunkEnd {
                #expect(w < 1.5, "aligner calls a sentence end after '\(tokens[i].text)' inside a chunker sentence; gap=\(gap.debugDescription)")
            }
        }
    }

    /// OC-QA5-18 (AC5). Blank line variants and the single-newline negative.
    @Test func paragraphBreakVariants() {
        for gap in [".\n\n", ".\n \n", ".\n\t\n", ".\"\n\n", ".)\n\n", ". \n\n "] {
            #expect(weight(gap, "Mr", "He") == 1.5, "\(gap.debugDescription)")
        }
        #expect(weight(".\n", "Mr", "Smith") == 0)
        #expect(weight(". ", "Mr", "Smith") == 0)
    }

    // MARK: AC6 - no breath after an abbreviation

    /// OC-QA5-19 (AC6). Red if: the abbreviation guard in `insertBreaths` is removed.
    /// The nearest-to-middle candidate follows an abbreviation; the breath must go elsewhere or nowhere.
    @Test(arguments: [
        "She bought apples pears plums grapes lemons limes figs dates etc. and then they all went home together happily",
        "Everyone knew that Mr. and Mrs. Smith were visiting the old house by the lake every single summer",
    ])
    func noBreathFollowsAnAbbreviation(body: String) {
        let out = shaped(body)
        for abbr in ["etc.", "Mr.", "Mrs."] where body.contains(abbr) {
            #expect(!out.contains("\(abbr) <break"), "\(out)")
        }
        #expect(!out.contains(". <break"), "\(out)")
    }

    /// OC-QA5-20 (AC6). Negative: the breath is not lost when a clean candidate exists; shaping twice is stable.
    @Test func breathStillLandsAndShapingIsIdempotent() {
        let body = "She bought apples pears plums grapes lemons limes figs dates and then they all went home together happily"
        let once = shaped(body)
        #expect(once.contains("<break time=\"160ms\"/>"))
        #expect(PauseShaper.shape(once) == once)
    }

    // MARK: AC7 - dead code removal; speed path

    /// OC-QA5-21 (AC7). The speed travels as the SSML prosody rate at both ends of the range, nothing at 1x.
    /// Red if: the rate stops being wrapped into the SSML (e.g. `setRate` removal took the wrapper with it).
    @Test(arguments: [(0.5, "rate=\"1%\""), (1.5, "rate=\"150%\""), (2.0, "rate=\"200%\""), (3.0, "rate=\"310%\"")])
    func speedStillGoesThroughSSMLProsodyRate(multiplier: Double, attribute: String) throws {
        let built = SpeechTuning.build(ssml: "<speak>one two</speak>", gender: .female, rateMultiplier: multiplier)
        let src = try #require(built.ssmlSource)
        #expect(src.contains(attribute), "\(src)")
    }

    @Test func normalSpeedAddsNoRateAttribute() throws {
        let built = SpeechTuning.build(ssml: "<speak>one two</speak>", gender: .female, rateMultiplier: 1.0)
        #expect(!(try #require(built.ssmlSource)).contains("rate="))
    }

    /// OC-QA5-22 (AC7). The highlight callback with a range the synthesizer cannot place still answers nil
    /// (449fc81) after SpokenWord lost its characterRange.
    @Test func notFoundRangeStillMapsToNil() {
        let ctx = AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: 10, strippedText: "one two three", isLast: false,
            ssmlSource: "<speak><prosody pitch=\"-10%\">one two three</prosody></speak>")
        #expect(AppleSpeechEngine.globalToken(forNSRange: NSRange(location: NSNotFound, length: 0), in: ctx) == nil)
    }

    /// OC-QA5-23 (AC7). SpokenWord is just the token index now: equality distinguishes words.
    @Test func spokenWordEqualityIsByToken() {
        #expect(SpokenWord(tokenIndex: 3) == SpokenWord(tokenIndex: 3))
        #expect(SpokenWord(tokenIndex: 3) != SpokenWord(tokenIndex: 4))
    }

    // MARK: AC8 - promptVersion 8 re-bakes once

    /// OC-QA5-24 (AC8). The baked-book set is keyed by version: a book marked done at v7 is NOT done at v8,
    /// and once marked at v8 it stays done (no second re-bake).
    /// Red if: `doneKey` stops including `promptVersion`, or the version is not 8.
    @Test func bakedSetIsKeyedByPromptVersion() {
        let suite = "QATask005.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        defaults.set([id.uuidString], forKey: "prosodyBaked.v7")
        let pass = ProsodyPassCoordinator(throttle: .zero, defaults: defaults)
        #expect(ProsodyStore.promptVersion == 8)
        #expect(!pass.isBaked(id))
        defaults.set([id.uuidString], forKey: "prosodyBaked.v8")
        let again = ProsodyPassCoordinator(throttle: .zero, defaults: defaults)
        #expect(again.isBaked(id))
        #expect(!again.isBaked(UUID()))
    }

    /// OC-QA5-25 (AC8). Every older cache file (v1..v7, unversioned) goes on the first v8 open; the v8 file
    /// of ANOTHER book is untouched; reopening after a bake does not delete the v8 file.
    @Test func olderCachesAreDroppedOnceAndOnlyForThisBook() async throws {
        let dir = URL.prosodyDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID(), other = UUID()
        func url(_ b: UUID, _ s: String) -> URL { dir.appendingPathComponent("\(b.uuidString)\(s).json") }
        let old = [""] + (1...6).map { "-v\($0)" }
        for s in old { try Data("{}".utf8).write(to: url(id, s)) }
        try Data("{}".utf8).write(to: url(other, "-v7"))

        let first = ProsodyStore(bookID: id)
        for s in old { #expect(!FileManager.default.fileExists(atPath: url(id, s).path), "\(s)") }
        #expect(FileManager.default.fileExists(atPath: url(other, "-v7").path))

        await first.store(ssml: "<speak>x</speak>", for: "John Smith Jr.")
        await first.flush()
        let second = ProsodyStore(bookID: id)
        #expect(await second.contains("John Smith Jr."))
        #expect(FileManager.default.fileExists(atPath: url(id, "-v8").path))
        await second.discard()
        try? FileManager.default.removeItem(at: url(other, "-v7"))
    }
}
