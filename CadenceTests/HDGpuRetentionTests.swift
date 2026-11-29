import Testing
import Foundation
import os
@testable import Cadence

final class FakePocketHandle: PocketModelHandle, @unchecked Sendable {
    let id: Int
    let placement: HDComputePlacement
    private let lock = OSAllocatedUnfairLock(initialState: (cleaned: false, failNext: false, synthesized: 0))

    init(id: Int, placement: HDComputePlacement) {
        self.id = id
        self.placement = placement
    }

    var cleaned: Bool { lock.withLock { $0.cleaned } }
    var synthesized: Int { lock.withLock { $0.synthesized } }
    func failNextSynthesis() { lock.withLock { $0.failNext = true } }

    func synthesizeSamples(text: String, voice: String) async throws -> [Float] {
        let fail = lock.withLock { s -> Bool in
            defer { s.failNext = false }
            if !s.failNext { s.synthesized += 1 }
            return s.failNext
        }
        if fail { throw HDSynthesisError.notPrepared }
        return [Float(id)]
    }

    func cleanup() async { lock.withLock { $0.cleaned = true } }
}

final class FakePocketLoader: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [FakePocketHandle]())
    var onLoad: (@Sendable (FakePocketHandle) -> Void)?

    var loaded: [FakePocketHandle] { lock.withLock { $0 } }
    func count(_ placement: HDComputePlacement) -> Int { loaded.filter { $0.placement == placement }.count }

    var loader: PocketModelLoader {
        { [self] placement in
            let handle = lock.withLock { all -> FakePocketHandle in
                let h = FakePocketHandle(id: all.count + 1, placement: placement)
                all.append(h)
                return h
            }
            onLoad?(handle)
            return handle
        }
    }
}

struct HDGpuRetentionTests {

    private func makeSynth(_ fake: FakePocketLoader, retention: Duration = .seconds(60)) -> (FluidPocketSynthesizer, () -> Void) {
        let name = "cadence.hd.retention.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        let synth = FluidPocketSynthesizer(directory: FileManager.default.temporaryDirectory,
                                           settings: HDVoiceSettings(defaults: d),
                                           retention: retention, loader: fake.loader)
        return (synth, { d.removePersistentDomain(forName: name) })
    }

    private func move(_ synth: FluidPocketSynthesizer, to placement: HDComputePlacement) async throws {
        synth.setPlacement(placement)
        try await synth.prepare()
    }

    @Test func quickReturnToTheForegroundReusesTheGpuModels() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await move(synth, to: .gpu)
        #expect(fake.count(.gpu) == 1)
        let samples = try await synth.synthesize(text: "hi", voice: "caro_davy")
        #expect(samples == [1])
        #expect(fake.loaded[0].synthesized == 1)
    }

    @Test func anHourOfAppSwitchingLoadsTheGpuModelsOnce() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        for _ in 0..<12 {
            try await move(synth, to: .cpuOnly)
            _ = try await synth.synthesize(text: "bg", voice: "caro_davy")
            try await move(synth, to: .gpu)
            _ = try await synth.synthesize(text: "fg", voice: "caro_davy")
        }
        #expect(fake.count(.gpu) == 1)
        #expect(fake.loaded.filter { $0.placement == .gpu && $0.cleaned }.isEmpty)
    }

    @Test func backgroundSynthesisNeverRunsOnTheParkedGpuModels() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        let samples = try await synth.synthesize(text: "bg", voice: "caro_davy")
        #expect(samples == [2])
        #expect(fake.loaded[0].synthesized == 0)
        #expect(fake.loaded[0].cleaned == false)
    }

    @Test func parkedGpuModelsAreFreedAfterTheRetentionWindow() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake, retention: .milliseconds(80)); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await Task.sleep(for: .milliseconds(500))
        #expect(fake.loaded[0].cleaned)
        try await move(synth, to: .gpu)
        #expect(fake.count(.gpu) == 2)
    }

    @Test func shutdownFreesTheParkedGpuModels() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        await synth.shutdown()
        #expect(fake.loaded.allSatisfy { $0.cleaned })
    }

    @Test func releasingParkedModelsFreesThemAndTheNextForegroundLoadsFresh() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        await synth.releaseParkedModels()
        #expect(fake.loaded[0].cleaned)
        #expect(fake.loaded[1].cleaned == false)
        try await move(synth, to: .gpu)
        #expect(fake.count(.gpu) == 2)
    }

    @Test func aParkedModelThatFailsAfterReturningIsReplacedByAFreshLoad() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        try await move(synth, to: .cpuOnly)
        try await move(synth, to: .gpu)
        fake.loaded[0].failNextSynthesis()
        let samples = try await synth.synthesize(text: "fg", voice: "caro_davy")
        #expect(fake.count(.gpu) == 2)
        #expect(fake.loaded[0].cleaned)
        #expect(samples == [Float(fake.loaded.last!.id)])
    }

    @Test func aFreshGpuModelThatFailsIsNotRetriedAsIfParked() async throws {
        let fake = FakePocketLoader()
        let (synth, cleanup) = makeSynth(fake); defer { cleanup() }
        try await synth.prepare()
        fake.loaded[0].failNextSynthesis()
        await #expect(throws: HDSynthesisError.self) {
            _ = try await synth.synthesize(text: "fg", voice: "caro_davy")
        }
        #expect(fake.count(.gpu) == 1)
    }
}
