import Testing
import Foundation
@testable import Cadence

/// Dialogue voice plumbing: splitting, token mapping across split utterances, voice ordering,
/// and the default-off preference. (Authored with the feature; the adversarial pass is Worf's.)
@Suite(.serialized)
@MainActor
struct DialogueVoiceTests {

    private func sentence(_ text: String, first: Int = 0) -> Sentence {
        Sentence(text: text, firstTokenIndex: first, tokenCount: Tokenizer.tokenize(text).count)
    }
    private func scan(_ s: Sentence) -> QuoteScanner.Scan { QuoteScanner.scan(s.text) }

    @Test func pureNarrationAndPureDialogueStayOnePiece() {
        let n = sentence("She walked to the door.")
        let d = sentence("\u{201C}Come in and sit down.\u{201D}")
        let pn = DialogueSplitter.pieces(for: n, scan: scan(n))
        let pd = DialogueSplitter.pieces(for: d, scan: scan(d))
        #expect(pn.count == 1 && !pn[0].isDialogue)
        #expect(pd.count == 1 && pd[0].isDialogue)
    }

    @Test func mixedSentenceSplitsAtTheQuoteMarks() {
        let s = sentence("\u{201C}Come in,\u{201D} she said quietly.")
        let p = DialogueSplitter.pieces(for: s, scan: scan(s))
        #expect(p.map(\.isDialogue) == [true, false])
        #expect(p.map(\.endsSentence) == [false, true])
        #expect(p.map(\.tokenCount) == [2, 3])
        #expect(p.map(\.firstTokenOffset) == [0, 2])
        #expect(p.map(\.text).joined() == s.text)
    }

    @Test func nilScanNeverSplits() {
        let s = sentence("\u{201C}Come in,\u{201D} she said.")
        #expect(DialogueSplitter.pieces(for: s, scan: nil).count == 1)
    }

    @Test func mismatchedTokenCountFallsBackToUnsplit() {
        let s = Sentence(text: "\u{201C}Come in,\u{201D} she said.", firstTokenIndex: 0, tokenCount: 99)
        #expect(DialogueSplitter.pieces(for: s, scan: scan(s)).count == 1)
    }

    @Test func wordlessSegmentsMergeIntoNeighbours() {
        let s = sentence("She said, \u{201C}Wait,\u{201D} then left \u{201C}\u{201D} quickly.")
        for p in DialogueSplitter.pieces(for: s, scan: scan(s)) {
            #expect(p.tokenCount > 0)
        }
    }

    /// The highlight must land on the right chapter word for every word of a split sentence:
    /// feed each piece's local NSRange through the engine's real range->token mapper.
    @Test func wordCallbacksMapToRightTokensAcrossSplitUtterances() throws {
        let chapter = "He paused. \u{201C}Come in, my friend,\u{201D} she said quietly, \u{201C}and shut the door.\u{201D} Then silence."
        let words = Tokenizer.tokenize(chapter)
        let sentences = SentenceChunker.sentences(text: chapter, tokens: words, from: 0)
        let scans = DialogueSplitter.scans(for: sentences, within: sentences)
        var checked = 0
        var splitSeen = false
        for (i, sent) in sentences.enumerated() {
            let pieces = DialogueSplitter.pieces(for: sent, scan: scans[i])
            splitSeen = splitSeen || pieces.count > 1
            for piece in pieces {
                let ctx = AppleSpeechEngine.UtteranceContext(
                    baseTokenIndex: sent.firstTokenIndex + piece.firstTokenOffset,
                    strippedText: piece.text, isLast: false, endsSentence: piece.endsSentence,
                    words: piece.layout)
                for (k, tok) in Tokenizer.tokenize(piece.text).enumerated() {
                    let ns = NSRange(tok.range, in: piece.text)
                    let global = try #require(AppleSpeechEngine.globalToken(forNSRange: ns, in: ctx))
                    let expected = sent.firstTokenIndex + piece.firstTokenOffset + k
                    #expect(global == expected)
                    #expect(words[global].text == tok.text, "highlight on '\(words[global].text)' while speaking '\(tok.text)'")
                    checked += 1
                }
            }
        }
        #expect(splitSeen, "fixture must exercise a split sentence")
        #expect(checked == words.count, "every chapter word must be reachable exactly once")
    }

    @Test func partialFirstSentenceIsNeverSplit() {
        let chapter = "\u{201C}Come in,\u{201D} she said. Then silence."
        let words = Tokenizer.tokenize(chapter)
        let whole = SentenceChunker.sentences(text: chapter, tokens: words, from: 0)
        let spoken = SentenceChunker.sentences(text: chapter, tokens: words, from: 1)  // starts at "in"
        let scans = DialogueSplitter.scans(for: spoken, within: whole)
        #expect(scans[0] == nil)
        #expect(DialogueSplitter.pieces(for: spoken[0], scan: scans[0]).count == 1)
    }

    @Test func orderVoicesPutsBookLanguageThenQuality() {
        typealias V = SpeechTuning.VoiceDescriptor
        let voices = [
            V(identifier: "a", name: "Anna", language: "de-DE", qualityRank: 3),
            V(identifier: "b", name: "Bob", language: "en-US", qualityRank: 1),
            V(identifier: "c", name: "Cat", language: "en-GB", qualityRank: 3),
            V(identifier: "d", name: "Dan", language: "en-US", qualityRank: 2),
            V(identifier: "e", name: "Abe", language: "en-US", qualityRank: 2),
        ]
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: "en").map(\.identifier) == ["c", "e", "d", "b", "a"])
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: "de_DE").map(\.identifier).first == "a")
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: nil).map(\.identifier).first == "c")
    }

    /// A book whose language is blank (stored before the parser mapped it to nil) orders like a
    /// book with no language: English first, not "nothing matches so everything is foreign".
    @Test func orderVoicesTreatsBlankBookLanguageLikeNil() {
        typealias V = SpeechTuning.VoiceDescriptor
        let voices = [
            V(identifier: "a", name: "Anna", language: "de-DE", qualityRank: 3),
            V(identifier: "b", name: "Bob", language: "en-US", qualityRank: 1),
            V(identifier: "c", name: "Cat", language: "en-GB", qualityRank: 3),
        ]
        let expected = SpeechTuning.orderVoices(voices, bookLanguage: nil).map(\.identifier)
        #expect(expected == ["c", "b", "a"])
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: "").map(\.identifier) == expected)
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: "  \n").map(\.identifier) == expected)
    }

    @Test func dialogueVoiceIsOffByDefault() {
        let key = DialogueVoicePreference.enabledKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(DialogueVoicePreference.isEnabled == false)
        #expect(ReaderSettings().dialogueVoiceEnabled == false)
    }

    @Test func opfLanguageIsReadFromDcLanguage() {
        let opf = Data("<package><metadata><dc:title>T</dc:title><dc:language>fr-CA</dc:language></metadata></package>".utf8)
        #expect(XMLScan.elementText(in: opf, element: "dc:language") == "fr-CA")
    }
}
