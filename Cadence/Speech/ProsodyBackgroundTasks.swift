import BackgroundTasks
import SwiftData
import Foundation

/// Task identifiers. Both are listed in Info.plist `BGTaskSchedulerPermittedIdentifiers`;
/// a continued-processing identifier must be prefixed with the bundle id.
enum NarrationTaskID {
    static let prepare = "com.heiloprojects.cadence.narration.prepare"
    static let overnight = "com.heiloprojects.cadence.narration.overnight"
}

/// `BGTask` is not Sendable but is only touched from the main actor after the hop.
private struct TaskBox<T>: @unchecked Sendable { let value: T }

/// The two BackgroundTasks entry points for the narration pass.
///
/// - Prepare (iOS 26 `BGContinuedProcessingTask`): the user taps "Finish preparing narration"
///   and the system keeps the pass running after they leave the app, with its own progress UI
///   and a cancel control. Apple requires a user action to start one, so this can never run
///   on its own.
/// - Overnight (`BGProcessingTask`): while the device is charging, at the system's discretion.
///   This is where Foundation Models is least restricted (rate limiting is not expected on power).
/// Neither can be exercised on the simulator; both only resume the pass, which is tested.
@MainActor
final class ProsodyBackgroundTasks {
    private let pass: ProsodyPassCoordinator
    private var container: ModelContainer?
    private var prepareRegistered = false

    init(pass: ProsodyPassCoordinator) { self.pass = pass }

    // MARK: Overnight processing

    /// Must run before the app finishes launching (`CadenceApp.init`).
    func registerOvernight(container: ModelContainer) {
        self.container = container
        BGTaskScheduler.shared.register(forTaskWithIdentifier: NarrationTaskID.overnight, using: nil) { [weak self] task in
            let box = TaskBox(value: task)
            Task { @MainActor in
                guard let self, let task = box.value as? BGProcessingTask else { box.value.setTaskCompleted(success: false); return }
                await self.runOvernight(task)
            }
        }
    }

    func scheduleOvernight() {
        let request = BGProcessingTaskRequest(identifier: NarrationTaskID.overnight)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        do { try BGTaskScheduler.shared.submit(request) }
        catch { Log.prosody.error("overnight narration task not scheduled: \(error.localizedDescription, privacy: .public)") }
    }

    private func runOvernight(_ task: BGProcessingTask) async {
        guard let container else { task.setTaskCompleted(success: false); return }
        pass.setContext(container.mainContext)
        pass.enterBackground()
        task.expirationHandler = { [weak self] in
            let box = TaskBox(value: task)
            Task { @MainActor in
                guard let self else { return }
                self.pass.suspendForExpiry()
                await self.pass.flushAll()
                box.value.setTaskCompleted(success: false)
            }
        }
        let books = (try? container.mainContext.fetch(FetchDescriptor<Book>())) ?? []
        pass.enqueue(books)
        await pass.waitUntilIdle()
        let finished = !pass.hasPendingWork
        if !finished { scheduleOvernight() }
        task.setTaskCompleted(success: finished)
    }

    // MARK: User-initiated continued processing

    /// Whether the system offers continued processing at all (never true on the simulator
    /// in tests: the pass itself is unavailable under a test host).
    var canOfferPrepare: Bool { pass.isAvailable && pass.hasPendingWork }

    /// Submit the continued-processing request. Call from a button action only.
    func startPrepare() {
        registerPrepareIfNeeded()
        let request = BGContinuedProcessingTaskRequest(
            identifier: NarrationTaskID.prepare,
            title: "Preparing narration",
            subtitle: "Getting your library ready")
        request.strategy = .queue
        do { try BGTaskScheduler.shared.submit(request) }
        catch { Log.prosody.error("continued narration task not submitted: \(error.localizedDescription, privacy: .public)") }
    }

    private func registerPrepareIfNeeded() {
        guard !prepareRegistered else { return }
        prepareRegistered = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: NarrationTaskID.prepare, using: nil) { [weak self] task in
            let box = TaskBox(value: task)
            Task { @MainActor in
                guard let self, let task = box.value as? BGContinuedProcessingTask else { box.value.setTaskCompleted(success: false); return }
                await self.runPrepare(task)
            }
        }
    }

    private static let progressUnits: Int64 = 1000

    private func runPrepare(_ task: BGContinuedProcessingTask) async {
        let pass = self.pass
        task.expirationHandler = {
            // Suspending ends the loop below, which completes the task.
            Task { @MainActor in pass.suspendForExpiry() }
        }
        task.progress.totalUnitCount = Self.progressUnits
        // The system expires a task that reports no progress, so keep it current. A suspended
        // pass (the model refused work in the background) ends the task rather than idle.
        while pass.hasPendingWork, !pass.isSuspended {
            let fraction = pass.overallProgress
            task.progress.completedUnitCount = Int64(fraction * Double(Self.progressUnits))
            task.updateTitle("Preparing narration", subtitle: "\(Int(fraction * 100))% of your library")
            try? await Task.sleep(for: .seconds(1))
        }
        await pass.flushAll()
        task.setTaskCompleted(success: !pass.hasPendingWork)
    }
}
