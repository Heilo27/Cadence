import Foundation

/// Gatekeeper between the neural synthesizer and the speakers. The predecessor
/// engine failed by producing garbage (NaN durations, silence). Nothing reaches
/// the audio engine unless it passes here; a failure triggers fallback to the
/// Apple voice instead of playing noise or going quiet.
enum HDAudioValidator {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case empty
        case nonFinite
        case outOfRange(peak: Float)
        case silent
        case tooShort(seconds: Double)
        case tooLong(seconds: Double)

        var description: String {
            switch self {
            case .empty: return "the synthesizer returned no audio"
            case .nonFinite: return "the synthesizer returned invalid samples (NaN or infinity)"
            case .outOfRange(let p): return "the synthesizer returned out-of-range audio (peak \(p))"
            case .silent: return "the synthesizer returned silence"
            case .tooShort(let s): return "the synthesized audio was implausibly short (\(String(format: "%.2f", s)) s)"
            case .tooLong(let s): return "the synthesized audio was implausibly long (\(String(format: "%.1f", s)) s)"
            }
        }
    }

    /// Peak above this is treated as corrupt. Peaks between 1.0 and this value
    /// are fp16 overshoot and are clamped rather than rejected.
    static let maxPeak: Float = 1.5
    /// Peak below this is silence.
    static let silentPeak: Float = 0.001

    /// Returns the samples (clamped to [-1, 1]) or throws why they are unusable.
    static func validate(samples: [Float], sampleRate: Double, text: String) throws -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { throw Failure.empty }
        var peak: Float = 0
        for s in samples {
            guard s.isFinite else { throw Failure.nonFinite }
            peak = max(peak, abs(s))
        }
        guard peak <= maxPeak else { throw Failure.outOfRange(peak: peak) }
        guard peak >= silentPeak else { throw Failure.silent }

        let seconds = Double(samples.count) / sampleRate
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        guard seconds >= max(0.1, 0.08 * Double(words)) else { throw Failure.tooShort(seconds: seconds) }
        guard seconds <= 2.0 + 1.0 * Double(words) else { throw Failure.tooLong(seconds: seconds) }

        return peak > 1 ? samples.map { min(1, max(-1, $0)) } : samples
    }
}
