import Testing
import Foundation
import os
@testable import Cadence

private enum FinError: Error, Equatable {
    case synthesis(Int)
}

private final class FinBay: @unchecked Sendable {
    struct State {
        var handles: [FinHandle] = []
        var loads: [HDComputePlacement] = []
        var heldLoads: Set<Int> = []
        var heldSynth: Set<Int> = []
        var failSynth: Set<Int> = []
        var stubborn: Set<Int> = []
        var usedAfterCleanup = 0
        var entered: [Int: Int] = [:]
        var onFail: (@Sendable () -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func configure(_ change: @Sendable (inout State) -> Void) { lock.withLock { change(&$0) } }
    func read<T: Sendable>(_ value: @Sendable (State) -> T) -> T { lock.withLock { value($0) } }

    var loader: PocketModelLoader {
        { [self] placement in
            let call = lock.withLock { s -> Int in
                s.loads.append(placement)
                return s.loads.count
            }
            while lock.withLock({ $0.heldLoads.contains(call) }) { try? await Task.sleep(for: .milliseconds(5)) }
            return lock.withLock { s -> FinHandle in
                let handle = FinHandle(id: s.handles.count + 1, placement: placement, bay: self)
                s.handles.append(handle)
                return handle
            }
        }
    }

    func handle(_ id: Int) -> FinHandle { lock.withLock { $0.handles[id - 1] } }
    func gpuLoads() -> Int { read { $0.loads.filter { $0 == .gpu }.count } }
    func loadCount() -> Int { read { $0.loads.count } }
    func entered(_ id: Int) -> Int { read { $0.entered[id] ?? 0 } }
    func cleanups(_ id: Int) -> Int { read { s in s.handles.count >= id ? s.handles[id - 1].cleanups : 0 } }
    func anyCleanedInFlight() -> Bool { read { s in s.handles.contains { $0.cleanedInFlight } } }
    func anyDoubleCleanup() -> Bool { read { s in s.handles.contains { $0.cleanups > 1 } } }
    func hold(synth id: Int) { configure { $0.heldSynth.insert(id) } }
    func release(synth id: Int) { configure { $0.heldSynth.remove(id) } }
    func hold(load call: Int) { configure { $0.heldLoads.insert(call) } }
    func release(load call: Int) { configure { $0.heldLoads.remove(call) } }

    fileprivate func enter(_ id: Int) { lock.withLock { $0.entered[id, default: 0] += 1 } }
    fileprivate func isHeld(_ id: Int) -> Bool { lock.withLock { $0.heldSynth.contains(id) } }
    fileprivate func shouldFail(_ id: Int) -> Bool { lock.withLock { $0.failSynth.contains(id) } }
    fileprivate func isStubborn(_ id: Int) -> Bool { lock.withLock { $0.stubborn.contains(id) } }
    fileprivate func fireOnFail() { let hook = lock.withLock { $0.onFail }; hook?() }
    fileprivate func noteUseAfterCleanup() { lock.withLock { $0.usedAfterCleanup += 1 } }
    func useAfterCleanupCount() -> Int { read { $0.usedAfterCleanup } }
}

private final class FinHandle: PocketModelHandle, @unchecked Sendable {
    let id: Int
    let placement: HDComputePlacement
    private let bay: FinBay
    private let counters = OSAllocatedUnfairLock(initialState: (cleanups: 0, inFlight: 0, cleanedInFlight: false))

    init(id: Int, placement: HDComputePlacement, bay: FinBay) {
        self.id = id
        self.placement = placement
        self.bay = bay
    }

    var cleanups: Int { counters.withLock { $0.cleanups } }
    var cleanedInFlight: Bool { counters.withLock { $0.cleanedInFlight } }

    func synthesizeSamples(text: String, voice: String) async throws -> [Float] {
        counters.withLock { $0.inFlight += 1 }
        defer { counters.withLock { $0.inFlight -= 1 } }
        bay.enter(id)
        if cleanups > 0 { bay.noteUseAfterCleanup() }
        while bay.isHeld(id) {
            if bay.isStubborn(id) { try? await Task.sleep(for: .milliseconds(5)) } else { try await Task.sleep(for: .milliseconds(5)) }
        }
        if bay.shouldFail(id) { bay.fireOnFail(); throw FinError.synthesis(id) }
        await Task.yield()
        return [Float(id)]
    }

    func cleanup() async {
        counters.withLock { c in
            if c.inFlight > 0 { c.cleanedInFlight = true }
            c.cleanups += 1
        }
    }
}

private final class FinClock: @unchecked Sendable {
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
    var now: ContinuousClock.Instant { ContinuousClock.now.advanced(by: offset.withLock { $0 }) }
    func advance(_ amount: Duration) { offset.withLock { $0 += amount } }
}

private func eventually(timeout: Duration = .seconds(20), _ condition: @Sendable () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func makeFinal(_ bay: FinBay, retention: Duration = .seconds(180), clock: FinClock = FinClock()) -> (FluidPocketSynthesizer, () -> Void) {
    let name = "cadence.qa055final.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    let synth = FluidPocketSynthesizer(directory: FileManager.default.temporaryDirectory,
                                       settings: HDVoiceSettings(defaults: defaults),
                                       retention: retention, loader: bay.loader,
                                       now: { clock.now })
    return (synth, { defaults.removePersistentDomain(forName: name) })
}

private func move(_ synth: FluidPocketSynthesizer, to placement: HDComputePlacement) async throws {
    synth.setPlacement(placement)
    try await synth.prepare()
}

private func reviveGpuSet(_ synth: FluidPocketSynthesizer) async throws {
    try await synth.prepare()
    try await move(synth, to: .cpuOnly)
    try await move(synth, to: .gpu)
}

struct QATask055FinalTests {

    @Test func aSentenceCancelledOnARevivedSetKeepsTheSetAndDoesNotLoadAFreshGpuSet() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        try await reviveGpuSet(synth)
        #expect(bay.gpuLoads() == 1)
        bay.hold(synth: 1)
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { bay.entered(1) == 1 })
        sentence.cancel()
        _ = await sentence.result
        #expect(bay.gpuLoads() == 1)
        #expect(bay.cleanups(1) == 0)
        bay.release(synth: 1)
        #expect(try await synth.synthesize(text: "y", voice: "caro_davy") == [1])
        await synth.shutdown()
    }

    @Test func aThrowingSynthesisDoesNotStrandItsLeaseSoTheSetIsFreedOnRelease() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        try await synth.prepare()
        bay.configure { $0.failSynth = [1] }
        do {
            _ = try await synth.synthesize(text: "x", voice: "caro_davy")
            Issue.record("synthesis on a failing set must throw")
        } catch let error as FinError {
            #expect(error == .synthesis(1))
        }
        try await move(synth, to: .cpuOnly)
        await synth.releaseParkedModels()
        #expect(await eventually { bay.cleanups(1) == 1 })
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(2) == 1 })
        #expect(bay.anyDoubleCleanup() == false)
    }

    @Test func aCancelledSynthesisDoesNotStrandItsLeaseSoShutdownFreesTheSet() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        try await synth.prepare()
        bay.hold(synth: 1)
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { bay.entered(1) == 1 })
        sentence.cancel()
        let outcome = await sentence.result
        if case .success = outcome { Issue.record("a cancelled sentence on a held handle must not return samples") }
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(1) == 1 })
        #expect(bay.anyDoubleCleanup() == false)
    }

    @Test func aHungSynthesisKeepsItsSetAfterShutdownAndFreesItExactlyOnceWhenItReturns() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        try await synth.prepare()
        bay.hold(synth: 1)
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { bay.entered(1) == 1 })
        await synth.shutdown()
        try await Task.sleep(for: .milliseconds(150))
        #expect(bay.cleanups(1) == 0)
        try await synth.prepare()
        #expect(bay.handle(2).cleanups == 0)
        bay.release(synth: 1)
        #expect(try await sentence.value == [1])
        #expect(await eventually { bay.cleanups(1) == 1 })
        #expect(bay.anyCleanedInFlight() == false)
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(2) == 1 })
        #expect(bay.anyDoubleCleanup() == false)
    }

    @Test func releaseExpiryAndShutdownRacingOnTheParkedSetCleanItExactlyOnce() async throws {
        for _ in 0..<5 {
            let bay = FinBay()
            let (synth, cleanup) = makeFinal(bay, retention: .milliseconds(40)); defer { cleanup() }
            try await synth.prepare()
            try await move(synth, to: .cpuOnly)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await synth.releaseParkedModels() }
                group.addTask { await synth.releaseParkedModels() }
                group.addTask { try? await Task.sleep(for: .milliseconds(40)); await synth.releaseParkedModels() }
                group.addTask { await synth.shutdown() }
            }
            #expect(await eventually { bay.cleanups(1) == 1 && bay.cleanups(2) == 1 })
            try await Task.sleep(for: .milliseconds(100))
            #expect(bay.cleanups(1) == 1)
            #expect(bay.cleanups(2) == 1)
        }
    }

    @Test func parkedModelsOlderThanTheRetentionByTheClockAreNotRevivedEvenBeforeTheTimerFires() async throws {
        let bay = FinBay()
        let clock = FinClock()
        let (synth, cleanup) = makeFinal(bay, retention: .seconds(180), clock: clock); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        clock.advance(.seconds(180))
        try await move(synth, to: .gpu)
        #expect(bay.gpuLoads() == 2)
        #expect(await eventually { bay.cleanups(1) == 1 })
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [3])
        await synth.shutdown()
    }

    @Test func parkedModelsYoungerThanTheRetentionByTheClockAreRevivedWithoutALoad() async throws {
        let bay = FinBay()
        let clock = FinClock()
        let (synth, cleanup) = makeFinal(bay, retention: .seconds(180), clock: clock); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        clock.advance(.seconds(175))
        try await move(synth, to: .gpu)
        #expect(bay.gpuLoads() == 1)
        #expect(bay.cleanups(1) == 0)
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [1])
        await synth.shutdown()
    }

    @Test func aRevivedAndRepeatedlyParkedSetIsNotFreedByTheFirstParksTimer() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay, retention: .milliseconds(800)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await Task.sleep(for: .milliseconds(250))
        try await move(synth, to: .gpu)
        try await move(synth, to: .cpuOnly)
        try await Task.sleep(for: .milliseconds(650))
        #expect(bay.cleanups(1) == 0)
        #expect(await eventually { bay.cleanups(1) == 1 })
        await synth.shutdown()
    }

    @Test func shuttingDownDuringALoadDropsTheLoadedModelsAndInstallsNothing() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        bay.hold(load: 1)
        let preparing = Task { try await synth.prepare() }
        #expect(await eventually { bay.loadCount() == 1 })
        await synth.shutdown()
        bay.release(load: 1)
        let outcome = await preparing.result
        if case .success = outcome { Issue.record("a prepare cancelled by shutdown must not report success") }
        #expect(await eventually { bay.cleanups(1) == 1 })
        do {
            _ = try await synth.synthesize(text: "x", voice: "caro_davy")
            Issue.record("nothing may be installed after shutdown")
        } catch let error as HDSynthesisError {
            #expect(error.description == HDSynthesisError.notPrepared.description)
        }
        try await synth.prepare()
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [2])
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(2) == 1 })
        #expect(bay.cleanups(1) == 1)
    }

    @Test func aPrepareAfterShutdownWaitsForTheCancelledLoadBeforeStartingItsOwn() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        bay.hold(load: 1)
        let first = Task { try await synth.prepare() }
        #expect(await eventually { bay.loadCount() == 1 })
        await synth.shutdown()
        let second = Task { try await synth.prepare() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(bay.loadCount() == 1)
        bay.release(load: 1)
        _ = await first.result
        try await second.value
        #expect(bay.loadCount() == 2)
        #expect(await eventually { bay.cleanups(1) == 1 })
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [2])
        #expect(bay.cleanups(2) == 0)
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(2) == 1 })
    }

    @Test func thePlacementFlippingWhileALoadIsInFlightSettlesOnTheWantedPlacementWithoutLosingASet() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        bay.hold(load: 1)
        let first = Task { try await synth.prepare() }
        #expect(await eventually { bay.loadCount() == 1 })
        synth.setPlacement(.cpuOnly)
        let second = Task { try await synth.prepare() }
        bay.release(load: 1)
        try await first.value
        try await second.value
        #expect(bay.read { $0.loads } == [.gpu, .cpuOnly])
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [2])
        #expect(bay.cleanups(1) == 0)
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(1) == 1 && bay.cleanups(2) == 1 })
        #expect(bay.anyDoubleCleanup() == false)
    }

    @Test func aStaleRevivedSetFailingDoesNotDiscardAHealthyFreshSetInstalledInTheMeantime() async throws {
        let bay = FinBay()
        let clock = FinClock()
        let (synth, cleanup) = makeFinal(bay, retention: .seconds(180), clock: clock); defer { cleanup() }
        try await reviveGpuSet(synth)
        bay.hold(synth: 1)
        bay.configure { $0.failSynth = [1] }
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { bay.entered(1) == 1 })
        try await move(synth, to: .cpuOnly)
        clock.advance(.seconds(200))
        try await move(synth, to: .gpu)
        #expect(bay.gpuLoads() == 2)
        bay.release(synth: 1)
        let samples = try await sentence.value
        #expect(bay.gpuLoads() == 2)
        #expect(samples == [4])
        #expect(bay.cleanups(4) == 0)
        await synth.shutdown()
    }

    @Test func aRevivedSetThatFailsIsReplacedOnceAndAFailingReplacementSurfacesTheErrorWithoutLooping() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        try await reviveGpuSet(synth)
        bay.configure { $0.failSynth = [1, 3] }
        do {
            _ = try await synth.synthesize(text: "x", voice: "caro_davy")
            Issue.record("a failing replacement must surface its error")
        } catch let error as FinError {
            #expect(error == .synthesis(3))
        }
        #expect(bay.gpuLoads() == 2)
        #expect(bay.entered(1) == 1)
        #expect(bay.entered(3) == 1)
        #expect(await eventually { bay.cleanups(1) == 1 })
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(3) == 1 })
        #expect(bay.anyDoubleCleanup() == false)
    }

    @Test func aGenuineFailureOfARevivedSetThatCoincidesWithCancellationDoesNotLeaveTheBrokenSetInstalledForever() async throws {
        let bay = FinBay()
        let (synth, cleanup) = makeFinal(bay); defer { cleanup() }
        try await reviveGpuSet(synth)
        bay.hold(synth: 1)
        bay.configure { $0.failSynth = [1]; $0.stubborn = [1] }
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { bay.entered(1) == 1 })
        sentence.cancel()
        bay.release(synth: 1)
        let outcome = await sentence.result
        if case .success = outcome { Issue.record("a failing set must not report success") }
        #expect(bay.gpuLoads() == 1)
        let recovered = try await synth.synthesize(text: "y", voice: "caro_davy")
        #expect(recovered == [3])
        #expect(bay.gpuLoads() == 2)
        #expect(await eventually { bay.cleanups(1) == 1 })
        #expect(bay.entered(1) == 2)
        await synth.shutdown()
        #expect(await eventually { bay.cleanups(3) == 1 })
        #expect(bay.anyDoubleCleanup() == false)
    }

    @Test func aStaleRevivedSetFailingWhileItIsStillParkedIsNeverRevivedAfterItsCleanup() async throws {
        var violations = 0
        for round in 0..<60 {
            let bay = FinBay()
            let (synth, cleanup) = makeFinal(bay)
            try await reviveGpuSet(synth)
            bay.hold(synth: 1)
            bay.configure { $0.failSynth = [1] }
            let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
            #expect(await eventually { bay.entered(1) == 1 })
            try await move(synth, to: .cpuOnly)
            bay.release(synth: 1)
            try? await Task.sleep(for: .microseconds(round * 150))
            synth.setPlacement(.gpu)
            _ = await sentence.result
            _ = try? await synth.synthesize(text: "y", voice: "caro_davy")
            violations += bay.useAfterCleanupCount()
            await synth.shutdown()
            cleanup()
        }
        #expect(violations == 0)
    }
}

struct QATask055DeterministicDTests {
    @Test func aParkedStaleSetFailingAsTheAppReturnsToTheGpuIsNeverReinstalledAfterItsCleanup() async throws {
        var reinstalled = 0
        var cleanedSetServed = 0
        let rounds = 40
        for _ in 0..<rounds {
            let bay = FinBay()
            let (synth, cleanup) = makeFinal(bay)
            try await reviveGpuSet(synth)
            bay.hold(synth: 1)
            bay.configure { $0.failSynth = [1]; $0.onFail = { synth.setPlacement(.gpu) } }
            let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
            #expect(await eventually { bay.entered(1) == 1 })
            try await move(synth, to: .cpuOnly)
            bay.release(synth: 1)
            _ = await sentence.result
            bay.configure { $0.onFail = nil }
            let after = try? await synth.synthesize(text: "y", voice: "caro_davy")
            if bay.entered(1) > 1 { reinstalled += 1 }
            if after == [1] { cleanedSetServed += 1 }
            #expect(bay.useAfterCleanupCount() == 0)
            await synth.shutdown()
            cleanup()
        }
        print("DDET reinstalled=\(reinstalled) cleanedSetServed=\(cleanedSetServed) of \(rounds)")
        #expect(reinstalled == 0)
        #expect(cleanedSetServed == 0)
    }
}
