import SwiftUI

/// The audio control surface: play/pause, chapter skip, speed, voice, and the
/// HD toggle when available. Designed to be glanceable and thumb-reachable — the
/// whole point is eyes-free control while driving.
struct PlaybackBar: View {
    @Bindable var session: ReadingSession
    @State private var showSpeed = false
    @State private var showVoice = false
    /// Told whenever one of this bar's dialogs opens or closes, so the reader can keep the bars up
    /// while it is open (ReaderChromeModel.setSheetPresented).
    var onDialogPresentedChange: (Bool) -> Void = { _ in }

    /// Speeds offered here and for the Library Settings default (one list).
    static let speedChoices: [Double] = SpeechTuning.speedSteps
    static let minimumTouchTarget: CGFloat = 44
    private var rates: [Double] { Self.speedChoices }

    var body: some View {
        VStack(spacing: 12) {
            // Book progress line
            ProgressView(value: session.book.progress?.fractionComplete ?? 0)
                .tint(CadenceTheme.accent)

            // Status line: shows what the audio pipeline is doing (or an error)
            // so silence never reads as "broken".
            if let status = statusText {
                Label {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                } icon: {
                    if case .enriching(let f) = session.playbackPhase {
                        // Determinate ring for the long prosody pass.
                        ProgressView(value: f).progressViewStyle(.circular)
                            .scaleEffect(0.6).frame(width: 16, height: 16)
                    } else if session.playbackError == nil {
                        ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).font(.caption)
                    }
                }
                .transition(.opacity)
            }

            HStack(spacing: 20) {
                controlButton("backward.end.fill", label: "Previous chapter") {
                    NarrationTrace.shared.record("ui tap Previous chapter")   // TASK-029
                    session.previousChapter()
                }

                Button { showSpeed = true } label: {
                    Text(speedLabel).font(.subheadline.weight(.semibold).monospacedDigit())
                        .frame(width: 46, height: Self.minimumTouchTarget)
                }
                .accessibilityLabel("Reading speed, \(speedLabel)")

                // Play / pause / preparing — the center control reflects phase.
                Button { session.togglePlay() } label: {
                    ZStack {
                        if session.playbackPhase.isPreparing {
                            // Spinner (or determinate ring) in place of the glyph.
                            if case .enriching(let f) = session.playbackPhase {
                                ProgressView(value: f).progressViewStyle(.circular)
                                    .tint(CadenceTheme.accent)
                                    .frame(width: 54, height: 54)
                            } else {
                                ProgressView().tint(CadenceTheme.accent)
                                    .frame(width: 54, height: 54)
                            }
                        } else {
                            Image(systemName: session.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 54))
                                .foregroundStyle(CadenceTheme.accent)
                        }
                    }
                }
                .accessibilityLabel(playAccessibilityLabel)

                // A dialog like the speed picker (not a Menu): SwiftUI does not say when a Menu is
                // open, and the bars must not fade behind an open choice.
                Button { showVoice = true } label: {
                    Image(systemName: "waveform").font(.title3)
                        .frame(width: Self.minimumTouchTarget, height: Self.minimumTouchTarget)
                }
                .accessibilityLabel("Voice: \(session.voiceGender.displayName)")

                controlButton("forward.end.fill", label: "Next chapter") {
                    NarrationTrace.shared.record("ui tap Next chapter")   // TASK-029
                    session.nextChapter()
                }
            }
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 24)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 8)
        .animation(.easeInOut(duration: 0.2), value: session.playbackPhase)
        .animation(.easeInOut(duration: 0.2), value: session.playbackError)
        .onChange(of: showSpeed || showVoice) { _, presented in onDialogPresentedChange(presented) }
        .confirmationDialog("Voice", isPresented: $showVoice, titleVisibility: .visible) {
            ForEach(VoiceGender.allCases) { gender in
                Button(Self.voiceChoiceLabel(gender, current: session.voiceGender)) { session.setVoice(gender) }
            }
        }
        .confirmationDialog("Reading Speed", isPresented: $showSpeed, titleVisibility: .visible) {
            ForEach(rates, id: \.self) { rate in
                Button(rateLabel(rate)) { session.setSpeechRate(rate) }
            }
        }
    }

    /// The voice dialog's row label: the name, with a check mark on the voice now in use (the
    /// old Menu picker showed this itself; a dialog does not). The one home for these labels.
    static func voiceChoiceLabel(_ gender: VoiceGender, current: VoiceGender) -> String {
        gender == current ? "\u{2713} \(gender.displayName)" : gender.displayName
    }

    /// Caption under the progress line: the current preparation step, or an error.
    private var statusText: String? {
        if let err = session.playbackError { return err }
        switch session.playbackPhase {
        case .preparingVoice: return "Preparing HD voice…"
        case .enriching(let f): return "Preparing narration… \(Int(f * 100))%"
        case .synthesizing: return "Generating audio…"
        case .idle, .playing: return nil
        }
    }

    private var playAccessibilityLabel: String {
        if session.playbackPhase.isPreparing { return "Cancel preparing" }
        return session.isPlaying ? "Pause" : "Play"
    }

    private var speedLabel: String { rateLabel(session.speechRate) }
    private func rateLabel(_ r: Double) -> String {
        r == r.rounded() ? "\(Int(r))×" : String(format: "%.2g×", r)
    }

    private func controlButton(_ system: String, label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system).font(.title2)
                .frame(width: Self.minimumTouchTarget, height: Self.minimumTouchTarget)
        }
        .accessibilityLabel(label)
    }
}
