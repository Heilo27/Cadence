import Testing
import Foundation
import os
@testable import Cadence

private final class RaceGate: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (isOpen: false, waiters: [CheckedContinuation<Void, Never>]()))

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { state -> Bool in
                if state.isOpen { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.isOpen = true
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume() }
    }
}

private final class RaceHandle: PocketModelHandle, @unchecked Sendable {
    let id: Int
    let placement: HDComputePlacement
    private let owner: RaceLoader
    private let flags = OSAllocatedUnfairLock(initialState: (cleaned: false, calls: 0))

    init(id: Int, placement: HDComputePlacement, owner: RaceLoader) {
        self.id = id
        self.placement = placement
        self.owner = owner
    }

    var cleaned: Bool { flags.withLock { $0.cleaned } }

    func synthesizeSamples(text: String, voice: String) async throws -> [Float] {
        let call = flags.withLock { state -> Int in
            state.calls += 1
            return state.calls
        }
        try await owner.synthesisHook?(id, call)
        return [Float(id)]
    }

    func cleanup() async { flags.withLock { $0.cleaned = true } }
}

private final class RaceLoader: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (calls: [HDComputePlacement](), gates: [Int: RaceGate](), entered: [Int: RaceGate](), handles: [RaceHandle]()))
    var synthesisHook: (@Sendable (Int, Int) async throws -> Void)?

    var calls: [HDComputePlacement] { state.withLock { $0.calls } }
    var handles: [RaceHandle] { state.withLock { $0.handles } }

    func hold(call: Int) -> (release: RaceGate, entered: RaceGate) {
        state.withLock { s in
            let release = RaceGate()
            let entered = RaceGate()
            s.gates[call] = release
            s.entered[call] = entered
            return (release, entered)
        }
    }

    var loader: PocketModelLoader {
        { [self] placement in
            let (call, gate, entered) = state.withLock { s -> (Int, RaceGate?, RaceGate?) in
                s.calls.append(placement)
                return (s.calls.count, s.gates[s.calls.count], s.entered[s.calls.count])
            }
            entered?.open()
            await gate?.wait()
            return state.withLock { s in
                let handle = RaceHandle(id: s.handles.count + 1, placement: placement, owner: self)
                s.handles.append(handle)
                return handle
            }
        }
    }
}

private final class RaceClock: @unchecked Sendable {
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
    var now: ContinuousClock.Instant { ContinuousClock.now.advanced(by: offset.withLock { $0 }) }
    func advance(_ amount: Duration) { offset.withLock { $0 += amount } }
}

private func settled(timeout: Duration = .seconds(10), _ condition: @Sendable () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func makeRaceSynth(_ loader: RaceLoader, retention: Duration = .seconds(120), clock: RaceClock = RaceClock()) -> (FluidPocketSynthesizer, () -> Void) {
    let name = "cadence.hdrace.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    let synth = FluidPocketSynthesizer(directory: FileManager.default.temporaryDirectory,
                                       settings: HDVoiceSettings(defaults: defaults),
                                       retention: retention, loader: loader.loader,
                                       now: { clock.now })
    return (synth, { defaults.removePersistentDomain(forName: name) })
}

struct HDPrepareRaceTests {

    @Test func waitersOfALoadThatFinishesAfterThePlacementChangedDoNotLivelockTheActor() async {
        let loader = RaceLoader()
        let (synth, cleanup) = makeRaceSynth(loader)
        let firstLoad = loader.hold(call: 1)
        let owner = Task { try? await synth.prepare() }
        await firstLoad.entered.wait()
        let waiters = (0..<4).map { _ in Task { try? await synth.prepare() } }
        try? await Task.sleep(for: .milliseconds(200))
        synth.setPlacement(.cpuOnly)
        firstLoad.release.open()

        let finished = OSAllocatedUnfairLock(initialState: false)
        Task {
            await owner.value
            for waiter in waiters { await waiter.value }
            finished.withLock { $0 = true }
        }
        let completed = await settled { finished.withLock { $0 } }
        if !completed { synth.setPlacement(.gpu) }
        #expect(completed)
        _ = await settled { finished.withLock { $0 } }
        #expect(loader.calls == [.gpu, .cpuOnly])
        await synth.shutdown()
        cleanup()
    }

    @Test func aLoadCancelledByShutdownNeverClearsTheLoadThatReplacedIt() async {
        let loader = RaceLoader()
        let (synth, cleanup) = makeRaceSynth(loader)
        let first = loader.hold(call: 1)
        let second = loader.hold(call: 2)
        let a = Task { try? await synth.prepare() }
        await first.entered.wait()
        await synth.shutdown()
        let b = Task { try? await synth.prepare() }
        try? await Task.sleep(for: .milliseconds(100))

        first.release.open()
        await a.value
        await second.entered.wait()
        let c = Task { try? await synth.prepare() }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(loader.calls.count == 2)

        second.release.open()
        await b.value
        await c.value
        #expect(loader.calls.count == 2)
        #expect(loader.handles.filter { !$0.cleaned }.count == 1)
        await synth.shutdown()
        cleanup()
    }

    @Test func aRevivedSetThatWasAdoptedAgainIsStillCheckedByItsFirstNarrationAfterTheSecondAdoption() async throws {
        let loader = RaceLoader()
        let (synth, cleanup) = makeRaceSynth(loader)
        let running = RaceGate()
        let proceed = RaceGate()
        loader.synthesisHook = { id, call in
            if id == 1, call == 1 { running.open(); await proceed.wait() }
            if id == 1, call == 2 { throw HDSynthesisError.notPrepared }
        }
        try await synth.prepare()
        synth.setPlacement(.cpuOnly)
        try await synth.prepare()
        synth.setPlacement(.gpu)
        try await synth.prepare()
        #expect(loader.calls == [.gpu, .cpuOnly])

        let first = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        await running.wait()
        synth.setPlacement(.cpuOnly)
        try await synth.prepare()
        synth.setPlacement(.gpu)
        try await synth.prepare()
        #expect(loader.calls == [.gpu, .cpuOnly, .cpuOnly])
        proceed.open()
        #expect(try await first.value == [1])

        let second = try await synth.synthesize(text: "x", voice: "caro_davy")
        #expect(second == [Float(loader.handles.count)])
        #expect(loader.calls.filter { $0 == .gpu }.count == 2)
        await synth.shutdown()
        cleanup()
    }

    @Test func aParkedSetPastItsWallClockDeadlineIsFreedInsteadOfRevivedEvenIfItsTimerNeverFired() async throws {
        let loader = RaceLoader()
        let clock = RaceClock()
        let (synth, cleanup) = makeRaceSynth(loader, retention: .seconds(180), clock: clock)
        try await synth.prepare()
        synth.setPlacement(.cpuOnly)
        try await synth.prepare()
        let parked = loader.handles[0]

        clock.advance(.seconds(181))
        synth.setPlacement(.gpu)
        try await synth.prepare()

        #expect(loader.calls == [.gpu, .cpuOnly, .gpu])
        #expect(await settled { parked.cleaned })
        await synth.shutdown()
        cleanup()
    }

    @Test func aParkedSetInsideItsWallClockDeadlineIsRevivedWithoutALoad() async throws {
        let loader = RaceLoader()
        let clock = RaceClock()
        let (synth, cleanup) = makeRaceSynth(loader, retention: .seconds(180), clock: clock)
        try await synth.prepare()
        synth.setPlacement(.cpuOnly)
        try await synth.prepare()

        clock.advance(.seconds(179))
        synth.setPlacement(.gpu)
        try await synth.prepare()

        #expect(loader.calls == [.gpu, .cpuOnly])
        #expect(!loader.handles[0].cleaned)
        await synth.shutdown()
        cleanup()
    }
}
