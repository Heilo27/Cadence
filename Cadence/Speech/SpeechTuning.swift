import Foundation
import AVFoundation

/// The ONE home for how a sentence utterance is voiced: which voice, how fast,
/// how high, how loud, and any delay around it. `AppleSpeechEngine` (playback)
/// and the PauseLab harness (`Tools/PauseLab`, offline rendering for measurement)
/// both build utterances through here, so what the loop measures is exactly what
/// the reader plays.
enum SpeechTuning {

    /// The ONE gate to `AVSpeechSynthesisVoice` lookups. Enumerating voices
    /// (`speechVoices()`, `init(identifier:)`) walks AXCoreUtilities, which is not safe to
    /// enter from several threads at once: parallel tests crashed the host with EXC_BAD_ACCESS
    /// there. So the list is built once, under a lock, and every lookup (playback, picker,
    /// tests) answers from it. It is rebuilt when iOS reports the installed voices changed
    /// (the user downloaded an enhanced voice), so the cache never goes stale.
    final class VoiceCatalog: @unchecked Sendable {
        static let shared = VoiceCatalog()

        private let lock = NSLock()
        private var cached: [AVSpeechSynthesisVoice]?
        private var observer: (any NSObjectProtocol)?

        private init() {
            observer = NotificationCenter.default.addObserver(
                forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
                object: nil, queue: nil
            ) { [weak self] _ in self?.invalidate() }
        }

        private func invalidate() {
            lock.lock(); defer { lock.unlock() }
            cached = nil
        }

        /// Every installed voice.
        func all() -> [AVSpeechSynthesisVoice] {
            lock.lock(); defer { lock.unlock() }
            return loadLocked()
        }

        /// The voice with this identifier, or nil. A voice the list does not carry is still
        /// asked of the system (under the lock), so a voice the enumeration omits is not lost.
        func voice(identifier: String) -> AVSpeechSynthesisVoice? {
            lock.lock(); defer { lock.unlock() }
            if let hit = loadLocked().first(where: { $0.identifier == identifier }) { return hit }
            return AVSpeechSynthesisVoice(identifier: identifier)
        }

        private func loadLocked() -> [AVSpeechSynthesisVoice] {
            if let cached { return cached }
            let voices = AVSpeechSynthesisVoice.speechVoices()
            cached = voices
            return voices
        }
    }

    /// Every installed voice (cached, see `VoiceCatalog`).
    static func allVoices() -> [AVSpeechSynthesisVoice] { VoiceCatalog.shared.all() }

    /// Per-utterance voicing knobs. `standard(for:)` is what the app ships.
    ///
    /// Softness is a lower voice, applied as an SSML `<prosody pitch>` wrapper (`prosodyPitch`),
    /// NOT as utterance `pitchMultiplier`: measured on iOS 26.5 sim, `synthesizer.write` ignores
    /// utterance pitch/rate/volume for SSML-built utterances (identical audio at every value)
    /// but honors `<prosody>` (pitch -10% -> f0 174 -> 165 Hz, centroid -2%). The utterance
    /// properties stay neutral so nothing is applied twice.
    ///
    /// Speed is the same story: `utterance.rate` is IGNORED for SSML-built utterances, so the
    /// reader's speed setting goes in as `<prosody rate="N%">` (`prosodyRate`, built from the
    /// multiplier by `ratePercent(for:)`). Only the ABSOLUTE percent form is used (100% = normal);
    /// the signed form ("-1%") is erratic (it halved the speed). `utterance.rate` is set only for
    /// the plain-text fallback, which does honor it. `<break>` durations scale with the rate.
    ///
    /// DO NOT add `<prosody volume>`: it renders quieter (-1dB nominal = -2.8 LUFS) but
    /// with it `speak()` stopped delivering `willSpeakRange` callbacks on the sim
    /// (SpeechDiagnosticsTests.appleEngineEmitsWordCallbacks), which would kill word highlight.
    /// Device `speak()` honoring of the pitch and rate wrapper is UNMEASURED.
    struct Params: Equatable {
        var pitchMultiplier: Float = 1.0
        var volume: Float = 1.0
        var preUtteranceDelay: TimeInterval = 0
        var postUtteranceDelay: TimeInterval = 0
        /// SSML `pitch` value for the wrapper (e.g. "-10%"), nil = none.
        var prosodyPitch: String?
        /// SSML `rate` value for the wrapper (e.g. "200%"), nil = derive it from the
        /// reader's speed in `makeUtterance` (none at 1x).
        var prosodyRate: String?

        static func standard(for gender: VoiceGender) -> Params {
            Params(prosodyPitch: "-10%")
        }
    }

    /// `ssml` with its `<speak>` content wrapped in the `<prosody>` element (soft-voice pitch
    /// and the reader's speed). No-op when the params carry neither, or the string is not a
    /// `<speak>` document. The wrapper adds no spoken text, so `utterance.speechString` is unchanged;
    /// its start tag does shift the SOURCE offsets that `willSpeakRange` reports for SSML
    /// utterances (`SSMLOffsetMap` accounts for it).
    static func voiced(ssml: String, params: Params) -> String {
        var attributes: [String] = []
        if let pitch = params.prosodyPitch { attributes.append("pitch=\"\(pitch)\"") }
        if let rate = params.prosodyRate { attributes.append("rate=\"\(rate)\"") }
        guard !attributes.isEmpty,
              let open = ssml.range(of: "<speak[^>]*>", options: .regularExpression),
              let close = ssml.range(of: "</speak>", options: .backwards), open.upperBound <= close.lowerBound
        else { return ssml }
        return String(ssml[..<open.upperBound]) + "<prosody \(attributes.joined(separator: " "))>"
            + String(ssml[open.upperBound..<close.lowerBound]) + "</prosody>" + String(ssml[close.lowerBound...])
    }

    /// An utterance plus the exact SSML string it was built from. `AVSpeechUtterance` does not
    /// hand its SSML back, and the `willSpeakRangeOfSpeechString` ranges of an SSML utterance
    /// index THAT string (tags and entities included), so the engine keeps it to map them.
    struct BuiltUtterance {
        let utterance: AVSpeechUtterance
        /// The SSML given to `AVSpeechUtterance(ssmlRepresentation:)`; nil when the utterance
        /// fell back to plain text (its ranges index `speechString`).
        let ssmlSource: String?
    }

    /// Build the utterance for one sentence's SSML. Malformed SSML falls back to
    /// the tag-stripped plain text for this sentence.
    /// `boundary` is what follows this sentence; its pause is the utterance's
    /// post-delay (`PauseShaper.Boundary.delay`), added to any `params` delay.
    static func makeUtterance(ssml: String, gender: VoiceGender, rateMultiplier: Double,
                              boundary: PauseShaper.Boundary = .sentence,
                              params: Params? = nil,
                              voice: AVSpeechSynthesisVoice? = nil) -> AVSpeechUtterance {
        build(ssml: ssml, gender: gender, rateMultiplier: rateMultiplier, boundary: boundary,
              params: params, voice: voice).utterance
    }

    /// `makeUtterance` that also returns the SSML source (see `BuiltUtterance`).
    static func build(ssml: String, gender: VoiceGender, rateMultiplier: Double,
                      boundary: PauseShaper.Boundary = .sentence,
                      params: Params? = nil,
                      voice: AVSpeechSynthesisVoice? = nil) -> BuiltUtterance {
        var p = params ?? .standard(for: gender)
        if p.prosodyRate == nil { p.prosodyRate = ratePercent(for: rateMultiplier) }
        let utterance: AVSpeechUtterance
        let source: String?
        let voiced = voiced(ssml: ssml, params: p)
        if let u = AVSpeechUtterance(ssmlRepresentation: voiced) {
            utterance = u
            source = voiced
            // `utterance.rate` is ignored for SSML (the speed is the prosody rate above).
        } else {
            let plain = ssml.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            utterance = AVSpeechUtterance(string: plain)
            utterance.rate = mapRate(rateMultiplier)   // plain text honors the utterance rate
            source = nil
        }
        // An explicit voice (the dialogue voice) wins; otherwise the usual best-voice pick.
        utterance.voice = voice ?? resolveVoice(for: gender)
        utterance.pitchMultiplier = p.pitchMultiplier
        utterance.volume = p.volume
        utterance.preUtteranceDelay = p.preUtteranceDelay
        utterance.postUtteranceDelay = p.postUtteranceDelay + boundary.delay
        return BuiltUtterance(utterance: utterance, ssmlSource: source)
    }

    /// Look a voice up by its identifier. iOS 26.0/26.1 regression: `AVSpeechSynthesisVoice(language:)`
    /// returns the DEFAULT voice for the language instead of the best one
    /// (https://developer.apple.com/forums/thread/804648), so every voice we hand to an utterance
    /// is fetched by identifier. nil / empty / unknown identifier -> nil.
    static func voice(identifier: String?) -> AVSpeechSynthesisVoice? {
        guard let identifier, !identifier.isEmpty else { return nil }
        return VoiceCatalog.shared.voice(identifier: identifier)
    }

    /// The voice to speak with: the user's chosen voice if `identifier` names an installed one,
    /// else the automatic premium > enhanced > default pick for `gender`.
    static func resolveVoice(identifier: String?, gender: VoiceGender) -> AVSpeechSynthesisVoice? {
        voice(identifier: identifier) ?? resolveVoice(for: gender)
    }

    /// Pick the best-sounding installed voice. QUALITY WINS over gender: a premium
    /// neural voice of either gender beats a compact voice of the requested gender,
    /// because naturalness is the whole point. Within the same quality tier we then
    /// prefer the requested gender.
    static func resolveVoice(for gender: VoiceGender) -> AVSpeechSynthesisVoice? {
        let voices = allVoices().filter { $0.language.hasPrefix("en") }
        // Last resort only (no English voice installed at all): the language lookup is the
        // regressed API (see `voice(identifier:)`), but there is nothing better to ask for.
        guard !voices.isEmpty else { return AVSpeechSynthesisVoice(language: "en-US") }
        let wanted: AVSpeechSynthesisVoiceGender = gender == .male ? .male : .female

        let best = voices.max { a, b in
            // Primary: higher quality wins.
            if a.quality.rank != b.quality.rank { return a.quality.rank < b.quality.rank }
            // Tie-break: requested gender wins.
            let aG = (a.gender == wanted) ? 1 : 0
            let bG = (b.gender == wanted) ? 1 : 0
            if aG != bG { return aG < bG }
            // Final tie-break: prefer a US voice for consistency.
            let aUS = a.language == "en-US" ? 1 : 0
            let bUS = b.language == "en-US" ? 1 : 0
            return aUS < bUS
        }
        // `best` came out of the catalog by identifier already: the same voice the identifier
        // lookup returns, with no second trip into the system.
        return best
    }

    // MARK: Voice lists (dialogue-voice picker)

    /// The facts about a voice that ordering needs. A plain value so ordering is testable
    /// without installed voices (`AVSpeechSynthesisVoice` cannot be constructed).
    struct VoiceDescriptor: Equatable, Identifiable {
        let identifier: String
        let name: String
        let language: String      // BCP-47, e.g. "en-US"
        let qualityRank: Int      // AVSpeechSynthesisVoiceQuality.rank
        var id: String { identifier }

        init(identifier: String, name: String, language: String, qualityRank: Int) {
            self.identifier = identifier
            self.name = name
            self.language = language
            self.qualityRank = qualityRank
        }
        init(_ v: AVSpeechSynthesisVoice) {
            self.init(identifier: v.identifier, name: v.name, language: v.language, qualityRank: v.quality.rank)
        }

        var qualityLabel: String {
            switch qualityRank {
            case 3: "Premium"
            case 2: "Enhanced"
            default: "Compact"
            }
        }
    }

    /// Primary language subtag, lowercased ("en-US", "en_GB" -> "en").
    static func primaryLanguage(_ tag: String) -> String {
        String(tag.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
    }

    /// A language tag, or nil when it is nil, empty or only whitespace (a book whose
    /// `dc:language` is blank has no language, same as one without the element).
    static func normalizedLanguage(_ tag: String?) -> String? {
        guard let trimmed = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Order voices for a picker: voices in the BOOK's language first (nil = English), then
    /// everything else; within each group premium, then enhanced, then compact; ties by name,
    /// then identifier, so the order is stable.
    static func orderVoices(_ voices: [VoiceDescriptor], bookLanguage: String?) -> [VoiceDescriptor] {
        let wanted = primaryLanguage(normalizedLanguage(bookLanguage) ?? "en")
        return voices.sorted { a, b in
            let aBook = primaryLanguage(a.language) == wanted
            let bBook = primaryLanguage(b.language) == wanted
            if aBook != bBook { return aBook }
            if a.qualityRank != b.qualityRank { return a.qualityRank > b.qualityRank }
            if a.name != b.name { return a.name < b.name }
            return a.identifier < b.identifier
        }
    }

    /// Every installed voice, ordered for `bookLanguage`.
    static func installedVoices(bookLanguage: String?) -> [VoiceDescriptor] {
        orderVoices(allVoices().map(VoiceDescriptor.init), bookLanguage: bookLanguage)
    }

    /// The voice for quoted dialogue: the user's pick if installed, else the best installed
    /// voice in the book's language that differs from the narrator (nil if there is none).
    static func resolveDialogueVoice(identifier: String?, bookLanguage: String?,
                                     narrator: AVSpeechSynthesisVoice?) -> AVSpeechSynthesisVoice? {
        if let chosen = voice(identifier: identifier) { return chosen }
        let wanted = primaryLanguage(normalizedLanguage(bookLanguage) ?? "en")
        let pick = installedVoices(bookLanguage: bookLanguage).first {
            primaryLanguage($0.language) == wanted && $0.identifier != narrator?.identifier
        }
        return voice(identifier: pick?.identifier)
    }

    // MARK: Speed calibration (the ONE table)

    /// One point of the speed calibration: what to ask the synthesizer for so the voice
    /// actually speaks at `multiplier` times its normal speed.
    struct RatePoint {
        let multiplier: Double
        /// SSML `<prosody rate>` percent (absolute; 100 = normal).
        let percent: Double
        /// `AVSpeechUtterance.rate` for plain-text utterances.
        let plainRate: Double
    }

    /// Measured on the iOS 26.5 simulator with `synthesizer.write` (audio duration, normal = 1.0):
    ///  - SSML percent -> speed: 1:0.50 50:0.77 100:1.00 125:1.24 150:1.50 175:1.72 200:1.96
    ///    250:2.49 280-300:2.80 310-330:3.12 340-350:3.52 400+:4.04. The synthesizer QUANTIZES
    ///    (steps, not a smooth curve), so 0.75x cannot be hit exactly (50% gives 0.77x) and
    ///    3.0x is approximate (310% gives 3.12x; 300% only 2.80x).
    ///  - plain rate -> speed: 0.0:0.50 0.3:0.77 0.5:1.00 0.55:1.29 0.585:1.50 0.67:1.96
    ///    0.75:2.49 0.83:2.80 0.9:3.52 1.0:4.04.
    /// The 1.75x plain rate is interpolated, not measured. The device is UNMEASURED: a real
    /// device may quantize differently.
    static let rateTable: [RatePoint] = [
        RatePoint(multiplier: 0.5,  percent: 1,   plainRate: 0.0),
        RatePoint(multiplier: 0.75, percent: 50,  plainRate: 0.30),
        RatePoint(multiplier: 1.0,  percent: 100, plainRate: 0.5),
        RatePoint(multiplier: 1.25, percent: 125, plainRate: 0.55),
        RatePoint(multiplier: 1.5,  percent: 150, plainRate: 0.585),
        RatePoint(multiplier: 1.75, percent: 175, plainRate: 0.64),
        RatePoint(multiplier: 2.0,  percent: 200, plainRate: 0.67),
        RatePoint(multiplier: 2.5,  percent: 250, plainRate: 0.75),
        RatePoint(multiplier: 3.0,  percent: 310, plainRate: 0.83),
    ]

    /// The reader's speed range: 0.7x...1.5x (NAR-3). The calibration table above reaches further;
    /// it is measured data, not the offer.
    static let speedRange: ClosedRange<Double> = 0.7...1.5

    static func clampedPlaybackRate(_ rate: Double) -> Double {
        min(max(rate, speedRange.lowerBound), speedRange.upperBound)
    }

    /// The speeds the reader offers (playback bar, library default, lock screen): 0.7x...1.5x in
    /// 0.1x steps. The ONE list.
    static let speedSteps: [Double] = (7...15).map { Double($0) / 10 }

    /// A stored or requested speed, put on the nearest offered step (a book saved at 2x by an
    /// earlier build reads at 1.5x; 1.25x reads at 1.3x).
    static func snappedSpeed(_ rate: Double) -> Double {
        guard rate.isFinite else { return 1.0 }
        let step = ((rate * 10).rounded() / 10)
        return clampedPlaybackRate(step)
    }

    private static func interpolate(_ multiplier: Double, _ value: (RatePoint) -> Double) -> Double {
        let t = rateTable
        let m = min(max(multiplier, t[0].multiplier), t[t.count - 1].multiplier)
        for i in 1..<t.count where m <= t[i].multiplier {
            let lo = t[i - 1], hi = t[i]
            let f = (m - lo.multiplier) / (hi.multiplier - lo.multiplier)
            return value(lo) + (value(hi) - value(lo)) * f
        }
        return value(t[t.count - 1])
    }

    /// SSML `<prosody rate>` value for a speed multiplier, e.g. 2.0 -> "200%". nil at normal
    /// speed (1x), where no attribute is needed.
    static func ratePercent(for multiplier: Double) -> String? {
        guard abs(multiplier - 1.0) > 0.001 else { return nil }
        return "\(Int(interpolate(multiplier) { $0.percent }.rounded()))%"
    }

    /// Map a human speaking-rate multiplier (calibrated 0.5x...3x) onto AVSpeech's plain `rate` scale
    /// (used for plain-text utterances; SSML utterances use `ratePercent`). Interpolates the
    /// calibration table: strictly increasing and always inside the valid range.
    static func mapRate(_ multiplier: Double) -> Float {
        let r = interpolate(multiplier) { $0.plainRate }
        return Float(min(max(r, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
    }
}

extension AVSpeechSynthesisVoiceQuality {
    var rank: Int {
        switch self {
        case .premium: return 3
        case .enhanced: return 2
        case .default: return 1
        @unknown default: return 0
        }
    }
}
