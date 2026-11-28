import Foundation
import AVFoundation

/// What the keep-alive needs from an audio engine. A protocol so tests can drive it without
/// real audio hardware.
@MainActor
protocol NarrationKeepAliveBackend: AnyObject {
    var isRunning: Bool { get }
    /// The object whose `AVAudioEngineConfigurationChange` means "the engine stopped under us".
    var configurationChangeSource: AnyObject { get }
    func start() throws
    func stop()
}

/// A running `AVAudioEngine` rendering silence, looped.
@MainActor
final class SilentEngineBackend: NarrationKeepAliveBackend {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var silence: AVAudioPCMBuffer?

    var isRunning: Bool { engine.isRunning }
    var configurationChangeSource: AnyObject { engine }

    func start() throws {
        if silence == nil {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
                                             channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)
            else { throw HDOutputError.badFormat }
            buffer.frameLength = 44_100            // a new buffer is zero-filled: one second of silence
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            silence = buffer
        }
        guard let silence else { return }
        // `stop()` discards what the player had scheduled, but a configuration-change restart
        // reaches here with the engine stopped and the player still holding its old loop. Stop
        // the player first so the buffer is scheduled once, not stacked on top of the old one.
        player.stop()
        player.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
        engine.prepare()
        try engine.start()
        player.play()
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}

/// Keeps the app's own audio I/O running while Apple-voice narration plays, so iOS keeps the
/// process alive with the screen locked.
///
/// `AVSpeechSynthesizer` renders in a system daemon, so while it speaks the app itself produces
/// no audio. Narration is queued a few sentences at a time and refilled from the app's
/// `didFinish` callback (see `AppleSpeechEngine.fillBuffer`); if iOS suspends the app, the queue
/// plays out in the daemon and nothing refills it, so narration stops after the queued
/// sentences. A running engine is audio the app is producing, which the audio background mode
/// protects. It is silent, runs only between `begin()` and `end()`, and `end()` (pause, stop,
/// end of book) stops the I/O so the app can suspend again.
///
/// It depends on nothing but the audio session the engine has already activated: no prosody or
/// background-processing task.
@MainActor
final class NarrationKeepAlive {
    private let backend: NarrationKeepAliveBackend
    private let center: NotificationCenter
    // Removed from `deinit`, which is nonisolated (same pattern as `AudioSessionEventMonitor`).
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    /// True between `begin()` and `end()`: narration wants the process kept alive.
    private(set) var isWanted = false

    #if DEBUG
    var diagnosticsBackendRunning: Bool { backend.isRunning }
    #endif

    init(backend: NarrationKeepAliveBackend = SilentEngineBackend(),
         center: NotificationCenter = .default) {
        self.backend = backend
        self.center = center
        // A route change or interruption stops the engine; if narration still wants it, restart.
        observer = center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                      object: backend.configurationChangeSource,
                                      queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engineConfigurationChanged() }
        }
    }

    // Isolated so it can stop the backend: a keep-alive dropped while wanted must not leave the
    // silent engine running (and the process held awake) with nothing left to end it.
    isolated deinit {
        if let observer { center.removeObserver(observer) }
        backend.stop()
    }

    /// Narration started or resumed. Idempotent: a call while already running changes nothing.
    func begin() {
        isWanted = true
        startIfNeeded(reason: "begin")
    }

    /// Narration paused, stopped or ended. Stops the I/O so the app can suspend.
    func end() {
        guard isWanted || backend.isRunning else { return }
        isWanted = false
        backend.stop()
        NarrationTrace.shared.record("keepAlive end")
    }

    private func engineConfigurationChanged() {
        NarrationTrace.shared.record("keepAlive configChange wanted=\(isWanted) running=\(backend.isRunning)")
        guard isWanted else { return }
        startIfNeeded(reason: "configChange")
    }

    private func startIfNeeded(reason: String) {
        guard isWanted, !backend.isRunning else { return }
        do {
            try backend.start()
            NarrationTrace.shared.record("keepAlive start (\(reason))")
        } catch {
            // Not fatal: narration still plays in the foreground; only the locked-screen
            // guarantee is lost. Logged so a locked-phone run shows why.
            Log.speech.error("NarrationKeepAlive: engine start failed: \(error.localizedDescription, privacy: .public)")
            NarrationTrace.shared.record("keepAlive start FAILED (\(reason)): \(error.localizedDescription)")
        }
    }
}
