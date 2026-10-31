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
    private let throttle: Duration

    /// Where the baked-book set persists. `.standard` in the app; tests inject a scratch suite.
    private let defaults: UserDefaults

    init(throttle: Duration = .milliseconds(200), defaults: UserDefaults = .standard) {
        self.throttle = throttle
        self.defaults = defaults
    }

    /// Consecutive generation failures that abort the pass for this launch. A run of failures
    /// means the model is down (assets missing, rate limited), not that those sentences are
    /// bad; grinding on would burn battery to bake nothing. Failed sentences are never
    /// cached, so the next launch retries them.
    static let maxConsecutiveFailures = 10
    private(set) var modelFaulted = false

    /// Persisted set of book ids fully baked at the current prompt version.
    private static var doneKey: String { "prosodyBaked.v\(ProsodyStore.promptVersion)" }
    private var doneBookIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.doneKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: Self.doneKey) }
    }

    /// Whether the book is persisted as fully baked at the current prompt version.
    func isBaked(_ id: UUID) -> Bool { doneBookIDs.contains(id.uuidString) }

    /// Whether the background pass can run at all on this device. Never under a test host:
    /// the pass would keep the host busy over the DEBUG sample books after the tests finish,
    /// and `xcodebuild test` would never exit (see `AppEnvironment.isRunningTests`).
    var isAvailable: Bool { !AppEnvironment.isRunningTests && !modelFaulted && ProsodyBaker.isModelAvailable }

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
        guard !isBaked(book.id) else {
            progress[book.id] = 1.0
            return true
        }

        let url = book.storedURL
        guard let doc = try? await Task.detached(priority: .utility, operation: {
            try EPUBParser.parse(url: url)
        }).value else { return true }

        // Flatten all chapter sentences, each with its context. Contexts are built per CHAPTER
        // (quote state and neighbours never cross a chapter) by the same ProsodyContext.build
        // the playback engine uses, so both paths prompt the model identically.
        var sentences: [(text: String, context: ProsodyContext)] = []
        for chapter in doc.chapters {
            let ss = SentenceChunker.sentences(text: chapter.plainText,
                                               tokens: chapter.words, from: 0)
            let contexts = ProsodyContext.build(ss)
            sentences.append(contentsOf: zip(ss, contexts).map { ($0.text, $1) })
        }
        return await bakeSentences(bookID: book.id, sentences: sentences, using: baker)
    }

    /// The bake loop over a book's already-flattened sentences. Split from `bake(book:using:)`
    /// (which needs a SwiftData `Book` and a stored EPUB) so the loop's stop, fault and
    /// done-marking rules can be driven with injected sentences and a scripted model.
    /// Same return contract as `bake(book:using:)`.
    func bakeSentences(bookID: UUID, sentences: [(text: String, context: ProsodyContext)],
                       using baker: ProsodyBaker) async -> Bool {
        guard !sentences.isEmpty else { markDone(bookID); return true }

        let store = store(for: bookID)
        var completed = 0
        var failures = 0              // sentences whose generation failed (not cached; retried next launch)
        var consecutiveFailures = 0
        let total = sentences.count

        for (sentence, context) in sentences {
            // Yield to a book being actively read. If it's queued, hand the pass
            // over to it now: waiting for this book to finish first left the open
            // book unbaked for hours. If it's already baked, pause here so
            // playback gets the model to itself.
            while let active = activeReadingBookID, active != bookID {
                if queue.contains(active) {
                    await store.flush()
                    return false
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            if await store.contains(sentence) {
                completed += 1
            } else {
                let baked = await baker.bake(sentence, store: store, context: context)
                completed += 1
                if baked.failed {
                    failures += 1
                    consecutiveFailures += 1
                    if consecutiveFailures >= Self.maxConsecutiveFailures {
                        Log.prosody.error("prosody pass stopped: \(consecutiveFailures) consecutive generation failures")
                        modelFaulted = true
                        await store.flush()
                        progress[bookID] = Double(completed - failures) / Double(total)
                        queue.removeAll()
                        return true
                    }
                } else {
                    consecutiveFailures = 0
                }
                try? await Task.sleep(for: throttle)   // don't cook the device
            }
            // Failed sentences do not count as baked, so a book with unretried failures
            // never reaches 1.0 (the library keeps showing it as in progress).
            progress[bookID] = Double(completed - failures) / Double(total)

            // Checkpoint periodically. A book is tens of thousands of sentences
            // (minutes of baking), so waiting for the loop to finish before
            // persisting anything meant any interruption — backgrounding, a
            // relaunch, opening another book — threw away the whole book's
            // progress and re-walked it from zero next launch.
            if completed % 50 == 0 { await store.flush() }
        }

        await store.flush()
        // Only a book with no failed sentences is done. Otherwise it is left unmarked so the
        // next launch re-walks it: baked sentences are skipped via the store, failed ones retry.
        if failures == 0 { markDone(bookID) }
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
