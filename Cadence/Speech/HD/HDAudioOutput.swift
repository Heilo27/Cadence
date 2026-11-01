import Foundation
import AVFoundation

/// Where the HD engine's samples go. A seam so tests can run the whole engine
/// without audio hardware; production uses `AVAudioEngineHDOutput`.
@MainActor
protocol HDAudioOutput: AnyObject {
    /// Called only if playback genuinely cannot continue (the audio engine would not
    /// restart). An interruption (call, Siri, alarm) or a route change is NOT an error:
    /// the session pauses and resumes the output, and the output rebuilds itself.
    var onError: ((String) -> Void)? { get set }
    /// Source frames (at the rate given to `prepare`) that have actually been
    /// played. Independent of the playback speed, so word timing computed in
    /// source time stays valid at any rate. Never exceeds the frames enqueued.
    var playedFrames: Int { get }

    func prepare(sampleRate: Double) throws
    /// Append mono Float32 samples to the end of the queue and start playing if not paused.
    func enqueue(_ samples: [Float])
    /// 1.0 = natural speed. Pitch is preserved.
    func setPlaybackRate(_ rate: Double)
    func pause()
    func resume()
    /// Drop everything queued and stop. The output can be `prepare`d again.
    func stop()
    func deactivateAudioSession()
}

/// Audio handed to the player that may not have finished playing yet. Kept so that a
/// rebuilt audio engine (route change, interruption) can continue at the exact frame the
/// listener reached instead of dropping the queue and forcing a re-synthesis.
/// Frames are source frames, counted from the first `append` after `removeAll`.
struct UnplayedAudio {
    private var segments: [(start: Int, samples: [Float])] = []
    private(set) var totalFrames = 0

    mutating func append(_ samples: [Float]) {
        segments.append((totalFrames, samples))
        totalFrames += samples.count
    }

    /// Forget segments that have fully played, so memory stays bounded to the look-ahead.
    mutating func discardPlayed(upTo played: Int) {
        segments.removeAll { $0.start + $0.samples.count <= played }
    }

    /// Everything from source frame `played` onward, in queue order.
    func remaining(from played: Int) -> [[Float]] {
        segments.compactMap { seg in
            let end = seg.start + seg.samples.count
            guard end > played else { return nil }
            let skip = max(0, played - seg.start)
            return skip == 0 ? seg.samples : Array(seg.samples[skip...])
        }
    }

    mutating func removeAll() {
        segments.removeAll()
        totalFrames = 0
    }
}

/// `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitTimePitch`.
@MainActor
final class AVAudioEngineHDOutput: HDAudioOutput {
    var onError: ((String) -> Void)?

    private let center: NotificationCenter

    init(notificationCenter: NotificationCenter = .default) {
        center = notificationCenter
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var graphBuilt = false
    private var format: AVAudioFormat?
    private var sourceRate: Double = 24_000
    private var observers: [NSObjectProtocol] = []

    private var enqueuedFrames = 0
    private var backlog = UnplayedAudio()
    /// Player-timeline frame that corresponds to source frame 0 (moved forward
    /// after an underrun, because the player's clock keeps running while idle).
    private var timelineOffset = 0
    private var lastPlayed = 0
    private var paused = false
    private var playing = false

    var playedFrames: Int {
        guard playing, let t = playerSampleTime() else { return lastPlayed }
        lastPlayed = max(lastPlayed, min(max(0, t - timelineOffset), enqueuedFrames))
        backlog.discardPlayed(upTo: lastPlayed)
        return lastPlayed
    }

    func prepare(sampleRate: Double) throws {
        stop()
        sourceRate = sampleRate
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)

        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                      channels: 1, interleaved: false)
        else { throw HDOutputError.badFormat }
        if !graphBuilt {
            engine.attach(player)
            engine.attach(timePitch)
            engine.connect(player, to: timePitch, format: fmt)
            engine.connect(timePitch, to: engine.mainMixerNode, format: fmt)
            graphBuilt = true
        }
        format = fmt
        engine.prepare()
        try engine.start()
        installObservers()
    }

    func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty, let buffer = makeBuffer(samples) else { return }

        // Underrun: everything queued has already played, so the player has been
        // idling while its clock ran on. Re-anchor so source frame `enqueuedFrames`
        // corresponds to "now".
        if playing, !paused, let t = playerSampleTime(), t - timelineOffset >= enqueuedFrames {
            timelineOffset = t - enqueuedFrames
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        backlog.append(samples)
        enqueuedFrames += samples.count
        if !playing && !paused {
            player.play()
            playing = true
        }
    }

    func setPlaybackRate(_ rate: Double) {
        timePitch.rate = Self.clampedPlaybackRate(rate)
    }

    /// The reader's whole speed range (0.5x...3x). AVAudioUnitTimePitch accepts 1/32...32,
    /// so the clamp only guards bad input; it used to stop at 2.0 and silently capped 2.5x and 3x.
    static func clampedPlaybackRate(_ rate: Double) -> Float {
        Float(min(max(rate, SpeechTuning.speedRange.lowerBound), SpeechTuning.speedRange.upperBound))
    }

    func pause() {
        paused = true
        if playing { player.pause() }
    }

    func resume() {
        paused = false
        guard enqueuedFrames > 0 else { return }
        // After an interruption the system stopped the engine (and the session). Rebuild
        // from the last played frame rather than trusting what survived in the player.
        if engine.isRunning == false {
            rebuildEngine()
            return
        }
        player.play()
        playing = true
    }

    func stop() {
        player.stop()
        backlog.removeAll()
        enqueuedFrames = 0
        timelineOffset = 0
        lastPlayed = 0
        paused = false
        playing = false
    }

    func deactivateAudioSession() {
        stop()
        engine.stop()
        removeObservers()
        do { try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation]) }
        catch { Log.speech.error("HD.output: audio session deactivation failed: \(error.localizedDescription, privacy: .public)") }
    }

    // MARK: - Private

    private func playerSampleTime() -> Int? {
        guard let nodeTime = player.lastRenderTime,
              let pt = player.playerTime(forNodeTime: nodeTime), pt.sampleRate > 0
        else { return nil }
        return Int((Double(pt.sampleTime) * sourceRate / pt.sampleRate).rounded())
    }

    private func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    /// Bring the audio engine back after the system stopped it (route change, interruption)
    /// and carry on from the frame the listener had reached. Reports an error only if the
    /// engine genuinely will not start; that is the one case that should fall back to Apple.
    private func rebuildEngine() {
        guard graphBuilt else { return }
        let resumeAt = playedFrames
        backlog.discardPlayed(upTo: resumeAt)
        player.stop()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            engine.prepare()
            try engine.start()
        } catch {
            onError?("Audio engine would not restart: \(error.localizedDescription)")
            return
        }
        // The stopped player's clock restarts at zero, so source frame `resumeAt` is time zero.
        timelineOffset = -resumeAt
        lastPlayed = resumeAt
        for chunk in backlog.remaining(from: resumeAt) {
            if let buffer = makeBuffer(chunk) { player.scheduleBuffer(buffer, completionHandler: nil) }
        }
        if !paused, enqueuedFrames > resumeAt {
            player.play()
            playing = true
        }
        Log.speech.notice("HD.output: engine rebuilt at frame \(resumeAt)")
    }

    private func installObservers() {
        removeObservers()
        // A hardware format change (Bluetooth connect, sample-rate switch) stops the engine
        // and drops the player's queue. That is routine, not a failure: rebuild and keep
        // going. Interruptions and unplugged-device pauses are handled one level up, by the
        // reading session, for both engines.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.rebuildEngine() }
        })
    }

    private func removeObservers() {
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
    }
}

enum HDOutputError: Error { case badFormat }
