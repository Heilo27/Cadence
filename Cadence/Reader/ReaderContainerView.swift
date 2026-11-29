import SwiftUI
import SwiftData

/// The reading experience for one book: the page, a top bar and playback bar that fade away on
/// their own and return only on a tap (rules: ReaderChromeModel, FRD-reader RDR-1), and access to
/// settings + chapters. Works as a pure reader when
/// audio is untouched, and as an audiobook when the user hits play.
struct ReaderContainerView: View {
    let book: Book

    @Environment(\.modelContext) private var context
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var session: ReadingSession?
    @State private var settings = ReaderSettings()
    @State private var chrome = ReaderChromeModel(tapQuiet: ReaderChromeModel.configuredTapQuiet)
    @State private var showSettings = false
    @State private var showChapters = false

    var body: some View {
        ZStack {
            (settings.theme.background).ignoresSafeArea()

            if let session {
                // A dedicated @Bindable child guarantees SwiftUI observes the
                // session's per-property changes (e.g. highlightedTokenIndex),
                // which an optional @State read in a helper func does not.
                ReaderContentView(
                    session: session,
                    settings: settings,
                    chrome: chrome,
                    showSettings: $showSettings,
                    showChapters: $showChapters,
                    onDismiss: { session.stopAudio(); dismiss() }
                )
            } else {
                ProgressView().tint(CadenceTheme.accent)
            }
        }
        .task {
            if session == nil {
                let s = ReadingSession(book: book, context: context, library: library)
                session = s
                await s.load()
                // Warm the audio pipeline in the background so Play feels instant.
                // prewarm() is @MainActor but its heavy work (model compile, neural
                // synth) runs off-main inside the engine actor, so the UI stays live.
                Task { await s.prewarm() }
            }
        }
        .statusBarHidden(!chrome.isShown)
        .preferredColorScheme(settings.theme.isDark ? .dark : .light)
        // The throttled save can lag up to a second behind the spoken word; the system may kill a
        // backgrounded app at any moment, so write the position as soon as we stop being active.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { session?.saveProgress(throttled: false) }
        }
        // The library store is swapped when the device unlocks (stand-in -> real). The open book
        // must follow it, or the reader keeps saving into the discarded store. If the new store
        // does not have this book, close the reader rather than pretend to save.
        .onChange(of: ObjectIdentifier(context.container)) { _, _ in
            if let session, !session.rebind(to: context) {
                session.stopAudio()
                dismiss()
            }
        }
    }

}

/// What a touch-and-hold does (RDR-1 AC3). A named seam so the guard is testable without a touch.
/// Eligibility is decided when the hold is recognised, never when the finger lifts.
enum ReaderHold {
    /// The 0.5 s press succeeded: decide whether this hold may move the place (not while the finger is
    /// scrolling the page or has caught a coasting one).
    @MainActor
    static func recognised(chrome: ReaderChromeModel) {
        chrome.holdRecognised()
    }

    /// The finger lifted: moves playback and the place to `word` only if the hold was allowed to when it
    /// was recognised. The bars are untouched.
    @MainActor
    static func complete(word: Int, chrome: ReaderChromeModel, session: ReadingSession) {
        if chrome.holdMovesPlace() { session.seekToWord(word) }
    }
}

/// The live reader content. Kept as its own view with `@Bindable var session` so
/// SwiftUI reliably observes every session property it reads — most importantly
/// `highlightedTokenIndex`, which drives the word highlight during playback.
private struct ReaderContentView: View {
    @Bindable var session: ReadingSession
    let settings: ReaderSettings
    let chrome: ReaderChromeModel
    @Binding var showSettings: Bool
    @Binding var showChapters: Bool
    let onDismiss: () -> Void

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverRunning
    /// The playback bar's speed or voice dialog is open.
    @State private var barDialogPresented = false

    var body: some View {
        if session.isLoading {
            ProgressView("Opening…").tint(CadenceTheme.accent)
        } else if let error = session.loadError {
            ContentUnavailableView("Couldn’t open this book", systemImage: "book.closed", description: Text(error))
        } else if let chapter = session.currentChapter {
            ZStack {
                HighlightedTextView(
                    chapter: chapter,
                    highlightedTokenIndex: session.highlightedTokenIndex,
                    settings: settings,
                    onTap: { handleTap() },
                    onLongPressWord: { handleLongPress(word: $0) },
                    onReadFromWord: { session.seekToWord($0) },
                    onVisibleTopWord: { session.noteSilentScroll(toWord: $0) },
                    onScrollPhaseChange: { old, new in
                        chrome.scrollPhaseChanged(from: old, to: new, now: .now)
                    },
                    onHoldRecognised: { ReaderHold.recognised(chrome: chrome) }
                )
                // One reader per chapter: every piece of its state (scroll position, measured frames,
                // the last reported word) belongs to that chapter, so none of it can leak into the next.
                // The id sits here, on the owner of the state, not on the scroll view inside it.
                .id(chapter.id)
                // Fires only for taps outside a paragraph (margins, gaps); a paragraph's own tap goes to
                // `onTap`. Both end in `handleTap`, so one rule decides, and neither moves the place.
                .onTapGesture { handleTap() }

                VStack {
                    fading(topBar)
                    if let notice = session.readOnlyNotice {
                        Label(notice, systemImage: "lock.fill")
                            .font(.footnote)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.regularMaterial)
                            .foregroundStyle(settings.theme.ink)
                            .accessibilityIdentifier("reader.readOnlyNotice")
                    }
                    #if DEBUG
                    // Small dev badge: picked voice + current word. Remove before ship.
                    Text("⚙︎ \(session.activeEngineName) · w\(session.highlightedTokenIndex)")
                        .font(.system(size: 9).monospaced())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(.top, 4)
                        .modifier(ShownWithBars(isShown: chrome.isShown))
                    #endif
                    Spacer()
                    fading(PlaybackBar(session: session, onDialogPresentedChange: { barDialogPresented = $0 }))
                }
                #if DEBUG
                // UI-test seam (DEBUG only, never in Release): a hidden bar still resolves in the XCUITest
                // tree with the same frame, and `isHittable` goes stale after a tap reveals the bars, so
                // neither can say whether the bars are up. This element always exists, is clear, takes no
                // touches and reports the chrome state. Do not use it for anything else.
                Color.clear
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("reader.chromeState")
                    .accessibilityValue(chrome.isShown ? "shown" : "hidden")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
                #endif
            }
            .onAppear { chrome.contentAppeared(now: .now) }
            // One sleep until the deadline; re-armed (new token) by anything that keeps the bars up.
            .task(id: chrome.idleToken) {
                guard let deadline = chrome.idleDeadline else { return }
                // Cancellation only means the countdown was re-armed or cleared: nothing to do.
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                withAnimation(Self.fade) { chrome.idleElapsed(now: .now) }
            }
            // Sheets and the bar's dialogs hold the bars up the same way: one rule in the model.
            .onChange(of: showSettings || showChapters || barDialogPresented, initial: true) { _, presented in
                chrome.setSheetPresented(presented, now: .now)
            }
            // A playback error shows in the playback bar: bring the bars up and keep them up.
            .onChange(of: session.playbackError, initial: true) { _, error in
                withAnimation(Self.fade) { chrome.playbackErrorChanged(present: error != nil, now: .now) }
            }
            .onChange(of: voiceOverRunning, initial: true) { _, running in
                chrome.setVoiceOverRunning(running, now: .now)
            }
            .sheet(isPresented: $showSettings) {
                ReaderSettingsSheet(settings: settings, session: session)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showChapters) {
                ChapterListSheet(session: session, onPick: { session.goToChapter($0); showChapters = false })
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private static let fade = Animation.easeInOut(duration: ReaderChromeModel.fadeDuration)

    /// A plain tap on the page: shows or hides the bars and nothing else (RDR-1 AC3).
    private func handleTap() {
        withAnimation(Self.fade) { _ = chrome.tap(now: .now) }
    }

    /// A touch-and-hold on a paragraph (`word` is its first word): moves playback and the place there,
    /// unless the touch is part of a scroll. The bars stay as they are.
    private func handleLongPress(word: Int) {
        ReaderHold.complete(word: word, chrome: chrome, session: session)
    }

    /// A bar fades by opacity, stays in the layout, and takes no touches or accessibility focus while
    /// hidden. A touch on it counts as using it, which keeps it up.
    private func fading(_ bar: some View) -> some View {
        bar
            .modifier(ShownWithBars(isShown: chrome.isShown))
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in chrome.barTouched(now: .now) }
                    .onEnded { _ in chrome.barTouched(now: .now) }
            )
    }

    private var topBar: some View {
        HStack {
            Button { onDismiss() } label: {
                Image(systemName: "chevron.left").font(.headline)
            }
            Spacer()
            VStack(spacing: 1) {
                Text(session.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("Chapter \(session.chapterIndex + 1) of \(session.chapterCount)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 18) {
                Button { showChapters = true } label: { Image(systemName: "list.bullet") }
                Button { showSettings = true } label: { Image(systemName: "textformat.size") }
            }.font(.headline)
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(.regularMaterial)
        .foregroundStyle(settings.theme.ink)
    }
}

/// How anything that belongs to the bars is shown: it fades by opacity (the animation comes from the
/// `withAnimation(fade)` that flips the chrome state), stays in the layout so nothing shifts, and takes
/// no touches or accessibility focus while hidden. The bars and the DEBUG badge share this one rule.
private struct ShownWithBars: ViewModifier {
    let isShown: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }
}
