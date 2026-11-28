import Foundation

enum HDTimeoutError: Error, Equatable, CustomStringConvertible {
    case timedOut(seconds: TimeInterval)
    var description: String {
        switch self {
        case .timedOut(let s): return "timed out after \(Int(s)) s"
        }
    }
}

/// Resumes a checked continuation at most once, whichever of the competing
/// tasks gets there first.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var tasks: [Task<Void, Never>] = []

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func register(_ task: Task<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        tasks.append(task)
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        let pending = tasks
        lock.unlock()
        guard let c else { return }
        c.resume(with: result)
        // Stops the timer if the work won. If the timer won, this only asks the
        // work to stop: Core ML ignores cancellation, so it may keep running.
        for t in pending { t.cancel() }
    }
}

/// Runs `operation` and returns its result, or throws `HDTimeoutError.timedOut`
/// after `seconds`, whichever comes first.
///
/// This is deliberately not a task group: a group waits for every child, and a
/// Core ML prediction cannot be cancelled, so a hung model would hang the group.
/// Here the first result resumes the caller and the straggler is abandoned (its
/// eventual result is discarded). Cancelling the caller also resumes it at once.
func withFirstResult<T: Sendable>(
    timeout seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let gateBox = GateBox<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let gate = ResumeOnce<T>(continuation)
            gateBox.set(gate)
            if Task.isCancelled {
                gate.resume(with: .failure(CancellationError()))
                return
            }
            let work = Task {
                do { gate.resume(with: .success(try await operation())) }
                catch { gate.resume(with: .failure(error)) }
            }
            let timer = Task {
                try? await Task.sleep(for: .seconds(seconds))
                gate.resume(with: .failure(HDTimeoutError.timedOut(seconds: seconds)))
            }
            gate.register(work)
            gate.register(timer)
        }
    } onCancel: {
        gateBox.get()?.resume(with: .failure(CancellationError()))
    }
}

private final class GateBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var gate: ResumeOnce<T>?
    func set(_ g: ResumeOnce<T>) { lock.lock(); gate = g; lock.unlock() }
    func get() -> ResumeOnce<T>? { lock.lock(); defer { lock.unlock() }; return gate }
}
