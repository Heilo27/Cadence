import Foundation
import FluidAudio
import os

enum HDSynthesisError: Error, CustomStringConvertible {
    case voiceNotAllowed(String)
    case notPrepared

    var description: String {
        switch self {
        case .voiceNotAllowed(let v): return "voice \(v) is not on the allowed list"
        case .notPrepared: return "HD Voice models are not loaded"
        }
    }
}

protocol PocketModelHandle: Sendable {
    func synthesizeSamples(text: String, voice: String) async throws -> [Float]
    func cleanup() async
}

extension PocketTtsManager: PocketModelHandle {
    func synthesizeSamples(text: String, voice: String) async throws -> [Float] {
        try await synthesizeDetailed(text: text, voice: voice).samples
    }
}

private final class HDModelSlot {
    let handle: any PocketModelHandle
    var leases = 0
    var retired = false
    var cleaned = false

    init(_ handle: any PocketModelHandle) { self.handle = handle }
}

typealias PocketModelLoader = @Sendable (HDComputePlacement) async throws -> any PocketModelHandle

/// Kyutai Pocket TTS through FluidAudio's Core ML pipeline.
///
/// Configuration is fixed by on-device findings, not preference: fp16 weights,
/// GPU placement, and `.avoidNeuralEngine` (the Neural Engine produced fp16
/// artifacts) while the app is in the foreground; CPU only while it is not, because iOS refuses
/// GPU work from a backgrounded app (see `HDComputePlacement`). Placement is a load-time Core ML
/// setting, so changing it loads a second copy of the models (same files) and drops the first.
/// Model files come from `HDVoiceModelStore`; this class never
/// touches the network (`ModelHub.offlineMode` is forced on).
///
/// Every native call is bracketed by the crash sentinel. The bracket sits inside
/// this actor, around the real call, so a call the engine gave up on (timeout)
/// keeps the sentinel raised until it actually returns. If it traps, the next
/// launch sees a non-zero depth and switches HD Voice off.
actor FluidPocketSynthesizer: PocketSynthesizing {
    nonisolated let sampleRate: Double = Double(PocketTtsConstants.audioSampleRate)

    private let settings: HDVoiceSettings
    private let loader: PocketModelLoader
    private let retention: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var manager: HDModelSlot?
    /// What `manager` was loaded with.
    private var loadedPlacement: HDComputePlacement?
    private var installCount = 0
    private var adoptedInstall: Int?
    private var parked: HDModelSlot?
    private var parkDeadline: ContinuousClock.Instant?
    private var parkTask: Task<Void, Never>?
    private var parkGeneration = 0
    private var loadSequence = 0
    private var loadTask: (id: Int, task: Task<Void, Error>)?
    private var cancelledLoads: [Int: Task<Void, Error>] = [:]
    /// What the app wants now; written synchronously by `setPlacement`, read by the actor.
    private nonisolated let wanted = OSAllocatedUnfairLock(initialState: HDComputePlacement.gpu)

    static func computeUnits(for placement: HDComputePlacement) -> PocketTtsComputeUnits {
        switch placement {
        case .gpu: return .avoidNeuralEngine
        case .cpuOnly: return .uniform(.cpuOnly)
        }
    }

    static let gpuRetention: Duration = .seconds(180)

    static func fluidLoader(directory: URL) -> PocketModelLoader {
        { placement in
            let m = PocketTtsManager(
                defaultVoice: HDVoiceSettings.allowedVoices[0],
                language: .english,
                directory: directory,
                precision: .fp16,
                placement: .gpu,
                computeUnits: computeUnits(for: placement)
            )
            try await m.initialize()
            return m
        }
    }

    init(directory: URL, settings: HDVoiceSettings = HDVoiceSettings(),
         retention: Duration = FluidPocketSynthesizer.gpuRetention, loader: PocketModelLoader? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.settings = settings
        self.retention = retention
        self.now = now
        self.loader = loader ?? Self.fluidLoader(directory: directory)
    }

    nonisolated func setPlacement(_ placement: HDComputePlacement) {
        let changed = wanted.withLock { current -> Bool in
            defer { current = placement }
            return current != placement
        }
        guard changed else { return }
        Log.speech.info("HD placement -> \(String(describing: placement), privacy: .public)")
        // Swap now, in the background, if models are loaded: for CPU the switch must be ready before
        // the next sentence, for GPU the CPU models keep serving until it is.
        Task { [weak self] in try? await self?.prepareIfLoaded() }
    }

    private func prepareIfLoaded() async throws {
        guard manager != nil else { return }
        try await prepare()
    }

    /// Loads the models for the wanted placement, once. Concurrent callers share one load.
    func prepare() async throws {
        while manager == nil || loadedPlacement != wanted.withLock({ $0 }) {
            if let inFlight = loadTask {
                try await inFlight.task.value
                continue
            }
            let target = wanted.withLock { $0 }
            loadSequence += 1
            let id = loadSequence
            let predecessors = Array(cancelledLoads.values)
            let task = Task {
                defer { self.finishLoad(id) }
                for predecessor in predecessors { _ = await predecessor.result }
                try Task.checkCancellation()
                try await self.load(target)
            }
            loadTask = (id, task)
            try await task.value
        }
    }

    private func finishLoad(_ id: Int) {
        if loadTask?.id == id { loadTask = nil }
        cancelledLoads[id] = nil
    }

    private func load(_ placement: HDComputePlacement) async throws {
        ModelHub.offlineMode = true
        settings.beginAttempt()
        defer { settings.endAttempt() }
        if placement == .gpu, let revived = takeParkedIfFresh() {
            install(revived, as: .gpu, adopted: true)
            return
        }
        let m = try await loader(placement)
        // Shut down while loading: drop what just loaded instead of resurrecting the manager.
        if Task.isCancelled { await m.cleanup(); throw CancellationError() }
        install(HDModelSlot(m), as: placement, adopted: false)
    }

    private func install(_ handle: HDModelSlot, as placement: HDComputePlacement, adopted: Bool) {
        let previous = manager
        let previousPlacement = loadedPlacement
        manager = handle
        loadedPlacement = placement
        installCount += 1
        adoptedInstall = adopted ? installCount : nil
        guard let previous else { return }
        if previousPlacement == .gpu, placement == .cpuOnly {
            park(previous)
        } else {
            Task { await retire(previous) }
        }
    }

    private func retire(_ slot: HDModelSlot) async {
        slot.retired = true
        guard slot.leases == 0 else { return }
        await finalize(slot)
    }

    private func finalize(_ slot: HDModelSlot) async {
        guard !slot.cleaned else { return }
        slot.cleaned = true
        await slot.handle.cleanup()
    }

    private func endLease(_ slot: HDModelSlot) {
        slot.leases -= 1
        if slot.retired, slot.leases == 0 { Task { await finalize(slot) } }
    }

    private func park(_ handle: HDModelSlot) {
        guard retention > .zero else { Task { await retire(handle) }; return }
        parkTask?.cancel()
        let stale = parked
        parked = handle
        parkGeneration += 1
        let generation = parkGeneration
        let window = retention
        parkDeadline = now().advanced(by: window)
        parkTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled else { return }
            await self?.expireParked(generation)
        }
        if let stale { Task { await retire(stale) } }
    }

    private func takeParked() -> HDModelSlot? {
        parkTask?.cancel()
        parkTask = nil
        parkGeneration += 1
        parkDeadline = nil
        defer { parked = nil }
        return parked
    }

    private func takeParkedIfFresh() -> HDModelSlot? {
        let deadline = parkDeadline
        guard let handle = takeParked() else { return nil }
        if let deadline, now() >= deadline {
            Task { await retire(handle) }
            return nil
        }
        return handle
    }

    private func expireParked(_ generation: Int) async {
        guard generation == parkGeneration, let handle = takeParked() else { return }
        await retire(handle)
    }

    func releaseParkedModels() async {
        if let handle = takeParked() { await retire(handle) }
    }

    private func perform(on slot: HDModelSlot, text: String, voice: String) async throws -> [Float] {
        slot.leases += 1
        defer { endLease(slot) }
        return try await slot.handle.synthesizeSamples(text: text, voice: voice)
    }

    func synthesize(text: String, voice: String) async throws -> [Float] {
        guard HDVoiceSettings.allowedVoices.contains(voice) else {
            throw HDSynthesisError.voiceNotAllowed(voice)
        }
        guard manager != nil else { throw HDSynthesisError.notPrepared }
        // Never start on the GPU once the app wants the CPU. Going back to the GPU is not awaited:
        // the CPU models keep serving until the GPU ones are loaded.
        if wanted.withLock({ $0 }) == .cpuOnly, loadedPlacement != .cpuOnly { try await prepare() }
        var attempts = 0
        var revivalRetried = false
        while true {
            guard let manager, let usedPlacement = loadedPlacement else { throw HDSynthesisError.notPrepared }
            let installed = installCount
            let revived = adoptedInstall == installed
            settings.beginAttempt()
            defer { settings.endAttempt() }
            attempts += 1
            do {
                let samples = try await perform(on: manager, text: text, voice: voice)
                // The app went to the background while this ran on the GPU: that work may have been
                // discarded as "complete" (garbage or silence). Do it again on the CPU, once.
                if HDComputePlacement.shouldRedoOnCPU(ranOn: usedPlacement, wanted: wanted.withLock({ $0 }), attempt: attempts) {
                    try await prepare()
                    continue
                }
                settings.recordHealthyBackgroundSynthesis()
                if adoptedInstall == installed { adoptedInstall = nil }
                return samples
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                if revived, !revivalRetried, usedPlacement == .gpu, wanted.withLock({ $0 }) == .gpu {
                    revivalRetried = true
                    Log.speech.error("HD parked GPU models failed after returning to the foreground, loading fresh: \(error.localizedDescription, privacy: .public)")
                    await discard(manager)
                    try await prepare()
                    continue
                }
                guard HDComputePlacement.shouldRedoOnCPU(ranOn: usedPlacement, wanted: wanted.withLock({ $0 }), attempt: attempts) else { throw error }
                Log.speech.error("HD GPU synthesis failed in background, retrying on CPU: \(error.localizedDescription, privacy: .public)")
                try await prepare()
            }
        }
    }

    private func discard(_ slot: HDModelSlot) async {
        if manager === slot {
            manager = nil
            loadedPlacement = nil
            adoptedInstall = nil
        }
        if parked === slot { _ = takeParked() }
        await retire(slot)
    }

    func shutdown() async {
        let previous = manager
        let held = takeParked()
        manager = nil
        loadedPlacement = nil
        adoptedInstall = nil
        if let inFlight = loadTask {
            inFlight.task.cancel()
            cancelledLoads[inFlight.id] = inFlight.task
        }
        loadTask = nil
        if let previous { await retire(previous) }
        if let held { await retire(held) }
    }
}
