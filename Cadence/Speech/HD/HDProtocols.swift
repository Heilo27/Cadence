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
    /// Where the neural work runs from now on. Synchronous so a burst of changes keeps its order.
    /// Applies to the next synthesis (the loaded models are swapped for ones with the new placement).
    func setPlacement(_ placement: HDComputePlacement)
    func releaseParkedModels() async
}

extension PocketSynthesizing {
    /// Test stubs and synthesizers with one fixed placement ignore it.
    func setPlacement(_ placement: HDComputePlacement) {}
    func releaseParkedModels() async {}
}

/// Which processor runs the HD model. The one home of the foreground/background rule.
///
/// iOS refuses GPU work from an app that is not in the foreground: a Metal command buffer submitted
/// then fails with `kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`
/// ("Insufficient Permission (to submit GPU work from background)"), or is discarded as if complete,
/// and Core ML surfaces that as a failed prediction. Only the Background GPU Access entitlement
/// (continued-processing tasks) lifts it, which a long-form narration app does not qualify for.
/// The audio background mode keeps the app running but does not grant the GPU. So HD narration that
/// has to survive a locked screen computes on the CPU there.
///
/// Neither placement touches the Neural Engine, which is why the GPU placement was `.avoidNeuralEngine`
/// in the first place (its fp16 output was audibly wrong, and the Mimi decoder beeps there).
enum HDComputePlacement: Equatable, Sendable {
    case gpu
    case cpuOnly

    static func forApp(inBackground: Bool) -> HDComputePlacement { inBackground ? .cpuOnly : .gpu }

    /// A synthesis that ran on the GPU while the app now wants the CPU may have been discarded by
    /// iOS as "complete" (silence or garbage) or failed outright: it is done again on the CPU, once.
    static func shouldRedoOnCPU(ranOn: HDComputePlacement, wanted: HDComputePlacement, attempt: Int) -> Bool {
        ranOn == .gpu && wanted == .cpuOnly && attempt == 1
    }
}

/// Recognizes what was said in a piece of synthesized audio, with timestamps.
/// Returns nil when recognition is unavailable or fails (never throws): word
/// timing is an enhancement, and the caller has a proportional fallback.
protocol WordAligning: Sendable {
    func recognize(samples: [Float], sampleRate: Double) async -> [RecognizedWord]?
}
