import SwiftUI

/// Full reading customization: theme, font family, size, weight, spacing,
/// margins, auto-scroll. Everything a modern reader expects, live-previewed.
struct ReaderSettingsSheet: View {
    @Bindable var settings: ReaderSettings
    let session: ReadingSession
    @Environment(\.dismiss) private var dismiss
    @State private var hdVoiceDeletion = PendingConfirmation<Void>()
    @AppStorage(HDVoiceSettings.cellularDownloadKey) private var allowCellularDownload = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Theme") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(ReaderTheme.allCases) { theme in
                                ThemeSwatch(theme: theme, selected: settings.theme == theme)
                                    .onTapGesture { settings.theme = theme }
                            }
                        }.padding(.vertical, 4)
                    }
                }

                Section("Font") {
                    Picker("Typeface", selection: $settings.fontName) {
                        ForEach(CadenceTheme.readingFonts, id: \.self) { name in
                            Text(name).font(.custom(name, size: 17)).tag(name)
                        }
                    }
                    HStack {
                        Image(systemName: "textformat.size.smaller")
                        Slider(value: $settings.fontSize,
                               in: CadenceTheme.minFontSize...CadenceTheme.maxFontSize, step: 1)
                        Image(systemName: "textformat.size.larger")
                    }
                    Toggle("Bold text", isOn: $settings.isBold)
                }

                Section("Layout") {
                    labeledSlider("Line spacing", value: $settings.lineSpacing, range: 0...24)
                    labeledSlider("Margins", value: $settings.margin, range: 8...64)
                }

                Section("Audio") {
                    Toggle("Keep spoken word centered", isOn: $settings.autoScroll)
                    Picker("Voice", selection: Binding(
                        get: { session.voiceGender }, set: { session.setVoice($0) })) {
                        ForEach(VoiceGender.allCases) { Text($0.displayName).tag($0) }
                    }

                    // Show which voice quality is actually playing, and guide the
                    // user to download Apple's neural voice if only a flat compact
                    // one is installed — that download is the difference between
                    // "robotic" and "Siri read-aloud".
                    if let info = AppleSpeechEngine.voiceInfo(for: session.voiceGender) {
                        HStack {
                            Text("Voice quality").font(.subheadline)
                            Spacer()
                            Text(info.qualityLabel)
                                .font(.subheadline)
                                .foregroundStyle(info.canImprove ? .orange : .secondary)
                        }
                        if info.canImprove {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("You're on a basic voice. Download Apple's neural voice for a much more natural read — it's the voice Siri uses to read aloud.")
                                    .font(.caption).foregroundStyle(.secondary)

                                // iOS 27 renamed "Spoken Content" → "Read & Speak".
                                // Apple gives apps no way to trigger the download, so
                                // these steps are the path.
                                VStack(alignment: .leading, spacing: 3) {
                                    Label("Open the **Settings** app", systemImage: "1.circle.fill")
                                    Label("**Accessibility** → **Read & Speak**", systemImage: "2.circle.fill")
                                    Label("**Voices** → **English**", systemImage: "3.circle.fill")
                                    Label("Tap the **cloud ⬇** next to a voice like **Ava** or **Samantha**", systemImage: "4.circle.fill")
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                                Button {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                } label: {
                                    Label("Open Settings", systemImage: "gear")
                                }
                                .buttonStyle(.borderless)

                                Text("After downloading, return here and press play — Cadence uses the best installed voice automatically.")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }

                    Toggle("Different voice for dialogue", isOn: $settings.dialogueVoiceEnabled)
                    if settings.dialogueVoiceEnabled {
                        Picker("Dialogue voice", selection: $settings.dialogueVoiceID) {
                            Text("Automatic").tag("")
                            ForEach(SpeechTuning.installedVoices(bookLanguage: session.bookLanguage)) { v in
                                Text("\(v.name) · \(v.language) · \(v.qualityLabel)").tag(v.identifier)
                            }
                        }
                    }
                    Text("Reads quoted speech in a second voice. Double quotes only; the highlight follows as usual.")
                        .font(.caption).foregroundStyle(.secondary)

                    if session.naturalReadingAvailable {
                        Toggle("Natural Reading", isOn: Binding(
                            get: { session.naturalReadingEnabled },
                            set: { session.naturalReadingEnabled = $0 }))
                        Text("Adds natural pacing and inflection using on-device intelligence. Never changes the author’s words.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                hdVoiceSection
            }
            .onChange(of: settings.dialogueVoiceEnabled) { session.dialogueVoiceSettingChanged() }
            .onChange(of: settings.dialogueVoiceID) { session.dialogueVoiceSettingChanged() }
            .navigationTitle("Reading")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: HD Voice (default engine; downloads itself on Wi-Fi)

    @ViewBuilder
    private var hdVoiceSection: some View {
        let store = session.hdStore
        let downloader = HDVoiceAutoDownloader.shared
        Section {
            Toggle("HD Voice", isOn: Binding(
                get: { session.hdVoiceEnabled },
                set: { session.setHDVoiceEnabled($0) }))

            if let notice = session.hdNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }

            if session.hdVoiceEnabled {
                switch store.state {
                case .installed:
                    Label("HD voice installed", systemImage: "checkmark.circle")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .downloading(let fraction):
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: fraction)
                        HStack {
                            Text("Downloading… \(Int((fraction * 100).rounded()))%")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel") { downloader.userCancelledDownload() }
                                .buttonStyle(.borderless).font(.caption)
                        }
                    }
                case .failed(let message):
                    Text("Download failed: \(message)")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Try again") { downloader.userStartedDownload() }
                case .notInstalled:
                    if downloader.isWaitingForNetwork {
                        Label(allowCellularDownload ? "Waiting for a connection to download…"
                                                    : "Waiting for Wi-Fi to download…",
                              systemImage: "wifi")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button {
                        downloader.userStartedDownload()
                    } label: {
                        Label("Download HD voice now (~400 MB)", systemImage: "arrow.down.circle")
                    }
                    Text("Until the download finishes, Cadence reads with the standard voice, then switches to HD without stopping.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Download over cellular", isOn: $allowCellularDownload)
                    .onChange(of: allowCellularDownload) { downloader.evaluate() }
            }

            if store.isInstalled || store.isDownloading {
                Button(role: .destructive) {
                    hdVoiceDeletion.request(())
                } label: {
                    Label("Delete downloaded voice", systemImage: "trash")
                }
                // `presenting:` keeps the confirmation alive across the binding being cleared by the
                // dialog's own dismissal, so Delete Voice always deletes and Cancel never does.
                .confirmationDialog("Delete the HD voice?", isPresented: Binding(get: { hdVoiceDeletion.isPending },
                                                         set: { if !$0 { hdVoiceDeletion.cancel() } }),
                                    titleVisibility: .visible,
                                    presenting: hdVoiceDeletion.item) { _ in
                    Button("Delete Voice", role: .destructive) {
                        _ = hdVoiceDeletion.confirm()
                        session.deleteHDVoice()
                    }
                    Button("Cancel", role: .cancel) { hdVoiceDeletion.cancel() }
                } message: { _ in
                    Text("This removes the ~400 MB download and stops it downloading again by itself. Cadence uses the standard voice until you download it again.")
                }
            }

            Text("A more natural on-device voice. It takes about 400 MB, downloads by itself on Wi-Fi, uses more battery, and may need a moment to start. If it ever has a problem, Cadence switches back to the standard voice automatically.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Voice model: Kyutai Pocket TTS (CC-BY-4.0, huggingface.co/kyutai/pocket-tts). Runtime: FluidAudio (Apache-2.0). Voices: public-domain LibriVox recordings (CC0).")
                .font(.caption2).foregroundStyle(.secondary)
        } header: {
            Text("HD Voice")
        }
    }

    private func labeledSlider(_ title: String, value: Binding<Double>,
                               range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.subheadline)
            Slider(value: value, in: range)
        }
    }
}

private struct ThemeSwatch: View {
    let theme: ReaderTheme
    let selected: Bool
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(theme.background)
                Text("Aa").font(.system(.title3, design: .serif)).foregroundStyle(theme.ink)
            }
            .frame(width: 56, height: 72)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected ? CadenceTheme.accent : Color.black.opacity(0.12),
                            lineWidth: selected ? 3 : 1)
            )
            Text(theme.displayName).font(.caption2)
                .foregroundStyle(selected ? CadenceTheme.accent : .secondary)
        }
    }
}
