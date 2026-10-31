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

    /// The book the pass is baking right now. Books are baked one at a time, so
    /// every other queued book is waiting, not stalled; the library shows them as
    /// queued rather than as a spinner stuck at 0%.
    private(set) var bakingBookID: UUID?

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

    /// Whether the background pass can run at all on this device. Never under a test host:
    /// the pass would keep the host busy over the DEBUG sample books after the tests finish,
    /// and `xcodebuild test` would never exit (see `AppEnvironment.isRunningTests`).
    var isAvailable: Bool { !AppEnvironment.isRunningTests && ProsodyBaker.isModelAvailable }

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
        // The ONE shared baker — a second session would run the model concurrently
        // with the reader's warming and trap. See ProsodyBaker.shared.
        let baker = ProsodyBaker.shared
        while !queue.isEmpty {
            // Prefer the actively-read book so its enrichment lands first.
            let bookID = pickNext()
            guard let book = fetchBook(bookID) else {
                queue.removeAll { $0 == bookID }; continue
            }
            bakingBookID = bookID
            let finished = await bake(book: book, using: baker)
            bakingBookID = nil
            // A book preempted by the reader stays queued; its baked sentences are
            // already in the store, so resuming it later skips them.
            if finished { queue.removeAll { $0 == bookID } }
        }
    }

    /// Pick the actively-read book if it's queued, else FIFO.
    private func pickNext() -> UUID {
        if let active = activeReadingBookID, queue.contains(active) { return active }
        return queue[0]
    }

    /// Returns false when the pass yielded to a different book the reader opened
    /// (the book stays queued), true when this book needs no further passes.
    private func bake(book: Book, using baker: ProsodyBaker) async -> Bool {
        // A book already marked done at this prompt version needs no work at all.
        // Checked here as well as in `enqueue` because the parse below is the
        // expensive part: unzipping the EPUB and re-hashing every sentence just to
        // confirm a finished book is finished burned real battery on every launch.
        guard !doneBookIDs.contains(book.id.uuidString) else {
            progress[book.id] = 1.0
            return true
        }

        let url = book.storedURL
        guard let doc = try? await Task.detached(priority: .utility, operation: {
            try EPUBParser.parse(url: url)
        }).value else { return true }

        // Flatten all chapter sentences.
        var sentences: [String] = []
        for chapter in doc.chapters {
            let ss = SentenceChunker.sentences(text: chapter.plainText,
                                               tokens: chapter.words, from: 0)
            sentences.append(contentsOf: ss.map(\.text))
        }
        guard !sentences.isEmpty else { markDone(book.id); return true }

        let store = store(for: book.id)
        var completed = 0
        let total = sentences.count

        for sentence in sentences {
            // Yield to a book being actively read. If it's queued, hand the pass
            // over to it now: waiting for this book to finish first left the open
            // book unbaked for hours. If it's already baked, pause here so
            // playback gets the model to itself.
            while let active = activeReadingBookID, active != book.id {
                if queue.contains(active) {
                    await store.flush()
                    return false
                }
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

            // Checkpoint periodically. A book is tens of thousands of sentences
            // (minutes of baking), so waiting for the loop to finish before
            // persisting anything meant any interruption — backgrounding, a
            // relaunch, opening another book — threw away the whole book's
            // progress and re-walked it from zero next launch.
            if completed % 50 == 0 { await store.flush() }
        }

        await store.flush()
        markDone(book.id)
        return true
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
