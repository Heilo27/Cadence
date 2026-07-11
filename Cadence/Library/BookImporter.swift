import Foundation
import SwiftData
import Observation

/// Handles bringing EPUBs into the app: from the document picker, and from the
/// system share sheet ("Copy to Cadence" in Messages / Mail / Files / Safari).
///
/// Imported files are copied into app storage so the library is stable even if
/// the original (a mail attachment, a temp inbox file) disappears.
@MainActor
@Observable
final class BookImporter {
    /// Set when an import fails so the UI can surface a friendly message.
    var lastError: String?
    /// Pulses true briefly after a successful import to trigger UI feedback.
    var lastImportedBookID: UUID?
    var isImporting = false

    /// Entry point for `onOpenURL`. Files arriving from share-in land in an
    /// Inbox or as security-scoped URLs; we handle both.
    func handleIncomingURL(_ url: URL, context: ModelContext) {
        Task { await importURLs([url], context: context) }
    }

    @MainActor
    func importURLs(_ urls: [URL], context: ModelContext) async {
        isImporting = true
        defer { isImporting = false }
        for url in urls {
            do {
                try await importOne(url, context: context)
            } catch {
                lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    @MainActor
    private func importOne(_ url: URL, context: ModelContext) async throws {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

        // Parse off the main actor — this can be heavy for large books.
        let source = url
        let document = try await Task.detached(priority: .userInitiated) {
            try EPUBParser.parse(url: source)
        }.value

        // Copy the EPUB into app storage under a fresh id.
        let bookID = UUID()
        let storedName = "\(bookID.uuidString).epub"
        let dest = URL.booksDirectory.appendingPathComponent(storedName)
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: url, to: dest)

        // Persist a cover thumbnail if we found one.
        var coverName: String?
        if let coverData = document.coverImageData {
            let name = "\(bookID.uuidString).img"
            try? coverData.write(to: URL.coversDirectory.appendingPathComponent(name))
            coverName = name
        }

        let book = Book(
            id: bookID,
            title: document.title,
            author: document.author,
            storedFilename: storedName,
            coverFilename: coverName,
            chapterCount: document.chapters.count
        )
        let progress = ReadingProgress(book: book)
        book.progress = progress
        context.insert(book)
        context.insert(progress)
        try context.save()   // autosave: library is durable the instant a book lands

        lastImportedBookID = bookID
    }
}
