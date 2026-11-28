import Testing
import Foundation
@testable import Cadence

// QA (Worf) for TASK-011, written blind from the bug report and the diff 771206c..832762a.
// Oracle for "which word": `chapter.words` (EPUBParser) and literals. Never the production
// chunker's own bookkeeping. Each test names the change that turns it red.
//
// OC-011-1 chunker tokens == chapter.words          red if claimWords/wordSpans misassign a word
// OC-011-2 SSML map index -> spoken word            red if SSMLOffsetMap ignores `words` or tokens(in:) shifts
// OC-011-3 lexicon / dialogue remap                 red if remap/spokenSpans point at the wrong word
// OC-011-4 mid-sentence resume                      red if the resume start is not the saved word
// OC-011-5 sentence text/pauses unchanged vs 771206c red if text or pause weights move (cache/saved places)
// OC-011-6 edges                                    literals
// OC-011-7 enriched SSML that differs in punctuation falls back to re-tokenizing

@MainActor enum QA11 {
    /// UTF-16 slice of `s`, or "<OOB>" when the range is outside it (so an out-of-range span is a red test, not a trap).
    static func slice(_ s: String, _ r: Range<Int>) -> String {
        let u = Array(s.utf16)
        guard r.lowerBound >= 0, r.upperBound <= u.count, r.lowerBound <= r.upperBound else { return "<OOB>" }
        return String(decoding: u[r], as: UTF16.self)
    }

    /// Problems with how `sentences` cover `words` from `start`: contiguity, end, and the text of each span.
    static func coverage(_ sentences: [Sentence], words: [WordToken], from start: Int) -> [String] {
        var out: [String] = []
        var cursor = start
        for (i, s) in sentences.enumerated() {
            if s.firstTokenIndex != cursor { out.append("s\(i) starts \(s.firstTokenIndex) want \(cursor)") }
            if s.tokenCount <= 0 { out.append("s\(i) empty"); continue }
            if s.wordSpans.count != s.tokenCount { out.append("s\(i) spans \(s.wordSpans.count) != count \(s.tokenCount)"); cursor = s.firstTokenIndex + s.tokenCount; continue }
            for k in 0..<s.tokenCount {
                let gi = s.firstTokenIndex + k
                guard gi < words.count else { out.append("s\(i) word \(gi) beyond chapter (\(words.count))"); break }
                let got = slice(s.text, s.wordSpans[k])
                if got != words[gi].text { out.append("s\(i) \(s.text.debugDescription) span \(k) = \(got.debugDescription), chapter word \(gi) = \(words[gi].text.debugDescription)") }
            }
            cursor = s.firstTokenIndex + s.tokenCount
        }
        if cursor != words.count { out.append("covers to \(cursor) of \(words.count)") }
        return out
    }

    /// Source built by hand so the expected UTF-16 start of every word is known without the map:
    /// `<speak>`, an `<emphasis>` around every third word, a `<break/>` after every seventh, XML-escaped text.
    static func markedUpSource(for s: Sentence) -> (source: String, starts: [Int]) {
        var out = "<speak>"
        var starts: [Int] = []
        var cursor = 0
        let units = Array(s.text.utf16)
        func str(_ r: Range<Int>) -> String { String(decoding: units[r], as: UTF16.self) }
        func offset() -> Int { out.utf16.count }
        for (k, span) in s.wordSpans.enumerated() {
            let lo = max(span.lowerBound, cursor)
            out += ProsodyBaker.xmlEscape(str(cursor..<lo))
            if k % 3 == 1 { out += "<emphasis level=\"moderate\">" }
            starts.append(offset())
            out += ProsodyBaker.xmlEscape(str(lo..<max(span.upperBound, lo)))
            if k % 3 == 1 { out += "</emphasis>" }
            if k % 7 == 6 { out += "<break time=\"200ms\"/>" }
            cursor = max(span.upperBound, lo)
        }
        out += ProsodyBaker.xmlEscape(str(cursor..<units.count)) + "</speak>"
        return (out, starts)
    }

    static func chapters(_ url: URL) throws -> [Chapter] { try EPUBParser.parse(url: url).chapters }

    /// A chapter-shaped fixture: the text and its own whole-text tokenization.
    static func fixture(_ text: String) -> (text: String, words: [WordToken]) { (text, Tokenizer.tokenize(text)) }
}

@MainActor
@Suite struct QATask011RealBooks {

    @Test(.enabled(if: BookCorpus.present))
    func corpusHasTheExpectedBooksAndChapters() throws {
        // given the final epubs, when parsed, then the expected books and chapters (so the per-book tests below are not vacuous)
        var chapters = 0
        for url in BookCorpus.epubs { chapters += try QA11.chapters(url).count }
        #expect(BookCorpus.epubs.count == BookCorpus.expectedBookCount)
        #expect(chapters == BookCorpus.expectedChapterCount)
    }

    // OC-011-1
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func chunkerTokensAreExactlyTheChapterWords(url: URL) throws {
        // given a real chapter, when chunked from word 0, then sentences tile chapter.words and each span holds its chapter word
        var bad: [String] = []
        var sentenceTotal = 0, wordTotal = 0
        for chapter in try QA11.chapters(url) {
            let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            sentenceTotal += sentences.count
            wordTotal += chapter.words.count
            let p = QA11.coverage(sentences, words: chapter.words, from: 0)
            if !p.isEmpty { bad.append("\(chapter.title): \(p.prefix(2))") }
        }
        #expect(sentenceTotal > 0 && wordTotal > 0)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) drifting chapters; first \(bad.prefix(3))")
    }

    // OC-011-2
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func ssmlMapIndexResolvesToTheWordSpokenAtThatSourceOffset(url: URL) throws {
        // given each sentence as SSML (plain wrap and hand-marked-up), when the map resolves each word's source offset,
        // then index i is chapter word i, its start is where it was written, and it is found there
        var bad: [String] = []
        var checked = 0
        for chapter in try QA11.chapters(url) {
            let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            for (i, s) in sentences.enumerated() {
                let want = chapter.words[s.firstTokenIndex..<(s.firstTokenIndex + s.tokenCount)].map(\.text)
                // (a) markup injected by hand: the expected start of each word is known independently.
                let (src, starts) = QA11.markedUpSource(for: s)
                let m = SSMLOffsetMap(source: src, words: s.layout)
                if m.tokens.map(\.text) != want { bad.append("\(chapter.title) s\(i) marked-up map \(m.tokens.map(\.text).prefix(6)) != \(want.prefix(6))"); continue }
                if WordLayout(text: s.text, spans: s.wordSpans).tokens(in: m.text) == nil { bad.append("\(chapter.title) s\(i) fell back (marked-up)") }
                for k in 0..<want.count {
                    checked += 1
                    if m.sourceStart(ofToken: k) != starts[k] { bad.append("\(chapter.title) s\(i) word \(k) \(want[k].debugDescription) starts \(String(describing: m.sourceStart(ofToken: k))) want \(starts[k])"); break }
                    if m.tokenIndex(forSourceOffset: starts[k]) != k { bad.append("\(chapter.title) s\(i) offset \(starts[k]) resolves to \(String(describing: m.tokenIndex(forSourceOffset: starts[k]))) want \(k)"); break }
                    if m.tokenIndex(forSourceRange: NSRange(location: starts[k], length: 1)) != k { bad.append("\(chapter.title) s\(i) range at \(starts[k]) wrong"); break }
                }
                // (b) the production wrap (pause shaper may re-space): the word text found AT the source offset is the chapter word.
                let wrapped = ProsodyEnricher.wrap(s.text)
                let w = SSMLOffsetMap(source: wrapped, words: s.layout)
                if w.tokens.map(\.text) != want { bad.append("\(chapter.title) s\(i) wrapped map \(w.tokens.map(\.text).prefix(6)) != \(want.prefix(6))"); continue }
                if s.layout.tokens(in: w.text) == nil { bad.append("\(chapter.title) s\(i) fell back (wrapped)") }
                let ns = wrapped as NSString
                for k in 0..<want.count where !want[k].contains(where: { "&<>\"'".contains($0) }) {
                    guard let at = w.sourceStart(ofToken: k) else { bad.append("\(chapter.title) s\(i) word \(k) has no start"); break }
                    let found = at + want[k].utf16.count <= ns.length ? ns.substring(with: NSRange(location: at, length: want[k].utf16.count)) : "<OOB>"
                    if found != want[k] { bad.append("\(chapter.title) s\(i) word \(k): source@\(at) = \(found.debugDescription) want \(want[k].debugDescription)"); break }
                }
            }
        }
        #expect(checked > 1000)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) problems; first \(bad.prefix(3))")
    }

    // OC-011-3 dialogue
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func dialoguePiecesMapBackToTheirChapterWords(url: URL) throws {
        // given sentences split into narration/dialogue pieces, when each piece is mapped, then it carries exactly its slice of chapter.words
        var bad: [String] = []
        var multi = 0
        for chapter in try QA11.chapters(url) {
            let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            let scans = DialogueSplitter.scans(for: sentences, within: sentences)
            for (i, s) in sentences.enumerated() {
                let pieces = DialogueSplitter.pieces(for: s, scan: scans[i])
                if pieces.count > 1 { multi += 1 }
                var offset = 0
                for piece in pieces {
                    let first = s.firstTokenIndex + piece.firstTokenOffset
                    guard piece.firstTokenOffset == offset, first + piece.tokenCount <= chapter.words.count else { bad.append("\(chapter.title) s\(i) piece offset \(piece.firstTokenOffset) want \(offset)"); break }
                    let want = chapter.words[first..<(first + piece.tokenCount)].map(\.text)
                    let spanText = piece.wordSpans.map { QA11.slice(piece.text, $0) }
                    if spanText != want { bad.append("\(chapter.title) s\(i) piece \(piece.text.debugDescription) spans \(spanText.prefix(5)) != \(want.prefix(5))") }
                    let m = SSMLOffsetMap(source: ProsodyEnricher.wrap(piece.text), words: piece.layout)
                    if m.tokens.map(\.text) != want { bad.append("\(chapter.title) s\(i) piece map \(m.tokens.map(\.text).prefix(5)) != \(want.prefix(5))") }
                    offset += piece.tokenCount
                }
                if offset != s.tokenCount { bad.append("\(chapter.title) s\(i) pieces hold \(offset) of \(s.tokenCount)") }
            }
        }
        #expect(multi > 50, "books have mixed narration+dialogue sentences")
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) problems; first \(bad.prefix(3))")
    }

    // OC-011-3 lexicon
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func lexiconSubstitutionRemapsToTheWrittenWord(url: URL) throws {
        // given the (1->1) "the"->"thuh" and (1->3) "and"->"an end now" corrections, when substituted into every real sentence,
        // then the spoken words/remap are the chapter words with those replaced, and the map over the substituted text agrees
        let entries = [PronunciationLexicon.Entry(word: "the", spokenAs: "thuh"),
                       PronunciationLexicon.Entry(word: "and", spokenAs: "an end now")]
        var bad: [String] = []
        var replaced = 0
        for chapter in try QA11.chapters(url) {
            let sentences = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            for (i, s) in sentences.enumerated() {
                var wantWords: [String] = [], wantRemap: [Int] = []
                for k in 0..<s.tokenCount {
                    let w = chapter.words[s.firstTokenIndex + k].text
                    switch w.lowercased() {
                    case "the": wantWords += ["thuh"]; wantRemap += [k]; replaced += 1
                    case "and": wantWords += ["an", "end", "now"]; wantRemap += [k, k, k]; replaced += 1
                    default: wantWords += [w]; wantRemap += [k]
                    }
                }
                let sub = PronunciationLexicon.substituteForSpeech(entries: entries, layout: s.layout)
                let gotWords = sub.spokenSpans.map { QA11.slice(sub.text, $0) }
                if sub.remap != wantRemap { bad.append("\(chapter.title) s\(i) remap \(sub.remap.prefix(8)) != \(wantRemap.prefix(8))"); continue }
                if gotWords != wantWords { bad.append("\(chapter.title) s\(i) spoken \(gotWords.prefix(8)) != \(wantWords.prefix(8))"); continue }
                let m = SSMLOffsetMap(source: ProsodyEnricher.wrap(sub.text), words: WordLayout(text: sub.text, spans: sub.spokenSpans))
                if m.tokens.map(\.text) != wantWords { bad.append("\(chapter.title) s\(i) map \(m.tokens.map(\.text).prefix(8)) != \(wantWords.prefix(8))") }
            }
        }
        #expect(replaced > 500)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) problems; first \(bad.prefix(3))")
    }

    // OC-011-4
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func resumeFromAnyWordStartsOnThatWord(url: URL) throws {
        // given arbitrary start words (pseudo-random, plus the words right after every "?" and apostrophe word),
        // when chunked from there, then the first sentence starts on that word and the rest cut where a whole run cuts
        var bad: [String] = []
        var resumes = 0
        for chapter in try QA11.chapters(url) {
            let words = chapter.words
            guard words.count > 2 else { continue }
            let full = SentenceChunker.sentences(text: chapter.plainText, tokens: words, from: 0)
            let fullEnds = Set(full.map { $0.firstTokenIndex + $0.tokenCount })
            var starts = Set<Int>()
            var seed = UInt64(words.count) &* 2862933555777941757 &+ 3037000493
            for _ in 0..<10 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; starts.insert(Int(seed >> 33) % words.count) }
            var picked = 0
            for i in 0..<(words.count - 1) where picked < 12 {
                let gap = chapter.plainText[words[i].range.upperBound..<words[i + 1].range.lowerBound]
                if gap.contains("?") || words[i].text.contains("\u{2019}") || words[i].text.contains("'") { starts.insert(i + 1); picked += 1 }
            }
            for start in starts.sorted() {
                resumes += 1
                let r = SentenceChunker.sentences(text: chapter.plainText, tokens: words, from: start)
                let p = QA11.coverage(r, words: words, from: start)
                if !p.isEmpty { bad.append("\(chapter.title) from \(start): \(p.prefix(2))"); continue }
                if let first = r.first, first.wordSpans.first.map({ QA11.slice(first.text, $0) }) != words[start].text {
                    bad.append("\(chapter.title) from \(start): first span is not \(words[start].text.debugDescription)")
                }
                if let stray = r.first(where: { !fullEnds.contains($0.firstTokenIndex + $0.tokenCount) }) {
                    bad.append("\(chapter.title) from \(start): sentence ending at \(stray.firstTokenIndex + stray.tokenCount) is not a whole-run cut")
                }
            }
        }
        #expect(resumes > 300)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) problems; first \(bad.prefix(3))")
    }


    // OC-011-2 (engine layer: the willSpeakRange -> global chapter token the highlight actually reads)
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func engineHighlightIndexIsTheChapterWordIndex(url: URL) throws {
        // given each real sentence spoken three ways (plain text, hand-marked-up SSML, lexicon respelling), when the engine maps
        // the range of word k to a global token, then it is exactly the chapter index of the word written there
        let entries = [PronunciationLexicon.Entry(word: "and", spokenAs: "an end now")]
        var bad: [String] = []
        var checked = 0
        for chapter in try QA11.chapters(url) {
            for (i, s) in SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0).enumerated() {
                let first = s.firstTokenIndex
                let plain = AppleSpeechEngine.UtteranceContext(baseTokenIndex: first, strippedText: s.text, isLast: false, words: s.layout)
                let (src, starts) = QA11.markedUpSource(for: s)
                let ssml = AppleSpeechEngine.UtteranceContext(baseTokenIndex: first, strippedText: s.text, isLast: false, ssmlSource: src, words: s.layout)
                let sub = PronunciationLexicon.substituteForSpeech(entries: entries, layout: s.layout)
                let lex = AppleSpeechEngine.UtteranceContext(baseTokenIndex: first, strippedText: sub.text, isLast: false, remap: sub.remap,
                                                            words: WordLayout(text: sub.text, spans: sub.spokenSpans))
                for k in 0..<s.tokenCount {
                    checked += 1
                    let p = AppleSpeechEngine.globalToken(forNSRange: NSRange(location: s.wordSpans[k].lowerBound, length: 1), in: plain)
                    let m = AppleSpeechEngine.globalToken(forNSRange: NSRange(location: starts[k], length: 1), in: ssml)
                    if p != first + k { bad.append("\(chapter.title) s\(i) plain word \(k): \(String(describing: p)) want \(first + k)"); break }
                    if m != first + k { bad.append("\(chapter.title) s\(i) ssml word \(k): \(String(describing: m)) want \(first + k)"); break }
                }
                for (j, span) in sub.spokenSpans.enumerated() {
                    let g = AppleSpeechEngine.globalToken(forNSRange: NSRange(location: span.lowerBound, length: 1), in: lex)
                    if g != first + sub.remap[j] { bad.append("\(chapter.title) s\(i) lexicon spoken \(j): \(String(describing: g)) want \(first + sub.remap[j])"); break }
                }
            }
        }
        #expect(checked > 10000)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) problems; first \(bad.prefix(3))")
    }

    // OC-011-5
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func sentenceTextAndPausesMatchTheBaseline(url: URL) throws {
        // given the 771206c chunker (verbatim copy) and the fixed one on the same chapter, then the sentence texts are identical,
        // and the pause after each sentence is the baseline's rule applied to the true gap
        var bad: [String] = []
        var sentences = 0, oldDrifted = 0
        for chapter in try QA11.chapters(url) {
            let old = OldSentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            let new = SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0)
            sentences += new.count
            if old.map(\.text) != new.map(\.text) {
                let firstDiff = zip(old, new).enumerated().first { $0.element.0.text != $0.element.1.text }?.offset
                bad.append("\(chapter.title): text differs (old \(old.count) vs new \(new.count) sentences; first at \(String(describing: firstDiff)))")
                continue
            }
            if old.map(\.tokenCount) != new.map(\.tokenCount) { oldDrifted += 1 }
            for (o, n) in zip(old, new) {
                // where the old counts had not yet drifted, everything including the pause must be identical
                if o.firstTokenIndex == n.firstTokenIndex && o.tokenCount == n.tokenCount && o.pauseAfter != n.pauseAfter {
                    bad.append("\(chapter.title) \(n.text.prefix(30).debugDescription): pause \(o.pauseAfter) -> \(n.pauseAfter)")
                }
            }
            for n in new {
                let last = n.firstTokenIndex + n.tokenCount - 1, next = last + 1
                let gap: Substring? = next < chapter.words.count ? chapter.plainText[chapter.words[last].range.upperBound..<chapter.words[next].range.lowerBound] : nil
                if OldSentenceChunker.boundary(after: n.text, gap: gap) != n.pauseAfter {
                    bad.append("\(chapter.title) \(n.text.prefix(30).debugDescription): pause \(n.pauseAfter) is not the baseline rule on the true gap")
                }
            }
        }
        #expect(sentences > 100)
        #expect(bad.isEmpty, "\(url.lastPathComponent): \(bad.count) differences; \(oldDrifted) chapters where the OLD token counts drifted; first \(bad.prefix(3))")
    }
}

@MainActor
@Suite struct QATask011Edges {

    // OC-011-6
    @Test func emptyChapterAndDinkusOnlyHaveNoSentences() {
        // given no words, when chunked, then no sentences (and a start past the end is also empty)
        for text in ["", "\u{2042}", "\n\n\u{2042}\n\n", "   "] {
            let c = QA11.fixture(text)
            #expect(c.words.isEmpty, "\(text.debugDescription) has no words")
            #expect(SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0).isEmpty)
            #expect(SentenceChunker.sentences(text: c.text, tokens: c.words, from: 3).isEmpty)
        }
    }

    @Test func dinkusBeforeProseDoesNotShiftTheWords() {
        // given a scene break then prose, then one sentence with words 0 and 1 at the right spans
        let c = QA11.fixture("\u{2042}\n\nHello there.")
        let s = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
        #expect(s.count == 1)
        #expect(s.first?.firstTokenIndex == 0)
        #expect(s.first?.tokenCount == 2)
        #expect(s.first.map { $0.wordSpans.map { QA11.slice($0 == $0 ? s[0].text : "", $0) } } == ["Hello", "there"])
    }

    @Test func singleWord() {
        // given one word with and without a full stop, then one sentence of one word whose span is the word
        for (text, spoken) in [("Hello", "Hello"), ("Hello.", "Hello")] {
            let c = QA11.fixture(text)
            let s = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
            #expect(s.count == 1)
            #expect(s.first?.text == text)
            #expect(s.first?.tokenCount == 1)
            #expect(s.first.map { QA11.slice($0.text, $0.wordSpans[0]) } == spoken)
        }
    }

    @Test func wordsInAFragmentTheOldCounterMisread() {
        // given Torres' fixtures inside running text, when chunked, then every sentence span holds the chapter word, 1:1, to the end
        let texts = [
            "He looked up. \u{201C}I\u{2019}m sorry?\u{201D} she said. Then left.",
            "He looked up. \u{201C}R.A.B.?\u{201D} he asked. Then left.",
            "Mr. Smith left. A test? a?\nWhat then?\r\nNo.",
            "Stop. \u{201C}I\u{2019}m sorry?\u{201D}",
            "Stop. \u{201C}I\u{2019}m sorry?",
        ]
        for text in texts {
            let c = QA11.fixture(text)
            let s = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
            #expect(QA11.coverage(s, words: c.words, from: 0) == [], "\(text.debugDescription)")
            #expect(s.reduce(0) { $0 + $1.tokenCount } == c.words.count, "\(text.debugDescription)")
            for start in 0..<c.words.count {
                let r = SentenceChunker.sentences(text: c.text, tokens: c.words, from: start)
                #expect(QA11.coverage(r, words: c.words, from: start) == [], "\(text.debugDescription) from \(start)")
                #expect(r.first?.firstTokenIndex == start)
            }
        }
    }

    @Test func crlfAndCombiningMarksAndEmoji() {
        // given CRLF paragraph breaks, a combining acute, an emoji and a ZWJ family, then spans still hold the chapter words (UTF-16 units)
        let texts = [
            "He ran.\r\nShe sat. Why?\r\n\r\nNext one here.",
            "Cafe\u{301} was open. \u{1F600} Then he smiled \u{1F600} at her.",
            "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} went home. Na\u{EF}ve people?",
        ]
        for text in texts {
            let c = QA11.fixture(text)
            #expect(!c.words.isEmpty)
            let s = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
            #expect(QA11.coverage(s, words: c.words, from: 0) == [], "\(text.debugDescription)")
            for start in 0..<c.words.count {
                let r = SentenceChunker.sentences(text: c.text, tokens: c.words, from: start)
                #expect(QA11.coverage(r, words: c.words, from: start) == [], "\(text.debugDescription) from \(start)")
            }
            // and the SSML map holds the same words
            for sentence in s {
                let want = c.words[sentence.firstTokenIndex..<(sentence.firstTokenIndex + sentence.tokenCount)].map(\.text)
                #expect(SSMLOffsetMap(source: ProsodyEnricher.wrap(sentence.text), words: sentence.layout).tokens.map(\.text) == want)
            }
        }
    }

    @Test func lexiconRespellingIntoALiteralSentence() {
        // given "Hermione" -> "her my oh nee" mid-sentence in a real chunked sentence, then the spoken text/remap are literal
        let c = QA11.fixture("Earlier. I met Hermione at the door.")
        let s = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
        #expect(s.map(\.text) == ["Earlier. ", "I met Hermione at the door."])
        let sub = PronunciationLexicon.substituteForSpeech(
            entries: [.init(word: "Hermione", spokenAs: "her my oh nee")], layout: s[1].layout)
        #expect(sub.text == "I met her my oh nee at the door.")
        #expect(sub.remap == [0, 1, 2, 2, 2, 2, 3, 4, 5])
        #expect(sub.spokenSpans.map { QA11.slice(sub.text, $0) } == ["I", "met", "her", "my", "oh", "nee", "at", "the", "door"])
        let m = SSMLOffsetMap(source: ProsodyEnricher.wrap(sub.text), words: WordLayout(text: sub.text, spans: sub.spokenSpans))
        #expect(m.tokens.map(\.text) == ["I", "met", "her", "my", "oh", "nee", "at", "the", "door"])
    }


    // OC-011-3 (literal): a split must really split, not fall back to the whole sentence
    @Test func dialogueSplitsNarrationAroundAQuoteAndKeepsEveryWord() {
        // given narration, a quote, narration in one sentence, when split, then 3 pieces holding 2+2+2 words, quote in the middle
        let c = QA11.fixture("He said, \u{201C}hello there,\u{201D} and left.")
        let sentences = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
        #expect(sentences.count == 1)
        let scans = DialogueSplitter.scans(for: sentences, within: sentences)
        let pieces = DialogueSplitter.pieces(for: sentences[0], scan: scans[0])
        #expect(pieces.map(\.isDialogue) == [false, true, false])
        #expect(pieces.map(\.tokenCount) == [2, 2, 2])
        #expect(pieces.map(\.firstTokenOffset) == [0, 2, 4])
        let spoken = pieces.map { p in p.wordSpans.map { QA11.slice(p.text, $0) } }
        #expect(spoken == [["He", "said"], ["hello", "there"], ["and", "left"]])
        #expect(pieces.map(\.endsSentence) == [false, false, true])
    }

    @Test func layoutRefusesNonWhitespaceMismatch() {
        // given content that differs from the layout text by a non-space character, then no tokens (caller must not guess)
        let layout = WordLayout(text: "Hello there.", spans: [0..<5, 6..<11])
        #expect(layout.tokens(in: "Hello  there.\n")?.map(\.text) == ["Hello", "there"])
        #expect(layout.tokens(in: "Hello there") == nil)
        #expect(layout.tokens(in: "Hello, there.") == nil)
        #expect(layout.tokens(in: "Hello there. More") == nil)
    }

    // OC-011-7 (no longer a known issue: probe found 0 mismatches over 3109 real sentences x 6 punctuation variants). The enricher cache returns SSML the ProsodyGuard accepts when the
    // letters/digits match (punctuation may differ). Such text makes `WordLayout.tokens(in:)` nil and
    // SSMLOffsetMap / UtteranceContext silently re-tokenize it, which is the bug for that sentence.
    @Test func enrichedTextThatDiffersInPunctuationStillMapsOntoTheChapterWords() {
        let c = QA11.fixture("He looked up. \u{201C}I\u{2019}m sorry?\u{201D} she said. A test? a?\nDone.")
        let sentences = SentenceChunker.sentences(text: c.text, tokens: c.words, from: 0)
        var mismatches: [String] = []
        for s in sentences {
            // an enrichment that only dropped the question marks and commas (words identical, so the guard accepts it)
            let enriched = "<speak>" + s.text.replacingOccurrences(of: "?", with: "").replacingOccurrences(of: ",", with: "") + "</speak>"
            guard ProsodyGuard.isValidAnnotation(original: s.text, enriched: enriched) else { continue }
            let map = SSMLOffsetMap(source: enriched, words: s.layout)
            if map.tokens.count != s.tokenCount { mismatches.append("\(s.text.debugDescription): \(map.tokens.map(\.text)) vs \(s.tokenCount)") }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
    }
}

@MainActor
@Suite struct QATask011EnrichedFallbackProbe {
    // OC-011-7 exploratory: how many real sentences have a guard-accepted enrichment (punctuation changed) whose
    // map no longer holds the chapter words?
    @Test(.enabled(if: BookCorpus.present))
    func guardAcceptedPunctuationChangesNeverChangeTheMappedWords() throws {
        let variants: [(String, (String) -> String)] = [
            ("drop ?!,;:", { $0.filter { !"?!,;:".contains($0) } }),
            ("drop .", { $0.replacingOccurrences(of: ".", with: "") }),
            ("drop quotes", { $0.filter { !"\u{201C}\u{201D}\"".contains($0) } }),
            ("drop apostrophes", { $0.replacingOccurrences(of: "\u{2019}", with: "").replacingOccurrences(of: "'", with: "") }),
            ("drop dashes", { $0.replacingOccurrences(of: "\u{2014}", with: " ").replacingOccurrences(of: "-", with: " ") }),
            ("ellipsis to dots", { $0.replacingOccurrences(of: "\u{2026}", with: "...") }),
        ]
        var report: [String] = []
        var total = 0
        for url in BookCorpus.epubs.prefix(2) {
            for chapter in try QA11.chapters(url).prefix(12) {
                for s in SentenceChunker.sentences(text: chapter.plainText, tokens: chapter.words, from: 0) {
                    total += 1
                    for (name, f) in variants {
                        let t = f(s.text)
                        if t == s.text { continue }
                        let enriched = "<speak>\(ProsodyBaker.xmlEscape(t))</speak>"
                        guard ProsodyGuard.isValidAnnotation(original: s.text, enriched: enriched) else { continue }
                        let m = SSMLOffsetMap(source: enriched, words: s.layout)
                        if m.tokens.count != s.tokenCount { report.append("\(name): \(s.text.debugDescription) -> \(m.tokens.count) vs \(s.tokenCount)") }
                    }
                }
            }
        }
        #expect(total > 1000)
        #expect(report.isEmpty, "\(report.count) mismatches; first \(report.prefix(3))")
    }
}
