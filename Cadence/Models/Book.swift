import Foundation
import SwiftData

/// A book in the user's library. Metadata is persisted; the heavy parsed
/// content (chapters, word tokens) is loaded on demand from the stored EPUB
/// file so the library stays lightweight.
@Model
final class Book {
    /// Stable identity, also used as the on-disk folder name for the copied EPUB.
    @Attribute(.unique) var id: UUID

    var title: String
    var author: String
    var addedAt: Date
    var lastOpenedAt: Date?

    /// Filename of the EPUB copied into the app's Books directory.
    /// Stored relative to `URL.booksDirectory` so the app stays container-relocatable.
    var storedFilename: String

    /// Filename of the extracted cover image inside the app's Covers directory,
    /// if one was found. Optional — we render a generated cover otherwise.
    var coverFilename: String?

    /// Total spine item count, cached for quick progress math without reparsing.
    var chapterCount: Int

    /// SHA256 of the source EPUB file, so importing the same book twice (from a
    /// different name or source) is detected and skipped. Optional for books
    /// added before this field existed.
    var contentHash: String?

    /// One-to-one reading progress. Cascade delete so removing a book cleans up.
    @Relationship(deleteRule: .cascade, inverse: \ReadingProgress.book)
    var progress: ReadingProgress?

    @Relationship(deleteRule: .cascade, inverse: \Bookmark.book)
    var bookmarks: [Bookmark] = []

    init(
        id: UUID = UUID(),
        title: String,
        author: String,
        storedFilename: String,
        coverFilename: String? = nil,
        chapterCount: Int = 0,
        contentHash: String? = nil
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.addedAt = .now
        self.storedFilename = storedFilename
        self.coverFilename = coverFilename
        self.chapterCount = chapterCount
        self.contentHash = contentHash
    }

    var storedURL: URL {
        URL.booksDirectory.appendingPathComponent(storedFilename)
    }

    var coverURL: URL? {
        coverFilename.map { URL.coversDirectory.appendingPathComponent($0) }
    }
}
