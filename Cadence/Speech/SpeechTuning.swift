import Foundation
import AVFoundation

/// The ONE home for how a sentence utterance is voiced: which voice, how fast,
/// how high, how loud, and any delay around it. `AppleSpeechEngine` (playback)
/// and the PauseLab harness (`Tools/PauseLab`, offline rendering for measurement)
/// both build utterances through here, so what the loop measures is exactly what
/// the reader plays.
enum SpeechTuning {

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
        return AVSpeechSynthesisVoice(identifier: identifier)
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
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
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
        // Hand the utterance the voice fetched BY IDENTIFIER (same voice, the reliable lookup).
        return voice(identifier: best?.identifier) ?? best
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
