import Testing
import Foundation
import AVFoundation
@testable import Cadence

// TASK-014: Apple-voice narration must not depend on the app being foregrounded or on any
// prosody task. These cover the keep-alive's own state machine and when the Apple engine
// turns it on and off. They cannot show iOS keeping a locked phone awake; that needs a device.

@MainActor
private final class FakeBackend: NarrationKeepAliveBackend {
    var starts = 0
    var stops = 0
    var failNextStart = false
    private(set) var isRunning = false
    let source = NSObject()
    var configurationChangeSource: AnyObject { source }

    struct Refused: Error {}
    func start() throws {
        if failNextStart { failNextStart = false; throw Refused() }
        starts += 1
        isRunning = true
    }
    func stop() { stops += 1; isRunning = false }
    /// What the system does on a route change: the engine is stopped under us.
    func systemStopsEngine() { isRunning = false }
}

@MainActor
private struct Rig {
    let backend = FakeBackend()
    let center = NotificationCenter()
    let keepAlive: NarrationKeepAlive
    init() { keepAlive = NarrationKeepAlive(backend: backend, center: center) }
    func postConfigurationChange() {
        center.post(name: .AVAudioEngineConfigurationChange, object: backend.source)
    }
}

@MainActor
private func engineWithFakeKeepAlive() -> (AppleSpeechEngine, FakeBackend) {
    let rig = Rig()
    let engine = AppleSpeechEngine()
    engine.sessionControl = .init(activate: {}, deactivate: {})
    engine.keepAlive = rig.keepAlive
    return (engine, rig.backend)
}

@MainActor
struct NarrationKeepAliveTests {

    // MARK: The keep-alive itself

    @Test func beginStartsOnceAndIsIdempotent() {
        let rig = Rig()
        rig.keepAlive.begin()
        rig.keepAlive.begin()
        #expect(rig.backend.starts == 1)
        #expect(rig.backend.isRunning)
    }

    @Test func endStopsTheIOSoTheAppCanSuspend() {
        let rig = Rig()
        rig.keepAlive.begin()
        rig.keepAlive.end()
        #expect(!rig.backend.isRunning)
        #expect(!rig.keepAlive.isWanted)
    }

    @Test func endWithoutBeginDoesNothing() {
        let rig = Rig()
        rig.keepAlive.end()
        #expect(rig.backend.stops == 0)
    }

    @Test func aRouteChangeThatStopsTheEngineRestartsItWhileWanted() {
        let rig = Rig()
        rig.keepAlive.begin()
        rig.backend.systemStopsEngine()
        rig.postConfigurationChange()
        #expect(rig.backend.starts == 2)
        #expect(rig.backend.isRunning)
    }

    @Test func aConfigurationChangeAfterEndDoesNotRestart() {
        let rig = Rig()
        rig.keepAlive.begin()
        rig.keepAlive.end()
        rig.postConfigurationChange()
        #expect(rig.backend.starts == 1)
        #expect(!rig.backend.isRunning)
    }

    @Test func aFailedStartIsNotFatalAndTheNextBeginRetries() {
        let rig = Rig()
        rig.backend.failNextStart = true
        rig.keepAlive.begin()
        #expect(!rig.backend.isRunning)
        rig.keepAlive.begin()
        #expect(rig.backend.isRunning)
    }

    // MARK: The Apple engine's use of it

    private static let text = "One sentence here. Another sentence follows. And a third one."

    private func speak(_ engine: AppleSpeechEngine) {
        engine.speak(text: Self.text, tokens: Tokenizer.tokenize(Self.text), from: 0, rate: 1, gender: .female)
    }

    @Test func speakingKeepsTheProcessAliveWithoutAnyProsodyTask() {
        let (engine, backend) = engineWithFakeKeepAlive()
        #expect(engine.enricher == nil)              // no prosody pass anywhere in this engine
        speak(engine)
        #expect(backend.isRunning)
        engine.stop()
    }

    @Test func pauseReleasesItAndResumeTakesItAgain() {
        let (engine, backend) = engineWithFakeKeepAlive()
        speak(engine)
        engine.pause()
        #expect(!backend.isRunning, "a paused narration must let the app suspend")
        engine.resume()
        #expect(backend.isRunning)
        engine.stop()
    }

    @Test func stopAndEndOfBookReleaseIt() {
        let (engine, backend) = engineWithFakeKeepAlive()
        speak(engine)
        engine.stop()
        #expect(!backend.isRunning)
        speak(engine)
        engine.deactivateAudioSession()              // what the session does at the end of a book
        #expect(!backend.isRunning)
    }

    @Test func changingChapterNeverDropsItOnALockedPhone() {
        let (engine, backend) = engineWithFakeKeepAlive()
        speak(engine)
        speak(engine)                                // the next chapter, or a seek
        #expect(backend.starts == 1)
        #expect(backend.stops == 0)
        engine.stop()
    }
}
