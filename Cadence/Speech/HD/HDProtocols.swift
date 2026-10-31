import Foundation

/// Text in, 24 kHz mono Float32 samples out. The production implementation is
/// `FluidPocketSynthesizer`; tests substitute stubs that throw, return NaN or hang.
protocol PocketSynthesizing: Sendable {
    /// Sample rate of the audio `synthesize` returns.
    var sampleRate: Double { get }
    /// Load models. Safe to call repeatedly.
    func prepare() async throws
    func synthesize(text: String, voice: String) async throws -> [Float]
    /// Release models.
    func shutdown() async
}

/// Recognizes what was said in a piece of synthesized audio, with timestamps.
/// Returns nil when recognition is unavailable or fails (never throws): word
/// timing is an enhancement, and the caller has a proportional fallback.
protocol WordAligning: Sendable {
    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]?
}
