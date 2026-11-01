import SwiftUI
import SwiftData

/// The reading experience for one book: the page, a tap-to-reveal top bar, the
/// playback bar, and access to settings + chapters. Works as a pure reader when
/// audio is untouched, and as an audiobook when the user hits play.
struct ReaderContainerView: View {
    let book: Book

    @Environment(\.modelContext) private var context
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var session: ReadingSession?
    @State private var settings = ReaderSettings()
    @State private var chromeVisible = true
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
                    book: book,
                    settings: settings,
                    chromeVisible: $chromeVisible,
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
        .statusBarHidden(!chromeVisible)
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

/// The live reader content. Kept as its own view with `@Bindable var session` so
/// SwiftUI reliably observes every session property it reads — most importantly
/// `highlightedTokenIndex`, which drives the word highlight during playback.
private struct ReaderContentView: View {
    @Bindable var session: ReadingSession
    let book: Book
    let settings: ReaderSettings
    @Binding var chromeVisible: Bool
    @Binding var showSettings: Bool
    @Binding var showChapters: Bool
    let onDismiss: () -> Void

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
                    onTapWord: { session.seekToWord($0) },
                    onVisibleTopWord: { session.noteSilentScroll(toWord: $0) }
                )
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
                }

                VStack {
                    if chromeVisible { topBar.transition(.move(edge: .top).combined(with: .opacity)) }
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
                    #endif
                    Spacer()
                    if chromeVisible { PlaybackBar(session: session)
                        .transition(.move(edge: .bottom).combined(with: .opacity)) }
                }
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

    private var topBar: some View {
        HStack {
            Button { onDismiss() } label: {
                Image(systemName: "chevron.left").font(.headline)
            }
            Spacer()
            VStack(spacing: 1) {
                Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(1)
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
