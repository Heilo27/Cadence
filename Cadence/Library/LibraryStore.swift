import Foundation
import Observation

/// Lightweight app-wide state that isn't per-book persistence: global defaults
/// and the currently open reading session. Persisted defaults live in
/// UserDefaults via `@ObservationIgnored` bridges so they survive relaunch.
@MainActor
@Observable
final class LibraryStore {
    /// Defaults for a book's first reading session (a book never opened has no saved settings).
    var defaultVoiceGender: String {
        didSet { UserDefaults.standard.set(defaultVoiceGender, forKey: "defaultVoiceGender") }
    }
    var defaultSpeechRate: Double {
        didSet { UserDefaults.standard.set(defaultSpeechRate, forKey: "defaultSpeechRate") }
    }
    var preferHDVoice: Bool {
        didSet { UserDefaults.standard.set(preferHDVoice, forKey: "preferHDVoice") }
    }
    /// App-wide light/dark appearance for the library and chrome.
    var appearance: AppAppearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }

    /// App-wide pronunciation corrections, shared across all books.
    let pronunciation = PronunciationLexicon()

    /// Background whole-library prosody pre-pass.
    let prosodyPass: ProsodyPassCoordinator
    /// BackgroundTasks entry points for the pass (overnight, and user-initiated).
    let narrationTasks: ProsodyBackgroundTasks
    /// Carries the pass across foreground/background changes.
    let backgroundRunner: ProsodyBackgroundRunner

    /// Whether the library can be written to; read-only while the stand-in store is active.
    let access: LibraryWriteAccess

    init(access: LibraryWriteAccess = LibraryWriteAccess()) {
        self.access = access
        let pass = ProsodyPassCoordinator()
        let tasks = ProsodyBackgroundTasks(pass: pass)
        prosodyPass = pass
        narrationTasks = tasks
        backgroundRunner = ProsodyBackgroundRunner(pass: pass, scheduleOvernight: { tasks.scheduleOvernight() })
        let d = UserDefaults.standard
        appearance = AppAppearance(rawValue: d.string(forKey: "appearance") ?? "") ?? .system
        defaultVoiceGender = d.string(forKey: "defaultVoiceGender") ?? "female"
        defaultSpeechRate = d.object(forKey: "defaultSpeechRate") as? Double ?? 1.0
        // HD (neural) voice is the whole point of the app — default it ON. Falls
        // back to Apple automatically if the model can't run on this device.
        preferHDVoice = (d.object(forKey: "preferHDVoice") as? Bool) ?? true
    }
}
