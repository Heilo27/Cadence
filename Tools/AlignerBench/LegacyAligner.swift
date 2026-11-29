import Foundation
import AVFoundation
import CoreMedia
import Speech

final class LegacyCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var files = 0
    private var analyzers = 0
    private var availabilityChecks = 0

    func note(file: Bool = false, analyzer: Bool = false, availability: Bool = false) {
        lock.lock()
        if file { files += 1 }
        if analyzer { analyzers += 1 }
        if availability { availabilityChecks += 1 }
        lock.unlock()
    }

    var snapshot: (files: Int, analyzers: Int, availabilityChecks: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (files, analyzers, availabilityChecks)
    }
}

struct LegacyWordAligner: WordAligning {
    let counters: LegacyCounters
    private let locale = Locale(identifier: "en-US")

    init(counters: LegacyCounters) {
        self.counters = counters
    }

    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]? {
        counters.note(availability: true)
        guard SpeechTranscriber.isAvailable else { return nil }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hd-align-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try Self.write(samples: samples, sampleRate: sampleRate, to: url)
            counters.note(file: true)
            let file = try AVAudioFile(forReading: url)
            let transcriber = SpeechTranscriber(
                locale: locale, transcriptionOptions: [], reportingOptions: [],
                attributeOptions: [.audioTimeRange])
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            counters.note(analyzer: true)
            let collector = Task { () -> [RecognizedWord] in
                var words: [RecognizedWord] = []
                for try await result in transcriber.results {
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
            _ = try await analyzer.analyzeSequence(from: file)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            let words = try await collector.value
            return words.isEmpty ? nil : words
        } catch {
            return nil
        }
    }

    private static func write(samples: [Float], sampleRate: Double, to url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { throw CocoaError(.fileWriteUnknown) }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}
