import Foundation
import AVFoundation
import CoreMedia
import Speech

/// Gets word timestamps by running the synthesized audio through Apple's
/// on-device `SpeechTranscriber` (iOS 26+). Everything here is best-effort:
/// any problem returns nil and the engine falls back to proportional timing.
///
/// It never triggers a language-asset download. If the English recognizer is
/// not already installed on the device, it returns nil.
struct SpeechAnalyzerWordAligner: WordAligning {
    private let locale = Locale(identifier: "en-US")

    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]? {
        guard SpeechTranscriber.isAvailable else { return nil }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            Log.speech.notice("HD align: en-US speech assets not installed; using proportional timing")
            return nil
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hd-align-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try Self.write(samples: samples, sampleRate: sampleRate, to: url)
            let file = try AVAudioFile(forReading: url)
            let transcriber = SpeechTranscriber(
                locale: locale, transcriptionOptions: [], reportingOptions: [],
                attributeOptions: [.audioTimeRange])
            let analyzer = SpeechAnalyzer(modules: [transcriber])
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
            Log.speech.notice("HD align failed: \(String(describing: error), privacy: .public)")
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
