import Testing
import Foundation
@testable import Cadence

@MainActor
private final class WorfPlayerBackend: HDPlaybackBackend {
    var isGraphBuilt = false
    var isEngineRunning = false
    var configurationChangeSource: AnyObject { self }
    private(set) var scheduledFrames = 0
    private(set) var playCount = 0
    private var started = false
    private var halted = false
    private var clock: Int?

    var playerFrames: Int? { isEngineRunning && started ? clock : nil }
    var isPaused: Bool { halted }

    func advance(_ frames: Int) {
        precondition(started && !halted && isEngineRunning, "the player's clock only runs while playing")
        clock = (clock ?? 0) + frames
    }

    func activateSession() throws {}
    func deactivateSession() throws {}
    func buildGraph(sampleRate: Double) throws { isGraphBuilt = true }
    func startEngine() throws { isEngineRunning = true }
    func stopEngine() { isEngineRunning = false }
    func schedule(_ samples: [Float]) { scheduledFrames += samples.count }
    func playPlayer() { playCount += 1; started = true; halted = false; if clock == nil { clock = 0 } }
    func pausePlayer() { halted = true }
    func stopPlayer() { started = false; halted = false; clock = nil; scheduledFrames = 0 }
    func setRate(_ rate: Float) {}
}

@MainActor
private func makeOutput() throws -> (AVAudioEngineHDOutput, WorfPlayerBackend) {
    let backend = WorfPlayerBackend()
    let output = AVAudioEngineHDOutput(backend: backend, notificationCenter: NotificationCenter())
    try output.prepare(sampleRate: 24_000)
    return (output, backend)
}

private func samples(_ n: Int) -> [Float] { [Float](repeating: 0.25, count: n) }

@Suite(.serialized) @MainActor
struct WorfTask047AudioTests {

    @Test func audioArrivingWhilePausedAfterAnUnderrunDoesNotMoveTheHighlightPastWhatWasHeard() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(100)
        backend.advance(50)
        #expect(out.playedFrames == 100)
        out.pause()
        out.enqueue(samples(100))
        #expect(out.playedFrames == 100, "new audio queued while paused must not count as heard")
        out.resume()
        #expect(out.playedFrames == 100)
        backend.advance(30)
        #expect(out.playedFrames == 130)
        backend.advance(70)
        #expect(out.playedFrames == 200)
    }

    @Test func theSameUnderrunWithoutPausingStillReanchors() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(150)
        out.enqueue(samples(100))
        #expect(out.playedFrames == 100)
        backend.advance(30)
        #expect(out.playedFrames == 130)
    }

    @Test func pauseMidBufferThenMoreAudioDoesNotReanchorAndResumesExactlyWhereItStopped() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(40)
        out.pause()
        out.enqueue(samples(100))
        #expect(out.playedFrames == 40)
        out.resume()
        backend.advance(60)
        #expect(out.playedFrames == 100)
        backend.advance(20)
        #expect(out.playedFrames == 120)
        backend.advance(80)
        #expect(out.playedFrames == 200)
    }

    @Test func severalChunksQueuedWhilePausedAfterAnUnderrunAllStayUnheardUntilPlayed() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(100)
        backend.advance(50)
        out.pause()
        out.enqueue(samples(100))
        out.enqueue(samples(100))
        #expect(out.playedFrames == 100)
        out.resume()
        backend.advance(150)
        #expect(out.playedFrames == 250)
        backend.advance(50)
        #expect(out.playedFrames == 300)
    }

    @Test func aSecondUnderrunAfterResumeReanchorsAgain() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(100)
        backend.advance(50)
        out.pause()
        out.enqueue(samples(100))
        out.resume()
        backend.advance(100)
        #expect(out.playedFrames == 200)
        backend.advance(70)
        out.pause()
        out.enqueue(samples(40))
        #expect(out.playedFrames == 200)
        out.resume()
        backend.advance(40)
        #expect(out.playedFrames == 240)
    }

    @Test func pausedUnderrunThenAudioThenPausedAgainBeforeResumeStaysConsistent() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(100)
        backend.advance(50)
        out.pause()
        out.enqueue(samples(100))
        out.pause()
        out.resume()
        backend.advance(10)
        #expect(out.playedFrames == 110)
    }

    @Test func pausedBeforeAnyAudioThenQueuedDoesNotStartPlayingUntilResumed() throws {
        let (out, backend) = try makeOutput()
        out.pause()
        out.enqueue(samples(100))
        #expect(backend.playCount == 0)
        #expect(out.playedFrames == 0)
        out.resume()
        #expect(backend.playCount == 1)
        backend.advance(60)
        #expect(out.playedFrames == 60)
    }

    @Test func stopClearsTheAnchorSoTheNextRunStartsFromZero() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(100)
        backend.advance(50)
        out.pause()
        out.enqueue(samples(100))
        out.stop()
        try out.prepare(sampleRate: 24_000)
        out.enqueue(samples(80))
        #expect(out.playedFrames == 0)
        backend.advance(25)
        #expect(out.playedFrames == 25)
    }

    @Test func playedFramesNeverExceedsWhatWasEnqueuedDuringALongPausedIdle() throws {
        let (out, backend) = try makeOutput()
        out.enqueue(samples(100))
        backend.advance(100)
        backend.advance(10_000)
        out.pause()
        out.enqueue(samples(50))
        #expect(out.playedFrames == 100)
        out.resume()
        backend.advance(50)
        #expect(out.playedFrames == 150)
    }
}
