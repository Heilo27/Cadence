import SwiftUI
import SwiftData

/// Top-level shell. Shows the library; opening a book pushes the reader.
struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(BookImporter.self) private var importer
    @Environment(LibraryStore.self) private var library
    @Query(sort: \Book.lastOpenedAt, order: .reverse) private var books: [Book]

    @State private var openedBook: Book?
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            LibraryView(
                books: books,
                onOpen: { openedBook = $0 },
                onImport: { showImporter = true }
            )
        }
        .fullScreenCover(item: $openedBook) { book in
            ReaderContainerView(book: book)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.epub, .plainText],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                // New books reach the narration queue through `.onChange(of: books)` below,
                // which sees the library after the import (a snapshot taken here would not).
                Task { await importer.importURLs(urls, context: context) }
            }
        }
        .task {
            // DEBUG-only: load bundled sample books so the simulator has content.
            await SampleBookSeeder.seedIfNeeded(importer: importer, context: context)
            // Kick off the background prosody pass over the whole library.
            library.prosodyPass.setContext(context)
            library.prosodyPass.enqueue(books)
        }
        .onChange(of: books) { _, newBooks in
            library.prosodyPass.enqueue(newBooks)
        }
    }
}

import UniformTypeIdentifiers
extension UTType {
    /// EPUB has a system-declared type; fall back to the identifier if needed.
    static var epub: UTType { UTType("org.idpf.epub-container") ?? .data }
}
