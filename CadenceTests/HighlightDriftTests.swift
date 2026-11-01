import Testing
import Foundation
@testable import Cadence

// TASK-011: word-highlight drift. Written from the bug report (Torres, drift-ios*.txt) before the fix.
// `chapter.words` is the one tokenization; a sentence's token range must be the chapter tokens that
// sit inside it, never a re-tokenization of the sentence text on its own.

/// Text run through the real reader extraction (EPUB, then HTML to text, then the chapter's own
/// word list). The words a test compares against are `chapter.words` as the reader produced them,
/// never a tokenization the test does itself, so a bug that re-tokenizes cannot agree with its oracle.
enum DriftFixture {
    struct Unreadable: Error, CustomStringConvertible { let description: String }

    /// The first chapter of an EPUB whose body is `text`: blank lines split paragraphs, a single
    /// newline becomes a line break.
    static func chapter(_ text: String) throws -> Chapter {
        let paragraphs = text.components(separatedBy: "\n\n").map { p in
            let escaped = p.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            return "<p>" + escaped.replacingOccurrences(of: "\n", with: "<br/>") + "</p>"
        }.joined()
        let epub = EPUBFixture.epub(
            manifest: "<item id=\"c1\" href=\"c1.xhtml\" media-type=\"application/xhtml+xml\"/>",
            spine: "<itemref idref=\"c1\"/>",
            files: [("c1.xhtml", EPUBFixture.xhtml(paragraphs))])
        guard let chapter = try EPUBFixture.parse(epub).chapters.first else { throw Unreadable(description: "no chapter") }
        // The extraction must not have eaten or invented any text, or the fixture proves nothing.
        let kept = { (t: String) in t.filter { !$0.isWhitespace } }
        guard kept(chapter.plainText) == kept(text) else {
            throw Unreadable(description: "extraction changed the fixture: \(chapter.plainText.debugDescription) from \(text.debugDescription)")
        }
        return chapter
    }
}

extension DriftFixture {
    /// `words` (positioned in `source`) moved onto `target`, a copy of `source` stored another way,
    /// by UTF-16 position. The chapter's words stay the oracle; nothing is tokenized.
    static func words(_ words: [WordToken], of source: String, onto target: String) -> [WordToken] {
        words.map { w in
            let lo = w.range.lowerBound.utf16Offset(in: source), hi = w.range.upperBound.utf16Offset(in: source)
            return WordToken(id: w.id, text: w.text,
                             range: String.Index(utf16Offset: lo, in: target)..<String.Index(utf16Offset: hi, in: target))
        }
    }
}

/// What a chapter's sentences claim, compared with the chapter's own word list.
enum DriftProbe {
    static func problems(chapter: Chapter, from start: Int = 0) -> [String] {
        problems(text: chapter.plainText, words: chapter.words, from: start)
    }

    /// Problems found chunking `text` (whose word list is `words`) from token `start`; empty means
    /// the cursor never left `words`. Besides the cursor, each sentence's own word spans must cut
    /// out exactly the words it claims, so the words are checked by text, not by a second count.
    static func problems(text: String, words: [WordToken], from start: Int = 0) -> [String] {
        guard start < words.count else { return [] }
        let sentences = SentenceChunker.sentences(text: text, tokens: words, from: start)
        var out: [String] = []
        var cursor = start
        for (i, s) in sentences.enumerated() {
            if s.firstTokenIndex != cursor { out.append("sentence \(i) starts at \(s.firstTokenIndex), expected \(cursor)") }
            cursor = s.firstTokenIndex + s.tokenCount
            guard s.tokenCount > 0, s.firstTokenIndex >= 0, s.firstTokenIndex + s.tokenCount <= words.count else {
                out.append("sentence \(i) claims \(s.tokenCount) words from \(s.firstTokenIndex) of \(words.count)")
                continue
            }
            let claimed = words[s.firstTokenIndex..<(s.firstTokenIndex + s.tokenCount)].map(\.text)
            if s.wordSpans.count != s.tokenCount {
                out.append("sentence \(i) has \(s.wordSpans.count) word spans for \(s.tokenCount) words")
            } else {
                let utf16 = Array(s.text.utf16)
                let cut = s.wordSpans.map { span -> String in
                    guard span.lowerBound >= 0, span.upperBound <= utf16.count else { return "<span \(span) outside the sentence>" }
                    return String(decoding: utf16[span], as: UTF16.self)
                }
                if cut != claimed { out.append("sentence \(i) \(s.text.debugDescription): spans cut \(cut), chapter words are \(claimed)") }
            }
        }
        if cursor != words.count { out.append("sentences end at word \(cursor) of \(words.count)") }
        return out
    }
}

@MainActor
@Suite struct HighlightDriftTests {

    // The fixtures Torres measured: short strings that tokenize differently alone than in the chapter.
    nonisolated static let fixtures: [String] = [
        "\u{201C}I\u{2019}m sorry?\u{201D} ",
        "\u{201C}R.A.B.?\u{201D} ",
        "A test? ",
        "a?\n",
    ]

    /// Each fixture sits inside running text, the way it does in a chapter, because that is where
    /// the old per-fragment tokenization disagreed with the chapter's.
    nonisolated static let embedded: [String] = fixtures.flatMap { f in
        ["He looked up. " + f + "She left.", "Mr. Smith left. " + f + "\u{201C}Fine,\u{201D} he said.\n\nDone."]
    }

    @Test(arguments: HighlightDriftTests.embedded)
    func fixtureSentencesStayOnTheChapterWordList(text: String) throws {
        let chapter = try DriftFixture.chapter(text)
        #expect(DriftProbe.problems(chapter: chapter) == [], "\(text.debugDescription)")
        // And resumed from every word of the chapter, wherever the fixture falls.
        for start in 1..<chapter.words.count {
            #expect(DriftProbe.problems(chapter: chapter, from: start) == [], "\(text.debugDescription) from \(start)")
        }
    }

    @Test func fixturesInsideLongerRunsStayOnTheChapterWordList() throws {
        let text = "He looked up. \u{201C}I\u{2019}m sorry?\u{201D} she said. \u{201C}R.A.B.?\u{201D} he asked.\n\nA test? a?\nDone."
        #expect(DriftProbe.problems(chapter: try DriftFixture.chapter(text)) == [])
    }

    // Results used to depend on how the String was stored (native, bridged NSString, copied out of a larger one).
    @Test func storageDoesNotChangeTheCounts() throws {
        let chapter = try DriftFixture.chapter("\u{201C}I\u{2019}m sorry?\u{201D} she said. A test? a?\nWhat R.A.B. meant.\n\nDone.")
        let base = chapter.plainText
        let big = "Prefix words here. " + base + " Suffix words here."
        let lo = big.index(big.startIndex, offsetBy: "Prefix words here. ".count)
        let hi = big.index(lo, offsetBy: base.count)
        let variants: [String] = [
            base,
            NSString(string: base) as String,
            String(big[lo..<hi]),
            String(decoding: Array(base.utf8), as: UTF8.self),
        ]
        // The chapter's own words, moved onto each storage by position (never re-tokenized).
        let counts = variants.map { v in
            SentenceChunker.sentences(text: v, tokens: DriftFixture.words(chapter.words, of: base, onto: v), from: 0).map(\.tokenCount)
        }
        #expect(counts.dropFirst().allSatisfy { $0 == counts[0] }, "\(counts)")
        for v in variants {
            #expect(DriftProbe.problems(text: v, words: DriftFixture.words(chapter.words, of: base, onto: v)) == [])
        }
    }

    // Resume from the middle of a chapter: 13%, 50%, 87% of the words.
    @Test(arguments: [13, 50, 87])
    func resumeFromMidChapterStartsOnTheSavedWord(percent: Int) throws {
        let paragraph = "\u{201C}I\u{2019}m sorry?\u{201D} she said. \u{201C}R.A.B.?\u{201D} he asked. A test? Mr. Smith left. Done!\n\n"
        let chapter = try DriftFixture.chapter(String(repeating: paragraph, count: 40))
        let words = chapter.words
        let start = words.count * percent / 100
        #expect(DriftProbe.problems(chapter: chapter, from: start) == [])
        let first = SentenceChunker.sentences(text: chapter.plainText, tokens: words, from: start).first
        #expect(first?.firstTokenIndex == start)
        #expect(first.map { $0.text.contains(words[start].text) } == true)
    }

    // Every chapter of the seven real books: 0 of 304 may drift.
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func realBookChaptersDoNotDrift(url: URL) throws {
        var drifting: [String] = []
        var chapters = 0
        for chapter in try EPUBParser.parse(url: url).chapters {
            chapters += 1
            let p = DriftProbe.problems(chapter: chapter)
            if !p.isEmpty { drifting.append("\(chapter.title): \(p.first ?? "")") }
        }
        #expect(chapters > 0)
        #expect(drifting.isEmpty, "\(url.lastPathComponent): \(drifting.count) of \(chapters) drift; first: \(drifting.prefix(3))")
    }

    // The sentence's SSML map must hold exactly the chapter words the sentence claims, in order.
    @Test func ssmlMapHoldsTheSentencesChapterWords() throws {
        let text = "He looked up. \u{201C}I\u{2019}m sorry?\u{201D} she said. \u{201C}R.A.B.?\u{201D} he asked.\n\nA test? a?\nDone."
        #expect(SpeechPathProbe.problems(chapter: try DriftFixture.chapter(text)) == [])
    }

    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func realBookSentencesMapOntoTheirChapterWords(url: URL) throws {
        var bad: [String] = []
        var sentences = 0
        for chapter in try EPUBParser.parse(url: url).chapters {
            let p = SpeechPathProbe.problems(chapter: chapter)
            sentences += 1
            if !p.isEmpty { bad.append("\(chapter.title): \(p.first ?? "")") }
        }
        #expect(sentences > 0)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) chapters; first: \(bad.prefix(3))")
    }
}

/// The two places a sentence's words reach the speech engine: the SSML offset map, and each
/// dialogue piece's own map. Both must carry the chapter words, never a re-tokenization.
@MainActor
enum SpeechPathProbe {
    static func problems(chapter: Chapter) -> [String] {
        let words = chapter.words
        let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: words, from: 0)
        let scans = DialogueSplitter.scans(for: sentences, within: sentences)
        var out: [String] = []
        if scans.count != sentences.count { out.append("\(scans.count) dialogue scans for \(sentences.count) sentences"); return out }
        for (i, s) in sentences.enumerated() {
            // A claim outside the chapter is reported, never indexed: a regression here must fail the
            // test, not trap the test host.
            guard s.firstTokenIndex >= 0, s.tokenCount >= 0, s.firstTokenIndex + s.tokenCount <= words.count else {
                out.append("sentence \(i) claims \(s.tokenCount) words from \(s.firstTokenIndex) of \(words.count)")
                continue
            }
            let want = words[s.firstTokenIndex..<(s.firstTokenIndex + s.tokenCount)].map(\.text)
            let whole = SSMLOffsetMap(source: ProsodyEnricher.wrap(s.text), words: s.layout).tokens.map(\.text)
            if whole != want { out.append("sentence \(i) \(s.text.debugDescription): map \(whole) != chapter \(want)") }

            var got: [String] = []
            for piece in DialogueSplitter.pieces(for: s, scan: scans[i]) {
                let m = SSMLOffsetMap(source: ProsodyEnricher.wrap(piece.text), words: piece.layout).tokens.map(\.text)
                if m.count != piece.tokenCount { out.append("sentence \(i) piece \(piece.text.debugDescription): map \(m.count) != tokenCount \(piece.tokenCount)") }
                if piece.firstTokenOffset != got.count { out.append("sentence \(i) piece starts at \(piece.firstTokenOffset), expected \(got.count)") }
                got += m
            }
            if got != want { out.append("sentence \(i) pieces carry \(got) != chapter \(want)") }
        }
        return out
    }
}

// MARK: - Aligning guard-accepted speech text onto the chapter's words
//
// `ProsodyGuard` compares letters and digits, ignoring case, so the narration pass may change
// punctuation or case. `WordLayout.alignedTokens(in:)` must still put every spoken word on the
// chapter word it belongs to, and refuse (nil) rather than guess when the letters really differ.

@Suite struct AlignedTokensTests {
    /// A layout whose spans are the given chapter words, found in order in `text` (no tokenizer).
    private static func layout(_ text: String, words: [String]) -> WordLayout {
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

    @Test func punctuationAndCaseChangesStillPutEverySpokenWordOnItsChapterWord() {
        // given a sentence whose speech text lost the comma, quotes and question mark, gained others, and changed case
        let layout = Self.layout("He said, \u{201C}I\u{2019}m sorry?\u{201D} Yes.",
                                 words: ["He", "said", "I\u{2019}m", "sorry", "Yes"])
        let spoken = "He said I'm sorry, yes!"
        // when aligned, then word n of the speech text is chapter word n, in order
        let tokens = layout.alignedTokens(in: spoken)
        #expect(tokens?.map(\.text) == ["He", "said", "I'm", "sorry", "yes"])
        #expect(tokens?.map(\.id) == [0, 1, 2, 3, 4])
        for token in tokens ?? [] { #expect(String(spoken[token.range]) == token.text) }
    }

    @Test func aWordSpellingOutLettersKeepsItsPlaceWhateverPunctuationSurroundsIt() {
        let layout = Self.layout("R.A.B. left", words: ["R.A.B.", "left"])
        #expect(layout.alignedTokens(in: "RAB left")?.map(\.text) == ["RAB", "left"])
        #expect(layout.alignedTokens(in: "R. A. B. LEFT")?.map(\.text) == ["R. A. B", "LEFT"])
    }

    @Test func exactMatchIsUnchangedByAlignment() {
        let layout = Self.layout("Hello there.", words: ["Hello", "there"])
        #expect(layout.alignedTokens(in: "Hello  there.\n")?.map(\.text) == ["Hello", "there"])
    }

    @Test func lettersThatReallyDifferGiveNoTokensNeverAWrongWord() {
        let layout = Self.layout("Hello there.", words: ["Hello", "there"])
        // same number of letters, one different: refused
        #expect(layout.alignedTokens(in: "Hullo there") == nil)
        // a word added or dropped: refused
        #expect(layout.alignedTokens(in: "Hello out there") == nil)
        #expect(layout.alignedTokens(in: "Hello") == nil)
        // nothing to speak: refused
        #expect(layout.alignedTokens(in: "") == nil)
        // and the guard agrees these are not annotations, so production never reaches the refusal
        #expect(!ProsodyGuard.isValidAnnotation(original: "Hello there.", enriched: "<speak>Hullo there</speak>"))
    }

    @Test func aChapterWordWithNoSpokenLettersIsAnEmptyTokenInPlaceNotAShift() {
        // a symbol-only chapter word the speech text dropped: the words around it keep their places
        let layout = Self.layout("a ? b", words: ["a", "?", "b"])
        let tokens = layout.alignedTokens(in: "a b")
        #expect(tokens?.map(\.text) == ["a", "", "b"])
        #expect(tokens?.map(\.id) == [0, 1, 2])
    }

    @Test func spansOutsideTheTextGiveNoTokensAndNoTrap() {
        let layout = WordLayout(text: "Hi there", spans: [0..<2, 3..<99])
        #expect(layout.alignedTokens(in: "Hi, there") == nil)
    }
}
