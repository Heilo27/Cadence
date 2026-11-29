import Testing
import UIKit
import Foundation
import SwiftData
@testable import Cadence

// Fixes for the TASK-008 QA defects. Bug fixes: each test below was written from Worf's report or from
// Friday's decision (read-only stand-in), not from the implementation.

// MARK: - Store backup: the support folder is named from the store file

struct StoreSupportFolderTests {
    /// Names observed from a real SwiftData container holding an externally stored blob
    /// (default.store, my.library.sqlite and Noext were each opened and the folder listed on disk).
    @Test func supportFolderIsNamedFromTheStoreFileMinusItsExtension() {
        let dir = URL(fileURLWithPath: "/tmp/x", isDirectory: true)
        func names(_ file: String) -> [String] {
            PersistentStore.storeFiles(for: dir.appendingPathComponent(file)).map(\.lastPathComponent)
        }
        #expect(names("default.store") == ["default.store", "default.store-wal", "default.store-shm", ".default_SUPPORT"])
        #expect(names("my.library.sqlite") == ["my.library.sqlite", "my.library.sqlite-wal", "my.library.sqlite-shm", ".my.library_SUPPORT"])
        #expect(names("Noext") == ["Noext", "Noext-wal", "Noext-shm", ".Noext_SUPPORT"])
    }

    /// Red if the support folder is derived from a hard-coded name instead of the store URL: a store with
    /// another file name must carry ITS support folder, and a folder belonging to a different store stays put.
    @Test func aDifferentlyNamedStoreMovesItsOwnSupportFolderOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("t008-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "t008-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        let storeURL = root.appendingPathComponent("Shelf.sqlite")
        let config = ModelConfiguration(schema: schema, url: storeURL)
        let live = try ModelContainer(for: schema, configurations: config)
        let ctx = ModelContext(live)
        ctx.insert(Book(title: "Kept", author: "A", storedFilename: "x.epub"))
        try ctx.save()
        let fm = FileManager.default
        let own = root.appendingPathComponent(".Shelf_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
        let other = root.appendingPathComponent(".default_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
        for d in [own, other] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            try Data("blob".utf8).write(to: d.appendingPathComponent("blob.bin"))
        }

        let corrupt = NSError(domain: "NSSQLiteErrorDomain", code: 11)
        final class Once: @unchecked Sendable { private let l = NSLock(); private var done = false
            func first() -> Bool { l.lock(); defer { l.unlock() }; let f = !done; done = true; return f } }
        let once = Once()
        let path = storeURL.path
        let opened = try PersistentStore.open(
            schema: schema, configuration: config, backupRoot: root.appendingPathComponent("Backups", isDirectory: true),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            makeContainer: { s, c in
                if c.url.path == path, once.first() { throw corrupt }
                return try ModelContainer(for: s, configurations: c)
            },
            protectedDataAvailable: { true }, probe: { _ in .corrupt },
            defaults: UserDefaults(suiteName: suite) ?? .standard).get()
        withExtendedLifetime((live, opened)) {}

        let backups = root.appendingPathComponent("Backups", isDirectory: true)
        let folder = try #require(try fm.contentsOfDirectory(atPath: backups.path).first)
        let moved = try fm.contentsOfDirectory(atPath: backups.appendingPathComponent(folder).path).sorted()
        #expect(moved.contains(".Shelf_SUPPORT"), "own support folder must move with the store: \(moved)")
        #expect(!moved.contains(".default_SUPPORT"), "another store's folder must not be taken")
        #expect(fm.fileExists(atPath: root.appendingPathComponent(".default_SUPPORT/_EXTERNAL_DATA/blob.bin").path),
                "the other store's folder is untouched")
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(".Shelf_SUPPORT").path), "no support folder left behind")
    }
}

// MARK: - Import messages are never lost

@Suite(.serialized) @MainActor
struct ImportMessageTests {
    @MainActor private final class Sandbox {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("t008imp-\(UUID().uuidString)")
        var books: URL { root.appendingPathComponent("Books") }
        var covers: URL { root.appendingPathComponent("Covers") }
        var inbox: URL { root.appendingPathComponent("Inbox") }
        var elsewhere: URL { root.appendingPathComponent("Files") }
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        let access: LibraryWriteAccess

        init(readOnly: Bool = false) throws {
            access = LibraryWriteAccess(isReadOnly: readOnly)
            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            for d in [books, covers, inbox, elsewhere] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func importer() -> BookImporter {
            BookImporter(booksDirectory: books, coversDirectory: covers, inboxDirectories: [inbox], access: access)
        }
        @discardableResult func write(_ data: Data, named name: String, in dir: URL) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }
        func count(_ dir: URL) -> Int { (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? -1 }
        func bookCount() throws -> Int { try context.fetchCount(FetchDescriptor<Book>()) }
    }

    private let junk = Data("not an epub".utf8)

    @Test func aSecondFailureBeforeTheFirstIsDismissedIsAddedNotOverwritten() async throws {
        let box = try Sandbox()
        let importer = box.importer()
        let a = try box.write(junk, named: "first.epub", in: box.elsewhere)
        let b = try box.write(junk, named: "second.epub", in: box.elsewhere)

        await importer.importURLs([a], context: box.context)
        await importer.importURLs([b], context: box.context)

        let alert = try #require(importer.alert)
        #expect(alert.title == "Couldn\u{2019}t Import")
        #expect(alert.message.contains("first.epub"))
        #expect(alert.message.contains("second.epub"))
    }

    @Test func afterTheUserDismissesItAFreshFailureStartsAFreshMessage() async throws {
        let box = try Sandbox()
        let importer = box.importer()
        let a = try box.write(junk, named: "first.epub", in: box.elsewhere)
        let b = try box.write(junk, named: "second.epub", in: box.elsewhere)

        await importer.importURLs([a], context: box.context)
        importer.alert = nil      // what RootView does when the user taps OK
        await importer.importURLs([b], context: box.context)

        let alert = try #require(importer.alert)
        #expect(alert.message.contains("second.epub"))
        #expect(!alert.message.contains("first.epub"), "a dismissed message must not come back")
    }

    @Test func aFailureAndALaterDuplicateAreBothShownUnderTheFailureTitle() async throws {
        let box = try Sandbox()
        let importer = box.importer()
        let good = try box.write(TestEPUBBuilder.epub(title: "Dup Book"), named: "good.epub", in: box.elsewhere)
        let bad = try box.write(junk, named: "bad.epub", in: box.elsewhere)

        await importer.importURLs([good], context: box.context)
        #expect(importer.alert == nil)
        await importer.importURLs([bad], context: box.context)
        await importer.importURLs([good], context: box.context)       // the duplicate arrives last

        let alert = try #require(importer.alert)
        #expect(alert.title == "Couldn\u{2019}t Import")
        #expect(alert.message.contains("bad.epub"))
        #expect(alert.message.contains("is already in your library"))
        #expect(try box.bookCount() == 1)
    }

    @Test func theSameMessageTwiceIsShownOnce() async throws {
        let box = try Sandbox()
        let importer = box.importer()
        let bad = try box.write(junk, named: "same.epub", in: box.elsewhere)
        await importer.importURLs([bad], context: box.context)
        let once = try #require(importer.alert).message
        await importer.importURLs([bad], context: box.context)
        #expect(importer.alert?.message == once)
    }

    // MARK: read-only stand-in, both ways

    @Test func readOnlyLibraryRefusesImportsExplainsWhyAndLeavesTheFileAlone() async throws {
        let box = try Sandbox(readOnly: true)
        let importer = box.importer()
        let inboxFile = try box.write(TestEPUBBuilder.epub(title: "Locked Out"), named: "arrived.epub", in: box.inbox)

        await importer.importURLs([inboxFile], context: box.context)

        let alert = try #require(importer.alert, "the user must be told why nothing was added")
        #expect(alert.title == "Library Locked")
        #expect(alert.message == "Your library is still locked. Unlock your iPhone to add books.")
        #expect(try box.bookCount() == 0)
        #expect(box.count(box.books) == 0, "nothing may be copied into app storage")
        #expect(FileManager.default.fileExists(atPath: inboxFile.path), "the offered file must not be deleted")
        #expect(!importer.isImporting)
        #expect(importer.lastImportedBookID == nil)

        // Offered again (say, two files shared in a row): still one message, not a pile.
        await importer.importURLs([inboxFile], context: box.context)
        #expect(importer.alert?.message == "Your library is still locked. Unlock your iPhone to add books.")
    }

    @Test func whenTheRealLibraryOpensImportsWorkAgain() async throws {
        let box = try Sandbox(readOnly: true)
        let importer = box.importer()
        let inboxFile = try box.write(TestEPUBBuilder.epub(title: "Back To Normal"), named: "arrived.epub", in: box.inbox)

        await importer.importURLs([inboxFile], context: box.context)
        #expect(try box.bookCount() == 0)

        box.access.setReadOnly(false)          // what CadenceApp does when the real store reopens
        importer.alert = nil
        await importer.importURLs([inboxFile], context: box.context)

        #expect(importer.alert == nil, "a successful import raises no alert")
        #expect(try box.bookCount() == 1)
        #expect(box.count(box.books) == 1)
        #expect(!FileManager.default.fileExists(atPath: inboxFile.path), "a handled Inbox file is cleaned up as before")
    }

    // MARK: cover decode end to end

    @Test func anImportedCoverDecodesToTheLibraryThumbnailAndIsCached() async throws {
        let box = try Sandbox()
        let importer = box.importer()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1350),
                                               format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let png = try #require(renderer.image { c in UIColor.blue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 900, height: 1350)) }.pngData())
        let epub = try box.write(TestEPUBBuilder.epub(title: "With Cover", cover: png), named: "cover.epub", in: box.elsewhere)

        await importer.importURLs([epub], context: box.context)
        let book = try #require(try box.context.fetch(FetchDescriptor<Book>()).first)
        let coverName = try #require(book.coverFilename, "an EPUB with a cover must record one")
        let coverURL = box.covers.appendingPathComponent(coverName)
        #expect(FileManager.default.fileExists(atPath: coverURL.path))
        let loader = CoverImageLoader(maxPixel: 300)

        #expect(loader.cached(for: coverURL) == nil)
        let image = try #require(await loader.load(url: coverURL))
        #expect(max(image.size.width * image.scale, image.size.height * image.scale) <= 300)
        #expect(loader.cached(for: coverURL) === image)
        loader.evict(coverURL)
        #expect(loader.cached(for: coverURL) == nil)
    }
}

// MARK: - Reader while the library is read-only

@Suite(.serialized) @MainActor
struct ReaderReadOnlyTests {
    private func makeSession(readOnly: Bool) async throws -> (ReadingSession, Book, ModelContext, LibraryWriteAccess, () -> Void) {
        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let body = (1...40).map { "word\($0)" }.joined(separator: " ")
        let name = "ro-\(UUID().uuidString).epub"
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let file = URL.booksDirectory.appendingPathComponent(name)
        try TestEPUBBuilder.epub(title: "RO", body: body).write(to: file)
        let book = Book(title: "RO", author: "A", storedFilename: name)
        context.insert(book)
        try context.save()
        let access = LibraryWriteAccess(isReadOnly: readOnly)
        let session = ReadingSession(book: book, context: context, library: LibraryStore(access: access), appleEngine: QuietAudio.appleEngine())
        await session.load()
        return (session, book, context, access, { try? FileManager.default.removeItem(at: file); withExtendedLifetime(container) {} })
    }

    @Test func readOnlyReaderSavesNothingAndSaysSo() async throws {
        let (session, book, context, _, cleanup) = try await makeSession(readOnly: true)
        defer { cleanup() }
        let openedAt = book.lastOpenedAt

        session.noteSilentScroll(toWord: 12)
        session.saveProgress(throttled: false)
        session.saveProgress(throttled: true)

        #expect(session.highlightedTokenIndex == 12, "reading itself still works")
        #expect(book.progress == nil, "no progress record may be created while read-only")
        #expect(!context.hasChanges, "no pending write may be left in the stand-in")
        #expect(book.lastOpenedAt == openedAt)
        #expect(book.chapterCount == 0)
        #expect(session.isReadOnly)
        #expect(session.readOnlyNotice == "Your library is still locked, so your place isn\u{2019}t being saved. Unlock your iPhone and Cadence will save again.")
    }

    @Test func whenTheRealLibraryOpensTheReaderSavesAgainAndTheNoticeGoes() async throws {
        let (session, book, context, access, cleanup) = try await makeSession(readOnly: true)
        defer { cleanup() }
        session.noteSilentScroll(toWord: 5)
        #expect(book.progress == nil)

        access.setReadOnly(false)
        #expect(!session.isReadOnly)
        #expect(session.readOnlyNotice == nil)

        session.noteSilentScroll(toWord: 12)
        #expect(book.progress?.wordIndex == 12)
        #expect(!context.hasChanges, "the position is saved, not left pending")
    }

    @Test func aReaderOpenedOnTheRealLibraryNeverShowsTheNotice() async throws {
        let (session, book, _, _, cleanup) = try await makeSession(readOnly: false)
        defer { cleanup() }
        #expect(session.readOnlyNotice == nil)
        #expect(book.chapterCount > 0)
        #expect(book.lastOpenedAt != nil)
    }
}

// MARK: - Deletions wait for a yes

struct PendingConfirmationTests {
    /// The shape both delete dialogs use (remove a book, delete the HD voice): asking changes nothing,
    /// only `confirm()` hands back the thing to delete, and only once.
    @Test func nothingIsDeletedUntilConfirmedAndOnlyOnce() {
        var deleted: [String] = []
        var pending = PendingConfirmation<String>()

        pending.request("Moby-Dick")
        #expect(pending.isPending)
        #expect(deleted.isEmpty, "requesting is not deleting")

        if let item = pending.confirm() { deleted.append(item) }
        #expect(deleted == ["Moby-Dick"])
        #expect(!pending.isPending)

        if let item = pending.confirm() { deleted.append(item) }     // a second tap, or a dialog re-firing
        #expect(deleted == ["Moby-Dick"], "a confirmation is single-use")
    }

    @Test func cancelForgetsTheRequest() {
        var deleted = 0
        var pending = PendingConfirmation<Int>()
        pending.request(7)
        pending.cancel()
        if pending.confirm() != nil { deleted += 1 }
        #expect(deleted == 0)
        #expect(!pending.isPending)
    }

    @Test func confirmWithNothingRequestedDeletesNothing() {
        var pending = PendingConfirmation<Void>()
        #expect(pending.confirm() == nil)
        pending.request(())
        #expect(pending.isPending)
        #expect(pending.confirm() != nil)
        #expect(pending.confirm() == nil)
    }

    @Test func aNewRequestReplacesAnUnansweredOne() {
        var pending = PendingConfirmation<String>()
        pending.request("A")
        pending.request("B")
        #expect(pending.confirm() == "B")
        #expect(pending.confirm() == nil)
    }
}

// MARK: - Paragraph cache follows the chapter

@MainActor
struct ParagraphCacheInvalidationTests {
    private func firstChapter(body: String) throws -> Chapter {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("pc-\(UUID().uuidString).epub")
        try TestEPUBBuilder.epub(title: "P", body: body).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        return try #require(EPUBParser.parse(url: src).chapters.first)
    }

    @Test func changingChapterReplacesTheCachedParagraphs() throws {
        let a = try firstChapter(body: "Alpha one two.")
        let b = try firstChapter(body: "Bravo three four five six.")
        let cache = ParagraphCache()

        let forA = cache.paragraphs(for: a).map(\.text)
        let forB = cache.paragraphs(for: b).map(\.text)

        #expect(forA == HighlightedTextView.paragraphs(for: a).map(\.text))
        #expect(forB == HighlightedTextView.paragraphs(for: b).map(\.text))
        #expect(forA != forB, "the new chapter must not be served the old chapter's paragraphs")
        #expect(forB.joined().contains("Bravo"))
        #expect(!forB.joined().contains("Alpha"))
        #expect(cache.splitCount == 2)
    }

    @Test func goingBackToAnEarlierChapterSplitsItAgainNotStale() throws {
        let a = try firstChapter(body: "Alpha one two.")
        let b = try firstChapter(body: "Bravo three four.")
        let cache = ParagraphCache()
        _ = cache.paragraphs(for: a)
        _ = cache.paragraphs(for: b)
        let back = cache.paragraphs(for: a).map(\.text)
        #expect(back.joined().contains("Alpha"))
        #expect(!back.joined().contains("Bravo"))
        #expect(cache.splitCount == 3)
        _ = cache.paragraphs(for: a)
        #expect(cache.splitCount == 3, "staying on a chapter must not split again")
    }
}

// MARK: - Cover loader edges

@MainActor
struct CoverLoaderEdgeTests {
    private func writePNG(_ side: Int) throws -> URL {
        let r = UIGraphicsImageRenderer(size: CGSize(width: side, height: side),
                                        format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cl-\(UUID().uuidString).png")
        try #require(r.image { c in UIColor.green.setFill(); c.fill(CGRect(x: 0, y: 0, width: side, height: side)) }.pngData()).write(to: url)
        return url
    }

    @Test func aFailedDecodeIsNotCachedSoALaterGoodFileLoads() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let loader = CoverImageLoader()
        #expect(await loader.load(url: url) == nil)
        #expect(loader.cached(for: url) == nil)

        let real = try writePNG(30)
        defer { try? FileManager.default.removeItem(at: real) }
        try FileManager.default.copyItem(at: real, to: url)
        #expect(await loader.load(url: url) != nil, "a miss must not poison the cache")
    }

    @Test func eachCoverIsCachedByItsOwnPathAndEvictionIsPerCover() async throws {
        let one = try writePNG(20), two = try writePNG(40)
        defer { for u in [one, two] { try? FileManager.default.removeItem(at: u) } }
        let loader = CoverImageLoader()
        let imgOne = try #require(await loader.load(url: one))
        let imgTwo = try #require(await loader.load(url: two))
        #expect(imgOne !== imgTwo)
        loader.evict(one)
        #expect(loader.cached(for: one) == nil)
        #expect(loader.cached(for: two) === imgTwo)
    }

    @Test func theLoaderPassesItsThumbnailSizeToTheDecoder() async throws {
        let url = try writePNG(10)
        defer { try? FileManager.default.removeItem(at: url) }
        final class Seen: @unchecked Sendable { var size = 0 }
        let seen = Seen()
        let loader = CoverImageLoader(maxPixel: 321, decode: { u, size in seen.size = size; return CoverImageLoader.downsample(u, maxPixel: size) })
        _ = await loader.load(url: url)
        #expect(seen.size == 321)
    }
}
