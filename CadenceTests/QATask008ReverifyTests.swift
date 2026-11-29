import Testing
import Foundation
import SwiftData
@testable import Cadence

// Worf's adversarial re-verify of the TASK-008 fixes (4bb2201..18bc74d). Expected values are literals or
// facts read back from disk / a fresh container; none come from the implementation's own expressions.

// MARK: - Support folder, against a REAL SwiftData store with a REAL externally stored blob

@Model
final class QAShelfItem {
    var title: String
    @Attribute(.externalStorage) var blob: Data
    init(title: String, blob: Data) { self.title = title; self.blob = blob }
}

@MainActor
struct QASupportFolderReverify {
    private static let blobSize = 400_000   // well past SwiftData's inline limit, so it goes external

    private func blob(_ seed: UInt8) -> Data { Data((0..<Self.blobSize).map { UInt8(truncatingIfNeeded: $0 &+ Int(seed)) }) }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// All regular files under `dir`, as relative paths with sizes.
    private func tree(_ dir: URL) -> [String: Int] {
        var out: [String: Int] = [:]
        let base = dir.resolvingSymlinksInPath().path
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return out }
        for case let u as URL in e {
            let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if v?.isRegularFile == true { out[String(u.resolvingSymlinksInPath().path.dropFirst(base.count))] = v?.fileSize ?? -1 }
        }
        return out
    }

    /// SQLite may checkpoint and truncate the -wal when the last connection closes; its size is not a moved-or-lost signal.
    private func sansWalSize(_ t: [String: Int]) -> [String: Int] {
        var o = t; for k in o.keys where k.hasSuffix("-wal") { o[k] = 0 }; return o
    }

    private func populate(_ url: URL, titles: [String]) throws {
        let schema = Schema([QAShelfItem.self])
        let c = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let ctx = ModelContext(c)
        for (i, t) in titles.enumerated() { ctx.insert(QAShelfItem(title: t, blob: blob(UInt8(i)))) }
        try ctx.save()
    }

    private func failFirstOpen(schema: Schema, config: ModelConfiguration, backups: URL, suite: String,
                               moveItem: PersistentStore.MoveItem? = nil) -> Result<PersistentStore.Opened, PersistentStore.OpenFailure> {
        final class Once: @unchecked Sendable { private let l = NSLock(); private var done = false
            func first() -> Bool { l.lock(); defer { l.unlock() }; let f = !done; done = true; return f } }
        let once = Once()
        let path = config.url.path
        let corrupt = NSError(domain: "NSSQLiteErrorDomain", code: 11)
        let make: PersistentStore.MakeContainer = { s, c in
            if c.url.path == path, once.first() { throw corrupt }
            return try ModelContainer(for: s, configurations: c)
        }
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        if let moveItem {
            return PersistentStore.open(schema: schema, configuration: config, backupRoot: backups,
                                        now: Date(timeIntervalSince1970: 1_800_000_000), makeContainer: make,
                                        protectedDataAvailable: { true }, probe: { _ in .corrupt },
                                        defaults: defaults, moveItem: moveItem)
        }
        return PersistentStore.open(schema: schema, configuration: config, backupRoot: backups,
                                    now: Date(timeIntervalSince1970: 1_800_000_000), makeContainer: make,
                                    protectedDataAvailable: { true }, probe: { _ in .corrupt }, defaults: defaults)
    }

    /// OC: support folder travels with the store. Red if storeFiles(for:) names the folder wrongly (the original defect):
    /// the real blob would be left behind and the moved backup would not hold it.
    @Test func realStoreWithBlobMovesWholeAndTheBackupOpensWithEveryBookAndBlob() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "qa8-\(UUID().uuidString)"; defer { UserDefaults().removePersistentDomain(forName: suite) }
        // Awkward names on purpose: extra dots.
        for file in ["default.store", "my.shelf.v2.sqlite"] {
            let dir = root.appendingPathComponent(file.replacingOccurrences(of: ".", with: "_"), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(file)
            try populate(url, titles: ["One", "Two", "Three"])

            // Given a real on-disk layout: record every file the store produced, and prove a hidden _SUPPORT dir exists.
            let before = tree(dir)
            let supportDirs = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix("_SUPPORT") }
            #expect(supportDirs.count == 1, "SwiftData is expected to create exactly one support folder for \(file): \(supportDirs)")
            #expect(before.keys.contains { $0.contains("_SUPPORT") }, "the blob must really be stored externally for this test to mean anything")

            // When the store is judged corrupt and moved aside.
            let schema = Schema([QAShelfItem.self])
            let config = ModelConfiguration(schema: schema, url: url)
            let backups = dir.appendingPathComponent("Backups", isDirectory: true)
            let opened = try failFirstOpen(schema: schema, config: config, backups: backups, suite: suite).get()
            withExtendedLifetime(opened) {}

            // Then everything is in the backup, byte for byte (nothing deleted), and nothing hidden is left behind.
            let stamp = try #require(try FileManager.default.contentsOfDirectory(atPath: backups.path).first)
            let backupDir = backups.appendingPathComponent(stamp, isDirectory: true)
            let after = tree(backupDir)
            #expect(sansWalSize(after) == sansWalSize(before), "every file moved, same sizes: \(file)")
            let stranded = tree(dir).filter { !$0.key.hasPrefix("/Backups") && $0.value >= Self.blobSize }
            #expect(stranded.isEmpty, "no externally stored blob may be stranded beside the fresh store: \(stranded)")
            #expect(try opened.container.mainContext.fetchCount(FetchDescriptor<QAShelfItem>()) == 0, "the fresh library is empty")

            // And the moved backup opens as a valid library: all books, all blobs intact.
            let moved = backupDir.appendingPathComponent(file)
            let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: moved))
            let items = try ModelContext(reopened).fetch(FetchDescriptor<QAShelfItem>(sortBy: [SortDescriptor(\.title)]))
            #expect(items.map(\.title) == ["One", "Three", "Two"])
            #expect(items.map(\.blob.count) == [Self.blobSize, Self.blobSize, Self.blobSize])
            #expect(items.first(where: { $0.title == "Two" })?.blob == blob(1))
        }
    }

    /// A store that never had a support folder (no externally stored data) must still move cleanly.
    @Test func storeWithoutSupportFolderMovesCleanly() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "qa8-\(UUID().uuidString)"; defer { UserDefaults().removePersistentDomain(forName: suite) }
        let url = root.appendingPathComponent("default.store")
        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        do {
            let c = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let ctx = ModelContext(c)
            ctx.insert(Book(title: "Solo", author: "A", storedFilename: "s.epub"))
            try ctx.save()
        }
        for n in try FileManager.default.contentsOfDirectory(atPath: root.path) where n.hasSuffix("_SUPPORT") {
            try FileManager.default.removeItem(at: root.appendingPathComponent(n))
        }
        let config = ModelConfiguration(schema: schema, url: url)
        let backups = root.appendingPathComponent("Backups", isDirectory: true)
        let opened = try failFirstOpen(schema: schema, config: config, backups: backups, suite: suite).get()
        withExtendedLifetime(opened) {}

        let stamp = try #require(try FileManager.default.contentsOfDirectory(atPath: backups.path).first)
        let movedNames = try FileManager.default.contentsOfDirectory(atPath: backups.appendingPathComponent(stamp).path)
        #expect(movedNames.contains("default.store"))
        #expect(!movedNames.contains { $0.hasSuffix("_SUPPORT") })
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: backups.appendingPathComponent(stamp).appendingPathComponent("default.store")))
        #expect(try ModelContext(reopened).fetch(FetchDescriptor<Book>()).map(\.title) == ["Solo"])
        if case .movedAside = opened.notice?.kind {} else { Issue.record("expected a movedAside notice, got \(String(describing: opened.notice?.kind))") }
    }

    /// If the LAST file (the support folder) cannot be moved, everything already moved is put back and nothing is lost.
    @Test func failureMovingTheSupportFolderRestoresEverythingAndDeletesNothing() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "qa8-\(UUID().uuidString)"; defer { UserDefaults().removePersistentDomain(forName: suite) }
        let url = root.appendingPathComponent("default.store")
        try populate(url, titles: ["One", "Two"])
        let before = tree(root)
        let schema = Schema([QAShelfItem.self])
        let config = ModelConfiguration(schema: schema, url: url)
        let backups = root.appendingPathComponent("Backups", isDirectory: true)
        struct Boom: Error {}
        let opened = try failFirstOpen(schema: schema, config: config, backups: backups, suite: suite,
                                       moveItem: { from, to in
                                           if from.lastPathComponent.hasSuffix("_SUPPORT") { throw Boom() }
                                           try FileManager.default.moveItem(at: from, to: to)
                                       }).get()
        withExtendedLifetime(opened) {}
        if case .temporary = opened.notice?.kind {} else { Issue.record("expected temporary stand-in notice, got \(String(describing: opened.notice?.kind))") }
        let after = tree(root).filter { !$0.key.hasPrefix("/Backups") }
        #expect(sansWalSize(after) == sansWalSize(before), "every original file is back where it was, same size")
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        #expect(try ModelContext(reopened).fetchCount(FetchDescriptor<QAShelfItem>()) == 2)
    }
}

// MARK: - Importer: read-only, merged errors

@Suite(.serialized) @MainActor
struct QAImporterReverify {
    @MainActor private final class Box {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa8imp-\(UUID().uuidString)")
        var books: URL { root.appendingPathComponent("Books") }
        var covers: URL { root.appendingPathComponent("Covers") }
        var inbox: URL { root.appendingPathComponent("Inbox") }
        var files: URL { root.appendingPathComponent("Files") }
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        let access: LibraryWriteAccess
        init(readOnly: Bool = false) throws {
            access = LibraryWriteAccess(isReadOnly: readOnly)
            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            for d in [books, covers, inbox, files] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        @MainActor func importer() -> BookImporter {
            BookImporter(booksDirectory: books, coversDirectory: covers, inboxDirectories: [inbox], access: access)
        }
        @discardableResult func write(_ data: Data, _ name: String, in dir: URL) throws -> URL {
            let u = dir.appendingPathComponent(name); try data.write(to: u); return u
        }
        func names(_ dir: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }
        func bookCount() throws -> Int { try context.fetchCount(FetchDescriptor<Book>()) }
    }
    /// Distinct bytes per file: identical bytes are (correctly) collapsed as the same in-flight file by content hash.
    private func junk(_ n: String) -> Data { Data("definitely not an epub: \(n)".utf8) }

    /// Red if any write path skips the read-only check: Share-in (onOpenURL) must add nothing and keep the Inbox copy.
    @Test func shareInWhileReadOnlyAddsNothingKeepsTheInboxFileAndSaysWhy() async throws {
        let box = try Box(readOnly: true)
        let importer = box.importer()
        let epub = try box.write(TestEPUBBuilder.epub(title: "Shared"), "shared.epub", in: box.inbox)

        importer.handleIncomingURL(epub, context: box.context)
        for _ in 0..<200 where importer.alert == nil { await Task.yield() }

        #expect(try box.bookCount() == 0)
        #expect(box.names(box.books).isEmpty)
        #expect(box.names(box.covers).isEmpty)
        #expect(box.names(box.inbox) == ["shared.epub"], "the offered file stays for later")
        #expect(importer.alert?.title == "Library Locked")
        #expect(importer.alert?.message == "Your library is still locked. Unlock your iPhone to add books.")
        #expect(importer.isImporting == false)
    }

    /// Picker path with several files while read-only: still nothing, one message (not three).
    @Test func pickerBatchWhileReadOnlyAddsNothingAndPostsOneMessage() async throws {
        let box = try Box(readOnly: true)
        let importer = box.importer()
        let urls = try (1...3).map { try box.write(TestEPUBBuilder.epub(title: "T\($0)"), "b\($0).epub", in: box.files) }
        await importer.importURLs(urls, context: box.context)
        #expect(try box.bookCount() == 0)
        #expect(box.names(box.books).isEmpty)
        #expect(box.names(box.files) == ["b1.epub", "b2.epub", "b3.epub"], "the user's own files untouched")
        #expect(importer.alert?.message == "Your library is still locked. Unlock your iPhone to add books.")
    }

    /// 3 simultaneous failures plus a duplicate: every one shown, once, under the failure title.
    @Test func threeSimultaneousFailuresAndADuplicateAreAllShown() async throws {
        let box = try Box()
        let importer = box.importer()
        let good = try box.write(TestEPUBBuilder.epub(title: "Keeper"), "keeper.epub", in: box.files)
        await importer.importURLs([good], context: box.context)
        #expect(try box.bookCount() == 1)
        #expect(importer.alert == nil)
        let dupCopy = try box.write(try Data(contentsOf: good), "keeper-copy.epub", in: box.files)
        let a = try box.write(junk("alpha"), "alpha.epub", in: box.files)
        let b = try box.write(junk("bravo"), "bravo.epub", in: box.files)
        let c = try box.write(junk("charlie"), "charlie.epub", in: box.files)

        let ctx = box.context
        let tasks = [a, b, c, dupCopy].map { u in Task { @MainActor in await importer.importURLs([u], context: ctx) } }
        for t in tasks { await t.value }

        let alert = try #require(importer.alert)
        let lines = alert.message.split(separator: "\n").map(String.init)
        #expect(alert.title == "Couldn\u{2019}t Import")
        #expect(lines.count == 4, "3 failures + 1 duplicate, none lost, none repeated: \(lines)")
        for name in ["alpha.epub", "bravo.epub", "charlie.epub"] {
            #expect(lines.filter { $0.contains("\u{201C}\(name)\u{201D}") }.count == 1, "\(name) appears exactly once in \(lines)")
        }
        #expect(lines.filter { $0 == "\u{201C}Keeper\u{201D} is already in your library." }.count == 1)
        #expect(try box.bookCount() == 1, "failures and the duplicate add no books")
        #expect(box.names(box.books).count == 1, "no stray copied file")
    }

    /// Same simultaneous batch but all in ONE importURLs call plus a second call: merged path across batches.
    @Test func dismissThenNewFailureStartsFreshAndOldLinesAreGone() async throws {
        let box = try Box()
        let importer = box.importer()
        let a = try box.write(junk("alpha"), "alpha.epub", in: box.files)
        let b = try box.write(junk("bravo"), "bravo.epub", in: box.files)
        await importer.importURLs([a], context: box.context)
        importer.alert = nil   // what the UI does on dismiss
        await importer.importURLs([b], context: box.context)
        let msg = try #require(importer.alert?.message)
        #expect(msg.contains("bravo.epub"))
        #expect(!msg.contains("alpha.epub"))
    }

    /// The lock lifts: after the swap the same importer accepts books and the Inbox copy is cleaned up.
    @Test func afterTheRealLibraryOpensTheSameImporterImports() async throws {
        let box = try Box(readOnly: true)
        let importer = box.importer()
        let epub = try box.write(TestEPUBBuilder.epub(title: "Later"), "later.epub", in: box.inbox)
        await importer.importURLs([epub], context: box.context)
        #expect(try box.bookCount() == 0)
        importer.alert = nil
        box.access.setReadOnly(false)
        await importer.importURLs([epub], context: box.context)
        #expect(try box.bookCount() == 1)
        #expect(box.names(box.inbox).isEmpty)
        #expect(importer.alert == nil)
    }

    /// Mixed titles: a locked notice merged with a later duplicate must not claim "Couldn't Import" for a non-failure.
    @Test func lockedNoticeThenDuplicateKeepsAnAccurateTitle() async throws {
        let locked = ImportAlert(title: "Library Locked", message: "L")
        let dup = ImportAlert(title: "Already in Your Library", message: "D")
        let merged = locked.merged(with: dup)
        #expect(merged.message == "L\nD")
        #expect(merged.title == LibraryWriteAccess.readOnlyTitle, "the locked notice keeps its own title")
        #expect(merged.title != "Couldn\u{2019}t Import", "no failure occurred, so the merged title must not say one did")
        // Either order, and a failure still wins.
        #expect(dup.merged(with: locked).title == LibraryWriteAccess.readOnlyTitle)
        let failure = ImportAlert(title: ImportAlert.failureTitle, message: "F")
        #expect(locked.merged(with: failure).title == ImportAlert.failureTitle)
        #expect(failure.merged(with: locked).title == ImportAlert.failureTitle)
    }
}

// MARK: - Reader: every write path while read-only, and the lift

@Suite(.serialized) @MainActor
struct QAReaderReverify {
    private func make(readOnly: Bool) async throws -> (ReadingSession, Book, ModelContext, LibraryWriteAccess, () -> Void) {
        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let name = "qa8-\(UUID().uuidString).epub"
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let file = URL.booksDirectory.appendingPathComponent(name)
        try TestEPUBBuilder.epub(title: "RO", body: (1...40).map { "w\($0)" }.joined(separator: " ")).write(to: file)
        let book = Book(title: "RO", author: "A", storedFilename: name)
        context.insert(book)
        try context.save()
        let access = LibraryWriteAccess(isReadOnly: readOnly)
        let session = ReadingSession(book: book, context: context, library: LibraryStore(access: access), appleEngine: QuietAudio.appleEngine())
        await session.load()
        return (session, book, context, access, { try? FileManager.default.removeItem(at: file); withExtendedLifetime(container) {} })
    }

    /// Every settings/navigation entry point that saves (rate, voice, chapter, pause, stop, scroll) writes nothing read-only.
    @Test func settingsAndNavigationWhileReadOnlyWriteNothing() async throws {
        let (s, book, ctx, _, cleanup) = try await make(readOnly: true)
        defer { cleanup() }
        s.setSpeechRate(1.5)
        s.setVoice(.male)
        s.goToChapter(0)
        s.pause()
        s.stopAudio()
        s.noteSilentScroll(toWord: 7)
        s.saveProgress(throttled: false)
        #expect(book.progress == nil, "no progress record created")
        #expect(!ctx.hasChanges)
        #expect(try ctx.fetchCount(FetchDescriptor<ReadingProgress>()) == 0)
        #expect(s.speechRate == 1.5 && s.voiceGender == .male, "the in-session setting still applies")
    }

    /// After the lift the SAME session saves the settings it accumulated while locked (rate/voice persist).
    @Test func afterTheLiftTheNextSaveCarriesTheSettingsChosenWhileLocked() async throws {
        let (s, book, ctx, access, cleanup) = try await make(readOnly: true)
        defer { cleanup() }
        s.setSpeechRate(1.5)
        s.setVoice(.male)
        #expect(book.progress == nil)
        access.setReadOnly(false)
        s.noteSilentScroll(toWord: 9)
        #expect(try ctx.fetchCount(FetchDescriptor<ReadingProgress>()) == 1)
        #expect(book.progress?.wordIndex == 9)
        #expect(book.progress?.speechRate == 1.5)
        #expect(book.progress?.voiceGender == VoiceGender.male.rawValue)
    }

    /// W3. The library store is swapped (stand-in -> real) while a session is open. The session must write to the
    /// real store's copy of the book, not the discarded stand-in's, so the "will save again" promise is true.
    @Test func aSessionSpanningTheStoreSwapSavesIntoTheRealStore() async throws {
        let (s, standInBook, standInCtx, access, cleanup) = try await make(readOnly: true)
        defer { cleanup() }
        let real = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                      configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let realBook = Book(id: standInBook.id, title: "RO", author: "A", storedFilename: standInBook.storedFilename)
        real.mainContext.insert(realBook)
        try real.mainContext.save()

        access.setReadOnly(false)
        #expect(s.rebind(to: real.mainContext), "the book exists in the real store")
        s.noteSilentScroll(toWord: 9)

        #expect(realBook.progress?.wordIndex == 9, "saved into the real store")
        #expect(standInBook.progress == nil)
        #expect(!standInCtx.hasChanges, "the stand-in is not written after the swap")
        #expect(s.book === realBook)
    }

    /// W3. If the real store does not have the open book, the session says so and writes nowhere.
    @Test func aSessionWhoseBookIsMissingFromTheRealStoreWritesNothing() async throws {
        let (s, standInBook, standInCtx, access, cleanup) = try await make(readOnly: true)
        defer { cleanup() }
        let real = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                      configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        access.setReadOnly(false)
        #expect(!s.rebind(to: real.mainContext))
        s.noteSilentScroll(toWord: 9)
        #expect(try real.mainContext.fetchCount(FetchDescriptor<ReadingProgress>()) == 0)
        #expect(standInBook.progress == nil)
        #expect(!standInCtx.hasChanges)
    }

    /// Going read-only again while a session is open (access can flip either way) stops writes at once.
    @Test func flippingToReadOnlyMidSessionStopsWritesImmediately() async throws {
        let (s, book, ctx, access, cleanup) = try await make(readOnly: false)
        defer { cleanup() }
        s.noteSilentScroll(toWord: 3)
        #expect(book.progress?.wordIndex == 3)
        access.setReadOnly(true)
        s.noteSilentScroll(toWord: 20)
        s.setSpeechRate(1.8)
        #expect(book.progress?.wordIndex == 3, "locked: the stored place does not move")
        #expect(book.progress?.speechRate != 1.8)
        #expect(!ctx.hasChanges)
        #expect(s.readOnlyNotice != nil)
    }
}

// MARK: - Delete confirmations

struct QAConfirmationReverify {
    /// Cancel after request must leave nothing to delete, even if confirm() is later invoked by a stray tap.
    @Test func cancelThenConfirmDeletesNothing() {
        var p = PendingConfirmation<String>()
        p.request("Book A")
        p.cancel()
        #expect(p.confirm() == nil)
        #expect(p.isPending == false)
    }
    /// Confirming returns exactly the requested item (not a later or earlier one) and only once.
    @Test func confirmReturnsTheRequestedItemOnce() {
        var p = PendingConfirmation<String>()
        p.request("A"); p.request("B")
        #expect(p.confirm() == "B")
        #expect(p.confirm() == nil)
    }
    /// Void payload (HD voice deletion): confirm must be non-nil after request, nil after cancel.
    @Test func voidConfirmationDistinguishesRequestedFromCancelled() {
        var p = PendingConfirmation<Void>()
        #expect(p.confirm() == nil)
        p.request(())
        #expect(p.isPending)
        #expect(p.confirm() != nil)
        p.request(()); p.cancel()
        #expect(p.confirm() == nil)
    }
}

// MARK: - Regressions: C1 transient rules, W5 defaults

struct QATransientRulesRegression {
    /// C1: a transient failure (device locked) must never move or delete a single file, and must open the in-memory stand-in.
    @Test func lockedDeviceNeverMovesTheStoreOrItsSupportFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa8c1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "qa8c1-\(UUID().uuidString)"; defer { UserDefaults().removePersistentDomain(forName: suite) }
        let url = root.appendingPathComponent("default.store")
        let support = root.appendingPathComponent(".default_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        try Data("blob".utf8).write(to: support.appendingPathComponent("b.bin"))
        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        let config = ModelConfiguration(schema: schema, url: url)
        let opened = try PersistentStore.open(
            schema: schema, configuration: config, backupRoot: root.appendingPathComponent("Backups"),
            makeContainer: { s, c in
                if !c.isStoredInMemoryOnly { throw NSError(domain: NSCocoaErrorDomain, code: 513) }   // file-protection style
                return try ModelContainer(for: s, configurations: c)
            },
            protectedDataAvailable: { false }, probe: { _ in .corrupt },
            defaults: UserDefaults(suiteName: suite) ?? .standard).get()
        withExtendedLifetime(opened) {}
        #expect(opened.notice?.kind == .deferred)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: support.appendingPathComponent("b.bin").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Backups").path), "no backup folder is even created")
    }

    /// The deferred notice has ONE wording (the alert and the Notice share it) and now says adding is off.
    @Test func deferredNoticeSaysAddingIsOff() {
        let m = PersistentStore.Notice(kind: .deferred).message
        #expect(m.contains("adding books is off"))
        #expect(m.contains("Nothing has been changed or moved"))
    }
}
