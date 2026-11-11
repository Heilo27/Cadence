import UIKit
import SwiftUI

/// What the runner needs from UIKit: a short grant of extra execution time after the app is
/// backgrounded. A protocol so tests can capture the expiration closure and fire it.
@MainActor
protocol BackgroundTimeProviding: AnyObject {
    func beginTask(expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier
    func endTask(_ id: UIBackgroundTaskIdentifier)
}

@MainActor
final class UIApplicationBackgroundTime: BackgroundTimeProviding {
    func beginTask(expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: "cadence.narration-pass") {
            // UIKit runs the expiration handler on the main thread, and the task must be ended
            // before it returns, so there is no hop to a Task here.
            MainActor.assumeIsolated { expiration() }
        }
    }
    func endTask(_ id: UIBackgroundTaskIdentifier) { UIApplication.shared.endBackgroundTask(id) }
}

/// Keeps the narration pass going across app-lifecycle changes, for as long as iOS allows.
///
/// Three things can keep the process running after the app leaves the screen:
/// - the audio background mode, while the reader is speaking (nothing to do: the pass simply
///   keeps going);
/// - a `beginBackgroundTask` grant, requested here on every entry to the background while
///   there is work (tens of seconds, not guaranteed);
/// - the BackgroundTasks tasks in `ProsodyBackgroundTasks` (user-initiated continued
///   processing, and an overnight processing task).
/// When a grant expires with nothing else running the pass, it suspends and keeps its queue;
/// foregrounding, a background task starting, or the next launch resumes from the per-sentence
/// cache. A live background task keeps the pass going through the grant's expiry.
@MainActor
final class ProsodyBackgroundRunner {
    private let pass: ProsodyPassCoordinator
    private let time: BackgroundTimeProviding
    private let scheduleOvernight: @MainActor () -> Void
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private(set) var isBackgrounded = false

    init(pass: ProsodyPassCoordinator,
         time: BackgroundTimeProviding = UIApplicationBackgroundTime(),
         scheduleOvernight: @escaping @MainActor () -> Void = {}) {
        self.pass = pass
        self.time = time
        self.scheduleOvernight = scheduleOvernight
        // Nothing left to bake: give the time back instead of holding it until it expires.
        pass.onDrained = { [weak self] in self?.endTime() }
        // Audio stopped (paused from the lock screen, end of book) while backgrounded: the
        // audio mode no longer keeps the process alive, so ask for a grant to carry on.
        pass.onAudioPlayingChanged = { [weak self] in
            guard let self, self.isBackgrounded, !self.pass.isAudioPlaying,
                  self.pass.isPreparationEnabled, self.pass.hasPendingWork else { return }
            self.beginTime()
        }
    }

    func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .background: didEnterBackground()
        case .active: didBecomeActive()
        case .inactive: break      // a transient state (app switcher, system alert): keep going
        @unknown default: break
        }
    }

    func didEnterBackground() {
        isBackgrounded = true
        pass.enterBackground()
        guard pass.isPreparationEnabled, pass.hasPendingWork else { return }
        beginTime()
        scheduleOvernight()
    }

    func didBecomeActive() {
        isBackgrounded = false
        endTime()
        pass.refreshModelAvailability()
        pass.enterForeground()
    }

    private func beginTime() {
        guard taskID == .invalid else { return }
        // `.invalid` back means iOS refused the grant; the pass then runs until the system
        // suspends the process, and resumes from the cache like any other interruption.
        taskID = time.beginTask { [weak self] in self?.expire() }
    }

    /// iOS is about to suspend the app. Runs synchronously on the main thread and must end the
    /// task before returning. With audio playing the process stays alive, so the pass carries on.
    private func expire() {
        // Audio keeps the process alive, and a live background task is still running the pass;
        // only with neither does the pass stop with the grant.
        if !pass.isAudioPlaying, pass.suspendForExpiry() {
            // Best effort: the store flushes itself at most a second behind, so at worst
            // about a second of generation is lost.
            Task { [pass] in await pass.flushAll() }
        }
        endTime()
    }

    private func endTime() {
        guard taskID != .invalid else { return }
        time.endTask(taskID)
        taskID = .invalid
    }
}
