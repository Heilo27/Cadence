import Testing
import Foundation
@testable import Cadence

/// Sentence-end decisions around periods: abbreviations, initials, closers and
/// paragraph breaks. The chunker, the pause shaper and the HD gap weighting all
/// ask `SentenceBoundary`, so these rules are checked once per consumer.
struct SentenceChunkerAbbreviationTests {

    private func chunk(_ text: String) -> [Sentence] {
        SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: 0)
    }

    private func texts(_ text: String) -> [String] {
        chunk(text).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: Honorifics, initials, acronyms

    @Test func honorificsDoNotSplit() {
        // "Jr." and "Sr." are suffixes, not titles: before a capital they end the sentence
        // (SpeechEdgeTests.suffixesEndTheSentenceBeforeACapital).
        for title in ["Mr.", "Mrs.", "Ms.", "Dr.", "Prof.", "St.", "Mt."] {
            let s = chunk("He met \(title) Weasley at noon. It was fine.")
            #expect(s.count == 2, "\(title) split the sentence")
            #expect(s[0].text.contains("\(title) Weasley"))
        }
    }

    @Test func initialsDoNotSplit() {
        #expect(texts("J. K. Rowling wrote it. Fine.") == ["J. K. Rowling wrote it.", "Fine."])
        #expect(texts("I met J. Smith. He left.") == ["I met J. Smith.", "He left."])
    }

    @Test func dottedAcronymsDoNotSplit() {
        #expect(texts("R.A.B. left. He ran.") == ["R.A.B. left.", "He ran."])
    }

    @Test func etcAndClockAbbreviationsContinueBeforeLowercase() {
        #expect(texts("He bought apples, etc. and left. Fine.") == ["He bought apples, etc. and left.", "Fine."])
        #expect(texts("At 5 p.m. on Monday he left. He ran.") == ["At 5 p.m. on Monday he left.", "He ran."])
    }

    // MARK: Real sentence ends stay

    @Test func pronounIAndSingleLetterNounsStillEndASentence() {
        #expect(texts("So did I. He left.") == ["So did I.", "He left."])
        #expect(texts("Plan B. He left.") == ["Plan B.", "He left."])
    }

    @Test func spacedEllipsisIsNotASentenceEnd() {
        #expect(texts("He paused . . . Then he left.").count == 2)
    }

    // MARK: Closers and NBSP

    @Test func closersAfterAnAbbreviationDoNotSplit() {
        // (A lone opening quote is a token-less fragment and is not spoken; unchanged.)
        let s = texts("\"See Mr.\" Harry said. Then left.")
        #expect(s.count == 2)
        #expect(s[0].hasSuffix("Mr.\" Harry said."))
        #expect(s[1] == "Then left.")
        #expect(texts("(See Dr.) Then he left.").count == 1)
    }

    @Test func nonBreakingSpaceAfterHonorificDoesNotSplit() {
        let s = chunk("He met Mr.\u{00A0}Weasley at noon. It was fine.")
        #expect(s.count == 2)
        #expect(s[0].text.contains("Weasley"))
    }

    // MARK: Paragraph breaks

    @Test func blankLineAfterAnAbbreviationIsStillAParagraphBreak() {
        let s = chunk("He said to Mr.\n\nNew para.")
        #expect(s.count == 2)
        #expect(s[0].pauseAfter == .paragraph)
    }

    @Test func singleNewlineAfterAnAbbreviationIsHardWrap() {
        #expect(chunk("He said to Mr.\nWeasley.").count == 1)
    }

    // MARK: Invariants

    @Test func tokenCountsSurviveEveryRule() {
        let samples = [
            "So did I. He left.", "J. K. Rowling wrote it. Fine.", "R.A.B. left. He ran.",
            "\"See Mr.\" Harry said. Then left.", "He said to Mr.\n\nNew para.",
            "At 5 p.m. Harry left. He ran.", "Plan B. He left.",
        ]
        for text in samples {
            let tokens = Tokenizer.tokenize(text)
            let s = SentenceChunker.sentences(text: text, tokens: tokens, from: 0)
            #expect(s.map(\.tokenCount).reduce(0, +) == tokens.count, "\(text)")
            var cursor = 0
            for sentence in s { #expect(sentence.firstTokenIndex == cursor); cursor += sentence.tokenCount }
        }
    }

    // MARK: PauseShaper and HD gap weighting use the same rule

    @Test func abbreviationPeriodIsNotAPauseForBreathRuns() {
        // 21 words with "Mr." in the middle. If "Mr." counted as a pause the run
        // would split into two runs under the breath threshold and get no breath.
        let ssml = "<speak>She walked home quietly with her old friend Mr. Smith and they talked about the weather for a very long while</speak>"
        #expect(PauseShaper.shape(ssml).contains("<break"))
    }

    @Test func gapWeightIgnoresAbbreviationPeriods() {
        #expect(TimedToken.pauseWeight(forGap: ". ", before: "Mr", after: "Weasley") == 0)
        #expect(TimedToken.pauseWeight(forGap: ". ", before: "J", after: "Rowling") == 0)
        #expect(TimedToken.pauseWeight(forGap: ".", before: "R", after: "A") == 0)
        #expect(TimedToken.pauseWeight(forGap: ".\" ", before: "Mr", after: "Harry") == 0)
    }

    @Test func gapWeightKeepsRealSentenceEnds() {
        #expect(TimedToken.pauseWeight(forGap: ". ", before: "left", after: "He") == 1.5)
        #expect(TimedToken.pauseWeight(forGap: ". ", before: "I", after: "He") == 1.5)
        #expect(TimedToken.pauseWeight(forGap: "? ", before: "Mr", after: "Harry") == 1.5)
        #expect(TimedToken.pauseWeight(forGap: ", ", before: "Mr", after: "Harry") == 0.7)
    }
}
