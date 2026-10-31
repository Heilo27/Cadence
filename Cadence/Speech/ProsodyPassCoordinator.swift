import Foundation
import SwiftData
import Observation
import OSLog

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
///
/// Queue policy: one book bakes at a time. The book being read goes first, the rest follow
/// most-recently-opened first (a never-opened book counts from when it was added). The pass
/// never competes with HD synthesis: while the HD voice is speaking it sleeps. It can be
/// suspended (background time expired, or the model refused work while backgrounded) and
/// resumes from the per-sentence cache with nothing lost but the sentence in flight.
///
/// Who owns a run: in the background the pass lives on whatever runtime iOS has granted. The
/// short `beginBackgroundTask` grant is the weakest; a user-tapped continued-processing task
/// or an overnight processing task is a longer, separate grant (`RuntimeOwner`). Losing the
/// grant only stops the pass when no task is still running it, and in the foreground nothing
/// ever stops it.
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
        didSet {
            guard activeReadingBookID != oldValue else { return }
            // Opening a book makes it the most recent one, whatever SwiftData's
            // `lastOpenedAt` says yet, so it stays ahead of the others after the reader closes.
            if let id = activeReadingBookID, queue.contains(id) { recency[id] = .now }
            kick()
        }
    }

    /// True while the HD voice is synthesizing speech. The pass sleeps for the duration so the
    /// model and the synthesizer never share the device at the same time; audio always wins.
    /// Set by the reading session (`ReadingSession.publishPlaybackLoad`).
    @ObservationIgnored var isHDSynthesisActive = false

    /// True while the reading session is speaking (either voice). In the background that is
    /// what keeps the process running (audio background mode), so the pass must not give up
    /// when the short `beginBackgroundTask` grant ends. `onAudioPlayingChanged` lets the
    /// background runner ask for more time when audio stops while the app is backgrounded.
    @ObservationIgnored var isAudioPlaying = false {
        didSet { if oldValue != isAudioPlaying { onAudioPlayingChanged?() } }
    }
    @ObservationIgnored var onAudioPlayingChanged: (() -> Void)?

    /// The app is in the background. A refusal from the model in this state (iOS rate-limits
    /// Foundation Models for background processes on battery) is not a model fault: the pass
    /// suspends instead and resumes when the app is foregrounded.
    private(set) var isBackgrounded = false

    /// The pass has been told to stop for now (background time expired, or the model refused
    /// work in the background). The queue is kept; `enterForeground()` resumes it.
    private(set) var isSuspended = false

    /// Where a sentence sits in a book: its chapter and the chapter-global index of its first word.
    struct ReadingPosition: Comparable, Equatable {
        let chapter: Int
        let token: Int
        static func < (a: Self, b: Self) -> Bool {
            a.chapter != b.chapter ? a.chapter < b.chapter : a.token < b.token
        }
    }

    /// Where the reader is in the book being read (nil when none is open). The pass bakes the
    /// open book from here forward, chapter by chapter ahead of playback, then wraps to the
    /// part already read. Updated by the reading session as the highlight moves.
    @ObservationIgnored var readingPosition: ReadingPosition?

    /// A book's sentences, in reading order, with the position of each.
    typealias BakeInput = (sentences: [(text: String, context: ProsodyContext)], positions: [ReadingPosition])

    /// A book waiting to be baked and how recently the reader touched it.
    struct Entry: Equatable {
        let id: UUID
        /// `lastOpenedAt`, or `addedAt` for a book never opened.
        let recency: Date

        init(id: UUID, recency: Date) { self.id = id; self.recency = recency }
        init(_ book: Book) { self.init(id: book.id, recency: book.lastOpenedAt ?? book.addedAt) }
    }

    /// A background task that is running the pass, independent of the `beginBackgroundTask`
    /// grant (which `ProsodyBackgroundRunner` owns).
    enum RuntimeOwner: Hashable {
        /// The user-tapped `BGContinuedProcessingTask`.
        case continuedTask
        /// The charging-time `BGProcessingTask`.
        case overnightTask
    }

    private var stores: [UUID: ProsodyStore] = [:]
    private var queue: [UUID] = []
    private var recency: [UUID: Date] = [:]
    private var runtimeOwners: Set<RuntimeOwner> = []
    /// Books deleted while their bake was in flight; the bake stops at its next check.
    private var cancelledBooks: Set<UUID> = []
    private var isRunning = false
    private var runTask: Task<Void, Never>?
    private var context: ModelContext?

    /// Called when the pass has nothing left to bake (every book done, or the model faulted),
    /// so the background runner can release its background time and tasks early.
    var onDrained: (() -> Void)?

    /// Test seams. In the app all three are nil/default.
    /// `availability` replaces the device/test-host check; `sentenceSource` replaces fetching
    /// the SwiftData `Book` and parsing its EPUB.
    private let availability: (() -> Bool)?
    private let sentenceSource: ((UUID) async -> BakeInput?)?
    private let baker: ProsodyBaker
    /// How often a sleeping pass re-checks whether HD speech has stopped.
    private let pollInterval: Duration

    /// Inter-sentence pause so sustained model calls don't overheat the device.
    private let throttle: Duration

    /// Where the baked-book set persists. `.standard` in the app; tests inject a scratch suite.
    private let defaults: UserDefaults

    init(throttle: Duration = .milliseconds(200), defaults: UserDefaults = .standard,
         pollInterval: Duration = .milliseconds(500),
         baker: ProsodyBaker = .shared,
         availability: (() -> Bool)? = nil,
         sentenceSource: ((UUID) async -> BakeInput?)? = nil) {
        self.throttle = throttle
        self.defaults = defaults
        self.pollInterval = pollInterval
        self.baker = baker
        self.availability = availability
        self.sentenceSource = sentenceSource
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
    var isAvailable: Bool {
        guard !modelFaulted else { return false }
        if let availability { return availability() }
        return !AppEnvironment.isRunningTests && ProsodyBaker.isModelAvailable
    }

    func setContext(_ context: ModelContext) { self.context = context }

    /// The shared store for a book — created once and reused by both the pass and
    /// the reader so their reads/writes are consistent.
    func store(for bookID: UUID) -> ProsodyStore {
        if let s = stores[bookID] { return s }
        let s = ProsodyStore(bookID: bookID)
        stores[bookID] = s
        return s
    }

    /// Enqueue books that aren't fully baked yet. Safe to call repeatedly: every call after the
    /// library changes (import, launch) is how a new book joins the queue.
    func enqueue(_ books: [Book]) {
        enqueue(entries: books.map(Entry.init))
    }

    /// `enqueue(_:)` over plain values: the part that needs no SwiftData `Book`.
    func enqueue(entries: [Entry]) {
        guard isAvailable else { return }
        let done = doneBookIDs
        for entry in entries where !done.contains(entry.id.uuidString) {
            recency[entry.id] = max(recency[entry.id] ?? .distantPast, entry.recency)
            if !queue.contains(entry.id) {
                queue.append(entry.id)
                if progress[entry.id] == nil { progress[entry.id] = 0 }
            }
        }
        kick()
    }

    /// The queued books in the order they will bake: the book being read, then the rest most
    /// recently opened first (ties keep the order they were queued in).
    var pendingOrder: [UUID] { Self.order(queue, recency: recency, active: activeReadingBookID) }

    nonisolated static func order(_ ids: [UUID], recency: [UUID: Date], active: UUID?) -> [UUID] {
        let ranked = ids.enumerated().sorted { a, b in
            let (ra, rb) = (recency[a.element] ?? .distantPast, recency[b.element] ?? .distantPast)
            return ra != rb ? ra > rb : a.offset < b.offset
        }.map(\.element)
        guard let active, let i = ranked.firstIndex(of: active) else { return ranked }
        return [active] + ranked[..<i] + ranked[(i + 1)...]
    }

    /// Mean progress over the books that were unfinished when queued (1.0 when there are none).
    /// Feeds the system's progress UI for a continued-processing task.
    var overallProgress: Double {
        progress.isEmpty ? 1 : progress.values.reduce(0, +) / Double(progress.count)
    }

    var hasPendingWork: Bool { !queue.isEmpty }

    // MARK: Lifecycle (background handoff)

    /// The app moved to the background. The pass keeps going on whatever time iOS grants.
    func enterBackground() { isBackgrounded = true }

    /// The app is active again: lift any suspension and resume from the cache.
    func enterForeground() {
        isBackgrounded = false
        isSuspended = false
        kick()
    }

    /// The short background grant ended. Stops at the next sentence boundary, keeping the
    /// queue (the sentence in flight finishes, everything baked so far is already cached) unless
    /// a background task is still running the pass, in which case it carries on. Returns whether
    /// it suspended.
    @discardableResult
    func suspendForExpiry() -> Bool {
        guard runtimeOwners.isEmpty else { return false }
        isSuspended = true
        return true
    }

    /// A background task started running the pass. It has its own runtime, so it lifts any
    /// suspension an earlier grant expiry left behind and starts baking.
    func beginRuntime(_ owner: RuntimeOwner) {
        runtimeOwners.insert(owner)
        isSuspended = false
        kick()
    }

    /// The task finished or was handed back. Idempotent.
    func endRuntime(_ owner: RuntimeOwner) { runtimeOwners.remove(owner) }

    /// The system is taking a task's runtime away (its expiration handler). The pass stops only
    /// if that leaves it with no runtime at all: backgrounded, no other task, no audio. In the
    /// foreground the app itself is the runtime, so a cancelled task must not stop the pass.
    func runtimeExpired(_ owner: RuntimeOwner) {
        runtimeOwners.remove(owner)
        if isBackgrounded, runtimeOwners.isEmpty, !isAudioPlaying { isSuspended = true }
    }

    /// The book was deleted: stop baking it and drop everything kept for it (queue entry,
    /// progress, baked-set mark, and the cache on disk). Safe whether or not it is baking now;
    /// a sentence already in the model finishes but its result is discarded.
    func remove(_ bookID: UUID) async {
        queue.removeAll { $0 == bookID }
        recency[bookID] = nil
        progress[bookID] = nil
        var done = doneBookIDs
        if done.remove(bookID.uuidString) != nil { doneBookIDs = done }
        if bakingBookID == bookID { cancelledBooks.insert(bookID) }
        if let store = stores.removeValue(forKey: bookID) {
            await store.discard()
        } else {
            ProsodyStore.removeCache(bookID: bookID)
        }
    }

    /// Wait for the current run to end (finished, suspended or faulted). Test and
    /// background-task plumbing; a no-op when nothing is running.
    func waitUntilIdle() async { await runTask?.value }

    /// Persist every book's cache now (before the process is suspended).
    func flushAll() async {
        for store in stores.values { await store.flush() }
    }

    // MARK: Driver

    private func kick() {
        guard isAvailable, !isRunning, !isSuspended, !queue.isEmpty else { return }
        isRunning = true
        runTask = Task { await run() }
    }

    private func run() async {
        defer { isRunning = false }
        while !queue.isEmpty, !isSuspended {
            // The book being read first so its enrichment lands first, then most recent.
            guard let bookID = pendingOrder.first else { break }
            bakingBookID = bookID
            let finished = await bake(bookID)
            bakingBookID = nil
            cancelledBooks.remove(bookID)
            // A book preempted by the reader or suspended stays queued; its baked sentences are
            // already in the store, so resuming it later skips them.
            if finished { queue.removeAll { $0 == bookID } }
        }
        if queue.isEmpty { onDrained?() }
    }

    /// Returns false when the pass yielded (to a different book the reader opened, or a
    /// suspension; the book stays queued), true when this book needs no further passes.
    private func bake(_ bookID: UUID) async -> Bool {
        // A book already marked done at this prompt version needs no work at all.
        // Checked here as well as in `enqueue` because the parse is the expensive part:
        // unzipping the EPUB and re-hashing every sentence just to confirm a finished book is
        // finished burned real battery on every launch.
        guard !isBaked(bookID) else {
            progress[bookID] = 1.0
            return true
        }
        guard let input = await loadSentences(bookID) else { return true }
        return await bakeSentences(bookID: bookID, sentences: input.sentences,
                                   positions: input.positions, using: baker)
    }

    /// Flattened sentences of a book, each with its context; nil when the book is gone or
    /// unreadable (it is dropped from the queue).
    private func loadSentences(_ bookID: UUID) async -> BakeInput? {
        if let sentenceSource { return await sentenceSource(bookID) }
        guard let book = fetchBook(bookID) else { return nil }
        let url = book.storedURL
        guard let doc = try? await Task.detached(priority: .utility, operation: {
            try EPUBParser.parse(url: url)
        }).value else { return nil }

        // Contexts are built per CHAPTER (quote state and neighbours never cross a chapter) by
        // the same ProsodyContext.build the playback engine uses, so both paths prompt the
        // model identically.
        var sentences: [(text: String, context: ProsodyContext)] = []
        var positions: [ReadingPosition] = []
        for (chapterIndex, chapter) in doc.chapters.enumerated() {
            let ss = SentenceChunker.sentences(text: chapter.plainText,
                                               tokens: chapter.words, from: 0)
            let contexts = ProsodyContext.build(ss)
            sentences.append(contentsOf: zip(ss, contexts).map { ($0.text, $1) })
            positions.append(contentsOf: ss.map { ReadingPosition(chapter: chapterIndex, token: $0.firstTokenIndex) })
        }
        return (sentences, positions)
    }

    /// The bake loop over a book's already-flattened sentences. Split from `bake(book:using:)`
    /// (which needs a SwiftData `Book` and a stored EPUB) so the loop's stop, fault and
    /// done-marking rules can be driven with injected sentences and a scripted model.
    /// Same return contract as `bake(book:using:)`.
    /// `positions` (one per sentence, ascending) lets the open book bake from the reader's
    /// place forward; without it, or for a book nobody is reading, sentences go in book order.
    func bakeSentences(bookID: UUID, sentences: [(text: String, context: ProsodyContext)],
                       positions: [ReadingPosition]? = nil,
                       using baker: ProsodyBaker) async -> Bool {
        // Deleted while its sentences were loading: nothing to bake, nothing to record.
        guard !cancelledBooks.contains(bookID) else { return true }
        guard !sentences.isEmpty else { markDone(bookID); return true }

        let store = store(for: bookID)
        var completed = 0
        var failures = 0              // sentences whose generation failed (not cached; retried next launch)
        var consecutiveFailures = 0
        let total = sentences.count

        // Visit each sentence once. The cursor starts at the top of the book and, while this
        // book is the one being read, follows the reader: the sentences about to be spoken are
        // baked before anything behind them, and the part already read is picked up last.
        var visited = [Bool](repeating: false, count: total)
        var cursor = 0
        var followedIndex: Int?
        for _ in 0..<total {
            // Yield before every sentence. Stop for good if suspended; hand the pass to a
            // different book the reader just opened (waiting for this book to finish first
            // left the open book unbaked for hours); sleep while the HD voice is speaking so
            // audio gets the device to itself.
            while true {
                if cancelledBooks.contains(bookID) { return true }
                if isSuspended { await store.flush(); return false }
                if let active = activeReadingBookID, active != bookID, queue.contains(active) {
                    await store.flush()
                    return false
                }
                guard isHDSynthesisActive else { break }
                try? await Task.sleep(for: pollInterval)
            }
            // Pick after any wait: the reader may have moved while this pass slept.
            if bookID == activeReadingBookID, let positions, positions.count == total,
               let at = readingPosition {
                let idx = Self.sentenceIndex(containing: at, in: positions)
                if idx != followedIndex { followedIndex = idx; cursor = idx }
            }
            while visited[cursor] { cursor = (cursor + 1) % total }
            visited[cursor] = true
            let (sentence, context) = sentences[cursor]
            if await store.contains(sentence) {
                completed += 1
            } else {
                let began = ContinuousClock.now
                let interval = Log.prosodySignposter.beginInterval("bakeSentence")
                let baked = await baker.bake(sentence, store: store, context: context)
                Log.prosodySignposter.endInterval("bakeSentence", interval)
                // Deleted during the model call: the store already ignores the late write; don't
                // resurrect the book's progress entry either.
                if cancelledBooks.contains(bookID) { return true }
                completed += 1
                if !baked.failed { recordTiming(since: began) }
                if baked.failed {
                    failures += 1
                    consecutiveFailures += 1
                    if consecutiveFailures >= Self.maxConsecutiveFailures {
                        await store.flush()
                        progress[bookID] = Double(completed - failures) / Double(total)
                        if isBackgrounded {
                            // Rate limiting, not a broken model: Foundation Models throttles
                            // background processes on battery. Park the pass until the app is
                            // foregrounded rather than disabling it for the launch.
                            Log.prosody.notice("prosody pass suspended: model refused work in the background")
                            isSuspended = true
                            return false
                        }
                        Log.prosody.error("prosody pass stopped: \(consecutiveFailures) consecutive generation failures")
                        modelFaulted = true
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

        if cancelledBooks.contains(bookID) { return true }
        await store.flush()
        // Only a book with no failed sentences is done. Otherwise it is left unmarked so the
        // next launch re-walks it: baked sentences are skipped via the store, failed ones retry.
        if failures == 0 { markDone(bookID) }
        return true
    }

    /// Index of the sentence the position falls in: the last sentence starting at or before it
    /// (the first sentence when the position precedes them all). `positions` is ascending.
    nonisolated static func sentenceIndex(containing at: ReadingPosition, in positions: [ReadingPosition]) -> Int {
        var lo = 0, hi = positions.count       // first index whose position is > `at`
        while lo < hi {
            let mid = (lo + hi) / 2
            if positions[mid] <= at { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }

    // MARK: Timing

    @ObservationIgnored private var meter = ProsodyBakeMeter()

    /// Rolling generation speed of this launch's pass (see `ProsodyBakeMeter`).
    var bakeStats: ProsodyBakeMeter.Snapshot { meter.snapshot(at: .now) }

    private func recordTiming(since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        meter.record(milliseconds: ms, at: .now)
        guard meter.total % 25 == 0 else { return }
        let stats = meter.snapshot(at: .now)
        Log.prosodySignposter.emitEvent("bakeRate", "\(stats.sentencesPerMinute, format: .fixed(precision: 1)) sentences/min, \(stats.averageMilliseconds, format: .fixed(precision: 0)) ms avg")
        Log.prosody.notice("prosody pass: \(stats.sentencesPerMinute, format: .fixed(precision: 1)) sentences/min, \(stats.averageMilliseconds, format: .fixed(precision: 0)) ms/sentence avg over last \(ProsodyBakeMeter.recentCount), \(stats.total) generated")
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
