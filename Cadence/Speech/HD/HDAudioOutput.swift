import Foundation
import AVFoundation

/// Where the HD engine's samples go. A seam so tests can run the whole engine
/// without audio hardware; production uses `AVAudioEngineHDOutput`.
@MainActor
protocol HDAudioOutput: AnyObject {
    /// Called if playback cannot continue (engine stopped, route lost, interrupted).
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

/// `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitTimePitch`.
@MainActor
final class AVAudioEngineHDOutput: HDAudioOutput {
    var onError: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var graphBuilt = false
    private var format: AVAudioFormat?
    private var sourceRate: Double = 24_000
    private var observers: [NSObjectProtocol] = []

    private var enqueuedFrames = 0
    /// Player-timeline frame that corresponds to source frame 0 (moved forward
    /// after an underrun, because the player's clock keeps running while idle).
    private var timelineOffset = 0
    private var lastPlayed = 0
    private var paused = false
    private var playing = false

    var playedFrames: Int {
        guard playing, let t = playerSampleTime() else { return lastPlayed }
        lastPlayed = max(lastPlayed, min(max(0, t - timelineOffset), enqueuedFrames))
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
        guard let format, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)

        // Underrun: everything queued has already played, so the player has been
        // idling while its clock ran on. Re-anchor so source frame `enqueuedFrames`
        // corresponds to "now".
        if playing, !paused, let t = playerSampleTime(), t - timelineOffset >= enqueuedFrames {
            timelineOffset = t - enqueuedFrames
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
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
        if engine.isRunning == false {
            do { try engine.start() } catch { onError?("Audio engine would not restart: \(error.localizedDescription)"); return }
        }
        player.play()
        playing = true
    }

    func stop() {
        player.stop()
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
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - Private

    private func playerSampleTime() -> Int? {
        guard let nodeTime = player.lastRenderTime,
              let pt = player.playerTime(forNodeTime: nodeTime), pt.sampleRate > 0
        else { return nil }
        return Int((Double(pt.sampleTime) * sourceRate / pt.sampleRate).rounded())
    }

    private func installObservers() {
        removeObservers()
        let center = NotificationCenter.default
        // A hardware format change (Bluetooth connect, sample-rate switch) stops
        // the engine and drops the player's queue. Recovering mid-sentence would
        // mean re-synthesizing; the engine reports failure and the session falls
        // back to the standard voice instead.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onError?("Audio route changed.") }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in self?.onError?("Audio was interrupted.") }
        })
    }

    private func removeObservers() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }
}

enum HDOutputError: Error { case badFormat }
