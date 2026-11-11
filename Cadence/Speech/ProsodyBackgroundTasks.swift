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

/// What the narration code needs from a `BGProcessingTask`, so tests can stand in for the
/// system-owned task (which cannot be created or run outside the scheduler).
protocol NarrationTaskHandle: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

/// The extra surface of a `BGContinuedProcessingTask`: its progress UI.
protocol NarrationPrepareTaskHandle: NarrationTaskHandle {
    var progress: Progress { get }
    func updateTitle(_ title: String, subtitle: String)
}

extension BGProcessingTask: NarrationTaskHandle {}
extension BGContinuedProcessingTask: NarrationPrepareTaskHandle {}

/// One task's run. The system's `setTaskCompleted` must be called at most once, and the
/// expiration handler (any queue) and the run loop (main actor) can both reach for it.
@MainActor
private final class TaskRun {
    private(set) var expired = false
    private var completed = false
    func markExpired() { expired = true }
    func complete(_ task: some NarrationTaskHandle, success: Bool) {
        guard !completed else { return }
        completed = true
        task.setTaskCompleted(success: success)
    }
}

/// The two BackgroundTasks entry points for the narration pass.
///
/// - Prepare (iOS 26 `BGContinuedProcessingTask`): the user taps "Finish preparing narration"
///   and the system keeps the pass running after they leave the app, with its own progress UI
///   and a cancel control. Apple requires a user action to start one, so this can never run
///   on its own.
/// - Overnight (`BGProcessingTask`): while the device is charging, at the system's discretion.
///   This is where Foundation Models is least restricted (rate limiting is not expected on power).
/// Neither can be scheduled on the simulator; their run loops are driven in tests through
/// `NarrationTaskHandle` fakes.
///
/// While either runs it is a runtime owner of the pass (`ProsodyPassCoordinator.RuntimeOwner`):
/// it lifts a suspension left by an earlier grant expiry, and the short grant's expiry no
/// longer stops the pass under it. If the system cancels the task, the pass stops only when
/// that leaves nothing else running it (never in the foreground).
@MainActor
final class ProsodyBackgroundTasks {
    private let pass: ProsodyPassCoordinator
    private var container: ModelContainer?
    private var prepareRegistered = false
    /// How often a continued-processing task refreshes its progress UI.
    private let progressInterval: Duration
    /// Hands a request to the system scheduler. A seam so tests can see what is scheduled
    /// (the real scheduler cannot be used on the simulator).
    private let submit: (BGTaskRequest) throws -> Void
    /// Withdraws a scheduled task by identifier.
    private let cancel: (String) -> Void

    init(pass: ProsodyPassCoordinator, progressInterval: Duration = .seconds(1),
         submit: @escaping (BGTaskRequest) throws -> Void = { try BGTaskScheduler.shared.submit($0) },
         cancel: @escaping (String) -> Void = { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) }) {
        self.pass = pass
        self.progressInterval = progressInterval
        self.submit = submit
        self.cancel = cancel
        // The user switched preparation off: take back everything scheduled for it.
        pass.onPreparationDisabled = { [weak self] in self?.cancelScheduled() }
    }

    /// Withdraws the overnight and continued-processing requests.
    func cancelScheduled() {
        cancel(NarrationTaskID.overnight)
        cancel(NarrationTaskID.prepare)
    }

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

    /// Points the already-registered overnight task at a new container (after a deferred store opens).
    func updateContainer(_ container: ModelContainer) {
        self.container = container
    }

    func scheduleOvernight() {
        guard pass.isPreparationEnabled else { return }
        let request = BGProcessingTaskRequest(identifier: NarrationTaskID.overnight)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        do { try submit(request) }
        catch { Log.prosody.error("overnight narration task not scheduled: \(error.localizedDescription, privacy: .public)") }
    }

    private func runOvernight(_ task: BGProcessingTask) async {
        guard let container else { task.setTaskCompleted(success: false); return }
        // Scheduled before the user switched preparation off: nothing to do, and no reason to
        // ask for another run.
        guard pass.isPreparationEnabled else { task.setTaskCompleted(success: true); return }
        pass.setContext(container.mainContext)
        let books = (try? container.mainContext.fetch(FetchDescriptor<Book>())) ?? []
        await runOvernightPass(task, entries: books.map(ProsodyPassCoordinator.Entry.init))
    }

    /// The overnight task's run: the pass runs here, on this task's own runtime, until it
    /// drains or the system takes the task back.
    func runOvernightPass(_ task: some NarrationTaskHandle, entries: [ProsodyPassCoordinator.Entry]) async {
        let pass = self.pass
        let run = TaskRun()
        pass.enterBackground()
        pass.beginRuntime(.overnightTask)
        let box = TaskBox(value: task)
        task.expirationHandler = {
            Task { @MainActor in
                run.markExpired()
                pass.runtimeExpired(.overnightTask)
                await pass.flushAll()
                run.complete(box.value, success: false)
            }
        }
        pass.enqueue(entries: entries)
        await pass.waitUntilIdle()
        pass.endRuntime(.overnightTask)
        let finished = !pass.hasPendingWork
        if !finished { scheduleOvernight() }   // not when switched off: scheduleOvernight checks
        run.complete(task, success: finished)
    }

    // MARK: User-initiated continued processing

    /// Whether the system offers continued processing at all (never true on the simulator
    /// in tests: the pass itself is unavailable under a test host).
    var canOfferPrepare: Bool { pass.canPrepare && pass.hasPendingWork }

    /// Submit the continued-processing request. Call from a button action only.
    func startPrepare() {
        guard pass.isPreparationEnabled else { return }
        registerPrepareIfNeeded()
        let request = BGContinuedProcessingTaskRequest(
            identifier: NarrationTaskID.prepare,
            title: "Preparing narration",
            subtitle: "Getting your library ready")
        request.strategy = .queue
        do { try submit(request) }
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

    /// The continued-processing task's run: keeps the system's progress UI current for as long
    /// as the pass has work, on this task's own runtime.
    func runPrepare(_ task: some NarrationPrepareTaskHandle) async {
        let pass = self.pass
        let run = TaskRun()
        pass.beginRuntime(.continuedTask)
        task.expirationHandler = {
            // Cancelled by the user or the system. In the foreground the pass carries on; in
            // the background it stops only if nothing else is running it. Either way the loop
            // below ends and the task completes.
            Task { @MainActor in
                run.markExpired()
                pass.runtimeExpired(.continuedTask)
            }
        }
        task.progress.totalUnitCount = Self.progressUnits
        // The system expires a task that reports no progress, so keep it current. A suspended
        // pass (the model refused work in the background) ends the task rather than idle.
        while pass.hasPendingWork, !pass.isSuspended, pass.isPreparationEnabled, !run.expired {
            let fraction = pass.overallProgress
            task.progress.completedUnitCount = Int64(fraction * Double(Self.progressUnits))
            task.updateTitle("Preparing narration", subtitle: "\(Int(fraction * 100))% of your library")
            try? await Task.sleep(for: progressInterval)
        }
        pass.endRuntime(.continuedTask)
        await pass.flushAll()
        run.complete(task, success: !pass.hasPendingWork || !pass.isPreparationEnabled)
    }
}
