import Testing
import AVFoundation
@testable import Cadence

/// `willSpeakRangeOfSpeechString` ranges of an SSML utterance index the SSML SOURCE (tags and
/// entities included), not `speechString`. The highlight must still land on the word spoken.
@Suite(.serialized)
@MainActor
struct SSMLHighlightMappingTests {

    /// A sentence with every kind of markup that sits before a word: entity, NBSP, curly
    /// quotes, mid-sentence emphasis and break.
    private let body = "Tom &amp; Jerry met Mr.\u{00A0}Smith, \u{201C}really\u{201D}, "
        + "<emphasis level=\"moderate\">truly</emphasis> at noon<break time=\"200ms\"/> today."
    private let words = ["Tom", "Jerry", "met", "Mr", "Smith", "really", "truly", "at", "noon", "today"]

    private func wrapped(pitch: String? = "-10%", rate: String? = "200%") -> String {
        SpeechTuning.voiced(ssml: "<speak>\(body)</speak>",
                            params: SpeechTuning.Params(prosodyPitch: pitch, prosodyRate: rate))
    }

    /// Where each word starts in `source`, found by searching the source itself (an oracle
    /// that does not use the code under test).
    private func sourceRanges(of words: [String], in source: String) -> [NSRange] {
        let ns = source as NSString
        var from = 0
        return words.map { w in
            let r = ns.range(of: w, options: [], range: NSRange(location: from, length: ns.length - from))
            from = r.location + r.length
            return r
        }
    }

    private func context(for source: String, base: Int = 100) -> AppleSpeechEngine.UtteranceContext {
        // `strippedText` here is deliberately NOT the source text: the real speechString has
        // different spacing around tags, and must not be what the offsets are read against.
        AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: base, strippedText: "Tom & Jerry met Mr. Smith, \u{201C}really\u{201D}, truly  at noon  today.",
            isLast: false, ssmlSource: source)
    }

    @Test(arguments: [(nil as String?, nil as String?), ("-10%", nil), ("-10%", "200%"), (nil, "150%")])
    func everyWordMapsToItself(pitch: String?, rate: String?) throws {
        let source = wrapped(pitch: pitch, rate: rate)
        let ctx = context(for: source)
        for (k, r) in sourceRanges(of: words, in: source).enumerated() {
            let global = try #require(AppleSpeechEngine.globalToken(forNSRange: r, in: ctx), "\(words[k])")
            #expect(global == 100 + k, "range \(r.location) for '\(words[k])' mapped to word \(global - 100)")
        }
    }

    @Test func rangeLandsOnTheSpokenWordNotAFewWordsAhead() throws {
        // The reported skew: with the pitch wrapper the first word's range starts at 29, which
        // read against the tag-free text pointed several words in.
        let source = wrapped(pitch: "-10%", rate: nil)
        let first = sourceRanges(of: ["Tom"], in: source)[0]
        #expect(first.location == 29)
        #expect(AppleSpeechEngine.globalToken(forNSRange: first, in: context(for: source)) == 100)
    }

    @Test func symbolsAndMarkupAnswerNoWord() {
        let source = wrapped()
        let map = SSMLOffsetMap(source: source)
        #expect(map.tokenIndex(forSourceOffset: 0) == nil)                       // inside <speak>
        let amp = (source as NSString).range(of: "&amp;").location
        #expect(map.tokenIndex(forSourceOffset: amp) == nil)
        #expect(map.tokenIndex(forSourceOffset: source.utf16.count + 5) == nil)
    }

    @Test func offsetMapReadsEntitiesNbspAndCurlyQuotes() {
        let map = SSMLOffsetMap(source: wrapped())
        #expect(map.tokens.map(\.text) == words)
        #expect(map.text.contains("Tom & Jerry"))
        #expect(map.text.contains("Mr.\u{00A0}Smith"))
        #expect(map.text.contains("\u{201C}really\u{201D}"))
    }

    @Test func remapStillAppliesOnTopOfTheSourceMap() throws {
        // A respelled word: two spoken tokens that stand for one written word.
        let source = "<speak>Dr Who</speak>"
        let ctx = AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: 10, strippedText: "Dr Who", isLast: false, remap: [0, 0], ssmlSource: source)
        let r = sourceRanges(of: ["Who"], in: source)[0]
        #expect(AppleSpeechEngine.globalToken(forNSRange: r, in: ctx) == 10)
    }

    // MARK: Real synthesizer (simulator)

    private final class RangeRecorder: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _ranges: [NSRange] = []
        private var _done = false
        var ranges: [NSRange] { lock.lock(); defer { lock.unlock() }; return _ranges }
        var done: Bool { lock.lock(); defer { lock.unlock() }; return _done }
        func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance u: AVSpeechUtterance) {
            lock.lock(); _ranges.append(r); lock.unlock()
        }
        func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
            lock.lock(); _done = true; lock.unlock()
        }
    }

    @Test(.realAudio) func realSynthesizerRangesMapToTheWordsSpoken() async throws {
        try #require(SpeechTuning.resolveVoice(for: .female) != nil, "no voice on this platform")
        let params = SpeechTuning.Params(prosodyPitch: "-10%", prosodyRate: "200%")
        let built = SpeechTuning.build(ssml: "<speak>\(body)</speak>", gender: .female,
                                       rateMultiplier: 2.0, params: params)
        let source = try #require(built.ssmlSource)
        let ctx = AppleSpeechEngine.UtteranceContext(
            baseTokenIndex: 0, strippedText: built.utterance.speechString, isLast: true, ssmlSource: source)

        let synth = AVSpeechSynthesizer()
        let rec = RangeRecorder()
        synth.delegate = rec
        synth.speak(built.utterance)
        for _ in 0..<150 where !rec.done { try? await Task.sleep(nanoseconds: 100_000_000) }
        synth.stopSpeaking(at: .immediate)

        let ranges = rec.ranges
        try #require(ranges.count >= 6, "synthesizer reported \(ranges.count) ranges")
        var seen = Set<Int>()
        let ns = source as NSString
        for r in ranges {
            let said = ns.substring(with: r)
            let global = AppleSpeechEngine.globalToken(forNSRange: r, in: ctx)
            if said.contains("&") {
                // "&amp;" is spoken ("and") but is not a word: the highlight stays put.
                #expect(global == nil, "'\(said)' is not a word to highlight")
                continue
            }
            let g = try #require(global, "range \(r) '\(said)'")
            seen.insert(g)
            #expect(said.contains(words[g]), "spoke '\(said)' but highlighted '\(words[g])'")
        }
        #expect(seen == Set(0..<words.count), "every word is highlighted once: \(seen.sorted())")
    }
}
