import Testing
import Foundation
@testable import Cadence

// TASK-011: word-highlight drift. Written from the bug report (Torres, drift-ios*.txt) before the fix.
// `chapter.words` is the one tokenization; a sentence's token range must be the chapter tokens that
// sit inside it, never a re-tokenization of the sentence text on its own.

/// What a chapter's sentences claim, compared with the chapter's own word list.
enum DriftProbe {
    /// Problems found chunking `text` from token `start`; empty means the cursor never left `chapter.words`.
    static func problems(text: String, from start: Int = 0) -> [String] {
        let words = Tokenizer.tokenize(text)
        guard start < words.count else { return [] }
        let sentences = SentenceChunker.sentences(text: text, tokens: words, from: start)
        var out: [String] = []
        var cursor = start
        for (i, s) in sentences.enumerated() {
            if s.firstTokenIndex != cursor { out.append("sentence \(i) starts at \(s.firstTokenIndex), expected \(cursor)") }
            cursor = s.firstTokenIndex + s.tokenCount
            guard s.tokenCount > 0, s.firstTokenIndex + s.tokenCount <= words.count else {
                out.append("sentence \(i) claims \(s.tokenCount) words from \(s.firstTokenIndex) of \(words.count)")
                continue
            }
            // The chapter words it claims must be found, in order, inside its own text.
            var from = s.text.startIndex
            for w in words[s.firstTokenIndex..<(s.firstTokenIndex + s.tokenCount)] {
                guard let r = s.text.range(of: w.text, range: from..<s.text.endIndex) else {
                    out.append("sentence \(i) \(s.text.debugDescription) lacks claimed word \(w.text.debugDescription)")
                    break
                }
                from = r.upperBound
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

    @Test(arguments: HighlightDriftTests.fixtures)
    func fixtureSentencesStayOnTheChapterWordList(text: String) {
        #expect(DriftProbe.problems(text: text) == [], "\(text.debugDescription)")
    }

    @Test func fixturesInsideLongerRunsStayOnTheChapterWordList() {
        let text = "He looked up. \u{201C}I\u{2019}m sorry?\u{201D} she said. \u{201C}R.A.B.?\u{201D} he asked.\n\nA test? a?\nDone."
        #expect(DriftProbe.problems(text: text) == [])
    }

    // Results used to depend on how the String was stored (native, bridged NSString, copied out of a larger one).
    @Test func storageDoesNotChangeTheCounts() {
        let base = "\u{201C}I\u{2019}m sorry?\u{201D} she said. A test? a?\nWhat R.A.B. meant.\n\n"
        let big = "Prefix words here. " + base + " Suffix words here."
        let lo = big.index(big.startIndex, offsetBy: "Prefix words here. ".count)
        let hi = big.index(lo, offsetBy: base.count)
        let variants: [String] = [
            base,
            NSString(string: base) as String,
            String(big[lo..<hi]),
            String(decoding: Array(base.utf8), as: UTF8.self),
        ]
        let counts = variants.map { v in
            SentenceChunker.sentences(text: v, tokens: Tokenizer.tokenize(v), from: 0).map(\.tokenCount)
        }
        #expect(counts.dropFirst().allSatisfy { $0 == counts[0] }, "\(counts)")
        for v in variants { #expect(DriftProbe.problems(text: v) == []) }
    }

    // Resume from the middle of a chapter: 13%, 50%, 87% of the words.
    @Test(arguments: [13, 50, 87])
    func resumeFromMidChapterStartsOnTheSavedWord(percent: Int) {
        let paragraph = "\u{201C}I\u{2019}m sorry?\u{201D} she said. \u{201C}R.A.B.?\u{201D} he asked. A test? Mr. Smith left. Done!\n\n"
        let text = String(repeating: paragraph, count: 40)
        let words = Tokenizer.tokenize(text)
        let start = words.count * percent / 100
        #expect(DriftProbe.problems(text: text, from: start) == [])
        let first = SentenceChunker.sentences(text: text, tokens: words, from: start).first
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
            let p = DriftProbe.problems(text: chapter.plainText)
            if !p.isEmpty { drifting.append("\(chapter.title): \(p.first ?? "")") }
        }
        #expect(chapters > 0)
        #expect(drifting.isEmpty, "\(url.lastPathComponent): \(drifting.count) of \(chapters) drift; first: \(drifting.prefix(3))")
    }
}
