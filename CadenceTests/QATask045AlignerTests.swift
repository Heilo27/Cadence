import Testing
import Foundation
import AVFoundation
import os
@testable import Cadence

private final class ScriptedRecognizer: AlignmentRecognizing, @unchecked Sendable {
    private struct State {
        var readyChecks = 0
        var wordCalls: [(count: Int, rate: Double)] = []
        var inFlight = 0
        var peakInFlight = 0
        var ready: Bool
    }

    private let state: OSAllocatedUnfairLock<State>
    private let readyDelay: Duration
    private let onWords: @Sendable (Int, Double) async throws -> [RecognizedWord]

    init(ready: Bool = true,
         readyDelay: Duration = .zero,
         onWords: @escaping @Sendable (Int, Double) async throws -> [RecognizedWord] = { count, _ in
             [RecognizedWord(text: "n\(count)", start: 0, end: 0.5)]
         }) {
        state = OSAllocatedUnfairLock(initialState: State(ready: ready))
        self.readyDelay = readyDelay
        self.onWords = onWords
    }

    var readyChecks: Int { state.withLock { $0.readyChecks } }
    var wordCalls: [(count: Int, rate: Double)] { state.withLock { $0.wordCalls } }
    var peakInFlight: Int { state.withLock { $0.peakInFlight } }
    func setReady(_ value: Bool) { state.withLock { $0.ready = value } }

    func isReady() async -> Bool {
        let snapshot = state.withLock { s -> Bool in
            s.readyChecks += 1
            return s.ready
        }
        if readyDelay > .zero { try? await Task.sleep(for: readyDelay) }
        return snapshot
    }

    func words(samples: [Float], sampleRate: Double) async throws -> [RecognizedWord] {
        state.withLock { s in
            s.wordCalls.append((samples.count, sampleRate))
            s.inFlight += 1
            s.peakInFlight = max(s.peakInFlight, s.inFlight)
        }
        defer { state.withLock { $0.inFlight -= 1 } }
        return try await onWords(samples.count, sampleRate)
    }
}

private struct Boom: Error {}

private func pcm(_ count: Int) -> [Float] { [Float](repeating: 0.1, count: count) }

private func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@Suite("QA TASK-045 word aligner")
struct QATask045AlignerTests {

    @Test("a throwing recognition returns nil and the next sentence still gets its own words without a readiness re-query")
    func failureDoesNotPoisonTheCache() async {
        let recognizer = ScriptedRecognizer(onWords: { count, _ in
            if count == 100 { throw Boom() }
            return [RecognizedWord(text: "second", start: 0.1, end: 0.6)]
        })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let first = await aligner.recognize(samples: pcm(100), sampleRate: 24_000)
        let second = await aligner.recognize(samples: pcm(200), sampleRate: 24_000)
        let third = await aligner.recognize(samples: pcm(300), sampleRate: 24_000)

        #expect(first == nil)
        #expect(second == [RecognizedWord(text: "second", start: 0.1, end: 0.6)])
        #expect(third == [RecognizedWord(text: "second", start: 0.1, end: 0.6)])
        #expect(recognizer.readyChecks == 1)
        #expect(recognizer.wordCalls.count == 3)
    }

    @Test("a failure on the very first sentence does not mark the aligner not-ready")
    func firstCallFailureLeavesAlignerReady() async {
        let failFirst = OSAllocatedUnfairLock(initialState: true)
        let recognizer = ScriptedRecognizer(onWords: { _, _ in
            if failFirst.withLock({ let v = $0; $0 = false; return v }) { throw Boom() }
            return [RecognizedWord(text: "ok", start: 0, end: 0.2)]
        })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let first = await aligner.recognize(samples: pcm(50), sampleRate: 24_000)
        let second = await aligner.recognize(samples: pcm(50), sampleRate: 24_000)

        #expect(first == nil)
        #expect(second == [RecognizedWord(text: "ok", start: 0, end: 0.2)])
        #expect(recognizer.readyChecks == 1)
    }

    @Test("a not-ready verdict is not re-queried inside the recheck window and the recognizer is never asked for words")
    func notReadyIsCachedInsideTheWindow() async {
        let recognizer = ScriptedRecognizer(ready: false)
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        var results: [[RecognizedWord]?] = []
        for _ in 0..<6 { results.append(await aligner.recognize(samples: pcm(10), sampleRate: 24_000)) }

        #expect(results.allSatisfy { $0 == nil })
        #expect(results.count == 6)
        #expect(recognizer.readyChecks == 1)
        #expect(recognizer.wordCalls.isEmpty)
    }

    @Test("a not-ready verdict is rechecked after the window elapses and the aligner recovers when assets arrive")
    func notReadyIsRecheckedAfterTheWindow() async {
        let recognizer = ScriptedRecognizer(ready: false)
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer, recheckAfter: .milliseconds(150))

        let early = await aligner.recognize(samples: pcm(10), sampleRate: 24_000)
        let stillEarly = await aligner.recognize(samples: pcm(10), sampleRate: 24_000)
        #expect(early == nil)
        #expect(stillEarly == nil)
        #expect(recognizer.readyChecks == 1)

        try? await Task.sleep(for: .milliseconds(350))
        let stillNotReady = await aligner.recognize(samples: pcm(10), sampleRate: 24_000)
        #expect(stillNotReady == nil)
        #expect(recognizer.readyChecks == 2)

        let again = await aligner.recognize(samples: pcm(10), sampleRate: 24_000)
        #expect(again == nil)
        #expect(recognizer.readyChecks == 2)

        recognizer.setReady(true)
        try? await Task.sleep(for: .milliseconds(350))
        let recovered = await aligner.recognize(samples: pcm(77), sampleRate: 24_000)
        #expect(recovered == [RecognizedWord(text: "n77", start: 0, end: 0.5)])
        #expect(recognizer.readyChecks == 3)
    }

    @Test("a ready verdict is permanent: later not-ready reports are never consulted")
    func readyVerdictIsSticky() async {
        let recognizer = ScriptedRecognizer(ready: true)
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer, recheckAfter: .milliseconds(1))

        let first = await aligner.recognize(samples: pcm(5), sampleRate: 24_000)
        recognizer.setReady(false)
        try? await Task.sleep(for: .milliseconds(50))
        let second = await aligner.recognize(samples: pcm(6), sampleRate: 24_000)

        #expect(first == [RecognizedWord(text: "n5", start: 0, end: 0.5)])
        #expect(second == [RecognizedWord(text: "n6", start: 0, end: 0.5)])
        #expect(recognizer.readyChecks == 1)
    }

    @Test("empty samples return nil without consulting readiness or the recognizer")
    func emptySamplesShortCircuit() async {
        let recognizer = ScriptedRecognizer()
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let result = await aligner.recognize(samples: [], sampleRate: 24_000)

        #expect(result == nil)
        #expect(recognizer.readyChecks == 0)
        #expect(recognizer.wordCalls.isEmpty)
    }

    @Test("an empty word list is reported as nil so the caller falls back to proportional timing")
    func emptyWordListIsNil() async {
        let recognizer = ScriptedRecognizer(onWords: { _, _ in [] })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let result = await aligner.recognize(samples: pcm(10), sampleRate: 24_000)

        #expect(result == nil)
        #expect(recognizer.wordCalls.count == 1)
    }

    @Test("the sample count and sample rate reach the recognizer unchanged, with word timings returned untouched")
    func samplesAndWordsPassThroughUnchanged() async {
        let expected = [RecognizedWord(text: "alpha", start: 0.12, end: 0.34),
                        RecognizedWord(text: "beta", start: 0.34, end: 0.9)]
        let recognizer = ScriptedRecognizer(onWords: { _, _ in expected })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let result = await aligner.recognize(samples: pcm(22_050), sampleRate: 22_050)

        #expect(result == [RecognizedWord(text: "alpha", start: 0.12, end: 0.34),
                           RecognizedWord(text: "beta", start: 0.34, end: 0.9)])
        #expect(recognizer.wordCalls.count == 1)
        #expect(recognizer.wordCalls.first?.count == 22_050)
        #expect(recognizer.wordCalls.first?.rate == 22_050)
    }

    @Test("eight simultaneous sentences each receive only their own words, and a later sentence does not re-query readiness")
    func concurrentSentencesDoNotCrossTalk() async {
        let counts = [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000]
        let recognizer = ScriptedRecognizer(readyDelay: .milliseconds(80), onWords: { count, _ in
            try await Task.sleep(for: .milliseconds(Int(9000 - count) / 100))
            return [RecognizedWord(text: "n\(count)", start: Double(count) / 1000, end: Double(count) / 1000 + 0.25)]
        })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let results = await withTaskGroup(of: (Int, [RecognizedWord]?).self) { group in
            for count in counts {
                group.addTask { (count, await aligner.recognize(samples: pcm(count), sampleRate: 24_000)) }
            }
            var all: [Int: [RecognizedWord]?] = [:]
            for await (count, words) in group { all[count] = words }
            return all
        }

        #expect(results.count == 8)
        #expect(results[1000] == [RecognizedWord(text: "n1000", start: 1, end: 1.25)])
        #expect(results[2000] == [RecognizedWord(text: "n2000", start: 2, end: 2.25)])
        #expect(results[3000] == [RecognizedWord(text: "n3000", start: 3, end: 3.25)])
        #expect(results[4000] == [RecognizedWord(text: "n4000", start: 4, end: 4.25)])
        #expect(results[5000] == [RecognizedWord(text: "n5000", start: 5, end: 5.25)])
        #expect(results[6000] == [RecognizedWord(text: "n6000", start: 6, end: 6.25)])
        #expect(results[7000] == [RecognizedWord(text: "n7000", start: 7, end: 7.25)])
        #expect(results[8000] == [RecognizedWord(text: "n8000", start: 8, end: 8.25)])
        #expect(recognizer.wordCalls.count == 8)

        let checksAfterBurst = recognizer.readyChecks
        let later = await aligner.recognize(samples: pcm(9), sampleRate: 24_000)
        #expect(later == [RecognizedWord(text: "n9", start: 0.009, end: 0.259)])
        #expect(recognizer.readyChecks == checksAfterBurst)
    }

    @Test("recognitions run concurrently rather than serialising behind the readiness actor")
    func recognitionsOverlap() async {
        let recognizer = ScriptedRecognizer(onWords: { count, _ in
            try await Task.sleep(for: .milliseconds(200))
            return [RecognizedWord(text: "n\(count)", start: 0, end: 0.1)]
        })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)
        _ = await aligner.recognize(samples: pcm(1), sampleRate: 24_000)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<4 { group.addTask { _ = await aligner.recognize(samples: pcm(10 + i), sampleRate: 24_000) } }
        }

        #expect(recognizer.peakInFlight >= 2)
    }

    @Test("cancelling a caller mid-recognition returns nil promptly, and the aligner serves the next sentence without re-querying readiness")
    func cancellationMidRecognition() async {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let recognizer = ScriptedRecognizer(onWords: { count, _ in
            if count == 999 {
                entered.withLock { $0 = true }
                try await Task.sleep(for: .seconds(30))
            }
            return [RecognizedWord(text: "after", start: 0, end: 0.3)]
        })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let task = Task { await aligner.recognize(samples: pcm(999), sampleRate: 24_000) }
        let reached = await waitUntil { entered.withLock { $0 } }
        #expect(reached)
        let started = ContinuousClock.now
        task.cancel()
        let cancelled = await task.value
        let elapsed = ContinuousClock.now - started

        #expect(cancelled == nil)
        #expect(elapsed < .seconds(2))

        let next = await aligner.recognize(samples: pcm(5), sampleRate: 24_000)
        #expect(next == [RecognizedWord(text: "after", start: 0, end: 0.3)])
        #expect(recognizer.readyChecks == 1)
    }

    @Test("cancelling one of several in-flight sentences leaves the others' words intact")
    func cancellingOneSentenceDoesNotAffectSiblings() async {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let recognizer = ScriptedRecognizer(onWords: { count, _ in
            if count == 111 {
                entered.withLock { $0 = true }
                try await Task.sleep(for: .seconds(30))
            }
            try await Task.sleep(for: .milliseconds(100))
            return [RecognizedWord(text: "n\(count)", start: 0, end: 0.1)]
        })
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let victim = Task { await aligner.recognize(samples: pcm(111), sampleRate: 24_000) }
        let sibling1 = Task { await aligner.recognize(samples: pcm(222), sampleRate: 24_000) }
        let sibling2 = Task { await aligner.recognize(samples: pcm(333), sampleRate: 24_000) }
        let reached = await waitUntil { entered.withLock { $0 } }
        #expect(reached)
        victim.cancel()

        #expect(await victim.value == nil)
        #expect(await sibling1.value == [RecognizedWord(text: "n222", start: 0, end: 0.1)])
        #expect(await sibling2.value == [RecognizedWord(text: "n333", start: 0, end: 0.1)])
    }

    @Test("a sentence cancelled while readiness is still being checked does not leave a not-ready verdict behind")
    func cancellationDuringReadinessCheckDoesNotPoison() async {
        let recognizer = ScriptedRecognizer(readyDelay: .milliseconds(300))
        let aligner = SpeechAnalyzerWordAligner(recognizer: recognizer)

        let task = Task { await aligner.recognize(samples: pcm(10), sampleRate: 24_000) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        _ = await task.value

        let next = await aligner.recognize(samples: pcm(11), sampleRate: 24_000)
        #expect(next == [RecognizedWord(text: "n11", start: 0, end: 0.5)])
    }
}

@Suite("QA TASK-045 analyzer buffer")
struct QATask045AnalyzerBufferTests {

    private func format(_ common: AVAudioCommonFormat, rate: Double) -> AVAudioFormat {
        AVAudioFormat(commonFormat: common, sampleRate: rate, channels: 1, interleaved: false)!
    }

    @Test("a same-format buffer keeps the exact samples and frame count")
    func sameFormatKeepsSamples() throws {
        let target = format(.pcmFormatFloat32, rate: 24_000)
        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(
            samples: [0.25, -0.5, 0.75], sampleRate: 24_000, target: target)

        #expect(buffer.frameLength == 3)
        let channel = try #require(buffer.floatChannelData?[0])
        #expect(channel[0] == 0.25)
        #expect(channel[1] == -0.5)
        #expect(channel[2] == 0.75)
    }

    @Test("a single sample converts without error and keeps its value")
    func singleSample() throws {
        let target = format(.pcmFormatFloat32, rate: 24_000)
        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(
            samples: [0.5], sampleRate: 24_000, target: target)

        #expect(buffer.frameLength == 1)
        #expect(buffer.floatChannelData?[0][0] == 0.5)
    }

    @Test("24 kHz float is resampled to 16 kHz Int16 with the right duration and amplitude")
    func resampleToInt16() throws {
        let tone = (0..<24_000).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / 24_000)) }
        let target = format(.pcmFormatInt16, rate: 16_000)

        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(samples: tone, sampleRate: 24_000, target: target)

        #expect(buffer.format.sampleRate == 16_000)
        #expect(abs(Int(buffer.frameLength) - 16_000) <= 64)
        let channel = try #require(buffer.int16ChannelData?[0])
        var peak: Int16 = 0
        for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channel[i])) }
        #expect(peak > 14_000)
        #expect(peak < 18_500)
    }

    @Test("44.1 kHz float is resampled to 16 kHz with the right duration")
    func resampleFrom44k() throws {
        let tone = (0..<44_100).map { Float(0.5 * sin(2 * Double.pi * 300 * Double($0) / 44_100)) }
        let target = format(.pcmFormatInt16, rate: 16_000)

        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(samples: tone, sampleRate: 44_100, target: target)

        #expect(abs(Int(buffer.frameLength) - 16_000) <= 64)
    }

    @Test("silence stays silent through conversion")
    func silenceStaysSilent() throws {
        let target = format(.pcmFormatInt16, rate: 16_000)

        let buffer = try SpeechTranscriberRecognizer.analyzerBuffer(
            samples: [Float](repeating: 0, count: 12_000), sampleRate: 24_000, target: target)

        let channel = try #require(buffer.int16ChannelData?[0])
        var peak: Int16 = 0
        for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channel[i])) }
        #expect(buffer.frameLength > 7_000)
        #expect(peak == 0)
    }
}
