import Testing
import Foundation
import SwiftData
@testable import Cadence

/// TASK-013 QA13-D4: deleting a book must leave nothing of it in the coordinator. Its label
/// object and its unreadable-file entry used to outlive it, for the life of the process and of
/// the defaults respectively.
@MainActor
struct ProsodyDeletePruneTests {

    @Test func deletingABookDropsItsLabelObjectAndItsUnreadableEntry() async throws {
        let container = try ModelContainer(
            for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let book = Book(title: "Broken", author: "Nobody", storedFilename: "prune-\(UUID().uuidString).epub")
        container.mainContext.insert(book)
        try FileManager.default.createDirectory(at: .booksDirectory, withIntermediateDirectories: true)
        try Data("not a zip".utf8).write(to: book.storedURL)
        let suite = "ProsodyDeletePrune.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer {
            try? FileManager.default.removeItem(at: book.storedURL)
            defaults.removePersistentDomain(forName: suite)
        }

        let pass = ProsodyPassCoordinator(
            throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5), availability: { true },
            parse: { _ in throw EPUBParser.ParseError.notAZip })
        pass.setContext(container.mainContext)
        let handedOut = pass.status(for: book.id)
        pass.enqueue(entries: [.init(id: book.id, recency: .now)])
        await pass.waitUntilIdle()

        let remembered = defaults.dictionary(forKey: "prosodyUnreadable") as? [String: String]
        #expect(remembered?[book.id.uuidString] != nil)     // precondition: the entry exists

        await pass.remove(book.id)

        let after = defaults.dictionary(forKey: "prosodyUnreadable") as? [String: String]
        #expect(after?[book.id.uuidString] == nil)
        #expect(pass.status(for: book.id) !== handedOut)    // the old label object was dropped
    }
}
