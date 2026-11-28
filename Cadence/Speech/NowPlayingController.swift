import Foundation
import MediaPlayer
import UIKit

/// Bridges a reading session to the system Now Playing surfaces — the lock
/// screen, Control Center, and CarPlay — so the book can be controlled without
/// unlocking the phone. Essential for the eyes-free / driving use case.
///
/// Wires:
///   • play / pause / toggle
///   • skip ±15s   → nudges the read forward/back by a word estimate
///   • next / prev track → next / previous chapter
///   • playback rate → reading speed
/// and publishes title / author / cover / progress to the lock screen.
@MainActor
final class NowPlayingController {
    private weak var session: ReadingSession?
    private var configured = false

    /// The skip interval for the ±15s buttons.
    private let skipSeconds: Double = 15
    /// Rough words-per-second at 1× for translating a 15s skip into a word jump.
    /// (Average reading-aloud pace ~2.75 wps; scaled by the current rate.)
    private let baseWordsPerSecond: Double = 2.75

    func attach(to session: ReadingSession) {
        self.session = session
        RemoteDiagnostics.start()
        if let cover = session.coverArtwork { buildArtwork(from: cover) }
        configureCommandsOnce()
    }

    // MARK: Remote commands

    private func configureCommandsOnce() {
        guard !configured else { return }
        configured = true
        let center = MPRemoteCommandCenter.shared()
        // The command center is process-global; a new reader session must not
        // stack another set of targets on top of a previous session's. Clear
        // first so only this controller's handlers are active.
        for c in Self.allCommands(center) { c.removeTarget(nil) }

        center.playCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("play", session: self?.session) {
                self?.session?.remotePlay(); self?.refresh()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("pause", session: self?.session) {
                self?.session?.remotePause(); self?.refresh()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("togglePlayPause", session: self?.session) {
                self?.session?.togglePlay(); self?.refresh()
            }
            return .success
        }

        // ±15s skip.
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipSeconds)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipSeconds)]
        center.skipForwardCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("skipForward", session: self?.session) { self?.skip(by: +1) }
            return .success
        }
        center.skipBackwardCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("skipBackward", session: self?.session) { self?.skip(by: -1) }
            return .success
        }

        // Chapter skip on the next/previous-track buttons.
        center.nextTrackCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("nextTrack", session: self?.session) {
                self?.session?.nextChapter(); self?.refresh()
            }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            RemoteDiagnostics.command("previousTrack", session: self?.session) {
                self?.session?.previousChapter(); self?.refresh()
            }
            return .success
        }

        // Playback rate → reading speed.
        center.changePlaybackRateCommand.supportedPlaybackRates =
            SpeechTuning.speedSteps.map { NSNumber(value: $0) }
        center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            RemoteDiagnostics.command("changePlaybackRate", session: self?.session) {
                self?.session?.setSpeechRate(SpeechTuning.snappedSpeed(Double(e.playbackRate)))
                self?.refresh()
            }
            return .success
        }

        // Explicitly enable the commands we handle and disable the rest — a stray
        // enabled command with no handler can suppress the whole control set.
        for c in [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
                  center.skipForwardCommand, center.skipBackwardCommand,
                  center.nextTrackCommand, center.previousTrackCommand,
                  center.changePlaybackRateCommand] {
            c.isEnabled = true
        }
        for c in [center.seekForwardCommand, center.seekBackwardCommand,
                  center.changePlaybackPositionCommand, center.ratingCommand,
                  center.likeCommand, center.dislikeCommand, center.bookmarkCommand] {
            c.isEnabled = false
        }

        // Become the app that receives remote-control events.
        UIApplication.shared.beginReceivingRemoteControlEvents()
    }

    /// Remove this controller's handlers and clear the lock-screen entry. Call
    /// when the reader closes so a stale session's closures don't linger on the
    /// process-global command center.
    func detach() {
        clear()
        for c in Self.allCommands(MPRemoteCommandCenter.shared()) { c.removeTarget(nil) }
        configured = false
    }

    private static func allCommands(_ center: MPRemoteCommandCenter) -> [MPRemoteCommand] {
        [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
         center.skipForwardCommand, center.skipBackwardCommand,
         center.nextTrackCommand, center.previousTrackCommand,
         center.changePlaybackRateCommand]
    }

    /// Move the read by ~15s worth of words in `direction` (+1 fwd, -1 back).
    private func skip(by direction: Int) {
        guard let session else { return }
        let rate = max(0.25, session.speechRate)
        let words = Int((baseWordsPerSecond * rate * skipSeconds).rounded())
        let target = max(0, session.highlightedTokenIndex + direction * words)
        session.seekToWord(target)
        refresh()
    }

    // MARK: Now Playing info

    /// Publish/refresh the lock-screen metadata. Call on any state change.
    func refresh() {
        guard let session else { return }
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = session.book.title
        info[MPMediaItemPropertyArtist] = session.book.author
        if let chapter = session.currentChapter {
            info[MPMediaItemPropertyAlbumTitle] = chapter.title
        }
        // IMPORTANT: this is the TIMELINE rate (1.0 = normal), NOT our reading-
        // speed setting. Publishing our reading speed here made iOS echo a rate
        // back through changePlaybackRateCommand, randomly resetting the user's
        // speed. Audio always plays at timeline-rate 1.0 (speed is baked into the
        // synthesis); use 1.0 when playing, 0.0 when paused.
        info[MPNowPlayingInfoPropertyPlaybackRate] = session.isPlaying ? 1.0 : 0.0
        // Book-level progress drives the scrubber position (approximate — we don't
        // expose a true audio timeline, but this keeps the bar sensible).
        let fraction = session.book.progress?.fractionComplete ?? 0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = fraction
        info[MPMediaItemPropertyPlaybackDuration] = 1.0

        if let art = artworkCache {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = session.isPlaying ? .playing : .paused
        RemoteDiagnostics.nowPlayingPublished()
    }

    /// Built once per book. The request handler MediaPlayer calls runs on a
    /// background queue, so it must be `@Sendable` and non-isolated — capturing a
    /// plain UIImage and returning it, touching no main-actor state. (The previous
    /// closure inherited @MainActor isolation and trapped under Swift 6 when
    /// MediaPlayer invoked it off the main thread.)
    private var artworkCache: MPMediaItemArtwork?

    private func buildArtwork(from image: UIImage) {
        let img = image
        artworkCache = MPMediaItemArtwork(boundsSize: img.size) { @Sendable _ in img }
    }

    /// Clear the lock-screen entry (on close / stop).
    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}
