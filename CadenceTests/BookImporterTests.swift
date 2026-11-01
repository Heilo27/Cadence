import Testing
import Foundation
import SwiftData
import UniformTypeIdentifiers
@testable import Cadence

/// Import behaviour: what the user is told, what is left on disk, and how Library Settings
/// defaults reach a new book. Serialized: the defaults tests touch UserDefaults.standard.
@Suite(.serialized) @MainActor
struct BookImporterTests {

    private struct Failure: Error {}

    @MainActor
    private final class Sandbox {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("importer-\(UUID().uuidString)")
        var books: URL { root.appendingPathComponent("Books") }
        var covers: URL { root.appendingPathComponent("Covers") }
        var inbox: URL { root.appendingPathComponent("Inbox") }
        var elsewhere: URL { root.appendingPathComponent("Files") }
        let container: ModelContainer
        var context: ModelContext { container.mainContext }

        init() throws {
            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            for d in [books, covers, inbox, elsewhere] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func importer(persist: @escaping BookImporter.Persist = { try $0.save() }) -> BookImporter {
            BookImporter(booksDirectory: books, coversDirectory: covers, inboxDirectories: [inbox], persist: persist)
        }

        @discardableResult
        func write(_ data: Data, named name: String, in dir: URL) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        func fileCount(_ dir: URL) -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? -1
        }
        func bookCount() throws -> Int { try context.fetchCount(FetchDescriptor<Book>()) }
    }

    private static let pngBytes = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4])

    // MARK: Errors are shown

    @Test func aFailedImportTellsTheUser() async throws {
        let box = try Sandbox()
        let bad = try box.write(Data("not an epub".utf8), named: "broken.epub", in: box.elsewhere)
        let importer = box.importer()

        await importer.importURLs([bad], context: box.context)

        let alert = try #require(importer.alert, "a failed import must produce a message")
        #expect(alert.title == "Couldn\u{2019}t Import")
        #expect(alert.message.contains("broken.epub"))
        #expect(try box.bookCount() == 0)
        #expect(box.fileCount(box.books) == 0)
        #expect(!importer.isImporting)
    }

    @Test func aDuplicateImportIsSurfacedNotSilent() async throws {
        let box = try Sandbox()
        let data = TestEPUBBuilder.epub(title: "Same Book")
        let first = try box.write(data, named: "a.epub", in: box.elsewhere)
        let second = try box.write(data, named: "b.epub", in: box.elsewhere)
        let importer = box.importer()

        await importer.importURLs([first], context: box.context)
        #expect(importer.alert == nil)
        await importer.importURLs([second], context: box.context)

        let alert = try #require(importer.alert)
        #expect(alert.title == "Already in Your Library")
        #expect(alert.message.contains("Same Book"))
        #expect(try box.bookCount() == 1)
        #expect(box.fileCount(box.books) == 1)
    }

    @Test func oneBatchWithAGoodAndABadFileKeepsTheGoodOneAndReportsTheBadOne() async throws {
        let box = try Sandbox()
        let good = try box.write(TestEPUBBuilder.epub(title: "Good"), named: "good.epub", in: box.elsewhere)
        let bad = try box.write(Data("nope".utf8), named: "bad.epub", in: box.elsewhere)
        let importer = box.importer()

        await importer.importURLs([bad, good], context: box.context)

        #expect(try box.bookCount() == 1)
        #expect(importer.alert?.message.contains("bad.epub") == true)
        #expect(importer.lastImportedBookID != nil)
    }

    // MARK: Nothing orphaned

    @Test func aFailedSaveLeavesNoStoredEPUBOrCoverAndNoPendingBook() async throws {
        let box = try Sandbox()
        let src = try box.write(TestEPUBBuilder.epub(title: "Doomed", cover: Self.pngBytes), named: "d.epub", in: box.elsewhere)
        let importer = box.importer(persist: { _ in throw Failure() })

        await importer.importURLs([src], context: box.context)

        #expect(box.fileCount(box.books) == 0, "copied EPUB must be removed")
        #expect(box.fileCount(box.covers) == 0, "written cover must be removed")
        #expect(try box.bookCount() == 0, "the unsaved insert must be rolled back")
        #expect(importer.alert?.title == "Couldn\u{2019}t Import")
    }

    @Test func coverNameIsSetOnlyWhenTheCoverWasWritten() async throws {
        let ok = try Sandbox()
        let withCover = try ok.write(TestEPUBBuilder.epub(title: "Has Cover", cover: Self.pngBytes), named: "c.epub", in: ok.elsewhere)
        await ok.importer().importURLs([withCover], context: ok.context)
        let saved = try #require(try ok.context.fetch(FetchDescriptor<Book>()).first)
        let name = try #require(saved.coverFilename)
        #expect(FileManager.default.fileExists(atPath: ok.covers.appendingPathComponent(name).path))

        // A regular file sits where the Covers directory should be, so the write cannot succeed.
        let blocked = try Sandbox()
        try FileManager.default.removeItem(at: blocked.covers)
        try Data().write(to: blocked.covers)
        let src = try blocked.write(TestEPUBBuilder.epub(title: "Cover Fails", cover: Self.pngBytes), named: "c.epub", in: blocked.elsewhere)
        await blocked.importer().importURLs([src], context: blocked.context)
        let book = try #require(try blocked.context.fetch(FetchDescriptor<Book>()).first, "the book still imports without its cover")
        #expect(book.coverFilename == nil)
    }

    // MARK: Inbox cleanup

    @Test func inboxFilesAreRemovedButUsersOwnFilesAreNot() async throws {
        let box = try Sandbox()
        let inboxGood = try box.write(TestEPUBBuilder.epub(title: "From Mail"), named: "mail.epub", in: box.inbox)
        let inboxBad = try box.write(Data("junk".utf8), named: "junk.epub", in: box.inbox)
        let mine = try box.write(TestEPUBBuilder.epub(title: "Mine"), named: "mine.epub", in: box.elsewhere)
        let importer = box.importer()

        await importer.importURLs([inboxGood, inboxBad, mine], context: box.context)

        #expect(!FileManager.default.fileExists(atPath: inboxGood.path))
        #expect(!FileManager.default.fileExists(atPath: inboxBad.path))
        #expect(FileManager.default.fileExists(atPath: mine.path), "files outside the Inbox are never touched")
    }

    @Test func aSiblingDirectoryWithTheInboxPrefixIsNotTheInbox() async throws {
        let box = try Sandbox()
        let lookalike = box.root.appendingPathComponent("Inbox-other")
        try FileManager.default.createDirectory(at: lookalike, withIntermediateDirectories: true)
        let file = try box.write(TestEPUBBuilder.epub(title: "Safe"), named: "safe.epub", in: lookalike)

        await box.importer().importURLs([file], context: box.context)

        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Concurrency

    @Test func busyStaysOnUntilTheLastImportFinishes() async throws {
        let box = try Sandbox()
        let good = try box.write(TestEPUBBuilder.epub(title: "Slow Path"), named: "g.epub", in: box.elsewhere)
        let bad = try box.write(Data("x".utf8), named: "b.epub", in: box.elsewhere)
        let importer = box.importer()
        let context = box.context

        var goodDone = false
        let goodTask = Task { await importer.importURLs([good], context: context); goodDone = true }
        let badTask = Task { await importer.importURLs([bad], context: context) }
        await Task.yield()
        #expect(importer.isImporting)
        await badTask.value
        // The failing import finished first; the other must still be counted as busy.
        if !goodDone { #expect(importer.isImporting, "the first finisher must not clear the busy state") }
        await goodTask.value
        #expect(!importer.isImporting)
        #expect(importer.activeImports == 0)
    }

    @Test func theSameFileImportedTwiceAtOnceAddsOneBook() async throws {
        let box = try Sandbox()
        let data = TestEPUBBuilder.epub(title: "Twin")
        let a = try box.write(data, named: "a.epub", in: box.elsewhere)
        let b = try box.write(data, named: "b.epub", in: box.elsewhere)
        let importer = box.importer()
        let context = box.context

        let t1 = Task { await importer.importURLs([a], context: context) }
        let t2 = Task { await importer.importURLs([b], context: context) }
        await t1.value
        await t2.value

        #expect(try box.bookCount() == 1)
        #expect(box.fileCount(box.books) == 1)
    }

    /// Two byte-identical files that are NOT books, imported at the same time: nothing is in the library, so
    /// neither may be reported as "already in your library". Each names its own file and the real reason.
    @Test func identicalInvalidFilesImportedAtOnceEachReportTheirOwnError() async throws {
        let box = try Sandbox()
        let junk = Data("definitely not an epub".utf8)
        let a = try box.write(junk, named: "first.epub", in: box.elsewhere)
        let b = try box.write(junk, named: "second.epub", in: box.elsewhere)
        let importer = box.importer()
        let context = box.context

        let t1 = Task { await importer.importURLs([a], context: context) }
        let t2 = Task { await importer.importURLs([b], context: context) }
        await t1.value
        await t2.value

        let alert = try #require(importer.alert)
        #expect(alert.title == ImportAlert.failureTitle)
        #expect(!alert.message.contains("already in your library"), "nothing is in the library: \(alert.message)")
        #expect(alert.message.contains("first.epub"))
        #expect(alert.message.contains("second.epub"))
        #expect(try box.bookCount() == 0)
        #expect(box.fileCount(box.books) == 0)
    }

    // MARK: Library Settings defaults reach a new book (W5)

    @Test func newlyImportedBookStartsFromTheLibrarySettingsDefaults() async throws {
        let keys = ["defaultSpeechRate", "defaultVoiceGender", "preferHDVoice"]
        let saved = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (k, v) in saved { if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) } } }

        let box = try Sandbox()
        let src = try box.write(TestEPUBBuilder.epub(title: "Defaults"), named: "d.epub", in: box.elsewhere)
        await box.importer().importURLs([src], context: box.context)
        let book = try #require(try box.context.fetch(FetchDescriptor<Book>()).first)
        #expect(book.progress == nil, "import must not freeze hard-coded voice settings into the book")

        let library = LibraryStore()
        library.defaultSpeechRate = 1.5
        library.defaultVoiceGender = "male"
        library.preferHDVoice = false
        let session = ReadingSession(book: book, context: box.context, library: library)

        #expect(session.speechRate == 1.5)
        #expect(session.voiceGender == .male)
        #expect(session.usesHDVoice == false)
    }

    // MARK: Picker and Info.plist (W6)

    @Test func plainTextIsNotOfferedAnywhere() {
        #expect(RootView.importContentTypes.count == 1)
        #expect(RootView.importContentTypes.first == UTType("org.idpf.epub-container"))
        let docTypes = Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let declared = docTypes.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        #expect(declared.contains("org.idpf.epub-container"))
        #expect(!declared.contains("public.plain-text"))
    }
}
