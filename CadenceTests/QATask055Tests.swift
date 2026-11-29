import Testing
import Foundation
import os
import UIKit
@testable import Cadence

private enum QAError: Error, Equatable {
    case loadFailed(Int)
    case synthesisFailed(Int)
}

private final class QAWeakHandle: @unchecked Sendable {
    weak var handle: QAHandle?
    init(_ handle: QAHandle) { self.handle = handle }
}

private final class QALedger: @unchecked Sendable {
    struct State {
        var nextID = 0
        var resident = 0
        var residentGPU = 0
        var maxResident = 0
        var maxResidentGPU = 0
        var useAfterCleanup = 0
        var doubleCleanup = 0
        var loadCalls: [HDComputePlacement] = []
        var failLoadCalls: Set<Int> = []
        var failSynthesisIDs: Set<Int> = []
        var synthesisCalls: [Int: Int] = [:]
        var weakHandles: [QAWeakHandle] = []
        var loadYields = 0
        var heldEntryIDs: Set<Int> = []
        var entryCalls: [Int: Int] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func configure(_ change: @Sendable (inout State) -> Void) { lock.withLock { change(&$0) } }
    func read<T: Sendable>(_ value: @Sendable (State) -> T) -> T { lock.withLock { value($0) } }

    var loader: PocketModelLoader {
        { [self] placement in
            let (call, yields) = lock.withLock { s -> (Int, Int) in
                s.loadCalls.append(placement)
                return (s.loadCalls.count, s.loadYields)
            }
            for _ in 0..<yields { await Task.yield() }
            if lock.withLock({ $0.failLoadCalls.contains(call) }) { throw QAError.loadFailed(call) }
            return make(placement)
        }
    }

    private func make(_ placement: HDComputePlacement) -> QAHandle {
        let id = lock.withLock { s -> Int in
            s.nextID += 1
            s.resident += 1
            s.maxResident = max(s.maxResident, s.resident)
            if placement == .gpu {
                s.residentGPU += 1
                s.maxResidentGPU = max(s.maxResidentGPU, s.residentGPU)
            }
            return s.nextID
        }
        let handle = QAHandle(id: id, placement: placement, ledger: self)
        lock.withLock { $0.weakHandles.append(QAWeakHandle(handle)) }
        return handle
    }

    func handle(_ id: Int) -> QAHandle? { lock.withLock { $0.weakHandles[id - 1].handle } }
    func isAlive(_ id: Int) -> Bool { handle(id) != nil }
    func wasCleaned(_ id: Int) -> Bool { handle(id)?.cleaned ?? true }
    func gpuLoads() -> Int { read { $0.loadCalls.filter { $0 == .gpu }.count } }
    func synthesisCount(_ id: Int) -> Int { read { $0.synthesisCalls[id] ?? 0 } }

    fileprivate func noteSynthesis(id: Int, afterCleanup: Bool) -> Bool {
        lock.withLock { s in
            if afterCleanup { s.useAfterCleanup += 1 }
            s.synthesisCalls[id, default: 0] += 1
            return s.failSynthesisIDs.contains(id)
        }
    }
    fileprivate func noteEntry(id: Int) {
        lock.withLock { $0.entryCalls[id, default: 0] += 1 }
    }
    fileprivate func isHeld(_ id: Int) -> Bool { lock.withLock { $0.heldEntryIDs.contains(id) } }
    func entryCount(_ id: Int) -> Int { read { $0.entryCalls[id] ?? 0 } }
    func hold(_ id: Int) { configure { $0.heldEntryIDs.insert(id) } }
    func release(_ id: Int) { configure { $0.heldEntryIDs.remove(id) } }
    fileprivate func noteDoubleCleanup() { lock.withLock { $0.doubleCleanup += 1 } }
    fileprivate func noteDeinit(_ placement: HDComputePlacement) {
        lock.withLock { s in
            s.resident -= 1
            if placement == .gpu { s.residentGPU -= 1 }
        }
    }
}

private final class QAHandle: PocketModelHandle, @unchecked Sendable {
    let id: Int
    let placement: HDComputePlacement
    private let ledger: QALedger
    private let cleanedFlag = OSAllocatedUnfairLock(initialState: false)

    init(id: Int, placement: HDComputePlacement, ledger: QALedger) {
        self.id = id
        self.placement = placement
        self.ledger = ledger
    }

    var cleaned: Bool { cleanedFlag.withLock { $0 } }

    func synthesizeSamples(text: String, voice: String) async throws -> [Float] {
        ledger.noteEntry(id: id)
        while ledger.isHeld(id) { try? await Task.sleep(for: .milliseconds(5)) }
        if ledger.noteSynthesis(id: id, afterCleanup: cleaned) { throw QAError.synthesisFailed(id) }
        await Task.yield()
        return [Float(id)]
    }

    func cleanup() async {
        let was = cleanedFlag.withLock { flag -> Bool in
            let previous = flag
            flag = true
            return previous
        }
        if was { ledger.noteDoubleCleanup() }
    }

    deinit { ledger.noteDeinit(placement) }
}

private func eventually(timeout: Duration = .seconds(30), _ condition: @Sendable () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

private func makeSynth(_ ledger: QALedger, retention: Duration) -> (FluidPocketSynthesizer, () -> Void) {
    let name = "cadence.qa055.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    let synth = FluidPocketSynthesizer(directory: FileManager.default.temporaryDirectory,
                                       settings: HDVoiceSettings(defaults: defaults),
                                       retention: retention, loader: ledger.loader)
    return (synth, { defaults.removePersistentDomain(forName: name) })
}

private func move(_ synth: FluidPocketSynthesizer, to placement: HDComputePlacement) async throws {
    synth.setPlacement(placement)
    try await synth.prepare()
}

private struct QASplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

struct QATask055LifetimeTests {

    @Test func expiredParkedGpuModelsAreDeallocatedAndTheCpuModelsSurvive() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .milliseconds(150)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        #expect(await eventually { !ledger.isAlive(1) })
        #expect(ledger.read { $0.resident } == 1)
        #expect(ledger.isAlive(2))
        #expect(ledger.wasCleaned(2) == false)
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [2])
    }

    @Test func parkedGpuModelsStayResidentInsideTheRetentionWindow() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await Task.sleep(for: .milliseconds(400))
        #expect(ledger.isAlive(1))
        #expect(ledger.wasCleaned(1) == false)
        #expect(ledger.read { $0.resident } == 2)
        await synth.shutdown()
    }

    @Test func shutdownDeallocatesParkedAndCurrentModels() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        await synth.shutdown()
        #expect(await eventually { ledger.read { $0.resident } == 0 })
        #expect(ledger.read { $0.doubleCleanup } == 0)
    }

    @Test func releasingParkedModelsDeallocatesOnlyTheParkedSetAndLeavesBackgroundSynthesisWorking() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        await synth.releaseParkedModels()
        #expect(await eventually { !ledger.isAlive(1) })
        #expect(ledger.isAlive(2))
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [2])
        try await move(synth, to: .gpu)
        #expect(ledger.gpuLoads() == 2)
        await synth.shutdown()
    }

    @Test func releasingWhenNothingIsParkedFreesNothing() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        await synth.releaseParkedModels()
        await synth.releaseParkedModels()
        #expect(ledger.isAlive(1))
        #expect(ledger.wasCleaned(1) == false)
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [1])
        await synth.shutdown()
    }

    @Test func returningToTheForegroundFreesTheCpuSetAndTheRevivedGpuSetIsTheOneKept() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await move(synth, to: .gpu)
        #expect(await eventually { !ledger.isAlive(2) })
        #expect(ledger.isAlive(1))
        #expect(ledger.wasCleaned(1) == false)
        #expect(ledger.gpuLoads() == 1)
        await synth.shutdown()
    }

    @Test func aTimerArmedBeforeTheReviveNeverFreesTheRevivedSet() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .milliseconds(250)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await move(synth, to: .gpu)
        try await Task.sleep(for: .milliseconds(900))
        #expect(ledger.isAlive(1))
        #expect(ledger.wasCleaned(1) == false)
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [1])
        await synth.shutdown()
    }

    @Test func aSecondParkGetsItsOwnFullWindowAfterAnEarlierOneWasRevived() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .milliseconds(600)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await move(synth, to: .gpu)
        try await Task.sleep(for: .milliseconds(300))
        try await move(synth, to: .cpuOnly)
        try await Task.sleep(for: .milliseconds(300))
        #expect(ledger.isAlive(1))
        #expect(ledger.wasCleaned(1) == false)
        #expect(await eventually { !ledger.isAlive(1) })
        await synth.shutdown()
    }

    @Test func backgroundSynthesisNeverTouchesTheParkedGpuSetAcrossManySentences() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        for _ in 0..<12 { _ = try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(ledger.synthesisCount(1) == 0)
        #expect(ledger.synthesisCount(2) == 12)
        await synth.shutdown()
    }
}

struct QATask055RetryTests {

    private func revivedSynth(_ ledger: QALedger) async throws -> (FluidPocketSynthesizer, () -> Void) {
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120))
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await move(synth, to: .gpu)
        return (synth, cleanup)
    }

    @Test func aFreshLoadThatAlsoFailsSurfacesTheLoaderErrorWithoutLooping() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = try await revivedSynth(ledger); defer { cleanup() }
        ledger.configure { $0.failSynthesisIDs = [1]; $0.failLoadCalls = [3] }
        await #expect(throws: QAError.loadFailed(3)) { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(ledger.read { $0.loadCalls.count } == 3)
        #expect(ledger.synthesisCount(1) == 1)
        #expect(await eventually { !ledger.isAlive(1) })
        await #expect(throws: HDSynthesisError.self) { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(ledger.read { $0.loadCalls.count } == 3)
    }

    @Test func afterAFailedRetryTheNextPrepareLoadsAFreshWorkingSet() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = try await revivedSynth(ledger); defer { cleanup() }
        ledger.configure { $0.failSynthesisIDs = [1]; $0.failLoadCalls = [3] }
        _ = try? await synth.synthesize(text: "x", voice: "caro_davy")
        try await synth.prepare()
        #expect(ledger.read { $0.loadCalls.count } == 4)
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [3])
        await synth.shutdown()
    }

    @Test func aFreshSetThatFailsToSynthesizeIsNotRetriedAgain() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = try await revivedSynth(ledger); defer { cleanup() }
        ledger.configure { $0.failSynthesisIDs = [1, 3] }
        await #expect(throws: QAError.synthesisFailed(3)) { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(ledger.read { $0.loadCalls.count } == 3)
        #expect(ledger.synthesisCount(1) == 1)
        #expect(ledger.synthesisCount(3) == 1)
        await synth.shutdown()
    }

    @Test func aFailureOnASetThatWasNeverParkedIsNotRetriedByTheRevivalPath() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        ledger.configure { $0.failSynthesisIDs = [1] }
        await #expect(throws: QAError.synthesisFailed(1)) { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(ledger.read { $0.loadCalls.count } == 1)
        await synth.shutdown()
    }

    @Test func aRevivedSetThatFailsWhileTheAppIsBackgroundedFallsToTheCpuNotToAFreshGpuLoad() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = try await revivedSynth(ledger); defer { cleanup() }
        synth.setPlacement(.cpuOnly)
        ledger.configure { $0.failSynthesisIDs = [1] }
        let samples = try await synth.synthesize(text: "x", voice: "caro_davy")
        #expect(samples.count == 1)
        #expect(ledger.gpuLoads() == 1)
        await synth.shutdown()
    }
}

struct QATask055InFlightTests {

    @Test func shutdownWhileASentenceIsHeadedForTheModelsDoesNotFreeThemUnderIt() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        ledger.hold(1)
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { ledger.entryCount(1) == 1 })
        await synth.shutdown()
        #expect(ledger.wasCleaned(1) == false)
        ledger.release(1)
        #expect(try await sentence.value == [1])
        #expect(ledger.read { $0.useAfterCleanup } == 0)
        #expect(await eventually { !ledger.isAlive(1) })
        #expect(ledger.read { $0.doubleCleanup } == 0)
    }

    @Test func replacingTheCurrentModelsWhileASentenceIsHeadedForThemDoesNotFreeThemUnderIt() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        ledger.hold(2)
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { ledger.entryCount(2) == 1 })
        try await move(synth, to: .gpu)
        try await Task.sleep(for: .milliseconds(200))
        #expect(ledger.wasCleaned(2) == false)
        ledger.release(2)
        #expect(try await sentence.value == [2])
        #expect(ledger.read { $0.useAfterCleanup } == 0)
        #expect(await eventually { !ledger.isAlive(2) })
        #expect(ledger.isAlive(1))
        #expect(ledger.read { $0.doubleCleanup } == 0)
        await synth.shutdown()
    }

    @Test func releasingTheParkedModelsWhileASentenceIsStillHeadedForThemDoesNotFreeThemUnderIt() async throws {
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        try await synth.prepare()
        ledger.hold(1)
        let sentence = Task { try await synth.synthesize(text: "x", voice: "caro_davy") }
        #expect(await eventually { ledger.entryCount(1) == 1 })
        synth.setPlacement(.cpuOnly)
        try await synth.prepare()
        await synth.releaseParkedModels()
        #expect(ledger.wasCleaned(1) == false)
        ledger.release(1)
        _ = try await sentence.value
        #expect(ledger.read { $0.useAfterCleanup } == 0)
        #expect(await eventually { !ledger.isAlive(1) })
        #expect(ledger.read { $0.doubleCleanup } == 0)
        await synth.shutdown()
    }
}

struct QATask055RaceTests {

    private func fuzz(retention: Duration, seed: UInt64, workers: Int, steps: Int) async -> QALedger {
        let ledger = QALedger()
        ledger.configure { $0.loadYields = 2 }
        let (synth, cleanup) = makeSynth(ledger, retention: retention)
        try? await synth.prepare()
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var rng = QASplitMix(state: seed &+ UInt64(worker) &* 7919)
                    for _ in 0..<steps {
                        switch rng.next() % 8 {
                        case 0, 1:
                            synth.setPlacement(.cpuOnly)
                            try? await synth.prepare()
                        case 2, 3:
                            synth.setPlacement(.gpu)
                            try? await synth.prepare()
                        case 4:
                            _ = try? await synth.synthesize(text: "x", voice: "caro_davy")
                        case 5:
                            await synth.releaseParkedModels()
                        case 6:
                            if rng.next() % 4 == 0 { await synth.shutdown() }
                            try? await synth.prepare()
                        default:
                            try? await Task.sleep(for: .milliseconds(Int(rng.next() % 6)))
                        }
                    }
                }
            }
        }
        await synth.shutdown()
        _ = await eventually { ledger.read { $0.resident } == 0 }
        cleanup()
        return ledger
    }

    @Test(arguments: [UInt64(1), 2, 3, 4])
    func shortRetentionRaceLeavesNothingLeakedDoubleFreedOrUsedAfterFree(seed: UInt64) async {
        let ledger = await fuzz(retention: .milliseconds(4), seed: seed, workers: 6, steps: 120)
        #expect(ledger.read { $0.resident } == 0)
        #expect(ledger.read { $0.useAfterCleanup } == 0)
        #expect(ledger.read { $0.doubleCleanup } == 0)
        #expect(ledger.read { $0.maxResidentGPU } <= 3)
        #expect(ledger.read { $0.maxResident } <= 4)
    }

    @Test(arguments: [UInt64(11), 12, 13, 14])
    func longRetentionRaceLeavesNothingLeakedDoubleFreedOrUsedAfterFree(seed: UInt64) async {
        let ledger = await fuzz(retention: .seconds(120), seed: seed, workers: 6, steps: 120)
        #expect(ledger.read { $0.resident } == 0)
        #expect(ledger.read { $0.useAfterCleanup } == 0)
        #expect(ledger.read { $0.doubleCleanup } == 0)
        #expect(ledger.read { $0.maxResidentGPU } <= 3)
        #expect(ledger.read { $0.maxResident } <= 4)
    }
}

private final class QAStubSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    var events: [String] { lock.withLock { $0 } }
    func count(_ event: String) -> Int { events.filter { $0 == event }.count }
    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] { [0] }
    func shutdown() async { lock.withLock { $0.append("shutdown") } }
    func setPlacement(_ placement: HDComputePlacement) { lock.withLock { $0.append("placement \(placement)") } }
    func releaseParkedModels() async { lock.withLock { $0.append("release") } }
}

@MainActor
private final class QAOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var playedFrames: Int { 0 }
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) {}
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() {}
    func deactivateAudioSession() {}
}

@MainActor
struct QATask055MemoryWarningTests {

    private func makeEngine(_ synth: PocketSynthesizing, center: NotificationCenter) -> PocketSpeechEngine {
        PocketSpeechEngine(synthesizer: synth, aligner: nil, output: QAOutput(), notificationCenter: center, isInBackground: { false })
    }

    @Test func aRealMemoryWarningReleasesTheParkedModelsExactlyOnceAndNotTheCurrentOnes() async {
        let center = NotificationCenter()
        let synth = QAStubSynth()
        let engine = makeEngine(synth, center: center)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await eventually { synth.count("release") >= 1 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(synth.events.filter { $0 != "placement cpuOnly" || true }.suffix(3).map { $0 } == ["placement cpuOnly", "placement gpu", "release"])
        #expect(synth.count("release") == 1)
        #expect(synth.count("shutdown") == 0)
        withExtendedLifetime(engine) {}
    }

    @Test func backgroundingAndForegroundingAloneNeverReleaseTheParkedModels() async {
        let center = NotificationCenter()
        let synth = QAStubSynth()
        let engine = makeEngine(synth, center: center)
        for _ in 0..<3 {
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        }
        center.post(name: Notification.Name("qa055.unrelated"), object: nil)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await eventually { synth.count("release") >= 1 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(synth.count("release") == 1)
        withExtendedLifetime(engine) {}
    }

    @Test func aMemoryWarningAfterTheEngineIsGoneReleasesNothing() async {
        let center = NotificationCenter()
        let synth = QAStubSynth()
        var engine: PocketSpeechEngine? = makeEngine(synth, center: center)
        weak var weakEngine = engine
        engine = nil
        #expect(weakEngine == nil)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(synth.count("release") == 0)
    }

    @Test func aMemoryWarningThroughTheRealSynthesizerFreesTheParkedGpuSetAndTheNextForegroundLoadsFresh() async throws {
        let center = NotificationCenter()
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        let engine = makeEngine(synth, center: center)
        try await synth.prepare()
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await eventually { ledger.read { $0.loadCalls.count } == 2 })
        #expect(ledger.isAlive(1))
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await eventually { !ledger.isAlive(1) })
        #expect(ledger.isAlive(2))
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(await eventually { ledger.gpuLoads() == 2 })
        await synth.shutdown()
        withExtendedLifetime(engine) {}
    }

    @Test func aBriefBackgroundTripThroughTheRealSynthesizerReusesTheSameGpuSet() async throws {
        let center = NotificationCenter()
        let ledger = QALedger()
        let (synth, cleanup) = makeSynth(ledger, retention: .seconds(120)); defer { cleanup() }
        let engine = makeEngine(synth, center: center)
        try await synth.prepare()
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await eventually { ledger.read { $0.loadCalls.count } == 2 })
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(await eventually { !ledger.isAlive(2) })
        #expect(ledger.gpuLoads() == 1)
        #expect(try await synth.synthesize(text: "x", voice: "caro_davy") == [1])
        await synth.shutdown()
        withExtendedLifetime(engine) {}
    }
}
