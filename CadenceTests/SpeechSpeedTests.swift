import Testing
import AVFoundation
@testable import Cadence

/// The reader's speed setting must change how fast the voice talks, on both engines.
/// Apple utterances are built from SSML, which ignores `utterance.rate`, so the speed
/// travels as `<prosody rate>`; Pocket HD scales playback and must not clamp below the
/// UI's 3x.
@Suite(.serialized)
@MainActor
struct SpeechSpeedTests {

    // MARK: SSML wrapper

    @Test func ratePercentFollowsTheCalibrationTable() {
        #expect(SpeechTuning.ratePercent(for: 1.0) == nil)
        #expect(SpeechTuning.ratePercent(for: 2.0) == "200%")
        #expect(SpeechTuning.ratePercent(for: 1.5) == "150%")
        #expect(SpeechTuning.ratePercent(for: 3.0) == "310%")
        #expect(SpeechTuning.ratePercent(for: 0.5) == "1%")
    }

    @Test func ratePercentIsStrictlyIncreasingAcrossTheUIRange() {
        let steps = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
        let percents = steps.map { Int(SpeechTuning.ratePercent(for: $0)?.dropLast() ?? "100") ?? -1 }
        for i in 1..<percents.count { #expect(percents[i] > percents[i - 1], "\(steps[i])x") }
    }

    @Test func voicedPutsRateAndPitchOnOneProsodyWrapper() {
        let p = SpeechTuning.Params(prosodyPitch: "-10%", prosodyRate: "200%")
        let out = SpeechTuning.voiced(ssml: "<speak>Hi there.</speak>", params: p)
        #expect(out == "<speak><prosody pitch=\"-10%\" rate=\"200%\">Hi there.</prosody></speak>")
    }

    @Test func voicedWrapsRateAloneAndLeavesNoRateAtNormalSpeed() {
        let rateOnly = SpeechTuning.voiced(ssml: "<speak>Hi.</speak>", params: SpeechTuning.Params(prosodyRate: "150%"))
        #expect(rateOnly == "<speak><prosody rate=\"150%\">Hi.</prosody></speak>")
        let none = SpeechTuning.voiced(ssml: "<speak>Hi.</speak>", params: SpeechTuning.Params())
        #expect(none == "<speak>Hi.</speak>")
    }

    // MARK: Real synthesizer (simulator): the speed is actually applied

    /// Duration in seconds of the audio `synthesizer.write` produces for one utterance.
    private func renderedSeconds(_ utterance: AVSpeechUtterance) async -> Double {
        let synth = AVSpeechSynthesizer()
        return await withCheckedContinuation { (c: CheckedContinuation<Double, Never>) in
            var frames = 0
            var rate = 22050.0
            var done = false
            synth.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if !done { done = true; c.resume(returning: Double(frames) / rate) }
                    return
                }
                rate = pcm.format.sampleRate
                frames += Int(pcm.frameLength)
            }
            _ = synth   // keep alive until the final empty buffer
        }
    }

    private let sample = "<speak>The quick brown fox jumps over the lazy dog and keeps on running far away.</speak>"

    @Test(.realAudio) func fasterSettingsShortenTheSpokenAudio() async throws {
        try #require(SpeechTuning.resolveVoice(for: .female) != nil, "no voice on this platform")
        let normal = await renderedSeconds(SpeechTuning.makeUtterance(ssml: sample, gender: .female, rateMultiplier: 1.0))
        let double = await renderedSeconds(SpeechTuning.makeUtterance(ssml: sample, gender: .female, rateMultiplier: 2.0))
        let triple = await renderedSeconds(SpeechTuning.makeUtterance(ssml: sample, gender: .female, rateMultiplier: 3.0))
        let half = await renderedSeconds(SpeechTuning.makeUtterance(ssml: sample, gender: .female, rateMultiplier: 0.5))
        try #require(normal > 0.5, "synthesizer produced no audio")
        // Quantized, so a band: 2x about 1.96, 3x about 3.1, 0.5x about 2.
        #expect((1.7...2.3).contains(normal / double), "2x ratio \(normal / double)")
        #expect((2.6...3.6).contains(normal / triple), "3x ratio \(normal / triple)")
        #expect(half / normal > 1.6, "0.5x ratio \(half / normal)")
    }

    @Test(.realAudio) func appleEngineStillEmitsWordCallbacksAtAFastRate() async {
        let engine = QuietAudio.appleEngine(synth: AVSpeechSynthesizer())
        let text = "The quick brown fox jumps over the lazy dog."
        var first: SpokenWord?
        engine.onWord = { if first == nil { first = $0 } }
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 2.0, gender: .female)
        for _ in 0..<30 where first == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        engine.stop()
        #expect(first != nil, "no word callback with <prosody rate> in the SSML")
    }

    // MARK: Pocket HD

    @Test func hdPlaybackRateCoversTheWholeUIRange() {
        for rate in SpeechTuning.speedSteps {
            #expect(AVAudioEngineHDOutput.clampedPlaybackRate(rate) == Float(rate), "\(rate)x")
        }
        #expect(AVAudioEngineHDOutput.clampedPlaybackRate(4.0) == 1.5)
        #expect(AVAudioEngineHDOutput.clampedPlaybackRate(0.1) == Float(0.7))
    }

    // MARK: TASK-041 speed steps (NAR-3)

    /// Red if: the offer gains or loses a step, or goes past 1.5x.
    @Test func theReaderOffersExactlyPointSevenToOnePointFiveByTenths() {
        #expect(SpeechTuning.speedSteps == [0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5])
        #expect(PlaybackBar.speedChoices == SpeechTuning.speedSteps)
    }

    /// Red if: a rate saved by an earlier build (0.5x, 1.25x, 2x, 3x) is used as-is.
    @Test(arguments: [(0.5, 0.7), (0.75, 0.8), (1.0, 1.0), (1.25, 1.3), (1.75, 1.5), (2.0, 1.5), (3.0, 1.5), (Double.nan, 1.0)])
    func savedRatesSnapToTheNearestStep(saved: Double, expected: Double) {
        #expect(SpeechTuning.snappedSpeed(saved) == expected)
    }

    /// Every step is audibly different on the system voice: strictly increasing prosody percent.
    @Test func everyStepHasItsOwnProsodyRate() {
        let percents = SpeechTuning.speedSteps.map { Int(SpeechTuning.ratePercent(for: $0)?.dropLast() ?? "100") ?? -1 }
        for i in 1..<percents.count { #expect(percents[i] > percents[i - 1], "\(SpeechTuning.speedSteps[i])x") }
    }
}
