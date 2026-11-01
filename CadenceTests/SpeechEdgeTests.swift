import Testing
import Foundation
@testable import Cadence

// TASK-005: edges of sentence cutting. Every expected value is a literal; each test says which
// rule, when broken, turns it red. These came from Worf's probes and the DEV-NOTES quirks.

struct SpeechEdgeTests {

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

    // MARK: AC1 - a chunk that opens on a quote keeps it

    /// Red if: the chunker slices from the first WORD token and drops the opener before it.
    @Test(arguments: [
        ("\u{201C}Come in,\u{201D} she said. He left.",
         ["\u{201C}Come in,\u{201D} she said.", "He left."]),
        ("\"Come in,\" she said. He left.", ["\"Come in,\" she said.", "He left."]),
        ("(See page two.) He left.", ["(See page two.)", "He left."]),
    ])
    func chapterOpeningOnAMarkKeepsIt(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// Red if: a start in the middle of a quote (token 2 = "Come") loses the quote mark before it.
    @Test func startingMidChapterKeepsTheOpenerBeforeTheStartToken() {
        let text = "He said, \u{201C}Come in.\u{201D} She left."
        #expect(chunks(text, from: 2) == ["\u{201C}Come in.\u{201D}", "She left."])
    }

    /// Red if: the opener is taken from inside a word ("rock'n'roll") or across a space.
    @Test func openerOnlyCountsWhenItIsGluedToTheStartWord() {
        let text = "He said \"hello\" and left."
        #expect(chunks(text, from: 2) == ["\"hello\" and left."])
        #expect(chunks("It was O'Brien who left.", from: 2) == ["O'Brien who left."])
    }

    /// Red if: the first sentence loses its opening quote (a straight closing quote then reads
    /// as an opener and the whole next sentence is voiced as dialogue).
    @Test func openingQuoteSentenceIsDialogueAndTheNextIsNot() {
        let list = sentences("\"Come in,\" she said. He left.")
        let scans = QuoteScanner.scan(sentences: list)
        #expect(scans.count == 2)
        #expect(scans[0].hasDialogueWords)
        #expect(!scans[0].endsInQuote)
        #expect(!scans[1].hasDialogueWords)
    }

    // MARK: AC2 - lone quote/paren fragments are not dropped

    /// Red if: a punctuation-only fragment is discarded instead of carried to its sentence.
    @Test(arguments: [
        ("He left.\n\n\u{201C}\n\nShe ran.", "\u{201C}"),
        ("He left.\n\n(\n\nShe ran.", "("),
        ("He left.\n\n\"\n\nShe ran.", "\""),
    ])
    func loneOpenerIsKept(text: String, mark: String) {
        let joined = sentences(text).map(\.text).joined()
        #expect(joined.contains(mark))
        #expect(sentences(text).map(\.tokenCount) == [2, 2])
        #expect(sentences(text).map(\.firstTokenIndex) == [0, 2])
    }

    /// Red if: a trailing closer fragment at the end of the text is discarded.
    @Test func loneCloserAtTheEndIsKept() {
        let joined = sentences("He left.\n\n\u{201D}").map(\.text).joined()
        #expect(joined.contains("\u{201D}"))
    }

    // MARK: AC3 - abbreviation before a digit does not end a sentence

    @Test(arguments: [
        ("See Fig. 3 for more. He left.", ["See Fig. 3 for more.", "He left."]),
        ("It is No. 4 here. He left.", ["It is No. 4 here.", "He left."]),
        ("Read Vol. 2 now. He left.", ["Read Vol. 2 now.", "He left."]),
        ("Then pp. 12 and on. He left.", ["Then pp. 12 and on.", "He left."]),
        ("He said no. She left.", ["He said no.", "She left."]),
    ])
    func chunkerKeepsDigitAbbreviations(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// Red if: the digit rule leaves `SentenceBoundary` (shaper and aligner then treat it as an end).
    @Test func digitRuleIsOneDecisionForAllThreeSites() {
        for (word, next) in [("Fig.", "3"), ("No.", "4"), ("Vol.", "2"), ("pp.", "12"), ("(Fig.", "\u{201C}3")] {
            #expect(SentenceBoundary.isAbbreviationPeriod(word: word, next: next), "\(word) \(next)")
        }
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "no.", next: "5"))
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "No.", next: "She"))
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "Fig.", next: nil))
        #expect(weight(". ", "Fig", "3") == 0)
        #expect(weight(". ", "pp", "12") == 0)
        #expect(weight(". ", "no", "5") == 1.5)
        #expect(weight(". ", "No", "She") == 1.5)
    }

    /// Red if: `PauseShaper.endsPause` stops asking `SentenceBoundary` about the digit rule.
    @Test func shaperTreatsDigitAbbreviationAsNoPause() {
        // 16 words in one run, so a breath lands before "and". If "Fig." ended a pause the run
        // would split into 5 + 11 words and the second, below the threshold, gets no breath.
        #expect(shaped("Today she carefully read Fig. 3 in the old garden and they talked for hours quietly.")
                == "<speak>Today she carefully read Fig. 3 in the old garden <break time=\"160ms\"/>and they talked for hours quietly.</speak>")
    }

    // MARK: AC4 - Jr. / Sr. end the sentence before a capital

    @Test(arguments: [
        ("John Smith Jr. He left.", ["John Smith Jr.", "He left."]),
        ("John Smith Sr. Then he left.", ["John Smith Sr.", "Then he left."]),
        ("John Smith Jr. met Anne. He left.", ["John Smith Jr. met Anne.", "He left."]),
        ("Visit St. Mungo's today. He left.", ["Visit St. Mungo's today.", "He left."]),
        ("Then Mr. Smith left.", ["Then Mr. Smith left."]),
    ])
    func suffixesEndTheSentenceBeforeACapital(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// Red if: jr/sr go back into `alwaysContinue` (the shaper and aligner would then disagree).
    @Test func suffixDecisionIsSharedByShaperAndAligner() {
        #expect(!SentenceBoundary.isAbbreviationPeriod(word: "Jr.", next: "He"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "Jr.", next: "met"))
        #expect(SentenceBoundary.isAbbreviationPeriod(word: "St.", next: "Mungo's"))
        #expect(weight(". ", "Jr", "He") == 1.5)
        #expect(weight(". ", "Jr", "met") == 0)
    }

    // MARK: AC5 - the aligner and the chunker agree at a paragraph break

    /// Red if: the aligner gives an abbreviation period zero weight across a blank line while
    /// the chunker (correctly) cuts there.
    @Test(arguments: ["Mr", "Dr", "etc", "Fig"])
    func paragraphBreakAfterAbbreviationIsAPauseForBoth(word: String) {
        let next = word == "Fig" ? "3" : "He"
        let text = "She saw \(word).\n\n\(next) left."
        #expect(sentences(text).count == 2)
        #expect(weight(".\n\n", word, next) == 1.5)
        #expect(weight(".\n  \n", word, next) == 1.5)
    }

    /// Red if: a single newline (source hard-wrap) starts counting as a break.
    @Test func singleNewlineAfterAbbreviationIsStillNoPause() {
        let text = "She saw Mr.\nSmith leave."
        #expect(sentences(text).count == 1)
        #expect(weight(".\n", "Mr", "Smith") == 0)
    }

    /// Red if: a scene break (dinkus) right after an abbreviation is not a hard break for the aligner.
    @Test func sceneBreakAfterAbbreviationIsAPause() {
        #expect(weight(". \u{2042} ", "Mr", "He") == 1.5)
    }

    // MARK: AC6 - no breath after an abbreviation

    /// Red if: `insertBreaths` puts the breath straight after "etc." (the best candidate here).
    @Test func breathNeverFollowsAnAbbreviationPeriod() {
        let out = shaped("She bought apples pears plums grapes lemons limes figs dates etc. and then they all went home together happily")
        #expect(!out.contains("etc. <break"))
        #expect(out == "<speak>She bought apples pears plums grapes lemons limes figs dates etc. and <break time=\"160ms\"/>then they all went home together happily</speak>")
    }

    /// Control: with no abbreviation in the way, the same sentence still gets its breath.
    @Test func breathStillLandsWhenNoAbbreviationIsInTheWay() {
        let out = shaped("She bought apples pears plums grapes lemons limes figs dates and then they all went home together happily")
        #expect(out.contains("dates <break time=\"160ms\"/>and"))
    }
}
