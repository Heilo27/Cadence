import Foundation
import FluidAudio

enum HDSynthesisError: Error, CustomStringConvertible {
    case voiceNotAllowed(String)
    case notPrepared

    var description: String {
        switch self {
        case .voiceNotAllowed(let v): return "voice \(v) is not on the allowed list"
        case .notPrepared: return "HD Voice models are not loaded"
        }
    }
}

/// Kyutai Pocket TTS through FluidAudio's Core ML pipeline.
///
/// Configuration is fixed by on-device findings, not preference: fp16 weights,
/// GPU placement, and `.avoidNeuralEngine` (the Neural Engine produced fp16
/// artifacts). Model files come from `HDVoiceModelStore`; this class never
/// touches the network (`ModelHub.offlineMode` is forced on).
///
/// Every native call is bracketed by the crash sentinel. The bracket sits inside
/// this actor, around the real call, so a call the engine gave up on (timeout)
/// keeps the sentinel raised until it actually returns. If it traps, the next
/// launch sees a non-zero depth and switches HD Voice off.
actor FluidPocketSynthesizer: PocketSynthesizing {
    nonisolated let sampleRate: Double = Double(PocketTtsConstants.audioSampleRate)

    private let directory: URL
    private let settings: HDVoiceSettings
    private var manager: PocketTtsManager?

    init(directory: URL, settings: HDVoiceSettings = HDVoiceSettings()) {
        self.directory = directory
        self.settings = settings
    }

    func prepare() async throws {
        guard manager == nil else { return }
        ModelHub.offlineMode = true
        settings.beginAttempt()
        defer { settings.endAttempt() }
        let m = PocketTtsManager(
            defaultVoice: HDVoiceSettings.allowedVoices[0],
            language: .english,
            directory: directory,
            precision: .fp16,
            placement: .gpu,
            computeUnits: .avoidNeuralEngine
        )
        try await m.initialize()
        manager = m
    }

    func synthesize(text: String, voice: String) async throws -> [Float] {
        guard HDVoiceSettings.allowedVoices.contains(voice) else {
            throw HDSynthesisError.voiceNotAllowed(voice)
        }
        guard let manager else { throw HDSynthesisError.notPrepared }
        settings.beginAttempt()
        defer { settings.endAttempt() }
        let result = try await manager.synthesizeDetailed(text: text, voice: voice)
        return result.samples
    }

    func shutdown() async {
        await manager?.cleanup()
        manager = nil
    }
}
