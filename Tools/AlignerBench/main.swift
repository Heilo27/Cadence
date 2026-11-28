import Foundation
import AVFoundation

setvbuf(stdout, nil, _IONBF, 0)

struct Usage: Error {}

func loadSamples(_ path: String) throws -> (samples: [Float], rate: Double) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { throw Usage() }
    try file.read(into: buffer)
    let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    return (samples, file.processingFormat.sampleRate)
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

func blockWrites() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return usage.ru_oublock
}

func wallSeconds(_ block: () async -> Void) async -> Double {
    let start = ContinuousClock.now
    await block()
    let d = start.duration(to: .now)
    return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
}

func render(_ words: [RecognizedWord]?) -> String {
    guard let words else { return "nil" }
    return words.map { "\($0.text)[\(String(format: "%.2f", $0.start))-\(String(format: "%.2f", $0.end))]" }.joined(separator: " ")
}

struct Totals {
    var wall = 0.0
    var cpu = 0.0
    var blocks = 0
    var sentences = 0
    var words: [String: [RecognizedWord]?] = [:]
}

let args = Array(CommandLine.arguments.dropFirst())
guard let rounds = args.first.flatMap(Int.init), args.count > 1 else {
    print("usage: alignerbench <rounds> <clip.wav> [clip.wav ...]")
    exit(2)
}
let clips = try args.dropFirst().map { path in (path, try loadSamples(path)) }

let counters = LegacyCounters()
let legacy = LegacyWordAligner(counters: counters)
let current = SpeechAnalyzerWordAligner()

var totals: [String: Totals] = ["legacy": Totals(), "current": Totals()]

func measure(_ label: String, _ aligner: any WordAligning, clip: (String, (samples: [Float], rate: Double))) async {
    let cpu0 = cpuSeconds()
    let blocks0 = blockWrites()
    var result: [RecognizedWord]?
    let wall = await wallSeconds { result = await aligner.recognize(samples: clip.1.samples, sampleRate: clip.1.rate) }
    var t = totals[label]!
    t.wall += wall
    t.cpu += cpuSeconds() - cpu0
    t.blocks += blockWrites() - blocks0
    t.sentences += 1
    t.words[clip.0] = result
    totals[label] = t
}

for clip in clips {
    _ = await legacy.recognize(samples: clip.1.samples, sampleRate: clip.1.rate)
    _ = await current.recognize(samples: clip.1.samples, sampleRate: clip.1.rate)
}
let warm = counters.snapshot

for round in 0..<rounds {
    for clip in clips {
        if round % 2 == 0 {
            await measure("legacy", legacy, clip: clip)
            await measure("current", current, clip: clip)
        } else {
            await measure("current", current, clip: clip)
            await measure("legacy", legacy, clip: clip)
        }
    }
}

let after = counters.snapshot
print("rounds=\(rounds) clips=\(clips.count) (one warm-up pass per aligner excluded)")
for label in ["legacy", "current"] {
    let t = totals[label]!
    let n = Double(t.sentences)
    print(String(format: "%@: wall %.0f ms/sentence, cpu %.0f ms/sentence, block writes %.2f/sentence",
                 label, t.wall / n * 1000, t.cpu / n * 1000, Double(t.blocks) / n))
}
let n = Double(totals["legacy"]!.sentences)
print("legacy per sentence: temp files \(Double(after.files - warm.files) / n), analyzers \(Double(after.analyzers - warm.analyzers) / n), availability queries \(Double(after.availabilityChecks - warm.availabilityChecks) / n)")
print("current per sentence: temp files 0 (no file API used), analyzers 1, availability queries 0 after the first")

var mismatches = 0
for clip in clips {
    let a = totals["legacy"]!.words[clip.0] ?? nil
    let b = totals["current"]!.words[clip.0] ?? nil
    var same = a?.count == b?.count
    var maxDelta = 0.0
    if let a, let b, a.count == b.count {
        for (x, y) in zip(a, b) {
            if x.text != y.text { same = false }
            maxDelta = max(maxDelta, abs(x.start - y.start), abs(x.end - y.end))
        }
    }
    if !same { mismatches += 1 }
    print("\(clip.0): words \(same ? "identical" : "DIFFER"), max timestamp delta \(String(format: "%.3f", maxDelta)) s")
    if !same {
        print("  legacy:  \(render(a))")
        print("  current: \(render(b))")
    }
}
exit(mismatches == 0 ? 0 : 1)
