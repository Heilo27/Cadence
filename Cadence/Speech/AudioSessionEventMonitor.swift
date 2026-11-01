import Foundation
import AVFoundation

/// Listens for the two system audio events that must stop narration on EVERY engine:
/// an interruption (call, Siri, alarm) and the loss of the output device (headphones
/// pulled, Bluetooth disconnected). It only reports; the reading session decides what
/// to do, so the policy lives in one place and neither engine needs to know about it.
///
/// The notification centre is injectable so tests can post the events themselves.
@MainActor
final class AudioSessionEventMonitor {

    enum Event: Equatable {
        case interruptionBegan
        case interruptionEnded(shouldResume: Bool)
        /// The device that was playing is gone. Never resumes by itself: the audio would
        /// come out of the phone speaker, which the listener did not ask for.
        case routeLost
    }

    /// Called on the main actor.
    var onEvent: ((Event) -> Void)?

    // Removed from `deinit`, which is nonisolated.
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []
    private let center: NotificationCenter

    init(center: NotificationCenter = .default) {
        self.center = center
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification] {
            // No queue: delivered on the posting thread, so a test that posts on the main
            // actor sees the effect immediately. The system posts from a background
            // thread, so hop to the main actor there.
            tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let event = Self.event(from: note) else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.onEvent?(event) }
                } else {
                    Task { @MainActor in self?.onEvent?(event) }
                }
            })
        }
    }

    deinit {
        tokens.forEach { center.removeObserver($0) }
    }

    /// Pure translation of a system notification. Anything that is not an interruption
    /// start/end or a lost output device is ignored.
    nonisolated static func event(from note: Notification) -> Event? {
        guard let info = note.userInfo else { return nil }
        switch note.name {
        case AVAudioSession.interruptionNotification:
            guard let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
            switch type {
            case .began:
                return .interruptionBegan
            case .ended:
                let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
                    .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
                return .interruptionEnded(shouldResume: options.contains(.shouldResume))
            @unknown default:
                return nil
            }
        case AVAudioSession.routeChangeNotification:
            guard let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return nil }
            return .routeLost
        default:
            return nil
        }
    }
}
