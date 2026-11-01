import Foundation
import SwiftData
import Observation
import CryptoKit

/// What the user sees after an import attempt that did not simply add a book.
struct ImportAlert: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String

    /// One alert for a whole batch: failures take the title, duplicates alone get their own.
    static func make(failures: [String], duplicates: [String]) -> ImportAlert? {
        var lines = failures
        lines += duplicates.map { "\u{201C}\($0)\u{201D} is already in your library." }
        guard !lines.isEmpty else { return nil }
        return ImportAlert(title: failures.isEmpty ? duplicateTitle : failureTitle,
                           message: lines.joined(separator: "\n"))
    }

    static let failureTitle = "Couldn\u{2019}t Import"
    static let duplicateTitle = "Already in Your Library"

    /// Two messages for the same user become one: every line of both, each once, in order. A
    /// failure keeps the failure title; a locked-library notice keeps its own over a duplicate notice.
    func merged(with newer: ImportAlert) -> ImportAlert {
        var lines = message.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        for line in newer.message.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        where !lines.contains(line) { lines.append(line) }
        let title: String
        if self.title == Self.failureTitle || newer.title == Self.failureTitle { title = Self.failureTitle }
        else if self.title == newer.title { title = self.title }
        // Locked beside a duplicate notice: the lock is the reason nothing was added, so it names the alert.
        else if self.title == LibraryWriteAccess.readOnlyTitle || newer.title == LibraryWriteAccess.readOnlyTitle {
            title = LibraryWriteAccess.readOnlyTitle
        }
        else { title = Self.failureTitle }
        return ImportAlert(title: title, message: lines.joined(separator: "\n"))
    }
}

/// Handles bringing EPUBs into the app: from the document picker, and from the
/// system share sheet ("Copy to Cadence" in Messages / Mail / Files / Safari).
///
/// Imported files are copied into app storage so the library is stable even if
/// the original (a mail attachment, a temp inbox file) disappears.
@MainActor
@Observable
final class BookImporter {
    /// Persists the context. Injectable so a save failure can be exercised.
    typealias Persist = @MainActor (ModelContext) throws -> Void

    /// Set after an import that failed or hit a duplicate, so the UI can tell the user. Never assign
    /// a new message over an unacknowledged one; use `post(_:)`, which merges them. The UI sets this
    /// to nil when the user dismisses it.
    var alert: ImportAlert?
    /// Whether the library accepts new books (it does not while the stand-in store is active).
    let access: LibraryWriteAccess
    /// Pulses true briefly after a successful import to trigger UI feedback.
    var lastImportedBookID: UUID?
    /// Imports currently running; `isImporting` is true until the LAST one finishes.
    private(set) var activeImports = 0
    var isImporting: Bool { activeImports > 0 }

    private let booksDirectory: URL
    private let coversDirectory: URL
    private let inboxDirectories: [URL]
    private let persist: Persist
    /// Imports running right now, by content hash. The same file started twice at once adds one
    /// book, and the second caller gets the first one's outcome (its error too, if it fails).
    private var inFlight: [String: Task<Outcome, Error>] = [:]

    /// Where the system drops files handed to the app ("Open in", share sheet).
    static var defaultInboxDirectories: [URL] {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let bundleID = Bundle.main.bundleIdentifier ?? "Cadence"
        return [documents.appendingPathComponent("Inbox", isDirectory: true),
                FileManager.default.temporaryDirectory.appendingPathComponent("\(bundleID)-Inbox", isDirectory: true)]
    }

    init(booksDirectory: URL = .booksDirectory,
         coversDirectory: URL = .coversDirectory,
         inboxDirectories: [URL] = BookImporter.defaultInboxDirectories,
         persist: @escaping Persist = { try $0.save() },
         access: LibraryWriteAccess = LibraryWriteAccess()) {
        self.access = access
        self.booksDirectory = booksDirectory
        self.coversDirectory = coversDirectory
        self.inboxDirectories = inboxDirectories
        self.persist = persist
    }

    private enum Outcome {
        case imported(UUID)
        case duplicate(title: String)
    }

    /// Entry point for `onOpenURL`. Files arriving from share-in land in an
    /// Inbox or as security-scoped URLs; we handle both.
    func handleIncomingURL(_ url: URL, context: ModelContext) {
        Task { await importURLs([url], context: context) }
    }

    /// Shows `new` to the user. If an earlier message is still waiting to be dismissed, the two are
    /// merged into one, so concurrent batches can never hide each other's errors.
    func post(_ new: ImportAlert) {
        alert = alert.map { $0.merged(with: new) } ?? new
    }

    @MainActor
    func importURLs(_ urls: [URL], context: ModelContext) async {
        // The stand-in library is read-only: a book added now would vanish when the real library
        // opens. Say so, and leave the offered files exactly where they are.
        guard !access.isReadOnly else {
            post(ImportAlert(title: LibraryWriteAccess.readOnlyTitle, message: LibraryWriteAccess.readOnlyImportMessage))
            return
        }
        activeImports += 1
        defer { activeImports -= 1 }
        var failures: [String] = []
        var duplicates: [String] = []
        for url in urls {
            do {
                switch try await importOne(url, context: context) {
                case .imported(let id): lastImportedBookID = id
                case .duplicate(let title): duplicates.append(title)
                }
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                Log.library.error("Import of \(url.lastPathComponent, privacy: .public) failed: \(reason, privacy: .public)")
                failures.append("\u{201C}\(url.lastPathComponent)\u{201D}: \(reason)")
            }
            removeIfInInbox(url)
        }
        if let made = ImportAlert.make(failures: failures, duplicates: duplicates) { post(made) }
    }

    @MainActor
    private func importOne(_ url: URL, context: ModelContext) async throws -> Outcome {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

        // Hash the file first — if this exact EPUB is already in the library,
        // don't create a duplicate. Tell the user instead.
        let source = url
        let hash = try await Task.detached(priority: .userInitiated) {
            try EPUBHash.sha256(of: source)
        }.value
        if let existing = try existingBook(withHash: hash, context: context) {
            Log.library.notice("Skipped duplicate import — already in library")
            lastImportedBookID = existing.id
            return .duplicate(title: existing.title)
        }
        if let running = inFlight[hash] {
            Log.library.notice("Same file already importing — waiting for its outcome")
            switch try await running.value {
            case .imported(let id):
                lastImportedBookID = id
                let title = try existingBook(withHash: hash, context: context)?.title
                return .duplicate(title: title ?? url.deletingPathExtension().lastPathComponent)
            case .duplicate(let title):
                return .duplicate(title: title)
            }
        }
        let work = Task { @MainActor in
            try await self.importNew(from: source, hash: hash, context: context)
        }
        inFlight[hash] = work
        defer { inFlight[hash] = nil }
        return try await work.value
    }

    /// The part of an import that runs once per distinct file: parse, copy, cover, persist.
    @MainActor
    private func importNew(from url: URL, hash: String, context: ModelContext) async throws -> Outcome {
        let source = url
        // Parse off the main actor — this can be heavy for large books.
        let document = try await Task.detached(priority: .userInitiated) {
            try EPUBParser.parse(url: source)
        }.value

        // Copy the EPUB into app storage under a fresh id.
        let bookID = UUID()
        let storedName = "\(bookID.uuidString).epub"
        let dest = booksDirectory.appendingPathComponent(storedName)
        try FileManager.default.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: url, to: dest)

        // Persist a cover thumbnail if we found one. The book only claims a cover that was written.
        var coverName: String?
        var coverURL: URL?
        if let coverData = document.coverImageData {
            let name = "\(bookID.uuidString).img"
            let target = coversDirectory.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
                try coverData.write(to: target, options: .atomic)
                coverName = name
                coverURL = target
            } catch {
                Log.library.error("Cover write failed for \(storedName, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }

        // No ReadingProgress yet: a book that was never opened has none, and the first reading
        // session then starts from the Library Settings defaults (voice, rate, HD).
        let book = Book(
            id: bookID,
            title: document.title,
            author: document.author,
            storedFilename: storedName,
            coverFilename: coverName,
            chapterCount: document.chapters.count,
            contentHash: hash
        )
        context.insert(book)
        do {
            try persist(context)   // autosave: library is durable the instant a book lands
        } catch {
            // Nothing was saved: drop the pending insert and the files copied for it.
            context.rollback()
            remove(dest)
            if let coverURL { remove(coverURL) }
            throw error
        }
        return .imported(bookID)
    }

    // MARK: Files

    private func remove(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch {
            Log.library.error("Could not remove \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Files the system handed us live in an Inbox we own; once imported (or rejected) they are
    /// just disk usage. Anything outside an Inbox (the user's own Files) is never touched.
    private func removeIfInInbox(_ url: URL) {
        let file = url.resolvingSymlinksInPath().standardizedFileURL.path
        let inInbox = inboxDirectories.contains { dir in
            file.hasPrefix(dir.resolvingSymlinksInPath().standardizedFileURL.path + "/")
        }
        guard inInbox, FileManager.default.fileExists(atPath: url.path) else { return }
        remove(url)
    }

    /// Find an existing library book with the same content hash, if any.
    @MainActor
    private func existingBook(withHash hash: String, context: ModelContext) throws -> Book? {
        var descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.contentHash == hash })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}

/// Content-hash helper for import dedupe.
enum EPUBHash {
    /// SHA256 of a file, computed in a streaming fashion so large books don't
    /// balloon memory.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while case let chunk = handle.readData(ofLength: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().compactMap { String(format: "%02x", $0) }.joined()
    }
}
