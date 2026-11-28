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

/// The audio hardware behind `AVAudioEngineHDOutput`: session, engine and player node.
/// A seam so tests can drive the output's frame arithmetic and rebuild policy without audio
/// hardware. Every frame count here is in SOURCE frames (the rate given to `buildGraph`).
@MainActor
protocol HDPlaybackBackend: AnyObject {
    var isGraphBuilt: Bool { get }
    var isEngineRunning: Bool { get }
    /// The object whose `AVAudioEngineConfigurationChange` notification means "the engine stopped".
    var configurationChangeSource: AnyObject { get }
    /// The player's own clock in source frames since it last started, or nil when it has none
    /// (stopped, or the engine is down).
    var playerFrames: Int? { get }

    func activateSession() throws
    func deactivateSession() throws
    /// Builds the player -> time-pitch -> mixer graph on first use; later calls only note the rate.
    func buildGraph(sampleRate: Double) throws
    func startEngine() throws
    func stopEngine()
    func schedule(_ samples: [Float])
    func playPlayer()
    func pausePlayer()
    /// Stops the player and discards every buffer scheduled on it; its clock restarts at zero.
    func stopPlayer()
    func setRate(_ rate: Float)
}

/// `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitTimePitch`.
@MainActor
final class SystemHDPlaybackBackend: HDPlaybackBackend {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var format: AVAudioFormat?
    private var sourceRate: Double = 24_000
    private(set) var isGraphBuilt = false

    var isEngineRunning: Bool { engine.isRunning }
    var configurationChangeSource: AnyObject { engine }

    var playerFrames: Int? {
        guard let nodeTime = player.lastRenderTime,
              let pt = player.playerTime(forNodeTime: nodeTime), pt.sampleRate > 0
        else { return nil }
        return Int((Double(pt.sampleTime) * sourceRate / pt.sampleRate).rounded())
    }

    func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        do { try session.setActive(true) }
        catch { RemoteDiagnostics.sessionActivation(active: true, error: error); throw error }
        RemoteDiagnostics.sessionActivation(active: true, error: nil)
    }

    func deactivateSession() throws {
        do { try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation]) }
        catch { RemoteDiagnostics.sessionActivation(active: false, error: error); throw error }
        RemoteDiagnostics.sessionActivation(active: false, error: nil)
    }

    func buildGraph(sampleRate: Double) throws {
        sourceRate = sampleRate
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                      channels: 1, interleaved: false)
        else { throw HDOutputError.badFormat }
        if !isGraphBuilt {
            engine.attach(player)
            engine.attach(timePitch)
            engine.connect(player, to: timePitch, format: fmt)
            engine.connect(timePitch, to: engine.mainMixerNode, format: fmt)
            isGraphBuilt = true
        }
        format = fmt
    }

    func startEngine() throws {
        engine.prepare()
        try engine.start()
    }

    func stopEngine() { engine.stop() }

    func schedule(_ samples: [Float]) {
        guard !samples.isEmpty, let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    func playPlayer() { player.play() }
    func pausePlayer() { player.pause() }
    func stopPlayer() { player.stop() }
    func setRate(_ rate: Float) { timePitch.rate = rate }
}

/// Plays the HD voice's samples and keeps playing across the system taking the audio engine
/// away (route change, interruption), continuing at the exact frame the listener reached.
@MainActor
final class AVAudioEngineHDOutput: HDAudioOutput {
    var onError: ((String) -> Void)?

    private let backend: HDPlaybackBackend
    private let center: NotificationCenter
    // Removed from `deinit`, which is nonisolated (same pattern as `AudioSessionEventMonitor`).
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// How long to wait before asking again after a restart the system refused as if the audio
    /// were busy, and how long (from the first refusal) to keep asking before reporting it. The
    /// budget is time, not a count: a burst of configuration changes each try a restart and must
    /// not use it up.
    private let restartRetryDelay: Duration
    private let restartRetryWindow: Duration
    private let now: @MainActor () -> ContinuousClock.Instant
    /// When the current run of refused restarts began; nil when none is in progress.
    private var firstRefusal: ContinuousClock.Instant?
    nonisolated(unsafe) private var retryTask: Task<Void, Never>?
    /// Bumped by `stop()`. A rebuild a configuration change queued before the stop carries the old
    /// value and is dropped, so a stopped (or deactivated) output is not brought back to life.
    private var stopEpoch = 0

    init(backend: HDPlaybackBackend = SystemHDPlaybackBackend(),
         notificationCenter: NotificationCenter = .default,
         restartRetryDelay: Duration = .seconds(1),
         restartRetryWindow: Duration = .seconds(5),
         now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.backend = backend
        center = notificationCenter
        self.restartRetryDelay = restartRetryDelay
        self.restartRetryWindow = restartRetryWindow
        self.now = now
    }

    /// Without this the notification centre keeps the observer blocks alive after the output
    /// is gone, until the next `deactivateAudioSession` that may never come.
    deinit {
        observers.forEach { center.removeObserver($0) }
        retryTask?.cancel()
    }

    private var enqueuedFrames = 0
    private var backlog = UnplayedAudio()
    /// Player-timeline frame that corresponds to source frame 0 (moved forward
    /// after an underrun, because the player's clock keeps running while idle).
    private var timelineOffset = 0
    private var lastPlayed = 0
    private var paused = false
    /// True while the player node has been told to play (running or paused mid-buffer).
    private var playing = false
    /// A system interruption (call, Siri, alarm) is in progress. Seen from the output's own
    /// observer so that it holds even if the engine stops before the session's pause arrives.
    private var interrupted = false
    /// The engine was taken away while we were paused or interrupted, so the rebuild waits
    /// for the interruption to end or the next `resume()`.
    private var needsRebuild = false

    var playedFrames: Int {
        guard playing, let t = backend.playerFrames else { return lastPlayed }
        lastPlayed = max(lastPlayed, min(max(0, t - timelineOffset), enqueuedFrames))
        backlog.discardPlayed(upTo: lastPlayed)
        return lastPlayed
    }

    func prepare(sampleRate: Double) throws {
        stop()
        try backend.activateSession()
        try backend.buildGraph(sampleRate: sampleRate)
        try backend.startEngine()
        installObservers()
    }

    func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty else { return }

        // Underrun: everything queued has already played, so the player has been
        // idling while its clock ran on. Re-anchor so source frame `enqueuedFrames`
        // corresponds to "now".
        if playing, !paused, let t = backend.playerFrames, t - timelineOffset >= enqueuedFrames {
            timelineOffset = t - enqueuedFrames
        }
        backend.schedule(samples)
        backlog.append(samples)
        enqueuedFrames += samples.count
        if !playing && !paused {
            backend.playPlayer()
            playing = true
        }
    }

    func setPlaybackRate(_ rate: Double) {
        backend.setRate(Self.clampedPlaybackRate(rate))
    }

    /// The reader's whole speed range (0.5x...3x). AVAudioUnitTimePitch accepts 1/32...32,
    /// so the clamp only guards bad input; it used to stop at 2.0 and silently capped 2.5x and 3x.
    static func clampedPlaybackRate(_ rate: Double) -> Float {
        Float(min(max(rate, SpeechTuning.speedRange.lowerBound), SpeechTuning.speedRange.upperBound))
    }

    func pause() {
        // Read the clock first: if the system takes the engine away next, the position
        // captured here is the one the rebuild continues from.
        if playing {
            _ = playedFrames
            backend.pausePlayer()
        }
        paused = true
    }

    func resume() {
        paused = false
        // An explicit resume is the user taking audio back. The system does not promise an
        // interruption-ended notification, so an interruption we saw begin and never saw end must
        // not hold the rebuild back (it left the engine stopped until the watchdog failed the
        // session). If the system still refuses, `rebuildEngine` retries within its window.
        if interrupted {
            interrupted = false
            firstRefusal = nil
            NarrationTrace.shared.record("hd.output resume clears unended interruption")
        }
        // The system may have stopped the engine while we were paused or interrupted.
        // Rebuild from the last played frame rather than trusting what survived in the player.
        if needsRebuild || !backend.isEngineRunning {
            rebuildEngine()
            return
        }
        guard enqueuedFrames > 0 else { return }
        backend.playPlayer()
        playing = true
    }

    func stop() {
        backend.stopPlayer()
        backlog.removeAll()
        enqueuedFrames = 0
        timelineOffset = 0
        lastPlayed = 0
        paused = false
        playing = false
        needsRebuild = false
        stopEpoch += 1
        cancelRestartRetry()
    }

    func deactivateAudioSession() {
        stop()
        backend.stopEngine()
        removeObservers()
        do { try backend.deactivateSession() }
        catch { Log.speech.error("HD.output: audio session deactivation failed: \(error.localizedDescription, privacy: .public)") }
    }

    // MARK: - Engine rebuild

    /// Bring the audio engine back after the system stopped it (route change, interruption)
    /// and carry on from the frame the listener had reached.
    ///
    /// While paused or interrupted nothing is restarted: the rebuild is deferred to the end of
    /// the interruption or the next `resume()`. A restart that fails because of an interruption
    /// is deferred the same way. Only a failure with no interruption to blame is reported, and
    /// that is the one case that should fall back to Apple.
    func rebuildEngine() {
        guard backend.isGraphBuilt else { return }
        if paused || interrupted {
            needsRebuild = true
            return
        }
        // Frames played so far, from the player's clock if it still has one, else the last
        // position captured by `playedFrames`/`pause()`.
        let resumeAt = playedFrames
        backlog.discardPlayed(upTo: resumeAt)
        backend.stopPlayer()                 // discards the scheduled buffers; its clock restarts at zero
        playing = false
        timelineOffset = -resumeAt           // so source frame `resumeAt` is player time zero
        lastPlayed = resumeAt
        do {
            try backend.activateSession()
            try backend.startEngine()
        } catch {
            // `interrupted` was ruled out by the guard above, so no `.ended` notification is coming
            // for this refusal: ask again by ourselves until the window since the first refusal
            // closes, then report.
            let current = now()
            let first = Self.isInterruptionError(error) ? (firstRefusal ?? current) : nil
            if let first, first.duration(to: current) < restartRetryWindow {
                firstRefusal = first
                needsRebuild = true
                scheduleRestartRetry()
                Log.speech.notice("HD.output: engine restart refused as busy, retrying: \(error.localizedDescription, privacy: .public)")
            } else {
                cancelRestartRetry()
                needsRebuild = false
                NarrationTrace.shared.record("hd.output engine would not restart: \(error.localizedDescription)")
                onError?("Audio engine would not restart: \(error.localizedDescription)")
            }
            return
        }
        needsRebuild = false
        cancelRestartRetry()
        // Always put the unplayed backlog back, so it plays instead of being repeated or lost.
        for chunk in backlog.remaining(from: resumeAt) { backend.schedule(chunk) }
        // With nothing left to play the player stays idle (`playing` false), and the next
        // `enqueue` starts it from zero, which is where `timelineOffset` already points.
        if enqueuedFrames > resumeAt {
            backend.playPlayer()
            playing = true
        }
        Log.speech.notice("HD.output: engine rebuilt at frame \(resumeAt)")
        NarrationTrace.shared.record("hd.output engine rebuilt at frame \(resumeAt)")
    }

    private func scheduleRestartRetry() {
        retryTask?.cancel()
        let delay = restartRetryDelay
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            if self.needsRebuild { self.rebuildEngine() }
        }
    }

    private func cancelRestartRetry() {
        retryTask?.cancel()
        retryTask = nil
        firstRefusal = nil
    }

    /// Session errors the system returns while another app holds the audio (a call, Siri). They
    /// are OSStatus codes; the same number in another domain is some other error.
    static func isInterruptionError(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSOSStatusErrorDomain,
              let code = AVAudioSession.ErrorCode(rawValue: ns.code) else { return false }
        return [.insufficientPriority, .cannotInterruptOthers, .isBusy].contains(code)
    }

    // MARK: - Observers

    private func installObservers() {
        removeObservers()
        interrupted = false
        // A hardware format change (Bluetooth connect, sample-rate switch) stops the engine
        // and drops the player's queue. That is routine, not a failure: rebuild and keep
        // going. Pausing for an interruption or an unplugged device is handled one level up,
        // by the reading session, for both engines.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: backend.configurationChangeSource, queue: .main) { [weak self] _ in
            // `queue: .main`, so this runs on the main actor; the epoch is read now, not after the hop.
            let epoch = MainActor.assumeIsolated { self?.stopEpoch }
            Task { @MainActor in
                guard let self, self.stopEpoch == epoch else { return }
                NarrationTrace.shared.record("hd.output engine configuration change")
                self.rebuildEngine()
            }
        })
        // Only tracks whether an interruption is in progress, so a configuration change that
        // lands during one is deferred. Pause and resume stay the session's decision
        // (see `AudioSessionEventMonitor`); this never resumes playback by itself.
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in self?.interruptionChanged(began: type == .began) }
        })
    }

    private func interruptionChanged(began: Bool) {
        interrupted = began
        NarrationTrace.shared.record(began ? "hd.output interruption began" : "hd.output interruption ended")
        // Whatever refusals came before, the interruption changes what the system will allow: the
        // next refusal starts a fresh window.
        firstRefusal = nil
        // The interruption is over; if the engine was lost during it and we are not held by
        // a pause, bring it back now. Otherwise `resume()` does it.
        if !began, needsRebuild, !paused { rebuildEngine() }
    }

    private func removeObservers() {
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
    }
}

enum HDOutputError: Error { case badFormat }
