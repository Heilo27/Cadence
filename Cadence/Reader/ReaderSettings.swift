import SwiftUI
import Observation

/// Live, per-reader presentation settings (font, size, theme, spacing, margins).
/// Persisted globally as defaults; the reader reads/writes these so a change is
/// instantly reflected and remembered next launch.
/// UserDefaults keys for the opt-in dialogue voice. Shared by `ReaderSettings` (UI) and
/// `ReadingSession` (playback), which has no settings object, so the keys have one home.
enum DialogueVoicePreference {
    static let enabledKey = "r.dialogueVoice"
    static let identifierKey = "r.dialogueVoiceID"
    /// OFF by default: playback is unchanged until the user turns it on.
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// The chosen voice identifier; nil/empty = automatic.
    static var identifier: String? { UserDefaults.standard.string(forKey: identifierKey) }
}

@Observable
final class ReaderSettings {
    var theme: ReaderTheme { didSet { persist() } }
    var fontName: String { didSet { persist() } }
    var fontSize: Double { didSet { persist() } }
    var lineSpacing: Double { didSet { persist() } }
    var margin: Double { didSet { persist() } }
    var isBold: Bool { didSet { persist() } }
    /// Keep the spoken word centered while audio plays.
    var autoScroll: Bool { didSet { persist() } }
    /// Read quoted dialogue in a second voice. Default OFF.
    var dialogueVoiceEnabled: Bool { didSet { persist() } }
    /// Identifier of the dialogue voice; empty = automatic.
    var dialogueVoiceID: String { didSet { persist() } }

    init() {
        let d = UserDefaults.standard
        theme = ReaderTheme(rawValue: d.string(forKey: "r.theme") ?? "") ?? .sepia
        fontName = d.string(forKey: "r.font") ?? "Georgia"
        fontSize = d.object(forKey: "r.size") as? Double ?? 20
        lineSpacing = d.object(forKey: "r.line") as? Double ?? 8
        margin = d.object(forKey: "r.margin") as? Double ?? 24
        isBold = d.bool(forKey: "r.bold")
        autoScroll = d.object(forKey: "r.autoscroll") as? Bool ?? true
        dialogueVoiceEnabled = DialogueVoicePreference.isEnabled
        dialogueVoiceID = DialogueVoicePreference.identifier ?? ""
    }

    private func persist() {
        let d = UserDefaults.standard
        d.set(theme.rawValue, forKey: "r.theme")
        d.set(fontName, forKey: "r.font")
        d.set(fontSize, forKey: "r.size")
        d.set(lineSpacing, forKey: "r.line")
        d.set(margin, forKey: "r.margin")
        d.set(isBold, forKey: "r.bold")
        d.set(autoScroll, forKey: "r.autoscroll")
        d.set(dialogueVoiceEnabled, forKey: DialogueVoicePreference.enabledKey)
        d.set(dialogueVoiceID, forKey: DialogueVoicePreference.identifierKey)
    }

    func font(scale: CGFloat = 1) -> Font {
        .custom(fontName, size: fontSize * scale)
    }
}
