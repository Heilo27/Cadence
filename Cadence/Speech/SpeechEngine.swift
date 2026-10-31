import Foundation

/// Which word is currently being spoken, reported continuously so the reader UI
/// can highlight it. `characterRange` is relative to the spoken chapter text.
struct SpokenWord: Equatable {
    let tokenIndex: Int
    let characterRange: Range<Int>
}

enum VoiceGender: String, CaseIterable, Identifiable {
    case female, male
    var id: String { rawValue }
    var displayName: String { self == .female ? "Female" : "Male" }
}

/// The contract every text-to-speech backend fulfills. The reader talks only to
/// this protocol, so the engine can be swapped without touching the UI. Current
/// implementation: `AppleSpeechEngine` (AVSpeechSynthesizer + premium neural
/// voices) and the opt-in `PocketSpeechEngine` (HD Voice, default OFF, falls back to
/// Apple on any failure). An earlier HD engine (Kokoro) was retired after crashing.
@MainActor
protocol SpeechEngine: AnyObject {
    var isAvailable: Bool { get }
    var isSpeaking: Bool { get }

    /// Called on the main actor as each word begins, driving the highlight.
    var onWord: ((SpokenWord) -> Void)? { get set }
    /// Called when the current chapter finishes so the reader can advance.
    var onFinishChapter: (() -> Void)? { get set }

    /// Called when the engine determines it cannot actually produce audio
    /// (e.g. the neural backend fails to run on this hardware). Lets the session
    /// fall back to another engine instead of sitting silent.
    var onFailure: ((String) -> Void)? { get set }

    /// Fired the moment real audio begins for a speak() call — the signal that
    /// the "preparing" phase is over and sound is actually coming out.
    var onDidBeginAudio: (() -> Void)? { get set }

    /// Begin speaking `text` from `startTokenIndex`. `tokens` lets neural
    /// engines that don't emit ranges natively still report word boundaries.
    func speak(text: String, tokens: [WordToken], from startTokenIndex: Int,
               rate: Double, gender: VoiceGender)
    func pause()
    /// Resume from exactly where pause() halted (buffered utterances intact).
    func resume()
    func stop()
    func setRate(_ rate: Double)
    /// Release the shared audio session (and the Now Playing slot) when the user
    /// stops reading and leaves — we shouldn't hold it indefinitely.
    func deactivateAudioSession()
}
