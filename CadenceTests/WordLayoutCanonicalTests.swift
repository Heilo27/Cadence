import Testing
import Foundation
@testable import Cadence

/// The alignment key is the guard's equivalence and no looser: canonically equivalent text aligns,
/// a different letter does not (an accent is part of the letter).
@Suite struct WordLayoutCanonicalTests {
    private func layout(_ text: String, _ words: [String]) -> WordLayout {
        var cursor = text.startIndex
        let spans: [Range<Int>] = words.map { word in
            let r = text.range(of: word, range: cursor..<text.endIndex)!
            cursor = r.upperBound
            let ns = NSRange(r, in: text)
            return ns.location..<(ns.location + ns.length)
        }
        return WordLayout(text: text, spans: spans)
    }

    @Test func accentIsNotDroppedOrAdded() {
        let accented = layout("caf\u{00E9} open", ["caf\u{00E9}", "open"])
        #expect(accented.alignedTokens(in: "cafe open") == nil)
        #expect(accented.alignedTokens(in: "cafe\u{0301} open")?.count == 2)
        let plain = layout("cafe open", ["cafe", "open"])
        #expect(plain.alignedTokens(in: "caf\u{00E9} open") == nil)
        #expect(plain.alignedTokens(in: "cafe\u{0301} open") == nil)
        let other = layout("caf\u{00E9} open", ["caf\u{00E9}", "open"])
        #expect(other.alignedTokens(in: "caf\u{00E8} open") == nil)
    }
}
