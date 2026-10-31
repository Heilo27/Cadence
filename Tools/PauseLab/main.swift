// PauseLab: renders a known corpus through the app's real speech pipeline to a WAV
// file plus a sidecar JSON of word timings, so analyze.py can measure pauses.
//
// Pipeline (same code the reader runs): corpus -> Tokenizer -> SentenceChunker ->
// ProsodyBaker.finalize (ProsodyGuard + break shaping) -> SpeechTuning.makeUtterance ->
// AVSpeechSynthesizer.write. See Tools/PauseLab/README.md.
import Foundation
import AVFoundation

struct Opts {
    var corpus = "Tools/PauseLab/corpus.txt"
    var out = "."
    var label = "run"
    var mode = "plain"          // plain | fm (call model, record raw) | replay (recorded raw only)
    var raw: String? = nil
    var gender: VoiceGender = .female
    var rate = 1.0
    var pitch: String? = nil
    var volume: String? = nil
    var gapMS = 0.0             // modeled engine gap between queued utterances
    var sections: Set<String>? = nil
}

func parseArgs() -> Opts {
    var o = Opts()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--corpus": o.corpus = it.next()!
        case "--out": o.out = it.next()!
        case "--label": o.label = it.next()!
        case "--mode": o.mode = it.next()!
        case "--raw": o.raw = it.next()!
        case "--gender": o.gender = VoiceGender(rawValue: it.next()!) ?? .female
        case "--rate": o.rate = Double(it.next()!) ?? 1.0
        case "--pitch": o.pitch = it.next()!
        case "--volume": o.volume = it.next()!
        case "--gap-ms": o.gapMS = Double(it.next()!) ?? 0
        case "--sections": o.sections = Set(it.next()!.split(separator: ",").map(String.init))
        default: FileHandle.standardError.write(Data("unknown arg \(a)\n".utf8)); exit(2)
        }
    }
    return o
}

struct Section { let id: String; let desc: String; let paragraphs: [String] }

func parseCorpus(_ path: String, only: Set<String>?) -> [Section] {
    let text = try! String(contentsOfFile: path, encoding: .utf8)
    var sections: [Section] = []
    var id = "", desc = "", paras: [String] = [], cur: [String] = []
    func flushPara() { if !cur.isEmpty { paras.append(cur.joined(separator: " ")); cur = [] } }
    func flushSection() {
        flushPara()
        if !id.isEmpty, only == nil || only!.contains(id) { sections.append(Section(id: id, desc: desc, paragraphs: paras)) }
        paras = []
    }
    for line in text.components(separatedBy: "\n") {
        if line.hasPrefix("## ") {
            flushSection()
            let parts = line.dropFirst(3).components(separatedBy: " | ")
            id = parts[0]; desc = parts.count > 1 ? parts[1] : ""
        } else if line.hasPrefix("# ") {
            continue
        } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
            flushPara()
        } else {
            cur.append(line)
        }
    }
    flushSection()
    return sections
}

/// Renders one utterance to PCM and records per-word start frames.
final class Renderer: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    let synth = AVSpeechSynthesizer()
    var samples: [Float] = []
    var words: [(loc: Int, len: Int, frame: Int)] = []
    var sampleRate = 22050.0
    var cont: CheckedContinuation<Void, Never>?
    var finished = false

    override init() { super.init(); synth.delegate = self }

    func render(_ u: AVSpeechUtterance) async {
        samples = []; words = []; finished = false
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            cont = c
            synth.write(u) { [self] buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 { finish(); return }
                sampleRate = pcm.format.sampleRate
                let n = Int(pcm.frameLength)
                if let f = pcm.floatChannelData {
                    samples.append(contentsOf: UnsafeBufferPointer(start: f[0], count: n))
                } else if let i = pcm.int16ChannelData {
                    samples.append(contentsOf: UnsafeBufferPointer(start: i[0], count: n).map { Float($0) / 32768 })
                }
            }
        }
    }
    func finish() { if !finished { finished = true; cont?.resume(); cont = nil } }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance: AVSpeechUtterance) {
        words.append((r.location, r.length, samples.count))
    }
}

func kindName(_ b: PauseShaper.Boundary) -> String {
    switch b { case .none: return "none"; case .sentence: return "sentence"
               case .paragraph: return "paragraph"; case .scene: return "scene" }
}

@MainActor
func run() async {
    let o = parseArgs()
    try? FileManager.default.createDirectory(atPath: o.out, withIntermediateDirectories: true)
    let sections = parseCorpus(o.corpus, only: o.sections)
    // Build the chapter text exactly like HTMLText does: paragraphs joined by a blank line.
    var chapter = ""
    var sectionStarts: [(Int, String)] = []
    for sec in sections {
        if !chapter.isEmpty { chapter += "\n\n" }
        sectionStarts.append((chapter.utf16.count, sec.id))
        chapter += sec.paragraphs.joined(separator: "\n\n")
    }
    let tokens = Tokenizer.tokenize(chapter)
    let sentences = SentenceChunker.sentences(text: chapter, tokens: tokens, from: 0)

    // Raw model output cache: sentence -> raw (or "" when the model failed).
    var rawCache: [String: String] = [:]
    if let rp = o.raw, let d = FileManager.default.contents(atPath: rp),
       let m = try? JSONDecoder().decode([String: String].self, from: d) { rawCache = m }

    var params = SpeechTuning.Params.standard(for: o.gender)
    if let p = o.pitch { params.prosodyPitch = p == "none" ? nil : p }

    let renderer = Renderer()
    var all: [Float] = []
    var sr = 22050.0
    var uttMeta: [[String: Any]] = []
    var prevPost = 0.0
    var generated = 0

    let contexts = ProsodyContext.build(sentences)
    for (idx, s) in sentences.enumerated() {
        let tok0 = tokens[s.firstTokenIndex]
        let startOff = chapter.utf16.distance(from: chapter.utf16.startIndex, to: tok0.range.lowerBound)
        var kind = idx == 0 ? "start" : kindName(sentences[idx - 1].pauseAfter)
        let sec = sectionStarts.last(where: { $0.0 <= startOff })?.1 ?? ""
        if idx > 0, kind == "paragraph",
           sectionStarts.contains(where: { $0.1 == sec && abs($0.0 - startOff) < 4 }) { kind = "section" }

        // SSML for this sentence.
        var ssml = ProsodyBaker.wrap(s.text)
        var raw = ""
        if o.mode != "plain" {
            if let cached = rawCache[s.text] { raw = cached }
            else if o.mode == "fm" {
                raw = await ProsodyBaker.shared.generate(s.text, context: contexts[idx]) ?? ""
                rawCache[s.text] = raw
                generated += 1
            }
            if !raw.isEmpty, let f = ProsodyBaker.finalize(raw: raw, original: s.text) { ssml = f }
        }

        let u = SpeechTuning.makeUtterance(ssml: ssml, gender: o.gender, rateMultiplier: o.rate,
                                       boundary: s.pauseAfter, params: params)
        await renderer.render(u)
        sr = renderer.sampleRate

        // Silence between utterances: previous post-delay (includes the PauseShaper boundary
        // delay; a non-zero delay also costs Timing.delayOverhead, measured) + this pre-delay + --gap-ms.
        if idx > 0 {
            let gap = (prevPost > 0 ? prevPost + PauseShaper.Timing.delayOverhead : 0) + params.preUtteranceDelay + o.gapMS / 1000
            all.append(contentsOf: [Float](repeating: 0, count: Int(gap * sr)))
        }
        let startFrame = all.count
        let wordsOut = renderer.words.map { ["loc": $0.loc, "len": $0.len, "frame": startFrame + $0.frame] }
        all.append(contentsOf: renderer.samples)
        uttMeta.append([
            "index": idx, "section": sec, "boundary": kind, "text": s.text,
            "spoken": u.speechString, "ssml": SpeechTuning.voiced(ssml: ssml, params: params),
            "startFrame": startFrame, "endFrame": all.count, "words": wordsOut,
        ])
        prevPost = u.postUtteranceDelay
    }

    if let rp = o.raw, o.mode == "fm", let d = try? JSONEncoder().encode(rawCache) { try? d.write(to: URL(fileURLWithPath: rp)) }

    // Write WAV (mono float32).
    let wavURL = URL(fileURLWithPath: o.out).appendingPathComponent("\(o.label).wav")
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)!
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(all.count))!
    buf.frameLength = AVAudioFrameCount(all.count)
    all.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: all.count) }
    do {   // scope so AVAudioFile deinit finalizes the WAV header before exit()
        let file = try AVAudioFile(forWriting: wavURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buf)
    } catch { print("wav write failed: \(error)"); exit(1) }

    let voice = SpeechTuning.resolveVoice(for: o.gender)
    let meta: [String: Any] = [
        "label": o.label, "mode": o.mode, "sampleRate": sr, "frames": all.count,
        "voice": voice?.name ?? "?", "voiceQuality": voice?.quality.rank ?? 0,
        "rate": o.rate, "rateMapped": SpeechTuning.mapRate(o.rate),
        "pitch": params.prosodyPitch ?? "none", "volume": "n/a",
        "pre": params.preUtteranceDelay, "post": params.postUtteranceDelay, "gapMS": o.gapMS,
        "modelAnswered": rawCache.values.filter { !$0.isEmpty }.count, "modelFailed": rawCache.values.filter { $0.isEmpty }.count,
        "utterances": uttMeta,
    ]
    let json = try! JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted])
    try! json.write(to: URL(fileURLWithPath: o.out).appendingPathComponent("\(o.label).json"))
    print("wrote \(wavURL.path) frames=\(all.count) sr=\(sr) utterances=\(uttMeta.count) newModelCalls=\(generated) voice=\(voice?.name ?? "?")")
    exit(0)
}

Task { @MainActor in await run() }
RunLoop.main.run()
