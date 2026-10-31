import SwiftUI
import SwiftData

/// Cadence — a polished ebook reader with high-quality native text-to-speech.
///
/// The whole product idea is *rhythm*: the app can read any EPUB aloud with a
/// natural cadence, highlighting each word as it is spoken, while remaining a
/// first-class silent reader when audio isn't wanted.
@main
struct CadenceApp: App {
    /// Shared SwiftData container. All persistence (library, per-book reading
    /// progress, and settings) flows through here so autosave is automatic.
    let modelContainer: ModelContainer

    @State private var library = LibraryStore()
    @State private var importer = BookImporter()

    init() {
        // HD Voice crash sentinel: if the last run died inside a native HD call, switch HD off.
        HDVoiceSettings().recoverFromCrashIfNeeded()
        do {
            let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
            let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
            modelContainer = try ModelContainer(for: schema, configurations: config)
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .environment(importer)
                .tint(CadenceTheme.accent)
                // App-wide light/dark preference (the reader overrides with its
                // own paper theme while open).
                .preferredColorScheme(library.appearance.colorScheme)
                // Handle "Copy to Cadence" / "Open in Cadence" from Messages,
                // Mail, Files, Safari — exactly like Apple Books.
                .onOpenURL { url in
                    importer.handleIncomingURL(url, context: modelContainer.mainContext)
                }
        }
        .modelContainer(modelContainer)
    }
}
