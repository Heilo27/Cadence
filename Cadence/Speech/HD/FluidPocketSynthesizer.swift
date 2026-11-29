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
    private var manager: (any PocketModelHandle)?
    /// What `manager` was loaded with.
    private var loadedPlacement: HDComputePlacement?
    private var adoptedFromPark = false
    private var parked: (any PocketModelHandle)?
    private var parkTask: Task<Void, Never>?
    private var parkGeneration = 0
    private var loadTask: Task<Void, Error>?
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
            if let loadTask {
                try await loadTask.value
                continue
            }
            let target = wanted.withLock { $0 }
            let task = Task { try await self.load(target) }
            loadTask = task
            defer { loadTask = nil }
            try await task.value
        }
    }

    private func load(_ placement: HDComputePlacement) async throws {
        ModelHub.offlineMode = true
        settings.beginAttempt()
        defer { settings.endAttempt() }
        if placement == .gpu, let revived = takeParked() {
            install(revived, as: .gpu, adopted: true)
            return
        }
        let m = try await loader(placement)
        // Shut down while loading: drop what just loaded instead of resurrecting the manager.
        if Task.isCancelled { await m.cleanup(); throw CancellationError() }
        install(m, as: placement, adopted: false)
    }

    private func install(_ handle: any PocketModelHandle, as placement: HDComputePlacement, adopted: Bool) {
        let previous = manager
        let previousPlacement = loadedPlacement
        manager = handle
        loadedPlacement = placement
        adoptedFromPark = adopted
        guard let previous else { return }
        if previousPlacement == .gpu, placement == .cpuOnly {
            park(previous)
        } else {
            Task { await previous.cleanup() }
        }
    }

    private func park(_ handle: any PocketModelHandle) {
        guard retention > .zero else { Task { await handle.cleanup() }; return }
        parkTask?.cancel()
        let stale = parked
        parked = handle
        parkGeneration += 1
        let generation = parkGeneration
        let window = retention
        parkTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled else { return }
            await self?.expireParked(generation)
        }
        if let stale { Task { await stale.cleanup() } }
    }

    private func takeParked() -> (any PocketModelHandle)? {
        parkTask?.cancel()
        parkTask = nil
        parkGeneration += 1
        defer { parked = nil }
        return parked
    }

    private func expireParked(_ generation: Int) async {
        guard generation == parkGeneration, let handle = takeParked() else { return }
        await handle.cleanup()
    }

    func releaseParkedModels() async {
        if let handle = takeParked() { await handle.cleanup() }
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
            let revived = adoptedFromPark
            settings.beginAttempt()
            defer { settings.endAttempt() }
            attempts += 1
            do {
                let samples = try await manager.synthesizeSamples(text: text, voice: voice)
                // The app went to the background while this ran on the GPU: that work may have been
                // discarded as "complete" (garbage or silence). Do it again on the CPU, once.
                if HDComputePlacement.shouldRedoOnCPU(ranOn: usedPlacement, wanted: wanted.withLock({ $0 }), attempt: attempts) {
                    try await prepare()
                    continue
                }
                settings.recordHealthyBackgroundSynthesis()
                adoptedFromPark = false
                return samples
            } catch {
                if revived, !revivalRetried, usedPlacement == .gpu, wanted.withLock({ $0 }) == .gpu {
                    revivalRetried = true
                    Log.speech.error("HD parked GPU models failed after returning to the foreground, loading fresh: \(error.localizedDescription, privacy: .public)")
                    await discardCurrentModels()
                    try await prepare()
                    continue
                }
                guard HDComputePlacement.shouldRedoOnCPU(ranOn: usedPlacement, wanted: wanted.withLock({ $0 }), attempt: attempts) else { throw error }
                Log.speech.error("HD GPU synthesis failed in background, retrying on CPU: \(error.localizedDescription, privacy: .public)")
                try await prepare()
            }
        }
    }

    private func discardCurrentModels() async {
        let previous = manager
        manager = nil
        loadedPlacement = nil
        adoptedFromPark = false
        await previous?.cleanup()
    }

    func shutdown() async {
        let previous = manager
        let held = takeParked()
        manager = nil
        loadedPlacement = nil
        adoptedFromPark = false
        loadTask?.cancel()
        loadTask = nil
        await previous?.cleanup()
        await held?.cleanup()
    }
}
