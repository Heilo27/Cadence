import Foundation
import AVFoundation
import MediaPlayer
import OSLog
import UIKit

#if DEBUG

final class RemoteDiagnostics: @unchecked Sendable {
    static let shared = RemoteDiagnostics()

    private static let logger = Logger(subsystem: "com.heiloprojects.cadence", category: "remote")
    private static let maxBytes = 256 * 1024

    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var lastSetActive: String = "never"
    private let url: URL?
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let dir = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        url = dir?.appendingPathComponent("remote-diag.log")
    }

    static func start() {
        shared.startObserving()
    }

    @MainActor
    static func command(_ name: String, session: ReadingSession?, _ body: () -> Void) {
        shared.write("CMD \(name) received | before: \(session?.remoteDiagState ?? "no session") | \(shared.audioSessionState())")
        body()
        shared.write("CMD \(name) handled  | after:  \(session?.remoteDiagState ?? "no session") | \(shared.audioSessionState())")
    }

    @MainActor
    static func nowPlayingPublished() {
        let center = MPNowPlayingInfoCenter.default()
        let info = center.nowPlayingInfo ?? [:]
        let rate = info[MPNowPlayingInfoPropertyPlaybackRate].map { "\($0)" } ?? "nil"
        let elapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime].map { "\($0)" } ?? "nil"
        let keys = info.keys.sorted().joined(separator: ",")
        shared.write("NOWPLAYING playbackState=\(describe(center.playbackState)) rate=\(rate) elapsed=\(elapsed) keys=[\(keys)]")
    }

    static func sessionActivation(active: Bool, error: Error?) {
        let result = error.map { "FAILED \(NarrationTrace.describe($0))" } ?? "ok"
        shared.lock.lock()
        shared.lastSetActive = "setActive(\(active)) \(result)"
        shared.lock.unlock()
        shared.write("AUDIOSESSION setActive(\(active)) \(result)")
    }

    private func startObserving() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()

        let center = NotificationCenter.default
        let audio: [(Notification.Name, String)] = [
            (AVAudioSession.interruptionNotification, "interruption"),
            (AVAudioSession.routeChangeNotification, "routeChange"),
            (AVAudioSession.mediaServicesWereLostNotification, "mediaServicesLost"),
            (AVAudioSession.mediaServicesWereResetNotification, "mediaServicesReset"),
            (AVAudioSession.silenceSecondaryAudioHintNotification, "silenceSecondaryAudioHint"),
        ]
        var tokens: [NSObjectProtocol] = audio.map { name, label in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self else { return }
                self.write("NOTIFY \(label) \(Self.describe(note)) | \(self.audioSessionState())")
            }
        }
        let app: [(Notification.Name, String)] = [
            (UIApplication.willResignActiveNotification, "willResignActive"),
            (UIApplication.didEnterBackgroundNotification, "didEnterBackground"),
            (UIApplication.willEnterForegroundNotification, "willEnterForeground"),
            (UIApplication.didBecomeActiveNotification, "didBecomeActive"),
        ]
        tokens += app.map { name, label in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.write("APP \(label)")
            }
        }
        lock.lock()
        observers = tokens
        lock.unlock()
        write("DIAG started | \(audioSessionState())")
    }

    func audioSessionState() -> String {
        let s = AVAudioSession.sharedInstance()
        let outputs = s.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        lock.lock()
        let active = lastSetActive
        lock.unlock()
        return "audioSession category=\(s.category.rawValue) mode=\(s.mode.rawValue) lastActivation=\(active) "
            + "secondaryAudioShouldBeSilencedHint=\(s.secondaryAudioShouldBeSilencedHint) "
            + "otherAudioPlaying=\(s.isOtherAudioPlaying) outputs=[\(outputs)]"
    }

    private static func describe(_ note: Notification) -> String {
        guard let info = note.userInfo else { return "" }
        var parts: [String] = []
        if let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt {
            parts.append("type=\(raw == AVAudioSession.InterruptionType.began.rawValue ? "began" : "ended")")
        }
        if let raw = info[AVAudioSessionInterruptionOptionKey] as? UInt {
            parts.append("options=\(raw)")
        }
        if let raw = info[AVAudioSessionInterruptionReasonKey] as? UInt {
            parts.append("reason=\(raw)")
        }
        if let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt {
            parts.append("routeReason=\(raw)")
        }
        if let raw = info[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt {
            parts.append("hintType=\(raw)")
        }
        return parts.joined(separator: " ")
    }

    private static func describe(_ state: MPNowPlayingPlaybackState) -> String {
        switch state {
        case .unknown: "unknown"
        case .playing: "playing"
        case .paused: "paused"
        case .stopped: "stopped"
        case .interrupted: "interrupted"
        @unknown default: "other"
        }
    }

    private func write(_ line: String) {
        Self.logger.notice("\(line, privacy: .public)")
        lock.lock()
        defer { lock.unlock() }
        guard let url, let data = "\(formatter.string(from: Date())) \(line)\n".data(using: .utf8) else { return }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
           size > Self.maxBytes {
            trimToNewerHalf(url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    private func trimToNewerHalf(_ url: URL) {
        guard let old = try? Data(contentsOf: url) else { return }
        let kept = old.suffix(Self.maxBytes / 2)
        let start = kept.firstIndex(of: UInt8(ascii: "\n")).map { kept.index(after: $0) } ?? kept.startIndex
        try? Data(kept[start...]).write(to: url)
    }
}

#else

enum RemoteDiagnostics {
    static func start() {}

    @MainActor
    static func command(_ name: String, session: ReadingSession?, _ body: () -> Void) { body() }

    @MainActor
    static func nowPlayingPublished() {}

    static func sessionActivation(active: Bool, error: Error?) {}
}

#endif
