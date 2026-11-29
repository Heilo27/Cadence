import Testing
import Foundation
import AVFoundation
@testable import Cadence

private final class QueueingSynth: SpeechSynthesizing, @unchecked Sendable {
    var delegate: (any AVSpeechSynthesizerDelegate)?
    private(set) var queue: [AVSpeechUtterance] = []
    private(set) var stopCalls = 0
    private(set) var pauseCalls = 0
    private(set) var continueCalls = 0
    private(set) var queueWhenPausedOrContinued: [Int] = []

    var isSpeaking: Bool { false }

    func speak(_ utterance: AVSpeechUtterance) { queue.append(utterance) }

    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stopCalls += 1
        let hadQueue = !queue.isEmpty
        queue.removeAll()
        return hadQueue
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        pauseCalls += 1
        queueWhenPausedOrContinued.append(queue.count)
        return false
    }

    func continueSpeaking() -> Bool {
        continueCalls += 1
        queueWhenPausedOrContinued.append(queue.count)
        return true
    }
}

extension HDReadingSessionTests {
    @Test func appleRestartBeforeTheFirstUtteranceStartsDropsTheSupersededQueue() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        let synth = QueueingSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()

        env.session.play()
        let firstRun = synth.queue.count
        #expect(firstRun > 0, "the first play queues sentences")

        env.session.play()
        #expect(synth.stopCalls >= 1, "the restart stops the synthesizer even though it has not reported speaking yet")
        #expect(synth.queue.count == firstRun, "only the restarted run is queued, not the superseded one as well")

        env.session.appleEngine.pause()
        env.session.appleEngine.resume()
        #expect(synth.queueWhenPausedOrContinued.allSatisfy { $0 == firstRun }, "pause and continue act on a single run's queue")
        await env.tearDown()
    }
}
