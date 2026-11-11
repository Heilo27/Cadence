import Foundation
import UIKit

/// Keeps the crash sentinel's "is the app in the background?" mark current (`HDVoiceSettings.setAppInBackground`).
///
/// It listens to the same two UIKit notifications `PocketSpeechEngine` uses to move the models
/// between GPU and CPU, so "in the background" means the same thing in both places. The mark is
/// written before the app can be suspended, which is what lets the next launch tell an OS kill
/// of a backgrounded app from a crash in the foreground.
final class HDBackgroundMarker: @unchecked Sendable {
    private let settings: HDVoiceSettings
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    /// Records `isInBackground` as the starting state, then follows the transitions.
    /// Call after `recoverFromCrashIfNeeded()`, which reads the previous run's mark.
    init(settings: HDVoiceSettings = HDVoiceSettings(), center: NotificationCenter = .default, isInBackground: Bool) {
        self.settings = settings
        self.center = center
        settings.setAppInBackground(isInBackground)
        let transitions: [(Notification.Name, Bool)] = [
            (UIApplication.didEnterBackgroundNotification, true),
            (UIApplication.willEnterForegroundNotification, false),
            (UIApplication.didBecomeActiveNotification, false),
        ]
        for (name, inBackground) in transitions {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [settings] _ in
                settings.setAppInBackground(inBackground)
            })
        }
    }

    deinit { for o in observers { center.removeObserver(o) } }
}
