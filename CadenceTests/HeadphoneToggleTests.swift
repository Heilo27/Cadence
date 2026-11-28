import Testing
import Foundation
@testable import Cadence

private final class ToggleSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] {
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
}

@MainActor
private struct ToggleRig {
    let output = InterruptionOutput()
    let engine: PocketSpeechEngine

    init() {
        var c = PocketSpeechEngine.Configuration()
        c.prepareTimeout = 120
        c.synthTimeout = 10
        c.alignTimeout = 0.15
        c.tick = .milliseconds(5)
        c.backPressurePoll = .milliseconds(10)
        c.stallLimit = 600
        engine = PocketSpeechEngine(synthesizer: ToggleSynth(), aligner: nil, output: output, configuration: c)
    }
}

@MainActor
private func toggleWaitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

private enum Press: CaseIterable, CustomStringConvertible {
    case toggle, command

    var description: String { self == .toggle ? "toggle" : "command" }
}

extension HDReadingSessionTests {

    @Test func headphoneButtonPausesAndResumesRepeatedlyOnTheAppleVoice() async throws {
        let env = try Env(installModels: false, enabled: nil)
        try await env.loadAndPickBigChapter()
        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        let run = env.session.appleEngine.runID
        var floor = env.session.highlightedTokenIndex

        for (cycle, press) in [Press.toggle, .command, .toggle, .command, .toggle].enumerated() {
            switch press {
            case .toggle: env.session.togglePlay()
            case .command: env.session.remotePause()
            }
            #expect(!env.session.isPlaying, "cycle \(cycle): paused")
            #expect(env.session.isPaused, "cycle \(cycle): resumable")
            #expect(env.session.appleEngine.paused, "cycle \(cycle): engine paused with the session")

            switch press {
            case .toggle: env.session.togglePlay()
            case .command: env.session.remotePlay()
            }
            #expect(env.session.isPlaying, "cycle \(cycle): resumed")
            #expect(!env.session.isPaused)
            #expect(!env.session.appleEngine.paused, "cycle \(cycle): engine resumed with the session")
            #expect(env.session.playbackPhase == .playing)
            #expect(env.session.appleEngine.runID == run, "cycle \(cycle): same buffer, never a new speak()")
            #expect(env.session.highlightedTokenIndex >= floor, "cycle \(cycle): never goes backwards")
            floor = env.session.highlightedTokenIndex
        }
        await env.tearDown()
    }

    @Test func mixedHeadphoneCommandsAlternateOnTheAppleVoice() async throws {
        let env = try Env(installModels: false, enabled: nil)
        try await env.loadAndPickBigChapter()
        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        let run = env.session.appleEngine.runID

        env.session.togglePlay()
        env.session.remotePlay()
        #expect(env.session.isPlaying)
        env.session.remotePause()
        env.session.togglePlay()
        #expect(env.session.isPlaying)
        env.session.togglePlay()
        env.session.remotePause()
        #expect(!env.session.isPlaying)
        #expect(env.session.isPaused)
        env.session.togglePlay()
        #expect(env.session.isPlaying)
        #expect(!env.session.appleEngine.paused)
        #expect(env.session.appleEngine.runID == run)
        await env.tearDown()
    }

    @Test func headphoneButtonPausesAndResumesRepeatedlyOnTheHDVoice() async throws {
        let rig = ToggleRig()
        let env = try Env(installModels: true, enabled: true, hdEngineFactory: { _ in rig.engine })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(await toggleWaitUntil { env.session.playbackPhase == .playing })

        var pauses = 0
        var resumes = 0
        for (cycle, press) in [Press.toggle, .command, .toggle, .command, .toggle].enumerated() {
            switch press {
            case .toggle: env.session.togglePlay()
            case .command: env.session.remotePause()
            }
            pauses += 1
            #expect(!env.session.isPlaying, "cycle \(cycle): paused")
            #expect(env.session.isPaused, "cycle \(cycle): resumable")
            #expect(rig.output.pauseCount == pauses, "cycle \(cycle): output paused exactly once per press")

            switch press {
            case .toggle: env.session.togglePlay()
            case .command: env.session.remotePlay()
            }
            resumes += 1
            #expect(env.session.isPlaying, "cycle \(cycle): resumed")
            #expect(env.session.playbackPhase == .playing, "cycle \(cycle): still HD")
            #expect(rig.output.resumeCount == resumes, "cycle \(cycle): output resumed exactly once per press")
            #expect(env.session.hdNotice == nil)
        }
        await env.tearDown()
    }
}
