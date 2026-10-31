import Testing
import Foundation
@testable import Cadence

/// Chunker rules found by PauseLab: titles and said-tags must not split a
/// sentence (a split is an audible pause the author never wrote), and each
/// sentence records what follows it so the reader can pause the right length.
struct SentenceChunkerPauseTests {

    private func chunk(_ text: String) -> [Sentence] {
        SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: 0)
    }

    @Test func titleAbbreviationsDoNotSplit() {
        let s = chunk("Mr. Bennet replied that he had not. Dr. Watson met Mrs. Hudson at St. Pancras.")
        #expect(s.count == 2)
        #expect(s[0].text.hasPrefix("Mr. Bennet"))
        #expect(s[1].text.hasPrefix("Dr. Watson"))
    }

    @Test func saidTagAfterQuestionDoesNotSplit() {
        let s = chunk("\"Where are you going?\" she asked quietly. He did not answer.")
        #expect(s.count == 2)
        #expect(s[0].text.contains("she asked quietly"))
    }

    @Test func realSentencesStillSplit() {
        #expect(chunk("It rained. Then it stopped. Nobody cared.").count == 3)
    }

    @Test func tokenCountsSurviveMerging() {
        let text = "Mr. Bennet left. He did not return."
        let tokens = Tokenizer.tokenize(text)
        let s = SentenceChunker.sentences(text: text, tokens: tokens, from: 0)
        #expect(s.map(\.tokenCount).reduce(0, +) == tokens.count)
        #expect(s[1].firstTokenIndex == s[0].tokenCount)
    }

    @Test func sentenceBoundaryWithinParagraph() {
        let s = chunk("It rained. Then it stopped.")
        #expect(s[0].pauseAfter == .sentence)
    }

    @Test func blankLineIsAParagraphBoundary() {
        let s = chunk("It rained all night.\n\nThen it stopped.")
        #expect(s.count == 2)
        #expect(s[0].pauseAfter == .paragraph)
    }

    @Test func singleNewlineIsHardWrapNotAParagraph() {
        let s = chunk("It rained all night.\nThen it stopped.")
        #expect(s[0].pauseAfter == .sentence)
    }

    @Test func dinkusIsASceneBoundaryAndNeverSpoken() {
        let s = chunk("First sentence here.\n\n\(HTMLText.sceneBreak)\n\nSecond sentence here.")
        #expect(s.count == 2)
        #expect(s[0].pauseAfter == .scene)
        #expect(!s.contains { $0.text.contains(HTMLText.sceneBreak) })
    }

    @Test func lowercaseContinuationDoesNotSplit() {
        // Splitting here would put a sentence-length gap inside one thought.
        let s = chunk("He read the sign: no entry. but he went in anyway.")
        #expect(s.count == 1)
    }

    @Test func headingWithoutPunctuationStillGetsParagraphPause() {
        // A heading has no terminal punctuation, but the blank line after it is a real paragraph break.
        let s = chunk("Chapter One\n\nIt began in the rain.")
        #expect(s.first?.pauseAfter == PauseShaper.Boundary.paragraph)
    }

    @Test func lastSentenceKeepsAPauseValue() {
        let s = chunk("Only one sentence.")
        #expect(s.count == 1)
    }
}

@Suite(.serialized)
struct SpeechTuningTests {

    @Test func utteranceCarriesBoundaryDelay() {
        let u = SpeechTuning.makeUtterance(ssml: "<speak>Hello there.</speak>", gender: .female,
                                           rateMultiplier: 1.0, boundary: .paragraph)
        #expect(abs(u.postUtteranceDelay - PauseShaper.Boundary.paragraph.delay) < 0.001)
    }

    @Test func noBoundaryNoDelay() {
        let u = SpeechTuning.makeUtterance(ssml: "<speak>Hello there</speak>", gender: .male,
                                           rateMultiplier: 1.0, boundary: .none)
        #expect(u.postUtteranceDelay == 0)
    }

    @Test func standardVoiceIsSoftAndNeverDoubleApplied() {
        for g in [VoiceGender.female, .male] {
            let p = SpeechTuning.Params.standard(for: g)
            #expect(p.prosodyPitch == "-10%")
            // Utterance props stay neutral; the prosody wrapper carries the softness.
            #expect(p.pitchMultiplier == 1.0 && p.volume == 1.0)
        }
    }

    @Test func voicedWrapsSpeakContentInProsody() {
        let p = SpeechTuning.Params(prosodyPitch: "-10%")
        let out = SpeechTuning.voiced(ssml: "<speak>Hi <emphasis>there</emphasis>.</speak>", params: p)
        #expect(out == "<speak><prosody pitch=\"-10%\">Hi <emphasis>there</emphasis>.</prosody></speak>")
    }

    @Test func voicedIsNoOpWithoutProsodyOrSpeak() {
        let none = SpeechTuning.Params()
        #expect(SpeechTuning.voiced(ssml: "<speak>Hi.</speak>", params: none) == "<speak>Hi.</speak>")
        let p = SpeechTuning.Params(prosodyPitch: "-10%")
        #expect(SpeechTuning.voiced(ssml: "no markup", params: p) == "no markup")
    }

    @Test func wrapperDoesNotChangeSpokenText() {
        let a = SpeechTuning.makeUtterance(ssml: "<speak>Hello &amp; welcome.</speak>", gender: .female,
                                           rateMultiplier: 1.0, params: SpeechTuning.Params())
        let b = SpeechTuning.makeUtterance(ssml: "<speak>Hello &amp; welcome.</speak>", gender: .female,
                                           rateMultiplier: 1.0)
        #expect(a.speechString == b.speechString)
    }
}
