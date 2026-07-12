import Foundation
import SwiftData
import Observation

/// Enriches whole books with prosody in the BACKGROUND, so that by the time the
/// user presses play a book already sounds natural (not flat) from the first
/// sentence. This is the "pre-bake the library" strategy: a first flat listen is
/// unacceptable, so we pay the on-device model cost up front, throttled.
///
/// For each queued book it parses the EPUB, walks every sentence of every
/// chapter, and bakes each into the book's `ProsodyStore` via the shared
/// `ProsodyBaker`. Progress is published per book for the library UI and
/// persisted so a finished book isn't re-scanned on relaunch.
///
/// The reader shares the SAME `ProsodyStore` instance for the open book (via
/// `store(for:)`), so background writes and playback reads see each other.
@MainActor
@Observable
final class ProsodyPassCoordinator {

    /// 0…1 enrichment progress per book id (1.0 == fully baked). Drives the
    /// library "Preparing narration…" indicator.
    private(set) var progress: [UUID: Double] = [:]

    /// The book currently being read, if any. Its baking is prioritized and other
    /// books' baking pauses so the reader's audio never contends with the model.
    var activeReadingBookID: UUID? {
        didSet { if activeReadingBookID != oldValue { kick() } }
    }

    private var stores: [UUID: ProsodyStore] = [:]
    private var queue: [UUID] = []
    private var isRunning = false
    private var context: ModelContext?

    /// Inter-sentence pause so sustained model calls don't overheat the device.
    private let throttle: Duration = .milliseconds(200)

    /// Persisted set of book ids fully baked at the current prompt version.
    private static var doneKey: String { "prosodyBaked.v\(ProsodyStore.promptVersion)" }
    private var doneBookIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.doneKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: Self.doneKey) }
    }

    /// Whether the background pass can run at all on this device.
    var isAvailable: Bool { ProsodyBaker.isModelAvailable }

    func setContext(_ context: ModelContext) { self.context = context }

    /// The shared store for a book — created once and reused by both the pass and
    /// the reader so their reads/writes are consistent.
    func store(for bookID: UUID) -> ProsodyStore {
        if let s = stores[bookID] { return s }
        let s = ProsodyStore(bookID: bookID)
        stores[bookID] = s
        return s
    }

    /// Enqueue books that aren't fully baked yet. Safe to call repeatedly.
    func enqueue(_ books: [Book]) {
        guard isAvailable else { return }
        let done = doneBookIDs
        for book in books where !done.contains(book.id.uuidString) {
            if !queue.contains(book.id) {
                queue.append(book.id)
                if progress[book.id] == nil { progress[book.id] = 0 }
            }
        }
        kick()
    }

    // MARK: Driver

    private func kick() {
        guard isAvailable, !isRunning, !queue.isEmpty else { return }
        isRunning = true
        Task { await run() }
    }

    private func run() async {
        defer { isRunning = false }
        let baker = ProsodyBaker()
        while !queue.isEmpty {
            // Prefer the actively-read book so its enrichment lands first.
            let bookID = pickNext()
            guard let book = fetchBook(bookID) else {
                queue.removeAll { $0 == bookID }; continue
            }
            await bake(book: book, using: baker)
            queue.removeAll { $0 == bookID }
        }
    }

    /// Pick the actively-read book if it's queued, else FIFO.
    private func pickNext() -> UUID {
        if let active = activeReadingBookID, queue.contains(active) { return active }
        return queue[0]
    }

    private func bake(book: Book, using baker: ProsodyBaker) async {
        let url = book.storedURL
        guard let doc = try? await Task.detached(priority: .utility, operation: {
            try EPUBParser.parse(url: url)
        }).value else { return }

        // Flatten all chapter sentences.
        var sentences: [String] = []
        for chapter in doc.chapters {
            let ss = SentenceChunker.sentences(text: chapter.plainText,
                                               tokens: chapter.words, from: 0)
            sentences.append(contentsOf: ss.map(\.text))
        }
        guard !sentences.isEmpty else { markDone(book.id); return }

        let store = store(for: book.id)
        var completed = 0
        let total = sentences.count

        for sentence in sentences {
            // Yield to a book being actively read: pause this pass while a
            // DIFFERENT book is on screen so playback gets the model.
            while let active = activeReadingBookID, active != book.id {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if await store.contains(sentence) {
                completed += 1
            } else {
                _ = await baker.bake(sentence, store: store)
                completed += 1
                try? await Task.sleep(for: throttle)   // don't cook the device
            }
            progress[book.id] = Double(completed) / Double(total)
        }

        await store.flush()
        markDone(book.id)
    }

    private func markDone(_ id: UUID) {
        progress[id] = 1.0
        var done = doneBookIDs
        done.insert(id.uuidString)
        doneBookIDs = done
    }

    private func fetchBook(_ id: UUID) -> Book? {
        guard let context else { return nil }
        var d = FetchDescriptor<Book>(predicate: #Predicate { $0.id == id })
        d.fetchLimit = 1
        return try? context.fetch(d).first
    }
}
