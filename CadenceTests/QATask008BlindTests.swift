import Testing
import Foundation
import SwiftData
import UniformTypeIdentifiers
@testable import Cadence

// Blind QA for TASK-008 (Worf). Written from the 12 ACs, not from the implementer's tests.
// Expected values are literals only.

// MARK: - C1: the store is never lost

/// OC-C1: store, -wal, -shm and the SwiftData support folder move together; nothing is deleted.
struct QAStoreRecoveryTests {

    private final class Box: @unchecked Sendable {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa-store-\(UUID().uuidString)", isDirectory: true)
        var storeURL: URL { root.appendingPathComponent("default.store") }
        var backupRoot: URL { root.appendingPathComponent("Store Backups", isDirectory: true) }
        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        var configuration: ModelConfiguration { ModelConfiguration(schema: schema, url: storeURL) }
        let suite = "qa-store-\(UUID().uuidString)"
        var defaults: UserDefaults { UserDefaults(suiteName: suite) ?? .standard }
        private let lock = NSLock()
        private var failuresLeft = 0

        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        deinit {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }

        func failNext(_ n: Int) { lock.lock(); failuresLeft = n; lock.unlock() }

        /// Throws `error` for the next `n` on-disk opens of the store, then behaves normally.
        func maker(error: NSError) -> PersistentStore.MakeContainer {
            let path = storeURL.path
            return { [self] schema, config in
                if config.url.path == path {
                    lock.lock(); let fail = failuresLeft > 0; if fail { failuresLeft -= 1 }; lock.unlock()
                    if fail { throw error }
                }
                return try ModelContainer(for: schema, configurations: config)
            }
        }

        func names(_ dir: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        }

        /// A real SwiftData store holding one book, kept open so -wal and -shm exist.
        func realStore(bookTitle: String) throws -> ModelContainer {
            let c = try ModelContainer(for: schema, configurations: configuration)
            let ctx = ModelContext(c)
            ctx.insert(Book(title: bookTitle, author: "A", storedFilename: "x.epub"))
            try ctx.save()
            return c
        }

        func titles(in container: ModelContainer) throws -> [String] {
            try ModelContext(container).fetch(FetchDescriptor<Book>()).map(\.title).sorted()
        }
    }

    private static let corrupt = NSError(domain: "NSSQLiteErrorDomain", code: 11)

    /// Red if: any of store, -wal, -shm or the .default_SUPPORT folder is left behind, deleted, or
    /// the moved store no longer opens with the book in it.
    @Test func aRealStoreMovesWithEverySidecarAndStaysReadable() throws {
        let box = try Box()
        let live = try box.realStore(bookTitle: "Precious")
        // SwiftData keeps external blobs in `.default_SUPPORT/_EXTERNAL_DATA` beside the store (observed in the
        // app's own container); plant that exact layout with a payload so a missed move is visible.
        let support = box.root.appendingPathComponent(".default_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("blob".utf8).write(to: support.appendingPathComponent("blob.bin"))
        let before = box.names(box.root)
        // The real SwiftData layout, discovered from disk, not assumed.
        #expect(before.contains("default.store"))
        #expect(before.contains("default.store-wal"))
        #expect(before.contains("default.store-shm"))
        #expect(before.contains(".default_SUPPORT"), "layout was: \(before)")

        box.failNext(1)
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            now: Date(timeIntervalSince1970: 1_800_000_000),
            makeContainer: box.maker(error: Self.corrupt),
            protectedDataAvailable: { true }, probe: { _ in .corrupt }, defaults: box.defaults).get()
        withExtendedLifetime(live) {}

        let folders = box.names(box.backupRoot)
        #expect(folders == ["20270115T080000Z"])
        let backup = box.backupRoot.appendingPathComponent(try #require(folders.first))
        let moved = box.names(backup)
        #expect(moved.contains("default.store"))
        #expect(moved.contains("default.store-wal"))
        #expect(moved.contains("default.store-shm"))
        #expect(moved.contains(".default_SUPPORT"), "support folder left behind: \(moved)")

        // The fresh store at the original path is empty; the moved copy still holds the book.
        #expect(try box.titles(in: opened.container) == [])
        let copy = try Box()
        for n in moved where !n.hasSuffix("_SUPPORT") {
            try FileManager.default.copyItem(at: backup.appendingPathComponent(n), to: copy.root.appendingPathComponent(n))
        }
        let recovered = try ModelContainer(for: copy.schema, configurations: copy.configuration)
        #expect(try copy.titles(in: recovered) == ["Precious"])
    }

    /// Red if: a locked device (protected data unavailable) moves anything, even on a "corruption" code.
    @Test func lockedDeviceNeverMovesAndDoesNotTouchBytes() throws {
        let box = try Box()
        try Data("old-store".utf8).write(to: box.storeURL)
        try Data("old-wal".utf8).write(to: box.root.appendingPathComponent("default.store-wal"))
        box.failNext(1)
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            makeContainer: box.maker(error: Self.corrupt),
            protectedDataAvailable: { false }, probe: { _ in .corrupt }, defaults: box.defaults).get()
        #expect(opened.notice?.kind == .deferred)
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path))
        #expect(try Data(contentsOf: box.storeURL) == Data("old-store".utf8))
        #expect(try Data(contentsOf: box.root.appendingPathComponent("default.store-wal")) == Data("old-wal".utf8))
    }

    /// Red if: a busy/locked SQLite file (code 5) or I/O error (10) is treated as corruption.
    @Test(arguments: [5, 6, 10, 13])
    func busyOrLockedFileNeverMoves(code: Int) throws {
        let box = try Box()
        try Data("old-store".utf8).write(to: box.storeURL)
        box.failNext(1)
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            makeContainer: box.maker(error: NSError(domain: "NSSQLiteErrorDomain", code: code)),
            protectedDataAvailable: { true }, probe: { _ in .unreadable }, defaults: box.defaults).get()
        #expect(opened.notice?.kind == .deferred)
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path))
        #expect(try Data(contentsOf: box.storeURL) == Data("old-store".utf8))
    }

    /// Red if: a missing store file triggers a move (nothing to move) or a backup folder.
    @Test func missingFileNeverCreatesABackup() throws {
        let box = try Box()
        box.failNext(1)
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            makeContainer: box.maker(error: NSError(domain: "x", code: 1)),
            protectedDataAvailable: { true }, probe: { _ in .missing }, defaults: box.defaults).get()
        #expect(opened.notice?.kind == .deferred)
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path))
    }

    /// Red if: the "third launch" counter is not reset by a successful open.
    /// Two sound-file failures, a success, two more failures must NOT move; the third consecutive one must.
    @Test func thirdLaunchCounterResetsAfterASuccessfulOpen() throws {
        let box = try Box()
        try Data("old-store".utf8).write(to: box.storeURL)
        let unknown = NSError(domain: "x", code: 1)
        func attempt(failing: Bool) throws -> PersistentStore.Opened {
            box.failNext(failing ? 1 : 0)
            // A success must not see the garbage file, so only the failing attempts use the planted bytes.
            return try PersistentStore.open(
                schema: box.schema, configuration: failing ? box.configuration : ModelConfiguration(schema: box.schema, isStoredInMemoryOnly: true),
                backupRoot: box.backupRoot, makeContainer: box.maker(error: unknown),
                protectedDataAvailable: { true }, probe: { _ in .sound }, defaults: box.defaults).get()
        }
        for _ in 0..<2 { #expect(try attempt(failing: true).notice?.kind == .deferred) }
        #expect(try attempt(failing: false).notice == nil)
        for _ in 0..<2 { #expect(try attempt(failing: true).notice?.kind == .deferred) }
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path), "moved before 3 consecutive failures")
        let third = try attempt(failing: true)
        if case .movedAside = third.notice?.kind {} else { Issue.record("third consecutive sound failure should move aside, got \(String(describing: third.notice?.kind))") }
    }

    /// Red if: two failures in the same second share a folder and the second overwrites the first.
    @Test func twoQuickFailuresKeepBothBackupsIntact() throws {
        let box = try Box()
        let same = Date(timeIntervalSince1970: 1_800_000_000)
        func fail(_ marker: String) throws {
            try Data(marker.utf8).write(to: box.storeURL)
            box.failNext(1)
            _ = try PersistentStore.open(
                schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot, now: same,
                makeContainer: box.maker(error: Self.corrupt),
                protectedDataAvailable: { true }, probe: { _ in .corrupt }, defaults: box.defaults).get()
            // remove the fresh store so the next plant is the only default.store
            for n in box.names(box.root) where n.hasPrefix("default.store") { try FileManager.default.removeItem(at: box.root.appendingPathComponent(n)) }
        }
        try fail("first-library")
        try fail("second-library")
        let folders = box.names(box.backupRoot)
        #expect(folders == ["20270115T080000Z", "20270115T080000Z-2"])
        let contents = try folders.map { try String(contentsOf: box.backupRoot.appendingPathComponent($0).appendingPathComponent("default.store"), encoding: .utf8) }
        #expect(contents == ["first-library", "second-library"])
    }

    /// Red if: the notice does not say where the old library went.
    @Test func noticeNamesTheBackupFolderAndSaysNothingWasDeleted() throws {
        let box = try Box()
        try Data("old".utf8).write(to: box.storeURL)
        box.failNext(1)
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            now: Date(timeIntervalSince1970: 1_800_000_000), makeContainer: box.maker(error: Self.corrupt),
            protectedDataAvailable: { true }, probe: { _ in .corrupt }, defaults: box.defaults).get()
        let message = try #require(opened.notice).message
        #expect(message.contains("Store Backups/20270115T080000Z"))
        #expect(message.contains("not deleted"))
    }

    /// Red if: the in-memory stand-in writes over, merges into, or deletes the real store when it reopens.
    /// Also pins WHAT HAPPENS to data created while the stand-in was active: it is discarded, not merged.
    @Test func inMemoryStandInNeverTouchesTheRealStoreAndItsOwnDataIsDiscarded() throws {
        let box = try Box()
        let live = try box.realStore(bookTitle: "Original")
        withExtendedLifetime(live) {}

        box.failNext(1)
        let standIn = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            makeContainer: box.maker(error: NSError(domain: "x", code: 1)),
            protectedDataAvailable: { false }, probe: { _ in .unreadable }, defaults: box.defaults).get()
        #expect(standIn.notice?.kind == .deferred)
        let ctx = ModelContext(standIn.container)
        ctx.insert(Book(title: "ImportedWhileLocked", author: "A", storedFilename: "y.epub"))
        try ctx.save()
        #expect(try box.titles(in: standIn.container) == ["ImportedWhileLocked"])

        let real = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            protectedDataAvailable: { true }, defaults: box.defaults).get()
        #expect(real.notice == nil)
        #expect(try box.titles(in: real.container) == ["Original"])
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path))
    }

    /// Red if: a failed move deletes or leaves a half-moved store.
    @Test func aFailedMoveLeavesEveryOriginalByteForByte() throws {
        let box = try Box()
        for (n, s) in [("default.store", "a"), ("default.store-wal", "b"), ("default.store-shm", "c")] {
            try Data(s.utf8).write(to: box.root.appendingPathComponent(n))
        }
        box.failNext(1)
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            makeContainer: box.maker(error: Self.corrupt),
            protectedDataAvailable: { true }, probe: { _ in .corrupt }, defaults: box.defaults,
            moveItem: { from, to in
                if from.lastPathComponent == "default.store-shm" { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.moveItem(at: from, to: to)
            }).get()
        #expect(opened.notice?.kind == .temporary)
        #expect(try String(contentsOf: box.storeURL, encoding: .utf8) == "a")
        #expect(try String(contentsOf: box.root.appendingPathComponent("default.store-wal"), encoding: .utf8) == "b")
        #expect(try String(contentsOf: box.root.appendingPathComponent("default.store-shm"), encoding: .utf8) == "c")
    }
}

// MARK: - Import

@Suite(.serialized) @MainActor
struct QAImportTests {

    private struct SaveFailed: Error {}

    @MainActor private final class Env {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa-import-\(UUID().uuidString)")
        var books: URL { root.appendingPathComponent("Books") }
        var covers: URL { root.appendingPathComponent("Covers") }
        var inbox: URL { root.appendingPathComponent("Inbox") }
        var files: URL { root.appendingPathComponent("Files") }
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        init() throws {
            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            for d in [books, covers, inbox, files] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func importer(covers: URL? = nil, persist: @escaping BookImporter.Persist = { try $0.save() }) -> BookImporter {
            BookImporter(booksDirectory: books, coversDirectory: covers ?? self.covers, inboxDirectories: [inbox], persist: persist)
        }
        @discardableResult func write(_ data: Data, _ name: String, in dir: URL? = nil) throws -> URL {
            let u = (dir ?? files).appendingPathComponent(name); try data.write(to: u); return u
        }
        func count(_ dir: URL) -> Int { (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? -1 }
        func bookCount() throws -> Int { try context.fetchCount(FetchDescriptor<Book>()) }
    }

    private static let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4])

    /// Red if: a bad file imports silently, adds a book, or leaves a file in Books/Covers.
    @Test(arguments: [
        ("zero.epub", Data()),
        ("notzip.epub", Data("this is plain text, not a zip".utf8)),
        ("story.txt", Data("Once upon a time".utf8)),
        ("corrupt.epub", TestEPUBBuilder.storedZip([("hello.txt", Data("no container".utf8))])),
    ])
    func badFilesProduceAnErrorAndAddNothing(name: String, bytes: Data) async throws {
        let env = try Env()
        let url = try env.write(bytes, name)
        let importer = env.importer()
        await importer.importURLs([url], context: env.context)
        let alert = try #require(importer.alert, "no error shown for \(name)")
        #expect(alert.title == "Couldn\u{2019}t Import")
        #expect(alert.message.contains(name))
        #expect(try env.bookCount() == 0)
        #expect(env.count(env.books) == 0)
        #expect(env.count(env.covers) == 0)
        #expect(importer.isImporting == false)
        #expect(FileManager.default.fileExists(atPath: url.path), "a file outside the Inbox must never be deleted")
    }

    /// Red if: a duplicate adds a second book/file or is silent.
    @Test func duplicateIsSurfacedAndAddsNothing() async throws {
        let env = try Env()
        let url = try env.write(TestEPUBBuilder.epub(title: "Dup"), "dup.epub")
        let importer = env.importer()
        await importer.importURLs([url], context: env.context)
        #expect(importer.alert == nil)
        #expect(try env.bookCount() == 1)
        await importer.importURLs([url], context: env.context)
        #expect(importer.alert?.title == "Already in Your Library")
        #expect(importer.alert?.message.contains("Dup") == true)
        #expect(try env.bookCount() == 1)
        #expect(env.count(env.books) == 1)
    }

    /// Red if: the same file started twice at once yields two books, or busy state is shared wrongly.
    @Test func sameFileImportedConcurrentlyAddsOneBook() async throws {
        let env = try Env()
        let url = try env.write(TestEPUBBuilder.epub(title: "Twin"), "twin.epub")
        let importer = env.importer()
        let a = Task { await importer.importURLs([url], context: env.context) }
        let b = Task { await importer.importURLs([url], context: env.context) }
        await a.value
        await b.value
        #expect(try env.bookCount() == 1)
        #expect(env.count(env.books) == 1)
        #expect(importer.isImporting == false)
    }

    /// Red if: busy state drops to false while one of two overlapping imports is still running.
    @Test func busyStateStaysTrueUntilTheLastImportFinishes() async throws {
        let env = try Env()
        let a = try env.write(TestEPUBBuilder.epub(title: "Alpha", body: "Alpha body words here."), "a.epub")
        let b = try env.write(TestEPUBBuilder.epub(title: "Beta", body: "Beta body words are different."), "b.epub")
        let importer = env.importer()
        let first = Task { await importer.importURLs([a], context: env.context) }
        let second = Task { await importer.importURLs([b], context: env.context) }
        await Task.yield()
        #expect(importer.isImporting == true)
        await first.value
        await second.value
        #expect(importer.isImporting == false)
        #expect(try env.bookCount() == 2)
    }

    /// Red if: two simultaneous failures leave only the later error visible (the first is lost).
    @Test func twoSimultaneousFailuresBothReachTheUser() async throws {
        let env = try Env()
        let a = try env.write(Data("junk one".utf8), "one.epub")
        let b = try env.write(Data("junk two".utf8), "two.epub")
        let importer = env.importer()
        let x = Task { await importer.importURLs([a], context: env.context) }
        let y = Task { await importer.importURLs([b], context: env.context) }
        await x.value
        await y.value
        let message = importer.alert?.message ?? ""
        #expect(message.contains("one.epub") && message.contains("two.epub"), "alert was: \(message)")
    }

    /// Red if: a failed save leaves the copied EPUB or cover behind, or a book row.
    @Test func saveFailureLeavesNoOrphanFilesAndNoBook() async throws {
        let env = try Env()
        let url = try env.write(TestEPUBBuilder.epub(title: "Doomed", cover: Self.png), "doomed.epub")
        let importer = env.importer(persist: { _ in throw SaveFailed() })
        await importer.importURLs([url], context: env.context)
        #expect(importer.alert?.title == "Couldn\u{2019}t Import")
        #expect(env.count(env.books) == 0)
        #expect(env.count(env.covers) == 0)
        #expect(try env.bookCount() == 0)
    }

    /// Red if: coverFilename is set although the cover could not be written.
    @Test func coverNameIsOnlySetWhenTheWriteSucceeds() async throws {
        let env = try Env()
        let blocker = try env.write(Data("i am a file".utf8), "not-a-dir")
        let bad = blocker.appendingPathComponent("Covers")   // parent is a regular file: cannot be created
        let url = try env.write(TestEPUBBuilder.epub(title: "Coverless", cover: Self.png), "c.epub")
        let importer = env.importer(covers: bad)
        await importer.importURLs([url], context: env.context)
        let book = try #require(try env.context.fetch(FetchDescriptor<Book>()).first)
        #expect(book.coverFilename == nil)

        let env2 = try Env()
        let url2 = try env2.write(TestEPUBBuilder.epub(title: "Covered", cover: Self.png), "c2.epub")
        await env2.importer().importURLs([url2], context: env2.context)
        let book2 = try #require(try env2.context.fetch(FetchDescriptor<Book>()).first)
        let name = try #require(book2.coverFilename)
        #expect(FileManager.default.fileExists(atPath: env2.covers.appendingPathComponent(name).path))
    }

    /// Red if: an imported Inbox file is kept, or a file outside the Inbox is deleted.
    @Test func inboxFileIsRemovedAfterImportButFilesAppFileIsKept() async throws {
        let env = try Env()
        let inboxFile = try env.write(TestEPUBBuilder.epub(title: "Shared"), "shared.epub", in: env.inbox)
        let keep = try env.write(TestEPUBBuilder.epub(title: "Kept", body: "Different kept body text."), "kept.epub")
        let importer = env.importer()
        await importer.importURLs([inboxFile, keep], context: env.context)
        #expect(!FileManager.default.fileExists(atPath: inboxFile.path))
        #expect(FileManager.default.fileExists(atPath: keep.path))
        #expect(try env.bookCount() == 2)
    }

    /// Red if: .txt is offered by the picker or declared in Info.plist.
    @Test func plainTextIsGoneFromPickerAndInfoPlist() throws {
        #expect(RootView.importContentTypes.map(\.identifier) == ["org.idpf.epub-container"])
        let types = (Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? [])
            .flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        #expect(!types.contains("public.plain-text"))
        #expect(types.contains("org.idpf.epub-container"))
    }
}

// MARK: - Reading position, defaults, cover colour

@Suite(.serialized) @MainActor
struct QAReaderTests {

    /// Red if: the clamp lets a bad index through, or changes an in-range one.
    @Test(arguments: [(-5, 10, 0), (0, 10, 0), (9, 10, 9), (10, 10, 9), (999_999, 10, 9), (5, 0, 0), (5, 1, 0)])
    func clampedWordIndex(index: Int, count: Int, expected: Int) {
        #expect(ReadingPosition.clampedWordIndex(index, wordCount: count) == expected)
    }

    /// Red if: the last word of the last chapter is not exactly 100%, or it overshoots 1.
    @Test func finishedBookIsExactlyOneHundredPercent() {
        #expect(ReadingPosition.fraction(chapterIndex: 2, chapterCount: 3, wordIndex: 49, wordCount: 50) == 1.0)
        #expect(ReadingPosition.fraction(chapterIndex: 2, chapterCount: 3, wordIndex: 5000, wordCount: 50) == 1.0)
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 3, wordIndex: 0, wordCount: 50) == 0.0)
        #expect(ReadingPosition.fraction(chapterIndex: 0, chapterCount: 0, wordIndex: 0, wordCount: 0) == 0.0)
    }

    /// Red if: the cover colour changes between processes (hash seeding). Literals computed with an external
    /// FNV-1a 64-bit implementation (python), not with this one.
    @Test func coverColourIsAFixedFunctionOfTheTitle() {
        #expect(GeneratedCover.hue(for: "Moby Dick") == 17.0 / 360)
        #expect(GeneratedCover.hue(for: "Emma") == 269.0 / 360)
        #expect(GeneratedCover.hue(for: "") == 77.0 / 360)
    }

    private final class Env {
        let container: ModelContainer
        let context: ModelContext
        let book: Book
        let epub: URL
        let savedKeys: [String: Any?]
        static let keys = ["defaultSpeechRate", "defaultVoiceGender", "preferHDVoice"]

        init(progress: ReadingProgress?) throws {
            savedKeys = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
            let samples = try #require(Bundle.main.url(forResource: "SampleBooks", withExtension: nil))
            let source = try #require(try FileManager.default.contentsOfDirectory(at: samples, includingPropertiesForKeys: [.fileSizeKey])
                .filter { $0.pathExtension.lowercased() == "epub" }
                .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }.first)
            try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
            let name = "qa008-\(UUID().uuidString).epub"
            epub = URL.booksDirectory.appendingPathComponent(name)
            try FileManager.default.copyItem(at: source, to: epub)
            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            context = ModelContext(container)
            book = Book(title: "QA", author: "QA", storedFilename: name)
            context.insert(book)
            if let progress { progress.book = book; book.progress = progress; context.insert(progress) }
        }
        deinit {
            try? FileManager.default.removeItem(at: epub)
            for (k, v) in savedKeys { if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) } }
        }
    }

    /// Red if: Library Settings defaults are ignored for a never-opened book, or overwrite an opened book's own settings.
    @Test func libraryDefaultsApplyToNewBooksAndNeverOverwriteExistingOnes() throws {
        UserDefaults.standard.set(1.75, forKey: "defaultSpeechRate")
        UserDefaults.standard.set("male", forKey: "defaultVoiceGender")
        UserDefaults.standard.set(false, forKey: "preferHDVoice")
        let fresh = try Env(progress: nil)
        let library = LibraryStore()
        let s1 = ReadingSession(book: fresh.book, context: fresh.context, library: library)
        #expect(s1.speechRate == 1.75)
        #expect(s1.voiceGender == .male)
        #expect(s1.usesHDVoice == false)

        UserDefaults.standard.set(true, forKey: "preferHDVoice")
        let opened = try Env(progress: ReadingProgress(speechRate: 0.5, voiceGender: "female", usesHDVoice: false))
        let s2 = ReadingSession(book: opened.book, context: opened.context, library: LibraryStore())
        #expect(s2.speechRate == 0.5)
        #expect(s2.voiceGender == .female)
        #expect(s2.usesHDVoice == false)
    }

    /// Red if: a saved word index past the chapter end survives load (the chapter would be skipped),
    /// or reaching the final word of the final chapter does not save 100%.
    @Test func restoredIndexIsClampedAndTheLastWordSaves100Percent() async throws {
        let env = try Env(progress: ReadingProgress(chapterIndex: 0, wordIndex: 9_999_999))
        let session = ReadingSession(book: env.book, context: env.context, library: LibraryStore())
        await session.load()
        let words = try #require(session.currentChapter?.words.count)
        #expect(session.highlightedTokenIndex == words - 1)

        session.goToChapter(session.chapterCount - 1)
        session.seekToWord(Int.max)
        #expect(env.book.progress?.fractionComplete == 1.0)
        session.stopAudio()
    }

    /// Red if: leaving the active scene does not write the position (called by ReaderContainerView on phase change).
    @Test func savingOnBackgroundWritesTheCurrentPosition() async throws {
        let env = try Env(progress: nil)
        let session = ReadingSession(book: env.book, context: env.context, library: LibraryStore())
        await session.load()
        session.highlightedTokenIndex = 7
        session.saveProgress(throttled: false)
        #expect(env.book.progress?.wordIndex == 7)
        session.highlightedTokenIndex = 11
        session.saveProgress(throttled: true)   // within 1s of the last write: coalesced
        #expect(env.book.progress?.wordIndex == 7)
        session.saveProgress(throttled: false)  // what scenePhase != .active calls
        #expect(env.book.progress?.wordIndex == 11)
        session.stopAudio()
    }
}
