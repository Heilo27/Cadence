import Testing
import Foundation
import UIKit
@testable import Cadence

// MARK: - Helpers

private func words(_ s: String) -> [String] {
    s.split(whereSeparator: \.isWhitespace).map(String.init)
}

private func tone(seconds: Double, amplitude: Float, rate: Double = 24_000) -> [Float] {
    let n = Int(seconds * rate)
    var out = (0..<n).map { Float(sin(Double($0) * 0.05)) * amplitude }
    if !out.isEmpty { out[0] = amplitude }   // pin the peak exactly
    return out
}

private func tokens(_ texts: [String]) -> [TimedToken] {
    texts.map { TimedToken(text: $0, pauseAfter: 0) }
}

private func freshDefaults() -> (UserDefaults, () -> Void) {
    let name = "cadence.hd.test.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    return (d, { d.removePersistentDomain(forName: name) })
}

// MARK: - PocketTextChunker (OC: chunks respect limit, lossless, edge input)

struct PocketTextChunkerTests {

    @Test func emptyAndWhitespaceYieldNoChunks() {
        // given/when/then: nothing to speak -> no chunks. Red if the guard is removed (would return [""]).
        #expect(PocketTextChunker.chunks(for: "") == [])
        #expect(PocketTextChunker.chunks(for: "   \n\t  ") == [])
    }

    @Test func shortSentenceReturnsWholeAndTrimmed() {
        #expect(PocketTextChunker.chunks(for: "  Hello there, friend.  ") == ["Hello there, friend."])
    }

    @Test func tokenEstimateLiterals() {
        // "Hello"(5 letters)=2, ","=1, "world"=2, "."=1
        #expect(PocketTextChunker.estimatedTokens("Hello, world.") == 6)
        // straight and curly apostrophes stay inside the word: don't = 4 letters = 1 token
        // (if the apostrophe split the word it would be 2 + 1 punctuation = 3 or more)
        #expect(PocketTextChunker.estimatedTokens("don't") == 1)
        #expect(PocketTextChunker.estimatedTokens("don\u{2019}t") == 1)
        #expect(PocketTextChunker.estimatedTokens("doesn't") == 2)
        #expect(PocketTextChunker.estimatedTokens("") == 0)
    }

    @Test func boundaryAtMaxAndMaxPlusOne() {
        // 5 one-letter words = 5 tokens: fits max 5 whole. 6 words: must split, each chunk <= 5.
        #expect(PocketTextChunker.chunks(for: "a b c d e", maxTokens: 5) == ["a b c d e"])
        let split = PocketTextChunker.chunks(for: "a b c d e f", maxTokens: 5)
        #expect(split == ["a b c d e", "f"])
    }

    @Test func longCommaSentenceRespectsLimitAndLosesNothing() {
        let clause = "the quick brown fox jumps over the lazy dog"
        let sentence = (0..<12).map { "\(clause) number \($0)" }.joined(separator: ", ") + "."
        let chunks = PocketTextChunker.chunks(for: sentence)
        #expect(chunks.count > 1)
        for c in chunks { #expect(PocketTextChunker.estimatedTokens(c) <= PocketTextChunker.targetTokens) }
        // no loss, no duplication, same order
        #expect(words(chunks.joined(separator: " ")) == words(sentence))
    }

    @Test func veryLongPunctuationFreeSentenceSplitsOnWords() {
        let sentence = (0..<300).map { "word\($0 % 10)" }.joined(separator: " ")
        let chunks = PocketTextChunker.chunks(for: sentence)
        #expect(chunks.count > 5)
        for c in chunks { #expect(PocketTextChunker.estimatedTokens(c) <= PocketTextChunker.targetTokens) }
        #expect(words(chunks.joined(separator: " ")) == words(sentence))
    }

    @Test func singleUnsplittableWordIsKeptIntact() {
        let monster = String(repeating: "x", count: 200)   // 50 tokens, no break point
        #expect(PocketTextChunker.chunks(for: monster) == [monster])
    }

    @Test func clockTimeAndSemicolonRulesKeepNumbersIntact() {
        // ';' / ':' only split when followed by whitespace, so "10:30" must survive in one chunk.
        let filler = (0..<45).map { "w\($0)" }.joined(separator: " ")
        let sentence = "Meet at 10:30 sharp; \(filler); then leave at 3;4 pm."
        let chunks = PocketTextChunker.chunks(for: sentence)
        #expect(chunks.contains { $0.contains("10:30") })
        #expect(chunks.contains { $0.contains("3;4") })
        #expect(words(chunks.joined(separator: " ")) == words(sentence))
    }

    @Test func unicodeCurlyQuotesAccentsAndEmojiSurvive() {
        let part = "\u{201C}Caf\u{00E9} na\u{00EF}ve r\u{00E9}sum\u{00E9}\u{201D} she said \u{2014} it\u{2019}s fine \u{1F600} \u{2026}"
        let sentence = (0..<10).map { _ in part }.joined(separator: ", ")
        let chunks = PocketTextChunker.chunks(for: sentence)
        #expect(chunks.count > 1)
        #expect(words(chunks.joined(separator: " ")) == words(sentence))
        for c in chunks { #expect(PocketTextChunker.estimatedTokens(c) <= PocketTextChunker.targetTokens) }
    }

    @Test func emDashWithoutSpacesSplitsWithoutLosingText() {
        let a = (0..<30).map { "alpha\($0)" }.joined(separator: " ")
        let b = (0..<30).map { "beta\($0)" }.joined(separator: " ")
        let sentence = "\(a)\u{2014}\(b)"
        let chunks = PocketTextChunker.chunks(for: sentence)
        #expect(chunks.count >= 2)
        // text content identical once whitespace is ignored
        let norm: (String) -> String = { $0.filter { !$0.isWhitespace } }
        #expect(norm(chunks.joined()) == norm(sentence))
    }
}

// MARK: - WordTimingAligner

struct WordTimingAlignerTests {

    private func rw(_ t: String, _ s: Double, _ e: Double) -> RecognizedWord { RecognizedWord(text: t, start: s, end: e) }

    @Test func exactMatchReturnsRecognizerTimes() {
        let toks = tokens(["The", "cat", "sat", "down"])
        let heard = [rw("the", 0.0, 0.2), rw("cat", 0.3, 0.6), rw("sat", 0.7, 1.0), rw("down", 1.1, 1.5)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 1.6)
        #expect(spans == [WordSpan(start: 0.0, end: 0.2), WordSpan(start: 0.3, end: 0.6),
                          WordSpan(start: 0.7, end: 1.0), WordSpan(start: 1.1, end: 1.5)])
    }

    @Test func unmatchedWordIsPlacedInsideItsAnchors() {
        let toks = tokens(["one", "zzzz", "three"])
        let heard = [rw("one", 0, 1), rw("three", 3, 4)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 4)!
        #expect(spans.count == 3)
        #expect(spans[1].start >= 1 && spans[1].end <= 3)
        #expect(spans[2] == WordSpan(start: 3, end: 4))
    }

    @Test func fewerRecognizedWordsThanHalfReturnsNil() {
        // 1 of 4 matched = 0.25 < 0.5 -> untrustworthy, caller must use proportional.
        let toks = tokens(["alpha", "bravo", "charlie", "delta"])
        #expect(WordTimingAligner.align(tokens: toks, recognized: [rw("bravo", 0, 1)], duration: 4) == nil)
    }

    @Test func exactlyHalfMatchedIsAccepted() {
        let toks = tokens(["alpha", "bravo", "charlie", "delta"])
        let heard = [rw("alpha", 0, 1), rw("delta", 3, 4)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 4)
        #expect(spans?.count == 4)
    }

    @Test func extraHallucinatedWordsStillMapEveryToken() {
        let toks = tokens(["red", "green", "blue"])
        let heard = [rw("uh", 0, 0.1), rw("red", 0.2, 0.5), rw("banana", 0.6, 0.7),
                     rw("green", 0.8, 1.1), rw("blue", 1.2, 1.5), rw("and", 1.6, 1.7), rw("so", 1.8, 1.9)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 2)!
        #expect(spans.count == 3)
        #expect(spans[0].start == 0.2 && spans[1].start == 0.8 && spans[2].start == 1.2)
    }

    @Test func degenerateInputsReturnNil() {
        let toks = tokens(["a", "b"])
        let heard = [rw("a", 0, 1)]
        #expect(WordTimingAligner.align(tokens: [], recognized: heard, duration: 1) == nil)
        #expect(WordTimingAligner.align(tokens: toks, recognized: [], duration: 1) == nil)      // empty audio
        #expect(WordTimingAligner.align(tokens: toks, recognized: heard, duration: 0) == nil)
        #expect(WordTimingAligner.align(tokens: toks, recognized: heard, duration: -3) == nil)
        // only punctuation tokens: nothing eligible to match
        #expect(WordTimingAligner.align(tokens: tokens(["\u{2014}", "\u{2026}"]), recognized: heard, duration: 1) == nil)
    }

    @Test func recognizerTimesBeyondDurationAreClamped() {
        let toks = tokens(["alpha", "bravo"])
        let heard = [rw("alpha", 0, 1), rw("bravo", 9, 12)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 2)!
        for s in spans { #expect(s.start >= 0 && s.end <= 2 && s.end >= s.start) }
    }

    @Test func realisticOutputIsMonotonicAndTotal() {
        let toks = tokens(["It", "was", "a", "bright", "cold", "day", "in", "April"])
        // recognizer misses "a", "in" and mishears "bright"
        let heard = [rw("it", 0.0, 0.2), rw("was", 0.25, 0.5), rw("brite", 0.7, 1.0),
                     rw("cold", 1.1, 1.4), rw("day", 1.5, 1.8), rw("april", 2.2, 2.7)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 3)!
        #expect(spans.count == toks.count)
        for (i, s) in spans.enumerated() {
            #expect(s.end >= s.start)
            #expect(s.start >= 0 && s.end <= 3)
            if i > 0 { #expect(s.start >= spans[i - 1].start) }
        }
    }

    /// Recognizers can emit overlapping words. Starts must still never go backwards or the
    /// highlight would jump, and no span may have a negative duration.
    @Test func overlappingRecognizedWordsKeepStartsMonotonic() {
        let toks = tokens(["alpha", "zzzz", "charlie"])
        let heard = [rw("alpha", 0, 2), rw("charlie", 1, 3)]
        let spans = WordTimingAligner.align(tokens: toks, recognized: heard, duration: 3)!
        #expect(spans.count == 3)
        for i in 1..<spans.count { #expect(spans[i].start >= spans[i - 1].start) }
        for span in spans { #expect(span.end >= span.start) }
    }

    @Test func proportionalCoversDurationMonotonically() {
        let toks = tokens(["a", "banana", "split"])
        let spans = WordTimingAligner.proportional(tokens: toks, duration: 6)
        #expect(spans.count == 3)
        #expect(spans[0].start == 0)
        for i in 1..<spans.count { #expect(spans[i].start >= spans[i - 1].end - 1e-9) }
        #expect(spans.last!.end <= 6 + 1e-9)
        // longer word (3 syllables) gets more time than a 1-syllable word
        #expect(spans[1].end - spans[1].start > spans[0].end - spans[0].start)
    }

    @Test func proportionalHandlesEmptyAndZeroOrNegativeDuration() {
        #expect(WordTimingAligner.proportional(tokens: [], duration: 5) == [])
        #expect(WordTimingAligner.proportional(tokens: tokens(["a", "b"]), duration: 0)
                == [WordSpan(start: 0, end: 0), WordSpan(start: 0, end: 0)])
        #expect(WordTimingAligner.proportional(tokens: tokens(["a"]), duration: -4) == [WordSpan(start: 0, end: 0)])
    }

    @Test func normalizeAndFuzzyLiterals() {
        #expect(WordTimingAligner.normalize("Don\u{2019}t!") == "dont")
        #expect(WordTimingAligner.normalize("Caf\u{00E9}") == "cafe")
        #expect(WordTimingAligner.normalize("\u{2014}") == "")
        #expect(WordTimingAligner.fuzzyEqual("colour", "color"))       // distance 1 within 6/4
        #expect(!WordTimingAligner.fuzzyEqual("cat", "cut"))           // under 4 letters: exact only
        #expect(!WordTimingAligner.fuzzyEqual("", ""))
        #expect(!WordTimingAligner.fuzzyEqual("house", "mouse1234"))
    }

    @Test func syllableLiterals() {
        #expect(WordTimingAligner.syllables(in: "make") == 1)
        #expect(WordTimingAligner.syllables(in: "table") == 2)
        #expect(WordTimingAligner.syllables(in: "banana") == 3)
        #expect(WordTimingAligner.syllables(in: "hmm") == 1)
        #expect(WordTimingAligner.syllables(in: "") == 1)
    }
}

// MARK: - HDAudioValidator

struct HDAudioValidatorTests {
    let sr = 24_000.0

    private func failure(_ samples: [Float], text: String = "hello", rate: Double = 24_000) -> HDAudioValidator.Failure? {
        do { _ = try HDAudioValidator.validate(samples: samples, sampleRate: rate, text: text); return nil }
        catch let f as HDAudioValidator.Failure { return f }
        catch { return nil }
    }

    @Test func goodAudioPassesUnchanged() throws {
        let s = tone(seconds: 0.5, amplitude: 0.5)
        let out = try HDAudioValidator.validate(samples: s, sampleRate: sr, text: "hello")
        #expect(out == s)
    }

    @Test func emptyAndBadRateRejected() {
        #expect(failure([]) == .empty)
        #expect(failure(tone(seconds: 0.5, amplitude: 0.5), rate: 0) == .empty)
    }

    @Test func nanAndInfinityRejected() {
        for bad: Float in [.nan, .infinity, -.infinity] {
            var s = tone(seconds: 0.5, amplitude: 0.5)
            s[s.count / 2] = bad
            #expect(failure(s) == .nonFinite)
        }
    }

    @Test func silenceRejectedAndThresholdBoundary() {
        #expect(failure([Float](repeating: 0, count: 12_000)) == .silent)
        #expect(failure(tone(seconds: 0.5, amplitude: 0.0005)) == .silent)
        #expect(failure(tone(seconds: 0.5, amplitude: 0.001)) == nil)   // exactly the floor passes
    }

    @Test func overshootClampedButCorruptRejected() throws {
        let clamped = try HDAudioValidator.validate(samples: tone(seconds: 0.5, amplitude: 1.2), sampleRate: sr, text: "hello")
        #expect(clamped.allSatisfy { $0 >= -1 && $0 <= 1 })
        #expect(clamped[0] == 1)
        #expect(failure(tone(seconds: 0.5, amplitude: 1.5)) == nil)
        if case .outOfRange? = failure(tone(seconds: 0.5, amplitude: 1.6)) {} else { Issue.record("1.6 peak must be rejected") }
    }

    @Test func lengthBoundsScaleWithWordCount() {
        // 1 word: min 0.1 s, max 3.0 s
        #expect(failure(tone(seconds: 0.1, amplitude: 0.5)) == nil)
        if case .tooShort? = failure([Float](repeating: 0.5, count: 2_399)) {} else { Issue.record("2399 samples (<0.1 s) must be too short") }
        #expect(failure([Float](repeating: 0.5, count: 72_000)) == nil)
        if case .tooLong? = failure([Float](repeating: 0.5, count: 72_001)) {} else { Issue.record("3.00004 s for one word must be too long") }
        // 50 words need >= 4 s: 1 s of audio is implausibly short
        let fifty = (0..<50).map { "w\($0)" }.joined(separator: " ")
        if case .tooShort? = failure(tone(seconds: 1, amplitude: 0.5), text: fifty) {} else { Issue.record("1 s for 50 words must be too short") }
        // empty text counts as one word, not zero
        #expect(failure(tone(seconds: 0.5, amplitude: 0.5), text: "") == nil)
    }
}

// MARK: - HDVoiceSettings and the crash sentinel

struct HDVoiceSettingsTests {

    @Test func defaultsAreOnAndClean() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        #expect(s.isEnabled == true)             // TASK-017: HD is the default engine
        #expect(s.attemptDepth == 0)
        #expect(s.autoDisabledReason == nil)
        #expect(s.lastFailure == nil)
        #expect(s.allowsCellularDownload == false)
        #expect(s.isAutoDownloadPaused == false)
    }

    // The default-resolution matrix (NAR-8 AC1): unset / explicit on / explicit off / sentinel-disabled.
    @Test func resolvedEnabledMatrix() {
        #expect(HDVoiceSettings.resolvedEnabled(nil) == true)
        #expect(HDVoiceSettings.resolvedEnabled(true) == true)
        #expect(HDVoiceSettings.resolvedEnabled(false) == false)
    }

    @Test func explicitOnAndExplicitOffAreHonoured() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        d.set(true, forKey: HDVoiceSettings.enabledKey)
        #expect(HDVoiceSettings(defaults: d).isEnabled == true)
        d.set(false, forKey: HDVoiceSettings.enabledKey)
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
    }

    @Test func crashWithTheSwitchNeverSetStillDisablesAndOutlastsTheDefault() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        #expect(s.isEnabled == true)             // unset means on ...
        s.beginAttempt()                         // ... so a native call died while HD was on
        let relaunch = HDVoiceSettings(defaults: d)
        #expect(relaunch.recoverFromCrashIfNeeded() == true)
        // the sentinel writes an EXPLICIT off: an unset key would resolve to on again
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) as? Bool == false)
        #expect(relaunch.isEnabled == false)
        #expect((relaunch.autoDisabledReason ?? "").contains("quit unexpectedly"))
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)     // still off on the next launch
    }

    @Test func turningHDOnClearsThePausedDownloadFlag() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isAutoDownloadPaused = true
        s.isEnabled = true
        #expect(s.isAutoDownloadPaused == false)
    }

    @Test func settingsRoundTripThroughAFreshInstance() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let a = HDVoiceSettings(defaults: d)
        a.isEnabled = true
        a.lastFailure = "boom"
        let b = HDVoiceSettings(defaults: d)
        #expect(b.isEnabled)
        #expect(b.lastFailure == "boom")
        a.lastFailure = nil
        #expect(HDVoiceSettings(defaults: d).lastFailure == nil)
    }

    @Test func enablingClearsStaleNoticesButDisablingKeepsThem() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        d.set("old reason", forKey: HDVoiceSettings.autoDisabledReasonKey)
        d.set("old failure", forKey: HDVoiceSettings.lastFailureKey)
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = false
        #expect(s.autoDisabledReason == "old reason")
        #expect(s.lastFailure == "old failure")
        s.isEnabled = true
        #expect(s.autoDisabledReason == nil)
        #expect(s.lastFailure == nil)
    }

    @Test func sentinelIsRaisedBetweenBeginAndEndAndPersists() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.beginAttempt()
        // visible to a different instance (i.e. survives a process death)
        #expect(HDVoiceSettings(defaults: d).attemptDepth == 1)
        s.beginAttempt()
        #expect(s.attemptDepth == 2)
        s.endAttempt()
        #expect(s.attemptDepth == 1)
        s.endAttempt()
        #expect(HDVoiceSettings(defaults: d).attemptDepth == 0)
    }

    @Test func unbalancedEndNeverGoesNegative() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.endAttempt()
        #expect(s.attemptDepth == 0)
    }

    @Test func crashWithHDOnDisablesHDAndStoresReason() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        s.beginAttempt()                      // process "dies" here: no endAttempt
        let relaunch = HDVoiceSettings(defaults: d)
        #expect(relaunch.recoverFromCrashIfNeeded() == true)
        #expect(relaunch.isEnabled == false)
        #expect(relaunch.attemptDepth == 0)
        #expect((relaunch.autoDisabledReason ?? "").contains("quit unexpectedly"))
        // second launch is quiet
        #expect(relaunch.recoverFromCrashIfNeeded() == false)
        #expect(HDVoiceSettings(defaults: d).autoDisabledReason != nil)
    }

    @Test func cleanLaunchChangesNothing() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        s.beginAttempt(); s.endAttempt()
        #expect(s.recoverFromCrashIfNeeded() == false)
        #expect(s.isEnabled == true)
        #expect(s.autoDisabledReason == nil)
    }

    // MARK: Crash sentinel vs. an OS kill in the background (NAR-8 AC8)

    /// iOS ends a backgrounded app that is mid-synthesis: the marker says background, so HD stays on.
    @Test func aDeathInTheBackgroundLeavesHDOn() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        s.setAppInBackground(true)
        s.beginAttempt()                                   // killed inside a native call
        let relaunch = HDVoiceSettings(defaults: d)
        #expect(relaunch.recoverFromCrashIfNeeded() == true)   // still reported as a death in a native call
        #expect(relaunch.isEnabled == true)
        #expect(relaunch.autoDisabledReason == nil)
        #expect(relaunch.attemptDepth == 0)
        #expect(relaunch.ambiguousDeaths == 1)
    }

    /// A death with the app in the foreground cannot be an OS kill: it is a crash and disables HD at once.
    @Test func aDeathInTheForegroundDisablesHD() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        s.setAppInBackground(false)
        s.beginAttempt()
        let relaunch = HDVoiceSettings(defaults: d)
        #expect(relaunch.recoverFromCrashIfNeeded() == true)
        #expect(relaunch.isEnabled == false)
        #expect((relaunch.autoDisabledReason ?? "").contains("quit unexpectedly"))
        #expect(relaunch.ambiguousDeaths == 0)
    }

    /// A genuine crash in the background repeats on every attempt, so the second one in a row disables HD.
    @Test func twoBackgroundDeathsInARowDisableHD() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        for launch in 1...2 {
            let run = HDVoiceSettings(defaults: d)
            run.setAppInBackground(true)
            run.beginAttempt()
            let relaunch = HDVoiceSettings(defaults: d)
            #expect(relaunch.recoverFromCrashIfNeeded() == true)
            #expect(relaunch.isEnabled == (launch == 1))
        }
        let after = HDVoiceSettings(defaults: d)
        #expect(after.isEnabled == false)
        #expect((after.autoDisabledReason ?? "").contains("twice in a row"))
        #expect(after.ambiguousDeaths == 0)
        // and the off is explicit, so it outlasts the ON default
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) as? Bool == false)
    }

    /// Background synthesis that completes proves the earlier death was not a deterministic crash.
    @Test func aHealthyBackgroundSynthesisBetweenDeathsResetsTheCount() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        s.setAppInBackground(true); s.beginAttempt()
        HDVoiceSettings(defaults: d).recoverFromCrashIfNeeded()
        #expect(s.ambiguousDeaths == 1)
        s.setAppInBackground(true)
        s.recordHealthyBackgroundSynthesis()
        #expect(s.ambiguousDeaths == 0)
        s.beginAttempt()                                   // killed again later
        let relaunch = HDVoiceSettings(defaults: d)
        relaunch.recoverFromCrashIfNeeded()
        #expect(relaunch.isEnabled == true)                // counted as a first death, not a second
        #expect(relaunch.ambiguousDeaths == 1)
    }

    /// A foreground synthesis says nothing about the background, so it must not erase the count.
    @Test func aHealthyForegroundSynthesisDoesNotResetTheCount() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true
        s.setAppInBackground(true); s.beginAttempt()
        HDVoiceSettings(defaults: d).recoverFromCrashIfNeeded()
        s.setAppInBackground(false)
        s.recordHealthyBackgroundSynthesis()
        #expect(s.ambiguousDeaths == 1)
    }

    @Test func theBackgroundMarkerFollowsTheAppLifecycle() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let center = NotificationCenter()
        let settings = HDVoiceSettings(defaults: d)
        func marked() -> Bool { d.bool(forKey: HDVoiceSettings.inBackgroundKey) }
        let marker = HDBackgroundMarker(settings: settings, center: center, isInBackground: false)
        #expect(marked() == false)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(marked() == true)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(marked() == false)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(marked() == false)
        withExtendedLifetime(marker) {}
        // a process launched by the OS into the background starts marked as background
        _ = HDBackgroundMarker(settings: settings, center: center, isInBackground: true)
        #expect(marked() == true)
    }

    @Test func staleCounterWithHDAlreadyOffResetsWithoutMessage() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = false                   // the user's explicit off (an unset switch now means on)
        s.beginAttempt()
        #expect(s.recoverFromCrashIfNeeded() == true)
        #expect(s.attemptDepth == 0)
        #expect(s.autoDisabledReason == nil)
    }

    @Test func reEnablingAfterCrashClearsTheMessage() {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.isEnabled = true; s.beginAttempt()
        s.recoverFromCrashIfNeeded()
        s.isEnabled = true
        #expect(s.autoDisabledReason == nil)
        #expect(s.isEnabled)
    }
}

// MARK: - Voice allowlist (CC0 only) and model download filter

struct HDVoiceLicenseTests {

    @Test func allowedVoicesAreExactlyTheTwoCC0Voices() {
        #expect(HDVoiceSettings.allowedVoices == ["caro_davy", "peter_yearsley"])
    }

    @Test func everyGenderMapsToAnAllowedVoice() {
        for g in VoiceGender.allCases { #expect(HDVoiceSettings.allowedVoices.contains(HDVoiceSettings.voice(for: g))) }
        #expect(HDVoiceSettings.voice(for: .female) == "caro_davy")
        #expect(HDVoiceSettings.voice(for: .male) == "peter_yearsley")
    }

    @Test func shouldSkipFiltersLicensedAndJunkFiles() {
        let model = HDVoiceModelStore.requiredModels.first!
        let req = HDVoiceModelStore.requiredModels
        func skip(_ p: String) -> Bool { HDVoiceModelStore.shouldSkip(path: p, required: req) }
        // NC-licensed voices never download
        #expect(skip("v2/english/constants_bin/cosette.safetensors"))
        #expect(skip("v2/english/constants_bin/jean.safetensors"))
        #expect(skip("constants_bin/someone_else.safetensors"))
        // allowed voices download
        #expect(!skip("v2/english/constants_bin/caro_davy.safetensors"))
        #expect(!skip("v2/english/constants_bin/peter_yearsley.safetensors"))
        // required compiled model downloads, an unrequired one does not
        #expect(!skip("v2/english/\(model)/weights/weight.bin"))
        #expect(skip("v2/english/NotARequiredModel.mlmodelc/weights/weight.bin"))
        // junk
        #expect(skip("v2/english/.DS_Store"))
        #expect(skip("v2/english/verify.wav"))
        #expect(skip("v2/english/foo.mlpackage"))
        #expect(skip("v2/english/foo.mlpackage/Data/x"))
        #expect(skip("v2/english/constants/embed.npy"))
        // an ordinary support file passes
        #expect(!skip("v2/english/tokenizer.model"))
    }

    @Test func nonAllowlistedVoiceNeverReachesTheNativeSynthesizer() async throws {
        let (d, cleanup) = freshDefaults(); defer { cleanup() }
        let settings = HDVoiceSettings(defaults: d)
        let synth = FluidPocketSynthesizer(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("hd-none-\(UUID().uuidString)"), settings: settings)
        for voice in ["cosette", "jean", "", "caro_davy "] {
            do { _ = try await synth.synthesize(text: "hi", voice: voice); Issue.record("\(voice) must be rejected") }
            catch let e as HDSynthesisError {
                if case .voiceNotAllowed = e {} else { Issue.record("wrong error for \(voice): \(e)") }
            }
        }
        #expect(settings.attemptDepth == 0)   // rejected before the sentinel was raised
        // allowed voice but no models loaded -> notPrepared, sentinel balanced
        do { _ = try await synth.synthesize(text: "hi", voice: "caro_davy"); Issue.record("must throw") }
        catch let e as HDSynthesisError { if case .notPrepared = e {} else { Issue.record("wrong error \(e)") } }
        #expect(settings.attemptDepth == 0)
    }

}
