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

    private let columns = [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 20)]

    var body: some View {
        ScrollView {
            if books.isEmpty {
                EmptyLibraryView(onImport: onImport)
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
                                Button(role: .destructive) {
                                    delete(book)
                                } label: { Label("Remove", systemImage: "trash") }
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
        .overlay {
            if importer.isImporting { ProgressView("Adding…").padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) }
        }
    }

    private func delete(_ book: Book) {
        try? FileManager.default.removeItem(at: book.storedURL)
        if let cover = book.coverURL { try? FileManager.default.removeItem(at: cover) }
        // Tell the narration pass first: a bake in flight must stop and its cache must go, or
        // the deleted book keeps burning model time and leaves an orphan file behind.
        let id = book.id
        let pass = library.prosodyPass
        Task { await pass.remove(id) }
        context.delete(book)
        try? context.save()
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
struct CoverImage: View {
    let book: Book
    var body: some View {
        if let url = book.coverURL, let data = try? Data(contentsOf: url),
           let ui = UIImage(data: data) {
            Image(uiImage: ui).resizable()
        } else {
            GeneratedCover(title: book.title, author: book.author)
        }
    }
}

struct GeneratedCover: View {
    let title: String
    let author: String
    private var hue: Double { Double(abs(title.hashValue) % 360) / 360 }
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
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical")
                .font(.system(size: 56)).foregroundStyle(CadenceTheme.accent.opacity(0.7))
            Text("Your library is empty").font(.title3.weight(.semibold))
            Text("Add an EPUB from Files, or share one to Cadence\nfrom Mail, Messages, or Safari.")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(action: onImport) {
                Label("Add a Book", systemImage: "plus")
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent).tint(CadenceTheme.accent).padding(.top, 4)
        }
    }
}
