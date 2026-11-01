import SwiftUI
import SwiftData

/// The bookshelf. A calm grid of covers with a continue-reading strip up top.
struct LibraryView: View {
    let books: [Book]
    let onOpen: (Book) -> Void
    let onImport: () -> Void

    @Environment(\.modelContext) private var context
    @Environment(BookImporter.self) private var importer
    @Environment(LibraryStore.self) private var library
    @State private var showSettings = false
    @State private var removal = PendingConfirmation<Book>()

    private let columns = [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 20)]

    var body: some View {
        ScrollView {
            if library.access.isReadOnly {
                Label(LibraryWriteAccess.readOnlyImportMessage, systemImage: "lock.fill")
                    .font(.footnote)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal).padding(.top, 8)
                    .accessibilityIdentifier("library.readOnlyNotice")
            }
            if books.isEmpty {
                EmptyLibraryView(onImport: onImport, canImport: !library.access.isReadOnly)
                    .padding(.top, 80)
            } else {
                if let continueBook = books.first(where: { ($0.progress?.fractionComplete ?? 0) > 0.001 }) {
                    ContinueReadingCard(book: continueBook, onOpen: onOpen)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }
                LazyVGrid(columns: columns, spacing: 24) {
                    ForEach(books) { book in
                        BookCoverCell(book: book)
                            .onTapGesture { onOpen(book) }
                            .contextMenu {
                                if !library.access.isReadOnly {
                                    Button(role: .destructive) {
                                        removal.request(book)
                                    } label: { Label("Remove", systemImage: "trash") }
                                }
                            }
                    }
                }
                .padding()
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Library")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: onImport) { Image(systemName: "plus") }
                    .disabled(library.access.isReadOnly)
                    .accessibilityLabel("Add Book")
            }
            // Offered only while narration is still being prepared. Starting it here is the
            // explicit user action iOS requires for a continued-processing task.
            if library.narrationTasks.canOfferPrepare {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { library.narrationTasks.startPrepare() } label: {
                        Image(systemName: "waveform.badge.magnifyingglass")
                    }
                    .accessibilityLabel("Finish preparing narration in the background")
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            LibrarySettingsView(library: library)
        }
        // `presenting:` hands the book to the buttons by value when the dialog opens. SwiftUI may clear
        // the isPresented binding (cancelling the pending state) before a button's action runs; the
        // action must not depend on state that the dismissal can empty.
        .confirmationDialog(
            "Remove \u{201C}\(removal.item?.title ?? "this book")\u{201D}?",
            isPresented: Binding(get: { removal.isPending },
                                 set: { if !$0 { removal.cancel() } }),
            titleVisibility: .visible,
            presenting: removal.item
        ) { book in
            Button("Remove Book", role: .destructive) {
                _ = removal.confirm()
                delete(book)
            }
            Button("Cancel", role: .cancel) { removal.cancel() }
        } message: { _ in
            Text("This also deletes your reading position and bookmarks for it.")
        }
        .overlay {
            if importer.isImporting { ProgressView("Adding…").padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) }
        }
    }

    /// Removes the book. The library record goes first and must save; only then are the files
    /// deleted, so a failed save never leaves a book pointing at a missing file.
    private func delete(_ book: Book) {
        // The stand-in library is read-only: a removal now would be undone when the real library opens.
        guard !library.access.isReadOnly else { return }
        let epub = book.storedURL
        let cover = book.coverURL
        // Tell the narration pass first: a bake in flight must stop and its cache must go, or
        // the deleted book keeps burning model time and leaves an orphan file behind.
        let id = book.id
        let pass = library.prosodyPass
        context.delete(book)
        do {
            try context.save()
        } catch {
            context.rollback()
            Log.library.error("Could not remove book \(id.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
            return
        }
        Task { await pass.remove(id) }
        for file in [epub, cover].compactMap({ $0 }) {
            do { try FileManager.default.removeItem(at: file) } catch {
                Log.library.error("Could not delete \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        if let cover { CoverImageLoader.shared.evict(cover) }
    }
}

private struct BookCoverCell: View {
    let book: Book
    @Environment(LibraryStore.self) private var library

    /// Background prosody-bake status for this book, if it's still preparing:
    /// a percentage while it is the book being baked, "queued" while it waits.
    private var prepLabel: (text: String, active: Bool)? {
        let pass = library.prosodyPass
        guard pass.isAvailable else { return nil }
        let p = pass.progress[book.id] ?? 0
        guard p < 1.0 else { return nil }
        guard pass.bakingBookID == book.id else { return ("Narration queued", false) }
        // One decimal: a whole book is thousands of sentences, so whole percents
        // sat at 0% for minutes and read as stuck.
        return ("Narration \(p.formatted(.percent.precision(.fractionLength(1))))", true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(book: book)
                .aspectRatio(2/3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .shadow(color: .black.opacity(0.18), radius: 6, x: 0, y: 3)
                .overlay(alignment: .top) {
                    // "Preparing narration…" while the background pass bakes prosody.
                    if let prep = prepLabel {
                        HStack(spacing: 4) {
                            if prep.active {
                                ProgressView().controlSize(.mini).tint(.white)
                            }
                            Text(prep.text)
                                .font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let f = book.progress?.fractionComplete, f > 0.001 {
                        ProgressView(value: f)
                            .tint(CadenceTheme.accent)
                            .padding(6)
                    }
                }
            Text(book.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(nil)                     // show the whole title
                .fixedSize(horizontal: false, vertical: true)  // grow vertically, wrap
                .multilineTextAlignment(.leading)
            Text(book.author)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        // Pin content to the top of the grid slot so covers stay row-aligned
        // even when titles wrap to different heights.
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Renders a real cover if present, otherwise a generated typographic one.
/// The image is decoded off the main thread and cached (`CoverImageLoader`).
struct CoverImage: View {
    let book: Book
    @State private var image: UIImage?

    init(book: Book) {
        self.book = book
        _image = State(initialValue: book.coverURL.flatMap { CoverImageLoader.shared.cached(for: $0) })
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable()
            } else {
                GeneratedCover(title: book.title, author: book.author)
            }
        }
        .task(id: book.coverURL) {
            guard let url = book.coverURL else { image = nil; return }
            image = await CoverImageLoader.shared.load(url: url)
        }
    }
}

struct GeneratedCover: View {
    let title: String
    let author: String

    /// Placeholder colour for a title. Stable across launches: `String.hashValue` is seeded per
    /// process, so this hashes the UTF-8 bytes itself (FNV-1a, 64-bit).
    static func hue(for title: String) -> Double {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in title.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return Double(hash % 360) / 360
    }

    private var hue: Double { Self.hue(for: title) }
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hue: hue, saturation: 0.5, brightness: 0.55),
                         Color(hue: hue, saturation: 0.6, brightness: 0.32)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack {
                Spacer()
                Text(title).font(.system(.headline, design: .serif)).bold()
                    .foregroundStyle(.white).multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
                Text(author).font(.caption2).foregroundStyle(.white.opacity(0.8))
                    .padding(.top, 2)
                Spacer()
            }.padding(.vertical, 12)
        }
    }
}

private struct ContinueReadingCard: View {
    let book: Book
    let onOpen: (Book) -> Void
    var body: some View {
        Button { onOpen(book) } label: {
            HStack(spacing: 14) {
                CoverImage(book: book).frame(width: 54, height: 81)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Continue Reading").font(.caption).foregroundStyle(.secondary)
                    Text(book.title).font(.headline).lineLimit(1)
                    ProgressView(value: book.progress?.fractionComplete ?? 0)
                        .tint(CadenceTheme.accent)
                }
                Spacer()
                Image(systemName: "play.circle.fill").font(.title).foregroundStyle(CadenceTheme.accent)
            }
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

private struct EmptyLibraryView: View {
    let onImport: () -> Void
    /// False while the library is locked (read-only stand-in): the shelf is not really empty.
    let canImport: Bool
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: canImport ? "books.vertical" : "lock")
                .font(.system(size: 56)).foregroundStyle(CadenceTheme.accent.opacity(0.7))
            if canImport {
                Text("Your library is empty").font(.title3.weight(.semibold))
                Text("Add an EPUB from Files, or share one to Cadence\nfrom Mail, Messages, or Safari.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: onImport) {
                    Label("Add a Book", systemImage: "plus")
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent).tint(CadenceTheme.accent).padding(.top, 4)
            } else {
                Text("Your library is locked").font(.title3.weight(.semibold))
                Text("Your books will appear when you unlock your iPhone.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }
}
