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
    /// properties stay neutral so nothing is applied twice. Rate stays on `utterance.rate` (the
    /// reader's speed setting): `<prosody rate>` percent values proved erratic (-1% halved the
    /// speed). DO NOT add `<prosody volume>`: it renders quieter (-1dB nominal = -2.8 LUFS) but
    /// with it `speak()` stopped delivering `willSpeakRange` callbacks on the sim
    /// (SpeechDiagnosticsTests.appleEngineEmitsWordCallbacks), which would kill word highlight.
    /// Device `speak()` honoring of the pitch wrapper is UNMEASURED.
    struct Params: Equatable {
        var pitchMultiplier: Float = 1.0
        var volume: Float = 1.0
        var preUtteranceDelay: TimeInterval = 0
        var postUtteranceDelay: TimeInterval = 0
        /// SSML `pitch` value for the wrapper (e.g. "-10%"), nil = none.
        var prosodyPitch: String?

        static func standard(for gender: VoiceGender) -> Params {
            Params(prosodyPitch: "-10%")
        }
    }

    /// `ssml` with its `<speak>` content wrapped in the soft-voice `<prosody>` element.
    /// No-op when the params carry no prosody, or the string is not a `<speak>` document.
    /// The wrapper adds no spoken text, so `utterance.speechString` (highlight mapping) is unchanged.
    static func voiced(ssml: String, params: Params) -> String {
        guard let pitch = params.prosodyPitch,
              let open = ssml.range(of: "<speak[^>]*>", options: .regularExpression),
              let close = ssml.range(of: "</speak>", options: .backwards), open.upperBound <= close.lowerBound
        else { return ssml }
        return String(ssml[..<open.upperBound]) + "<prosody pitch=\"\(pitch)\">"
            + String(ssml[open.upperBound..<close.lowerBound]) + "</prosody>" + String(ssml[close.lowerBound...])
    }

    /// Build the utterance for one sentence's SSML. Malformed SSML falls back to
    /// the tag-stripped plain text for this sentence.
    /// `boundary` is what follows this sentence; its pause is the utterance's
    /// post-delay (`PauseShaper.Boundary.delay`), added to any `params` delay.
    static func makeUtterance(ssml: String, gender: VoiceGender, rateMultiplier: Double,
                              boundary: PauseShaper.Boundary = .sentence,
                              params: Params? = nil,
                              voice: AVSpeechSynthesisVoice? = nil) -> AVSpeechUtterance {
        let p = params ?? .standard(for: gender)
        let utterance: AVSpeechUtterance
        if let u = AVSpeechUtterance(ssmlRepresentation: voiced(ssml: ssml, params: p)) {
            utterance = u
        } else {
            let plain = ssml.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            utterance = AVSpeechUtterance(string: plain)
        }
        // An explicit voice (the dialogue voice) wins; otherwise the usual best-voice pick.
        utterance.voice = voice ?? resolveVoice(for: gender)
        utterance.rate = mapRate(rateMultiplier)
        utterance.pitchMultiplier = p.pitchMultiplier
        utterance.volume = p.volume
        utterance.preUtteranceDelay = p.preUtteranceDelay
        utterance.postUtteranceDelay = p.postUtteranceDelay + boundary.delay
        return utterance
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

    /// Map a human speaking-rate multiplier (0.5x...3x) onto AVSpeech's rate scale.
    ///
    /// The old `default x multiplier` was wrong: `defaultSpeechRate` (~0.5) times
    /// anything >= 1 lands at or above `maximumSpeechRate`, so every fast setting
    /// clamped to the same ceiling and sounded identical. Instead we interpolate
    /// piecewise through the REAL device range:
    ///   0.5x...1x -> min...default,   1x...3x -> default...max.
    static func mapRate(_ multiplier: Double) -> Float {
        let minR = Double(AVSpeechUtteranceMinimumSpeechRate)
        let defR = Double(AVSpeechUtteranceDefaultSpeechRate)
        let maxR = Double(AVSpeechUtteranceMaximumSpeechRate)
        let m = max(0.5, min(3.0, multiplier))
        let rate: Double
        if m <= 1.0 {
            let t = (m - 0.5) / 0.5
            rate = minR + (defR - minR) * t
        } else {
            let t = (m - 1.0) / 2.0
            rate = defR + (maxR - defR) * t
        }
        return Float(rate)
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
