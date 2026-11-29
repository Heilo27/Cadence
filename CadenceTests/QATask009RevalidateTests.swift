import Testing
import Foundation
@testable import Cadence

// TASK-009 re-verify (Worf, 7a3c5dc). Expected values are literals measured or reasoned before the run;
// each test names the change that turns it red.

// MARK: - Real-book agreement (chunker vs HD aligner)

/// The seven "Second Time" epubs, read-only. Absent (CI, another machine) -> the real-book test is skipped, not passed.
enum BookCorpus {
    static let expectedBookCount = 7
    static let expectedChapterCount = 308

    static let dir: URL? = {
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent("Documents/Development/Playwrite/the-second-time/final/epub")
    }()

    static func epubs(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "epub" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static let epubs: [URL] = dir.map { epubs(in: $0) } ?? []
    static let present = !epubs.isEmpty
}

struct BookCorpusTests {
    @Test func aMissingFolderIsAnEmptyCorpusNotAFailure() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-corpus-\(UUID().uuidString)")
        #expect(BookCorpus.epubs(in: missing).isEmpty)
    }

    @Test func onlyEpubsAreListedInNameOrder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corpus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["b.epub", "notes.txt", "a.epub"] { try Data().write(to: dir.appendingPathComponent(name)) }
        #expect(BookCorpus.epubs(in: dir).map(\.lastPathComponent) == ["a.epub", "b.epub"])
    }
}

/// Gap-by-gap comparison, by character position (not by the chunker's token bookkeeping), of "the chunker cuts
/// here" against "the aligner weights this gap as a sentence end (1.5)".
struct AgreementCount {
    var gaps = 0
    var bothEnd = 0
    var alignerOnly: [String: Int] = [:]   // aligner pauses 1.5, chunker joins
    var chunkerOnly: [String: Int] = [:]   // chunker cuts, aligner weight < 1.5
    var samples: [String: [String]] = [:]
}

@MainActor
enum AgreementProbe {
    static func kind(of gap: Substring) -> String {
        if gap.contains("\u{2026}") || gap.contains("..") { return "ellipsis" }
        if gap.contains(".") { return "period" }
        if gap.contains("?") || gap.contains("!") { return "terminal" }
        return "other"
    }

    static func measure(text: String, into c: inout AgreementCount) {
        let tokens = Tokenizer.tokenize(text)
        guard tokens.count > 1 else { return }
        var chunkerEnd = Set<Int>()
        var cursor = text.startIndex
        var tok = 0
        for s in SentenceChunker.sentences(text: text, tokens: tokens, from: 0).dropLast() {
            let t = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let r = text.range(of: t, options: .literal, range: cursor..<text.endIndex) else { continue }
            cursor = r.upperBound
            while tok + 1 < tokens.count, tokens[tok + 1].range.upperBound <= r.upperBound { tok += 1 }
            if tokens[tok].range.upperBound <= r.upperBound { chunkerEnd.insert(tok) }
        }
        for i in 0..<(tokens.count - 1) {
            let gap = text[tokens[i].range.upperBound..<tokens[i + 1].range.lowerBound]
            let a = TimedToken.pauseWeight(forGap: gap, before: tokens[i].text, after: tokens[i + 1].text) >= 1.5
            let k = chunkerEnd.contains(i)
            c.gaps += 1
            if a && k { c.bothEnd += 1; continue }
            if a == k { continue }
            let label = kind(of: gap) + (tokens[i + 1].text.first?.isNumber == true ? "+digitNext" : "")
            if a { c.alignerOnly[label, default: 0] += 1 } else { c.chunkerOnly[label, default: 0] += 1 }
            let key = (a ? "A:" : "C:") + label
            if c.samples[key, default: []].count < 4 {
                c.samples[key, default: []].append("\(tokens[i].text)\(gap.debugDescription)\(tokens[i + 1].text)")
            }
        }
    }
}

@MainActor
struct QATask009RealBookAgreementTests {

    // OC-T9R-AGREE. given: every chapter of seven real novels. when: the chunker cuts sentences and the aligner
    // weights every gap. then: no period-driven digit gap is cut by one and joined by the other (the real corpus holds
    // exactly one such gap, in Order of the Phoenix, which the old aligner rule split). Red if: the aligner (or
    // the chunker) goes back to `isAbbreviationPeriod` for a period before a digit (book 5: 1 gap, measured).
    // The comparison is not vacuous: tens of thousands of gaps are checked and thousands are sentence ends in both.
    @Test(.enabled(if: BookCorpus.present), arguments: BookCorpus.epubs)
    func chunkerAndAlignerAgreeOnPeriodsBeforeDigitsInARealBook(url: URL) throws {
        var c = AgreementCount()
        for chapter in try EPUBParser.parse(url: url).chapters { AgreementProbe.measure(text: chapter.plainText, into: &c) }
        #expect(c.gaps > 50_000, "\(url.lastPathComponent): only \(c.gaps) gaps compared")
        #expect(c.bothEnd > 3_000, "\(url.lastPathComponent): only \(c.bothEnd) shared sentence ends")
        #expect(c.alignerOnly["period+digitNext"] == nil,
                "aligner pauses, chunker joins, before a digit: \(c.samples["A:period+digitNext"] ?? [])")
        #expect(c.chunkerOnly["period+digitNext"] == nil,
                "chunker cuts, aligner joins, before a digit: \(c.samples["C:period+digitNext"] ?? [])")
    }
}

// MARK: - D2 re-attack: the narrowed rule, as built

@MainActor
struct QATask009D2ReattackTests {

    private func chunkerSentences(_ text: String) -> [String] {
        SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: 0)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    private func alignerEnds(_ text: String) -> Int {
        let t = Tokenizer.tokenize(text)
        return t.indices.dropLast().filter { i in
            TimedToken.pauseWeight(forGap: text[t[i].range.upperBound..<t[i + 1].range.lowerBound],
                                   before: t[i].text, after: t[i + 1].text) >= 1.5
        }.count
    }

    // OC-T9R-D2a. given: the answer "no." in every spelling of the closer / spacing, then a digit. then: two
    // sentences in the chunker and one aligner end, both agreeing. Red if: `isAnswerNo` stops seeing through the quote
    // closer, the spacing or the newline, or the aligner stops asking `periodContinues`.
    @Test(arguments: [
        "He said no. 4 men left.",
        "He said \"no.\" 4 men left.",
        "He said \u{201C}no.\u{201D} 4 men left.",
        "He said no.  4 men left.",
        "He said no.\n4 men left.",
        "Room no. 4 men left.",   // accepted trade-off: a lowercase "no." splits even as an abbreviation
    ])
    func theAnswerNoBeforeADigitEndsTheSentenceInBothPlaces(text: String) {
        #expect(chunkerSentences(text).count == 2, "\(chunkerSentences(text))")
        #expect(alignerEnds(text) == 1)
    }

    // OC-T9R-D2b. given: a period before a digit that is NOT the lowercase answer "no" (capital No / NO, a year, a
    // listed abbreviation). then: one sentence in the chunker and no aligner end. Red if: the exception widens to
    // "No."/"NO." or to any word (the digit rule inverted).
    @Test(arguments: [
        "He said No. 4 men left.",
        "NO. 4 men left.",
        "In 1990. 4 men left.",
        "See fig. 4 men left.",
    ])
    func aPeriodBeforeADigitThatIsNotTheAnswerNoJoins(text: String) {
        #expect(chunkerSentences(text).count == 1, "\(chunkerSentences(text))")
        #expect(alignerEnds(text) == 0)
    }

    // OC-T9R-D2c. DOCUMENTED, not endorsed: an ellipsis before a digit. The chunker joins ("He waited... 4 men left."
    // is one sentence) and the aligner still weights the ellipsis 1.5, an inside-the-sentence pause exactly as it does
    // before a lowercase word (855 such gaps in Order of the Phoenix). Zero ellipsis-before-digit gaps exist in the
    // seven books. Red if: the chunker starts cutting at an ellipsis before a digit, or the aligner stops pausing there
    // (either is a behaviour change that must come with an FRD edit).
    @Test(arguments: ["He waited... 4 men left.", "He waited\u{2026} 4 men left."])
    func anEllipsisBeforeADigitIsOneSentenceWithAnInternalPause(text: String) {
        #expect(chunkerSentences(text).count == 1)
        #expect(alignerEnds(text) == 1)
    }
}
