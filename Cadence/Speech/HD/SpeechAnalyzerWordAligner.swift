import Foundation
import AVFoundation
import CoreMedia
import Speech

protocol AlignmentRecognizing: Sendable {
    func isReady() async -> Bool
    func words(samples: [Float], sampleRate: Double) async throws -> [RecognizedWord]
}

actor AlignerReadiness {
    private let recheckAfter: Duration
    private var verdict: Bool?
    private var checkedAt: ContinuousClock.Instant?

    init(recheckAfter: Duration) {
        self.recheckAfter = recheckAfter
    }

    func isReady(using recognizer: any AlignmentRecognizing) async -> Bool {
        if let verdict, verdict { return true }
        if let checkedAt, ContinuousClock.now - checkedAt < recheckAfter { return false }
        let ready = await recognizer.isReady()
        verdict = ready
        checkedAt = .now
        return ready
    }
}

struct SpeechAnalyzerWordAligner: WordAligning {
    private let recognizer: any AlignmentRecognizing
    private let readiness: AlignerReadiness

    init(recognizer: any AlignmentRecognizing = SpeechTranscriberRecognizer(),
         recheckAfter: Duration = .seconds(30)) {
        self.recognizer = recognizer
        self.readiness = AlignerReadiness(recheckAfter: recheckAfter)
    }

    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]? {
        guard !samples.isEmpty, await readiness.isReady(using: recognizer) else { return nil }
        do {
            let words = try await recognizer.words(samples: samples, sampleRate: sampleRate)
            return words.isEmpty ? nil : words
        } catch {
            Log.speech.notice("HD align failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

struct SpeechTranscriberRecognizer: AlignmentRecognizing {
    private let locale: Locale
    private let formats = AnalyzerFormatCache()

    init(locale: Locale = Locale(identifier: "en-US")) {
        self.locale = locale
    }

    func isReady() async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            Log.speech.notice("HD align: en-US speech assets not installed; using proportional timing")
            return false
        }
        return true
    }

    func words(samples: [Float], sampleRate: Double) async throws -> [RecognizedWord] {
        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [],
            attributeOptions: [.audioTimeRange])
        let format = try await formats.format(compatibleWith: transcriber)
        let buffer = try Self.analyzerBuffer(samples: samples, sampleRate: sampleRate, target: format)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { try await Self.collect(transcriber.results) }
        do {
            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            try await analyzer.start(inputSequence: stream)
            continuation.yield(AnalyzerInput(buffer: buffer))
            continuation.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return try await collector.value
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func collect<Results: AsyncSequence>(_ results: Results) async throws -> [RecognizedWord]
    where Results.Element == SpeechTranscriber.Result {
        var words: [RecognizedWord] = []
        for try await result in results {
            for run in result.text.runs {
                guard let range = run.audioTimeRange else { continue }
                let pieces = String(result.text[run.range].characters)
                    .split(whereSeparator: \.isWhitespace)
                guard !pieces.isEmpty else { continue }
                let start = range.start.seconds
                let span = max(0, range.duration.seconds)
                for (i, piece) in pieces.enumerated() {
                    let a = start + span * Double(i) / Double(pieces.count)
                    let b = start + span * Double(i + 1) / Double(pieces.count)
                    words.append(RecognizedWord(text: String(piece), start: a, end: b))
                }
            }
        }
        return words
    }

    static func analyzerBuffer(samples: [Float], sampleRate: Double, target: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false),
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = sourceBuffer.floatChannelData?[0]
        else { throw AlignmentError.bufferAllocation }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { channel.update(from: base, count: samples.count) }
        }
        sourceBuffer.frameLength = AVAudioFrameCount(samples.count)
        if source == target { return sourceBuffer }
        guard let converter = AVAudioConverter(from: source, to: target) else { throw AlignmentError.conversion }
        let capacity = AVAudioFrameCount((Double(samples.count) * target.sampleRate / sampleRate).rounded(.up)) + 1024
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw AlignmentError.bufferAllocation
        }
        var supplied = false
        var failure: NSError?
        let status = converter.convert(to: converted, error: &failure) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return sourceBuffer
        }
        guard status != .error else { throw failure ?? AlignmentError.conversion }
        return converted
    }
}

enum AlignmentError: Error {
    case bufferAllocation
    case conversion
    case noCompatibleFormat
}

actor AnalyzerFormatCache {
    private var cached: AVAudioFormat?

    func format(compatibleWith transcriber: SpeechTranscriber) async throws -> AVAudioFormat {
        if let cached { return cached }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw AlignmentError.noCompatibleFormat
        }
        cached = format
        return format
    }
}
