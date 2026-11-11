import SwiftUI

/// App-level settings reached from the library (distinct from per-book reading
/// settings). Home of the Appearance (light/dark) control and global defaults.
struct LibrarySettingsView: View {
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    /// The one HD switch (`HDVoiceSettings`), the same one the reader's settings sheet flips.
    @State private var hdEnabled = HDVoiceSettings().isEnabled

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $library.appearance) {
                        ForEach(AppAppearance.allCases) { mode in
                            Label(mode.label, systemImage: mode.symbol).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Sets the app's light or dark look. While reading, the page uses your chosen reading theme.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Default Voice") {
                    Picker("Voice", selection: Binding(
                        get: { VoiceGender(rawValue: library.defaultVoiceGender) ?? .female },
                        set: { library.defaultVoiceGender = $0.rawValue })) {
                        ForEach(VoiceGender.allCases) { Text($0.displayName).tag($0) }
                    }
                    if let info = AppleSpeechEngine.voiceInfo(for:
                        VoiceGender(rawValue: library.defaultVoiceGender) ?? .female) {
                        HStack {
                            Text("Quality")
                            Spacer()
                            Text(info.qualityLabel)
                                .foregroundStyle(info.canImprove ? .orange : .secondary)
                        }
                        .font(.subheadline)
                    }
                }

                Section {
                    Picker("Speed", selection: $library.defaultSpeechRate) {
                        ForEach(Self.speedChoices, id: \.self) { Text(Self.label(for: $0)).tag($0) }
                    }
                } header: {
                    Text("New Books")
                } footer: {
                    Text("Used the first time you open a book. Books you have already opened keep their own settings.")
                }

                Section {
                    Toggle("HD Voice", isOn: $hdEnabled)
                } header: {
                    Text("HD Voice")
                } footer: {
                    Text("A more natural voice that runs on-device. On for every book; turn it off to read with the standard voice.")
                }

                Section {
                    Toggle("Prepare narration", isOn: Binding(
                        get: { library.prosodyPass.isPreparationEnabled },
                        set: { library.prosodyPass.setPreparationEnabled($0) }))
                } header: {
                    Text("Narration")
                } footer: {
                    Text("Cadence prepares your books in the background so they read with natural pacing. Turn this off to stop that work and save battery; books still read aloud, with whatever is already prepared.")
                }

                Section("Speech") {
                    NavigationLink {
                        PronunciationView(lexicon: library.pronunciation)
                    } label: {
                        HStack {
                            Label("Pronunciation", systemImage: "character.bubble")
                            Spacer()
                            if !library.pronunciation.entries.isEmpty {
                                Text("\(library.pronunciation.entries.count)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    LabeledContent("Version", value: appVersion)
                } header: {
                    Text("About")
                } footer: {
                    Text("Cadence reads your books aloud with natural pacing, on-device.")
                }
            }
            .onChange(of: hdEnabled) { _, on in HDVoiceAutoDownloader.shared.setHDEnabled(on) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// Same speeds the playback bar offers.
    static let speedChoices: [Double] = PlaybackBar.speedChoices

    private static func label(for rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "\u{00D7}"
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }
}
