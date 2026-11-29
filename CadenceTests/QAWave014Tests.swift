import Testing
import Foundation
import AVFoundation
@testable import Cadence

@MainActor
private final class WaveBackend: NarrationKeepAliveBackend {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var doubleStarts = 0
    private(set) var isRunning = false
    let source = NSObject()
    var configurationChangeSource: AnyObject { source }

    func start() throws {
        if isRunning { doubleStarts += 1 }
        starts += 1
        isRunning = true
    }

    func stop() {
        stops += 1
        isRunning = false
    }
}

@MainActor
private func waveEngine() -> (engine: AppleSpeechEngine, backend: WaveBackend) {
    let backend = WaveBackend()
    let engine = AppleSpeechEngine(synth: QuietSynth(), sessionControl: QuietAudio.noSession,
                                   keepAlive: NarrationKeepAlive(backend: backend, center: NotificationCenter()))
    return (engine, backend)
}

private let waveText = "The captain walked slowly across the quiet deck. The sea was calm and grey. "
    + "Nobody spoke for a long while. Then the first bell rang out over the water."

@MainActor
private func waveSpeak(_ engine: AppleSpeechEngine) {
    engine.speak(text: waveText, tokens: Tokenizer.tokenize(waveText), from: 0, rate: 1, gender: .female)
}

@MainActor
struct QAWave014ResumeTests {

    @Test func resumeOnAnEngineThatNeverSpokeMustNotHoldTheProcessAwake() {
        let (engine, backend) = waveEngine()
        engine.resume()
        withKnownIssue("QA-014-m2: resume() begins the keep-alive with nothing ever queued") {
            #expect(backend.isRunning == false)
        }
        #expect(backend.starts == 1)
        engine.stop()
        #expect(backend.isRunning == false)
        #expect(backend.stops == 1)
    }

    @Test func resumeAfterAnEmptySpeakMustStayReleased() {
        let (engine, backend) = waveEngine()
        engine.speak(text: "", tokens: [], from: 0, rate: 1, gender: .female)
        #expect(backend.isRunning == false)
        engine.resume()
        withKnownIssue("QA-014-m2: resume() re-begins the keep-alive that the empty speak released") {
            #expect(backend.isRunning == false)
        }
        engine.stop()
        #expect(backend.isRunning == false)
    }

    @Test func resumeAfterDeactivateMustStayReleased() throws {
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        let (engine, backend) = waveEngine()
        waveSpeak(engine)
        #expect(backend.isRunning == true)
        engine.deactivateAudioSession()
        #expect(backend.isRunning == false)
        engine.resume()
        withKnownIssue("QA-014-m2: a resume after the reader released the session re-holds the process") {
            #expect(backend.isRunning == false)
        }
        engine.stop()
        #expect(backend.isRunning == false)
    }

    @Test func pauseResumeResumeStartsTheEngineOncePerResumeAndNeverDoubleStarts() throws {
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        let (engine, backend) = waveEngine()
        waveSpeak(engine)
        #expect(backend.starts == 1)
        engine.pause()
        #expect(backend.isRunning == false)
        #expect(backend.stops == 1)
        engine.resume()
        engine.resume()
        #expect(backend.isRunning == true)
        #expect(backend.starts == 2)
        #expect(backend.doubleStarts == 0)
        engine.pause()
        #expect(backend.isRunning == false)
        #expect(backend.stops == 2)
        engine.stop()
        #expect(backend.stops == 2)
    }

    @Test func stopWhilePausedThenStopAgainLeavesNothingRunningAndWantedFalse() throws {
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        let (engine, backend) = waveEngine()
        waveSpeak(engine)
        engine.pause()
        engine.stop()
        engine.stop()
        #expect(backend.isRunning == false)
        #expect(engine.keepAlive.isWanted == false)
        #expect(backend.doubleStarts == 0)
    }

    @Test func speakAgainAfterStopRestartsTheKeepAliveExactlyOnce() throws {
        try #require(AppleSpeechEngine.resolveVoice(for: .female) != nil)
        let (engine, backend) = waveEngine()
        waveSpeak(engine)
        engine.stop()
        waveSpeak(engine)
        #expect(backend.isRunning == true)
        #expect(backend.starts == 2)
        #expect(backend.doubleStarts == 0)
        engine.stop()
        #expect(backend.isRunning == false)
    }
}
