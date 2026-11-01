import Testing
import AVFoundation
@testable import Cadence

// Blind QA of bf5e02b (TASK-002 abbreviation pauses, TASK-003 highlight skew, TASK-004 speed).
// Every expected value is a literal. Each test names the code change that turns it red.

// MARK: - TASK-002: abbreviation pauses at all three sites

struct QAAbbreviationTests {

    private func chunks(_ text: String) -> [String] {
        SentenceChunker.sentences(text: text, tokens: Tokenizer.tokenize(text), from: 0)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// OC-AB-01. Titles inside a sentence do not end it; the real end still does.
    /// given a title then a name / when chunked / then one sentence per real end.
    /// Red if: any of mr/mrs/ms/dr/st/prof is dropped from `SentenceBoundary.alwaysContinue`
    /// (the title splits: 3 chunks), or `shouldMerge` merges real ends (1 chunk).
    @Test(arguments: [
        ("She met Mr. Weasley today. He left.", ["She met Mr. Weasley today.", "He left."]),
        ("She met Mrs. Weasley. He left.", ["She met Mrs. Weasley.", "He left."]),
        ("She met Ms. Granger today. He left.", ["She met Ms. Granger today.", "He left."]),
        ("She met Dr. Watson today. He left.", ["She met Dr. Watson today.", "He left."]),
        ("She met Prof. Snape today. He left.", ["She met Prof. Snape today.", "He left."]),
        ("They toured St. Paul today. He left.", ["They toured St. Paul today.", "He left."]),
    ])
    func titlesDoNotSplitButRealEndsDo(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// OC-AB-02. Initials, dotted acronyms, etc. mid vs end, ellipsis.
    /// Red if: initials stop continuing (J. | K. | Rowling splits), `etc` lands in the wrong list
    /// (mid-sentence etc. splits, or end-of-sentence etc. fails to split before a capital),
    /// or an ellipsis becomes a sentence end.
    @Test(arguments: [
        ("J. K. Rowling wrote it. Fine.", ["J. K. Rowling wrote it.", "Fine."]),
        ("He bought apples, pears, etc. and left. She stayed.",
         ["He bought apples, pears, etc. and left.", "She stayed."]),
        ("He bought apples, pears, etc. She left.", ["He bought apples, pears, etc.", "She left."]),
        ("The U.S. Army left. Fine.", ["The U.S. Army left.", "Fine."]),
        ("He lived in the U.S. He left.", ["He lived in the U.S.", "He left."]),
        ("Wait... what happened?", ["Wait... what happened?"]),
        ("He whispered, \"I saw Mr.\" Harry nodded.", ["He whispered, \"I saw Mr.\" Harry nodded."]),
    ])
    func initialsAcronymsEtcEllipsis(text: String, expected: [String]) {
        #expect(chunks(text) == expected)
    }

    /// OC-AB-03. Empty and whitespace-only text produce no sentences (boundary / negative).
    /// Red if: the chunker emits a blank sentence for empty input.
    @Test func emptyAndWhitespaceYieldNothing() {
        #expect(SentenceChunker.sentences(text: "", tokens: [], from: 0).isEmpty)
        #expect(chunks("   \n  ").isEmpty)
    }

    private func shaped(_ body: String) -> String { PauseShaper.shape("<speak>\(body)</speak>") }
    private let tail = " in the garden and they talked for hours about nothing at all."

    /// OC-AB-04. PauseShaper: an abbreviation period behaves like no period at all; a real
    /// period does not. The title text must shape exactly like the period-free text.
    /// given "Mrs. Weasley" / when shaped / then the breath lands where it lands for "Mrs Weasley".
    /// Red if: `PauseShaper.endsPause` stops asking `SentenceBoundary` (Mrs. then counts as a
    /// clause end and the breath after "garden" moves or vanishes).
    @Test func shaperTreatsTitlePeriodAsNoPause() {
        let withPeriod = shaped("She met Mrs. Weasley" + tail)
        #expect(withPeriod == "<speak>She met Mrs. Weasley in the garden <break time=\"160ms\"/>and they talked for hours about nothing at all.</speak>")
        #expect(shaped("She met Mrs Weasley" + tail)
                == "<speak>She met Mrs Weasley in the garden <break time=\"160ms\"/>and they talked for hours about nothing at all.</speak>")
        #expect(shaped("She met Dr. Watson" + tail).contains("garden <break time=\"160ms\"/>and"))
        #expect(shaped("She met J. K. Rowling" + tail).contains("garden <break time=\"160ms\"/>and"))
    }

    /// OC-AB-05. PauseShaper negative control: a real sentence-ending period resets the clause
    /// counter, so the breath does NOT appear (proves the test above can tell the two apart).
    /// Red if: the shaper ignores real periods (the break would appear here).
    @Test func shaperStillTreatsRealPeriodAsClauseEnd() {
        #expect(shaped("She met me. Weasley" + tail)
                == "<speak>She met me. Weasley in the garden and they talked for hours about nothing at all.</speak>")
    }

    /// OC-AB-06. PauseShaper: "etc." mid-sentence adds nothing.
    /// Red if: `etc` is removed from the continue lists (a break appears after "etc.").
    @Test func shaperEtcMidSentenceAddsNoBreak() {
        #expect(shaped("He bought apples, pears, etc. and left the shop quickly with all of them.")
                == "<speak>He bought apples, pears, etc. and left the shop quickly with all of them.</speak>")
    }

    /// OC-AB-07. HD aligner gap weights. 0 = no pause for abbreviations, 1.5 = sentence end.
    /// Red if: `pauseWeight` stops calling `SentenceBoundary` (Mr./etc. weigh 1.5) or stops
    /// treating real ends as pauses (S. / He weighs 0).
    @Test(arguments: [
        (". ", "Mr", "Weasley", 0.0),
        (". ", "Mrs", "Weasley", 0.0),
        (". ", "Dr", "Who", 0.0),
        (". ", "etc", "and", 0.0),
        (". ", "etc", "She", 1.5),
        (". ", "left", "Fine", 1.5),
        (". ", "S", "He", 1.5),
        ("... ", "Wait", "what", 1.5),
        (".\u{201D} ", "Mr", "Smith", 0.0),
        (", ", "apples", "pears", 0.7),
        ("", "a", "b", 0.0),
    ] as [(String, String, String, Double)])
    func alignerGapWeights(gap: String, before: String, after: String, weight: Double) {
        #expect(TimedToken.pauseWeight(forGap: Substring(gap), before: before, after: after) == weight)
    }

    /// OC-AB-08. Through the real Tokenizer: "Mrs. Weasley" carries no pause weight between
    /// the two words, "left. Fine" does.
    /// Red if: the Tokenizer's gap and `pauseWeight` disagree on what an abbreviation is.
    @Test func alignerThroughTokenizer() {
        func weights(_ text: String) -> [Double] {
            let toks = Tokenizer.tokenize(text)
            return toks.indices.dropLast().map { i in
                TimedToken.pauseWeight(forGap: text[toks[i].range.upperBound..<toks[i + 1].range.lowerBound],
                                       before: toks[i].text, after: toks[i + 1].text)
            }
        }
        #expect(weights("She met Mrs. Weasley. Fine") == [0.0, 0.0, 0.0, 1.5])
        #expect(weights("J. K. Rowling left. Fine") == [0.0, 0.0, 0.0, 1.5])
    }
}

// MARK: - TASK-003: SSML source offsets -> word

struct QAOffsetMapTests {

    private func start(_ m: SSMLOffsetMap, _ i: Int) -> Int { m.sourceStart(ofToken: i) ?? -1 }

    /// OC-HL-01. Offsets with non-ASCII, apostrophe, em dash, ellipsis, entities, emoji.
    /// given a source / when mapped / then each token starts at a hand-counted UTF-16 offset
    /// and the source text at that offset begins with the word.
    /// Red if: the map counts scalars/Characters instead of UTF-16 (emoji shifts the next word
    /// by one), forgets entity width (&amp; is 5 units), or skips tags.
    @Test func utf16OffsetsSurviveEntitiesAndEmoji() {
        let src = "<speak>Café &amp; crème &lt;ok&gt; 😀 wow</speak>"
        let m = SSMLOffsetMap(source: src)
        #expect(m.tokens.map(\.text) == ["Café", "crème", "ok", "wow"])
        #expect((0..<4).map { start(m, $0) } == [7, 18, 28, 38])
        let ns = src as NSString
        for (i, w) in ["Café", "crème", "ok", "wow"].enumerated() {
            #expect(ns.substring(from: start(m, i)).hasPrefix(w))
        }
        #expect(m.tokenIndex(forSourceOffset: 38) == 3)       // inside "wow"
        #expect(m.tokenIndex(forSourceOffset: 12) == nil)     // inside "&amp;"
        #expect(m.tokenIndex(forSourceOffset: 35) == nil)     // the emoji
        #expect(m.tokenIndex(forSourceRange: NSRange(location: 16, length: 3)) == 1)  // starts before the word
    }

    /// OC-HL-02. The pitch/rate wrapper plus a mid-sentence break, curly quotes, ellipsis.
    /// Red if: tag lengths are not skipped (the wrapper alone shifts everything by 34).
    @Test func wrapperBreakCurlyQuotesEllipsis() {
        let src = "<speak><prosody pitch=\"-10%\" rate=\"200%\">He said \u{201C}hi\u{201D} <break time=\"160ms\"/>and left\u{2026} then Dr. Who</prosody></speak>"
        let m = SSMLOffsetMap(source: src)
        #expect(m.tokens.map(\.text) == ["He", "said", "hi", "and", "left", "then", "Dr", "Who"])
        #expect((0..<8).map { start(m, $0) } == [41, 44, 50, 75, 79, 85, 90, 94])
        #expect(m.tokenIndex(forSourceOffset: 75) == 3)
        #expect(m.tokenIndex(forSourceOffset: 60) == nil)     // inside <break .../>
    }

    /// OC-HL-03. Apostrophe and em dash stay inside / between words.
    /// Red if: the tokenizer split "it’s" or the dash became a word.
    @Test func apostropheAndEmDash() {
        let src = "<speak>Mrs. Weasley said it\u{2019}s fine \u{2014} really.</speak>"
        let m = SSMLOffsetMap(source: src)
        #expect(m.tokens.map(\.text) == ["Mrs", "Weasley", "said", "it\u{2019}s", "fine", "really"])
        #expect((0..<6).map { start(m, $0) } == [7, 12, 20, 25, 30, 37])
    }

    /// OC-HL-04. Empty, whitespace-only and tag-only sources have no words and answer nil.
    /// Red if: the map answers token 0 for an empty source (highlight would jump to word 0).
    @Test(arguments: ["", "   ", "<speak></speak>", "<speak> \n </speak>"])
    func noWordsMeansNilNotZero(src: String) {
        let m = SSMLOffsetMap(source: src)
        #expect(m.tokens.isEmpty)
        #expect(m.tokenIndex(forSourceOffset: 0) == nil)
        #expect(m.tokenIndex(forSourceRange: NSRange(location: 0, length: 1)) == nil)
        #expect(m.sourceStart(ofToken: 0) == nil)
    }

    /// OC-HL-05 (DEFECT PROBE, disabled: would trap the test host). `willSpeakRange` can hand
    /// `NSRange(location: NSNotFound, ...)`; `location + max(length, 1)` overflows at
    /// SSMLOffsetMap.swift:91 and traps (executed on macOS: exit 133). Enable after the fix.
    /// Red today (crash). Green after: range with NSNotFound answers nil.
    @Test(.disabled("defect: SSMLOffsetMap.swift:91 overflows on NSNotFound location"))
    func notFoundRangeAnswersNil() {
        let m = SSMLOffsetMap(source: "<speak>one two</speak>")
        #expect(m.tokenIndex(forSourceRange: NSRange(location: NSNotFound, length: 0)) == nil)
    }
}

// MARK: - TASK-003: real synthesizer, non-ASCII

@Suite(.serialized)
@MainActor
struct QARealSynthHighlightTests {

    private final class Recorder: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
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

    /// OC-HL-06. The synthesizer's real ranges, on text with apostrophe, accent, em dash,
    /// ellipsis, curly quotes and an abbreviation, map to the word the range covers.
    /// given SSML built with the production wrapper / when the sim speaks it / then every
    /// reported range that maps to a word covers that word's own text, and mapped indices
    /// never move backwards.
    /// Red if: the map reads ranges against the tag-free text (maps a few words ahead).
    @Test func rangesLandOnTheirOwnWordsForNonASCIIText() async throws {
        try #require(SpeechTuning.resolveVoice(for: .female) != nil, "no voice on this platform")
        let body = "Caf\u{00E9} owners don\u{2019}t stop \u{2014} really\u{2026} \u{201C}Dr. Who\u{201D} said hello today"
        let built = SpeechTuning.build(ssml: "<speak>\(body)</speak>", gender: .female, rateMultiplier: 2.0,
                                       params: SpeechTuning.Params(prosodyPitch: "-10%", prosodyRate: "200%"))
        let source = try #require(built.ssmlSource)
        let map = SSMLOffsetMap(source: source)
        let ctx = AppleSpeechEngine.UtteranceContext(baseTokenIndex: 0, strippedText: built.utterance.speechString,
                                                     isLast: true, ssmlSource: source)
        let synth = AVSpeechSynthesizer()
        let rec = Recorder()
        synth.delegate = rec
        synth.speak(built.utterance)
        for _ in 0..<150 where !rec.done { try? await Task.sleep(nanoseconds: 100_000_000) }
        synth.stopSpeaking(at: .immediate)

        let ranges = rec.ranges
        try #require(ranges.count >= 6, "synthesizer reported \(ranges.count) ranges")
        let ns = source as NSString
        var last = -1
        var mapped = 0
        for r in ranges {
            guard let g = AppleSpeechEngine.globalToken(forNSRange: r, in: ctx) else { continue }
            let said = ns.substring(with: r)
            #expect(said.contains(map.tokens[g].text), "spoke '\(said)' highlighted '\(map.tokens[g].text)'")
            #expect(g >= last, "highlight moved backwards \(last) -> \(g)")
            last = g
            mapped += 1
        }
        #expect(mapped >= 6)
        #expect(last == map.tokens.count - 1, "last word never highlighted (last = \(last))")
    }
}

// MARK: - TASK-004: speed

@MainActor
struct QASpeedTests {

    private let uiSteps: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    private func percent(_ m: Double) -> Int {
        SpeechTuning.ratePercent(for: m).flatMap { Int($0.dropLast()) } ?? 100
    }

    /// OC-SP-01. The reported bug: 2.0x hardly differed from 1.2x.
    /// Red if: the table flattens above 1.2x (e.g. 2.0 -> 125%): 200 vs 120 collapses.
    @Test func twoXIsClearlyFasterThanOnePointTwo() {
        #expect(SpeechTuning.ratePercent(for: 2.0) == "200%")
        #expect(SpeechTuning.ratePercent(for: 1.2) == "120%")
        #expect(percent(2.0) * 10 >= percent(1.2) * 15)   // at least 1.5x as fast
    }

    /// OC-SP-02. Endpoints, 1.0 and out-of-range clamping.
    /// Red if: 1.0 gets an attribute, or the range stops at 2.0.
    @Test func endpointsAndClamp() {
        #expect(SpeechTuning.ratePercent(for: 1.0) == nil)
        #expect(SpeechTuning.ratePercent(for: 0.5) == "1%")
        #expect(SpeechTuning.ratePercent(for: 3.0) == "310%")
        #expect(SpeechTuning.ratePercent(for: 0.1) == "1%")
        #expect(SpeechTuning.ratePercent(for: 5.0) == "310%")
        #expect(SpeechTuning.ratePercent(for: 2.5) == "250%")
        #expect(SpeechTuning.speedRange == 0.5...3.0)
    }

    /// OC-SP-03. Monotonic across the whole slider (0.05 steps), strictly increasing at the
    /// UI steps. Red if: any table point is out of order (a step speeds down).
    @Test func monotonicAcrossTheRange() {
        var prev = 0
        var m = 0.5
        while m <= 3.0001 {
            let p = percent(min(m, 3.0))
            #expect(p >= prev, "rate dropped at \(m): \(p) < \(prev)")
            prev = p
            m += 0.05
        }
        let steps = uiSteps.map(percent)
        #expect(steps == [1, 50, 100, 125, 150, 175, 200, 250, 310])
        for i in 1..<steps.count { #expect(steps[i] > steps[i - 1]) }
    }

    /// OC-SP-04. Plain-text rate is strictly increasing at the UI steps and inside AVSpeech's range.
    /// Red if: mapRate goes flat (two steps share a rate) or leaves [min, max].
    @Test func plainRateStrictlyIncreasesInsideValidRange() {
        let rates = uiSteps.map { SpeechTuning.mapRate($0) }
        for i in 1..<rates.count { #expect(rates[i] > rates[i - 1], "step \(uiSteps[i]) not faster") }
        for r in rates {
            #expect(r >= AVSpeechUtteranceMinimumSpeechRate && r <= AVSpeechUtteranceMaximumSpeechRate)
        }
        #expect(SpeechTuning.mapRate(0.5) == 0.0)
        #expect(SpeechTuning.mapRate(1.0) == 0.5)
    }

    /// OC-SP-05. HD Pocket clamp is the same 0.5...3.0 range, not the old 2.0 cap.
    /// Red if: the clamp goes back to 2.0 (2.5 and 3.0 would come back 2.0).
    @Test func pocketClampMatchesTheSliderRange() {
        #expect(AVAudioEngineHDOutput.clampedPlaybackRate(2.5) == 2.5)
        #expect(AVAudioEngineHDOutput.clampedPlaybackRate(3.0) == 3.0)
        #expect(AVAudioEngineHDOutput.clampedPlaybackRate(4.0) == 3.0)
        #expect(AVAudioEngineHDOutput.clampedPlaybackRate(0.1) == 0.5)
    }

    /// OC-SP-06. The SSML an utterance is actually built from carries the rate (SSML ignores
    /// `utterance.rate`). 2.0x -> rate="200%", 1.0x -> none.
    /// Red if: `build` stops injecting the percent, or injects it at 1.0x.
    @Test func builtSSMLCarriesTheRate() throws {
        let fast = SpeechTuning.build(ssml: "<speak>one two</speak>", gender: .female, rateMultiplier: 2.0)
        let normal = SpeechTuning.build(ssml: "<speak>one two</speak>", gender: .female, rateMultiplier: 1.0)
        let fastSrc = try #require(fast.ssmlSource)
        let normalSrc = try #require(normal.ssmlSource)
        #expect(fastSrc.contains("rate=\"200%\""))
        #expect(!normalSrc.contains("rate="))
    }
}

// MARK: - Re-bake: promptVersion 6 invalidates old bakes exactly once

@MainActor
struct QARebakeTests {

    private func file(_ id: UUID, _ suffix: String) -> URL {
        URL.prosodyDirectory.appendingPathComponent("\(id.uuidString)\(suffix).json")
    }

    /// OC-RB-01. A v5 cache is dropped on the first v6 open; what is baked afterwards survives
    /// the next open (not invalidated twice).
    /// given a v5 file with a baked sentence / when v6 opens, bakes, flushes, and reopens /
    /// then the old sentence is a miss once, the new one is a hit, the v5 file is gone.
    /// Red if: the version stays 5 (old bake still hits), or v6 deletes its own file on open.
    @Test func v5InvalidatedOnceThenV6Persists() async throws {
        let id = UUID()
        let seed = ProsodyStore(bookID: id)
        await seed.store(ssml: "<speak>Mr. Smith left.</speak>", for: "Mr.")
        await seed.flush()
        let payload = try Data(contentsOf: file(id, "-v6"))
        try FileManager.default.removeItem(at: file(id, "-v6"))
        try payload.write(to: file(id, "-v5"))

        let first = ProsodyStore(bookID: id)
        #expect(!(await first.contains("Mr.")))
        #expect(!FileManager.default.fileExists(atPath: file(id, "-v5").path))

        await first.store(ssml: "<speak>Mr. Smith left.</speak>", for: "Mr. Smith left.")
        await first.flush()
        #expect(FileManager.default.fileExists(atPath: file(id, "-v6").path))

        let second = ProsodyStore(bookID: id)
        #expect(await second.contains("Mr. Smith left."))
        #expect(!(await second.contains("Mr.")))
        #expect(FileManager.default.fileExists(atPath: file(id, "-v6").path))
        await second.discard()
    }
}
