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
    /// Nil only when neither the saved library nor a fresh one could be opened (the app then
    /// shows `StoreFailureView` instead of crashing).
    @State private var modelContainer: ModelContainer?
    // Whether an in-memory stand-in is open (the real store is unreadable for now) is
    // `library.access.isReadOnly`: the stand-in is read-only, and that state has one home.
    private let openFailure: PersistentStore.OpenFailure?

    @State private var library: LibraryStore
    @State private var importer: BookImporter
    /// A pending "your library was moved aside" message, kept until the user dismisses it.
    @State private var recoveryNotice: String? = StoreRecoveryNoticeStore().pending()
    @Environment(\.scenePhase) private var scenePhase

    /// Lives for the whole process; created (and so records the starting state) on first touch in `init`.
    private static let hdBackgroundMarker = HDBackgroundMarker(
        isInBackground: UIApplication.shared.applicationState == .background)

    init() {
        // HD Voice crash sentinel: if the last run died inside a native HD call, switch HD off.
        HDVoiceSettings().recoverFromCrashIfNeeded()
        // From here on the sentinel knows whether a death happened in the background (an OS kill is
        // not a crash). Read after the recovery above, which needs the previous run's value.
        _ = Self.hdBackgroundMarker
        // HD Voice is the default engine: fetch the model in the background (Wi-Fi only unless
        // the user allowed cellular). Never in tests: they must not touch the network.
        if !AppEnvironment.isRunningTests { HDVoiceAutoDownloader.shared.start() }
        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        // A store that won't open is moved aside (never deleted) and a fresh one is opened.
        var container: ModelContainer?
        var failure: PersistentStore.OpenFailure?
        var deferred = false
        switch PersistentStore.open(schema: schema, configuration: config) {
        case .success(let opened):
            container = opened.container
            if let notice = opened.notice {
                if notice.isRecovery { StoreRecoveryNoticeStore().save(notice.message) } else { deferred = true }
            }
        case .failure(let openFailure):
            failure = openFailure
            Log.library.fault("No usable library store: \(openFailure.reason, privacy: .public)")
        }
        _modelContainer = State(initialValue: container)
        openFailure = failure
        let modelContainer = container
        // BackgroundTasks launch handlers must be registered before launch finishes, which is
        // earlier than any view exists, so the library store is built here.
        let access = LibraryWriteAccess(isReadOnly: deferred)
        let library = LibraryStore(access: access)
        _importer = State(initialValue: BookImporter(access: access))
        if let modelContainer { library.narrationTasks.registerOvernight(container: modelContainer) }
        _library = State(initialValue: library)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let modelContainer {
                    RootView()
                        .modelContainer(modelContainer)
                } else {
                    StoreFailureView(reason: openFailure?.reason ?? "Unknown error")
                }
            }
            .environment(library)
            .environment(importer)
            .tint(CadenceTheme.accent)
            // App-wide light/dark preference (the reader overrides with its
            // own paper theme while open).
            .preferredColorScheme(library.appearance.colorScheme)
            // Handle "Copy to Cadence" / "Open in Cadence" from Messages,
            // Mail, Files, Safari — exactly like Apple Books.
            .onOpenURL { url in
                guard let modelContainer else { return }
                importer.handleIncomingURL(url, context: modelContainer.mainContext)
            }
            // Keep the narration pass going while backgrounded; resume it on return.
            .onChange(of: scenePhase) { _, phase in
                library.backgroundRunner.scenePhaseChanged(to: phase)
                if phase == .active { retryDeferredStore() }
            }
            // A store that was unreadable only because the device was locked is retried the moment
            // protected data becomes available. Its files were never moved.
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                retryDeferredStore()
            }
            .alert("Library Not Readable Yet",
                   isPresented: Binding(get: { library.access.isReadOnly }, set: { _ in })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(PersistentStore.Notice(kind: .deferred).message)
            }
            .alert("Your Library Was Reset",
                   isPresented: Binding(get: { recoveryNotice != nil },
                                        set: { if !$0 { dismissRecoveryNotice() } })) {
                Button("OK", role: .cancel) { dismissRecoveryNotice() }
            } message: {
                Text(recoveryNotice ?? "")
            }
        }
    }

    /// Re-opens the real store after a deferral. A second deferral keeps the stand-in; a real failure
    /// now takes the normal move-aside path inside `PersistentStore.open`.
    private func retryDeferredStore() {
        guard library.access.isReadOnly else { return }
        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        switch PersistentStore.open(schema: schema, configuration: ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)) {
        case .success(let opened):
            if let notice = opened.notice, !notice.isRecovery { return }   // still unreadable
            if let notice = opened.notice { StoreRecoveryNoticeStore().save(notice.message); recoveryNotice = notice.message }
            library.narrationTasks.updateContainer(opened.container)
            modelContainer = opened.container
            library.access.setReadOnly(false)   // the real library is open: writes are safe again
        case .failure(let failure):
            Log.library.error("Deferred store retry failed: \(failure.reason, privacy: .public)")
        }
    }

    private func dismissRecoveryNotice() {
        StoreRecoveryNoticeStore().clear()
        recoveryNotice = nil
    }
}
