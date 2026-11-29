import Testing
@testable import Cadence

struct QATask057RateClampTests {

    @Test func clampHoldsTheOfferedRangeExactlyAtAndBeyondItsBounds() {
        #expect(SpeechTuning.clampedPlaybackRate(0.7) == 0.7)
        #expect(SpeechTuning.clampedPlaybackRate(1.0) == 1.0)
        #expect(SpeechTuning.clampedPlaybackRate(1.5) == 1.5)
        #expect(SpeechTuning.clampedPlaybackRate(1.5000001) == 1.5)
        #expect(SpeechTuning.clampedPlaybackRate(0.6999999) == 0.7)
        #expect(SpeechTuning.clampedPlaybackRate(3.0) == 1.5)
        #expect(SpeechTuning.clampedPlaybackRate(0.5) == 0.7)
        #expect(SpeechTuning.clampedPlaybackRate(0) == 0.7)
        #expect(SpeechTuning.clampedPlaybackRate(-2) == 0.7)
        #expect(SpeechTuning.clampedPlaybackRate(.infinity) == 1.5)
        #expect(SpeechTuning.clampedPlaybackRate(-.infinity) == 0.7)
    }

    @Test func everyOfferedSpeedPassesThroughTheClampUnchanged() {
        for step in SpeechTuning.speedSteps {
            #expect(SpeechTuning.clampedPlaybackRate(step) == step, "\(step)x")
        }
        #expect(SpeechTuning.speedSteps.count == 9)
    }
}
