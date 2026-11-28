import Testing
import Foundation
import AVFoundation
import os
@testable import Cadence

private final class FakeRecognizer: AlignmentRecognizing, @unchecked Sendable {
    struct Boom: Error {}

    private struct State {
        var ready: Bool
        var readyChecks = 0
        var calls: [(count: Int, rate: Double)] = []
        var result: Result<[RecognizedWord], Error>
    }

    private let state: OSAllocatedUnfairLock<State>

    init(ready: Bool = true, result: Result<[RecognizedWord], Error> = .success([RecognizedWord(text: "hello", start: 0, end: 0.4)])) {
        state = OSAllocatedUnfairLock(initialState: State(ready: ready, result: result))
    }

    var ready: Bool {
        get { state.withLock { $0.ready } }
        set { state.withLock { $0.ready = newValue } }
    }
    var result: Result<[RecognizedWord], Error> {
        get { state.withLock { $0.result } }
        set { state.withLock { $0.result = newValue } }
    }
    var readyChecks: Int { state.withLock { $0.readyChecks } }
    var calls: [(count: Int, rate: Double)] { state.withLock { $0.calls } }

    func isReady() async -> Bool {
        state.withLock {
            $0.readyChecks += 1
            return $0.ready
        }
    }

    func words(samples: [Float], sampleRate: Double) async throws -> [RecognizedWord] {
        let outcome = state.withLock { s -> Result<[RecognizedWord], Error> in
            s.calls.append((samples.count, sampleRate))
            return s.result
        }
        return try outcome.get()
    }
}

private let oneSecond = [Float](repeating: 0.1, count: 24_000)

@Suite struct SpeechAnalyzerWordAlignerTests {
    @Test func availabilityIsQueriedOnceAcrossManySentences() async {
        let fake = FakeRecognizer()
        let aligner = SpeechAnalyzerWordAligner(recognizer: fake)
        for _ in 0..<5 {
            let words = await aligner.recognize(samples: oneSecond, sampleRate: 24_000)
            #expect(words?.map(\.text) == ["hello"])
        }
        #expect(fake.readyChecks == 1)
        #expect(fake.calls.count == 5)
    }

    @Test func notReadyVerdictIsNotRecheckedInsideTheInterval() async {
        let fake = FakeRecognizer(ready: false)
        let aligner = SpeechAnalyzerWordAligner(recognizer: fake, recheckAfter: .seconds(3600))
        for _ in 0..<3 {
            #expect(await aligner.recognize(samples: oneSecond, sampleRate: 24_000) == nil)
        }
        #expect(fake.readyChecks == 1)
        #expect(fake.calls.isEmpty)
    }

    @Test func notReadyVerdictIsRecheckedOnceTheIntervalPassesAndRecovers() async {
        let fake = FakeRecognizer(ready: false)
        let aligner = SpeechAnalyzerWordAligner(recognizer: fake, recheckAfter: .zero)
        #expect(await aligner.recognize(samples: oneSecond, sampleRate: 24_000) == nil)
        #expect(await aligner.recognize(samples: oneSecond, sampleRate: 24_000) == nil)
        #expect(fake.readyChecks == 2)
        fake.ready = true
        #expect(await aligner.recognize(samples: oneSecond, sampleRate: 24_000)?.count == 1)
        #expect(fake.readyChecks == 3)
    }

    @Test func samplesAndRateReachTheRecognizerUnchanged() async {
        let fake = FakeRecognizer()
        let aligner = SpeechAnalyzerWordAligner(recognizer: fake)
        _ = await aligner.recognize(samples: [Float](repeating: 0.2, count: 12_345), sampleRate: 22_050)
        #expect(fake.calls.count == 1)
        #expect(fake.calls.first?.count == 12_345)
        #expect(fake.calls.first?.rate == 22_050)
    }

    @Test func emptyAudioNeverReachesTheRecognizer() async {
        let fake = FakeRecognizer()
        let aligner = SpeechAnalyzerWordAligner(recognizer: fake)
        #expect(await aligner.recognize(samples: [], sampleRate: 24_000) == nil)
        #expect(fake.readyChecks == 0)
        #expect(fake.calls.isEmpty)
    }

    @Test func noRecognizedWordsAndRecognizerFailureBothFallBackToNil() async {
        let none = SpeechAnalyzerWordAligner(recognizer: FakeRecognizer(result: .success([])))
        #expect(await none.recognize(samples: oneSecond, sampleRate: 24_000) == nil)
        let failing = SpeechAnalyzerWordAligner(recognizer: FakeRecognizer(result: .failure(FakeRecognizer.Boom())))
        #expect(await failing.recognize(samples: oneSecond, sampleRate: 24_000) == nil)
    }

    @Test func aFailureDoesNotPoisonTheNextSentence() async {
        let fake = FakeRecognizer(result: .failure(FakeRecognizer.Boom()))
        let aligner = SpeechAnalyzerWordAligner(recognizer: fake)
        #expect(await aligner.recognize(samples: oneSecond, sampleRate: 24_000) == nil)
        fake.result = .success([RecognizedWord(text: "again", start: 0, end: 0.5)])
        #expect(await aligner.recognize(samples: oneSecond, sampleRate: 24_000)?.map(\.text) == ["again"])
        #expect(fake.readyChecks == 1)
    }
}

@Suite struct AnalyzerBufferTests {
    @Test func convertsInMemoryToTheAnalyzerFormatKeepingTheSignal() throws {
        let target = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let tone = (0..<24_000).map { Float(sin(Double($0) / 24_000 * 2 * .pi * 440)) * 0.5 }
        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(samples: tone, sampleRate: 24_000, target: target)
        #expect(buffer.format == target)
        let frames = Int(buffer.frameLength)
        #expect(abs(frames - 16_000) <= 64)
        let channel = try #require(buffer.int16ChannelData?[0])
        let peak = (0..<frames).map { abs(Int(channel[$0])) }.max() ?? 0
        #expect(peak > 10_000 && peak < 20_000)
    }

    @Test func passesThroughWhenTheFormatAlreadyMatches() throws {
        let target = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))
        let samples = (0..<1_000).map { Float($0) / 1_000 }
        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(samples: samples, sampleRate: 24_000, target: target)
        #expect(Int(buffer.frameLength) == 1_000)
        let channel = try #require(buffer.floatChannelData?[0])
        #expect((0..<1_000).allSatisfy { channel[$0] == samples[$0] })
    }
}
