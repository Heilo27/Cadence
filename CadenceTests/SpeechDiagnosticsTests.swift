import Testing
import AVFoundation
@testable import Cadence

/// Diagnostics for the speech path. These run without UI automation and pinpoint
/// where TTS breaks: voice resolution, rate mapping, and the Apple engine's
/// ability to actually produce an utterance on this platform.
@MainActor
struct SpeechDiagnosticsTests {

    @Test func systemHasEnglishVoices() {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        // If this fails, the platform (e.g. a bare simulator) has NO voices and
        // the Apple engine can't speak — that's an environment problem, not ours.
        #expect(!voices.isEmpty, "No English AVSpeech voices installed on this platform")
    }

    @Test func resolvesAFemaleVoice() {
        let voice = AppleSpeechEngine.resolveVoice(for: .female)
        #expect(voice != nil, "Could not resolve a female voice")
        #expect(voice?.language.hasPrefix("en") == true)
    }

    @Test func resolvesAMaleVoice() {
        let voice = AppleSpeechEngine.resolveVoice(for: .male)
        #expect(voice != nil, "Could not resolve a male voice")
    }

    @Test func rateMappingStaysInBounds() {
        // Every multiplier must map into AVSpeech's valid range.
        let steps = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]
        for mult in steps {
            let r = AppleSpeechEngine.mapRate(mult)
            #expect(r >= AVSpeechUtteranceMinimumSpeechRate)
            #expect(r <= AVSpeechUtteranceMaximumSpeechRate)
        }
        // STRICTLY monotonic — each faster setting must be measurably faster than
        // the previous. The old mapping clamped everything ≥1× to the ceiling, so
        // fast steps sounded identical; this guards against that regression.
        let rates = steps.map { AppleSpeechEngine.mapRate($0) }
        for i in 1..<rates.count {
            #expect(rates[i] > rates[i - 1],
                    "rate must increase: \(steps[i-1])×=\(rates[i-1]) vs \(steps[i])×=\(rates[i])")
        }
    }

    /// The Apple engine should actually begin speaking real text and report word
    /// boundaries — this is what drives the highlight. We wait briefly for the
    /// first willSpeakRange callback.
    @Test func appleEngineEmitsWordCallbacks() async {
        let engine = AppleSpeechEngine()
        let text = "The quick brown fox jumps over the lazy dog."
        let tokens = Tokenizer.tokenize(text)

        var firstWord: SpokenWord?
        await confirmation("engine speaks a word", expectedCount: 1) { got in
            engine.onWord = { spoken in
                if firstWord == nil { firstWord = spoken; got() }
            }
            engine.speak(text: text, tokens: tokens, from: 0, rate: 1.0, gender: .female)
            // Give the synthesizer up to ~3s to emit the first boundary.
            for _ in 0..<30 where firstWord == nil {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            engine.stop()
        }
        #expect(firstWord != nil, "Apple engine never emitted a word boundary")
    }

    /// Pause must actually STOP progress. Regression guard for "hit pause but it
    /// kept reading": after pause, word callbacks must stop advancing.
    @Test func pauseStopsWordProgress() async {
        let engine = AppleSpeechEngine()
        // Multiple sentences so the streaming queue has look-ahead utterances —
        // the exact condition where a queued utterance could roll on past pause.
        let text = "One two three four five. Six seven eight nine ten. " +
                   "Eleven twelve thirteen fourteen fifteen. Sixteen seventeen eighteen."
        let tokens = Tokenizer.tokenize(text)

        var lastIndex = -1
        engine.onWord = { lastIndex = $0.tokenIndex }
        engine.speak(text: text, tokens: tokens, from: 0, rate: 1.0, gender: .female)

        // Wait until it's actually speaking, then pause.
        for _ in 0..<30 where lastIndex < 0 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        engine.pause()
        let indexAtPause = lastIndex

        // Give it ~1.5s — if pause failed, queued utterances would keep firing
        // callbacks and lastIndex would climb well past the pause point.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        engine.stop()

        // Allow at most a tiny amount of in-flight progress (the word being
        // spoken at the instant of pause), but not continued reading.
        #expect(lastIndex <= indexAtPause + 1,
                "words kept advancing after pause: \(indexAtPause) → \(lastIndex)")
    }

    /// The Apple engine must fire onDidBeginAudio when it starts speaking — this
    /// is what clears the "preparing" spinner and flips the reader to .playing.
    @Test func appleEngineFiresDidBeginAudio() async {
        let engine = AppleSpeechEngine()
        let text = "Hello world."
        let tokens = Tokenizer.tokenize(text)

        var began = false
        await confirmation("engine reports audio began", expectedCount: 1) { got in
            engine.onDidBeginAudio = { if !began { began = true; got() } }
            engine.speak(text: text, tokens: tokens, from: 0, rate: 1.0, gender: .female)
            for _ in 0..<30 where !began {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            engine.stop()
        }
        #expect(began, "Apple engine never reported onDidBeginAudio")
    }
}

/// Prosody enrichment progress reporting — drives the determinate bar.
@MainActor
struct ProsodyProgressTests {

    @Test func passthroughReportsCompleteImmediately() async {
        let enricher = ProsodyEnricher()
        enricher.mode = .passthrough
        var reported: [Double] = []
        let result = await enricher.enrich("Some plain text.") { reported.append($0) }
        #expect(result.text == "Some plain text.")
        #expect(!result.wasEnriched)
        #expect(reported == [1.0], "passthrough should report 1.0 once, got \(reported)")
    }

    @Test func cacheHitReportsCompleteImmediately() async {
        let enricher = ProsodyEnricher()
        enricher.mode = .passthrough
        _ = await enricher.enrich("Cached paragraph.")   // populate cache
        var reported: [Double] = []
        _ = await enricher.enrich("Cached paragraph.") { reported.append($0) }
        #expect(reported == [1.0], "cache hit should report 1.0 immediately")
    }

    @Test func segmentSplitsParagraphs() {
        let groups = ProsodyEnricher.segment("Para one.\n\nPara two.\n\nPara three.")
        #expect(groups.count == 3)
        #expect(groups[0] == "Para one.")
    }
}

/// The streaming per-sentence enrichment path.
@MainActor
struct StreamingProsodyTests {

    @Test func passthroughSentenceIsSpeakWrapped() async {
        let enricher = ProsodyEnricher()
        enricher.mode = .passthrough
        let result = await enricher.enrichSentence("Hello there, friend.")
        #expect(!result.wasEnriched)
        #expect(result.text.hasPrefix("<speak>"))
        #expect(result.text.contains("Hello there, friend."))
        #expect(result.text.hasSuffix("</speak>"))
    }

    @Test func wrapEscapesXML() {
        let wrapped = ProsodyEnricher.wrap("Tom & Jerry <3 you")
        #expect(wrapped.contains("&amp;"))
        #expect(wrapped.contains("&lt;3"))
        #expect(!wrapped.contains("<3"))   // the raw < must be escaped
    }

    @Test func ensureSpeakWrappedIdempotent() {
        let already = "<speak>Hi <break time=\"200ms\"/> there</speak>"
        #expect(ProsodyEnricher.ensureSpeakWrapped(already) == already)
        let bare = "Hi there"
        #expect(ProsodyEnricher.ensureSpeakWrapped(bare) == "<speak>Hi there</speak>")
    }

    @Test func diskStoreRoundTrips() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        let ssml = "<speak>Cached <emphasis>sentence</emphasis>.</speak>"
        await store.store(ssml: ssml, for: "A cached sentence.")
        await store.flush()
        // A fresh store for the same book id should read it back from disk.
        let reopened = ProsodyStore(bookID: id)
        let got = await reopened.ssml(for: "A cached sentence.")
        #expect(got == ssml)
    }
}
