import Testing
import Foundation
@testable import Cadence

/// Rule 9 guard (TASK-009): the chunker (where sentences are cut) and the HD aligner (which gaps it
/// weights as a sentence end) must reach the same answer on the same text, or the highlight drifts.
@MainActor
struct SentenceEndAgreementTests {

    /// Token indices after which the chunker ends a sentence (the last sentence's end is not a cut).
    private func chunkerEnds(_ text: String) -> [Int] {
        let tokens = Tokenizer.tokenize(text)
        let sentences = SentenceChunker.sentences(text: text, tokens: tokens, from: 0)
        return sentences.dropLast().map { $0.firstTokenIndex + $0.tokenCount - 1 }
    }

    /// Token indices after which the aligner weights the gap as a sentence end (1.5).
    private func alignerEnds(_ text: String) -> [Int] {
        let t = Tokenizer.tokenize(text)
        return t.indices.dropLast().filter { i in
            TimedToken.pauseWeight(forGap: text[t[i].range.upperBound..<t[i + 1].range.lowerBound],
                                   before: t[i].text, after: t[i + 1].text) >= 1.5
        }
    }

    /// Red if: the aligner (or the chunker) keeps its own period rule instead of asking `SentenceBoundary`.
    @Test(arguments: [
        ("On Oct. 4 he left home.", 1),
        ("On Dec. 25 it snowed.", 1),
        ("He was born ca. 1850 in Ohio.", 1),
        ("Take U.S. 40 west to the river.", 1),
        ("Prop. 8 passed by a narrow margin.", 1),
        ("Turn to Chap. 4 now.", 1),
        ("It weighs approx. 5 pounds.", 1),
        ("It happened Sept. 11 of that year.", 1),
        ("Packed Jan. 1 and gone by noon.", 1),
        ("Do Ex. 4 for homework.", 1),
        ("She counted them. 4 men were there.", 1),
        ("He said no. 4 men left.", 2),
        ("They live at No. 4 Privet Drive.", 1),
        ("They live in house no. 4 on the hill.", 2),
        ("Mr. Smith left. He ran.", 2),
    ] as [(String, Int)])
    func alignerAndChunkerAgree(text: String, sentenceCount: Int) {
        #expect(chunkerEnds(text) == alignerEnds(text), "\(text)")
        #expect(chunkerEnds(text).count + 1 == sentenceCount, "\(text)")
    }
}
