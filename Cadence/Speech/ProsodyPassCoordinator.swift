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

    /// 0…1 enrichment progress per book id (1.0 == fully baked).
    ///
    /// Deliberately NOT observed: it changes on every baked sentence, and the Observation
    /// framework tracks a property as a whole, so a view reading `progress[book.id]` was
    /// re-evaluated for every book in the grid on every sentence (the main-thread re-render
    /// storm behind two background CPU-limit kills, TASK-013). Views read `status(for:)`, which
    /// only changes when the text a cell shows changes.
    @ObservationIgnored private(set) var progress: [UUID: Double] = [:] {
        didSet { refreshLabels() }
    }

    /// The book the pass is baking right now. Books are baked one at a time, so
    /// every other queued book is waiting, not stalled; the library shows them as
    /// queued rather than as a spinner stuck at 0%. Not observed, for the reason `progress` is
    /// not: views read `status(for:)`.
    @ObservationIgnored private(set) var bakingBookID: UUID? {
        didSet { refreshLabels() }
    }

    /// What a library cell shows about this book's narration preparation, or nil for nothing.
    struct PrepLabel: Equatable {
        let text: String
        /// True for the book being baked right now (the cell shows a spinner).
        let active: Bool
    }

    /// One book's narration label as an observable of its own, so a cell is re-evaluated only
    /// when ITS label changes: the baking book's text moves one tenth of a percent at a time,
    /// every other cell stays put however many sentences bake.
    @MainActor @Observable
    final class BookPrepStatus {
        fileprivate(set) var label: PrepLabel?
        fileprivate init(label: PrepLabel?) { self.label = label }
    }

    @ObservationIgnored private var statuses: [UUID: BookPrepStatus] = [:]

    /// The observable label for a library cell. Reading it registers nothing on the coordinator
    /// itself, only on the returned status.
    func status(for bookID: UUID) -> BookPrepStatus {
        if let existing = statuses[bookID] { return existing }
        let created = BookPrepStatus(label: label(for: bookID))
        statuses[bookID] = created
        return created
    }

    /// The label a book gets right now. The text is one decimal of a percent: a whole book is
    /// thousands of sentences, so whole percents sat at 0% for minutes and read as stuck.
    /// A finished book, and one that left the queue unfinished (unreadable file, given up), have
    /// none (NAR-7 AC7): nothing more will be done to either until the next launch, so "queued"
    /// would be false for them.
    private func label(for bookID: UUID) -> PrepLabel? {
        guard canPrepare, !doneBookIDs.contains(bookID.uuidString), !leftQueueUnfinished.contains(bookID) else { return nil }
        let p = progress[bookID] ?? 0
        guard p < 1.0 else { return nil }
        guard bakingBookID == bookID else { return PrepLabel(text: "Narration queued", active: false) }
        return PrepLabel(text: "Narration \(p.formatted(.percent.precision(.fractionLength(1))))", active: true)
    }

    /// Re-derives every handed-out label and publishes only the ones that changed.
    private func refreshLabels() {
        for (id, status) in statuses {
            let fresh = label(for: id)
            if status.label != fresh { status.label = fresh }
        }
    }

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

    /// Called when the pass has nothing left to do for now (every book done, the model
    /// faulted, or the user switched preparation off), so the background runner can release its
    /// background time and tasks early.
    var onDrained: (() -> Void)?

    /// UserDefaults key of the "Prepare narration" switch. The one home of the setting: the
    /// settings screen, the background tasks and the reader all read it through this pass.
    static let preparationEnabledKey = "narration.prepareEnabled"

    /// The user's "Prepare narration" switch (default ON). While OFF the pass does no work
    /// (it stops at the next sentence boundary and keeps its queue), no background task is
    /// scheduled or started, and nothing calls Foundation Models; narration itself is untouched
    /// and uses whatever is already cached. Change it through `setPreparationEnabled(_:)`.
    private(set) var isPreparationEnabled = true

    /// Called when preparation is switched OFF, so scheduled background tasks can be cancelled.
    @ObservationIgnored var onPreparationDisabled: (() -> Void)?

    /// Test seams. In the app all three are nil/default.
    /// `availability` replaces the device/test-host check; `sentenceSource` replaces fetching
    /// the SwiftData `Book` and parsing its EPUB.
    private let availability: (() -> Bool)?
    private let sentenceSource: ((UUID) async -> BakeInput?)?
    /// Opens a book's EPUB. `EPUBParser.parse` in the app; a seam so tests can count the parses
    /// and make a book unreadable.
    private let parse: @Sendable (URL) throws -> EPUBDocument
    private let baker: ProsodyBaker
    /// How often a sleeping pass re-checks whether HD speech has stopped.
    private let pollInterval: Duration

    /// Inter-sentence pause so sustained model calls don't overheat the device.
    private let throttle: Duration

    /// Where the baked-book set persists. `.standard` in the app; tests inject a scratch suite.
    private let defaults: UserDefaults

    /// The device's thermal state. The pass sleeps while it is `.serious` or `.critical`.
    /// A seam so tests can heat and cool the "device".
    private let thermalState: () -> ProcessInfo.ThermalState

    init(throttle: Duration = .milliseconds(200), defaults: UserDefaults = .standard,
         pollInterval: Duration = .milliseconds(500),
         baker: ProsodyBaker = .shared,
         availability: (() -> Bool)? = nil,
         thermalState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         parse: @escaping @Sendable (URL) throws -> EPUBDocument = { try EPUBParser.parse(url: $0) },
         sentenceSource: ((UUID) async -> BakeInput?)? = nil) {
        self.throttle = throttle
        self.defaults = defaults
        self.thermalState = thermalState
        self.isPreparationEnabled = (defaults.object(forKey: Self.preparationEnabledKey) as? Bool) ?? true
        self.pollInterval = pollInterval
        self.baker = baker
        self.availability = availability
        self.sentenceSource = sentenceSource
        self.parse = parse
        self.doneCache = Set(defaults.stringArray(forKey: Self.doneKey) ?? [])
    }

    /// Consecutive generation failures that abort the pass for this launch. A run of failures
    /// means the model is down (assets missing, rate limited), not that those sentences are
    /// bad; grinding on would burn battery to bake nothing. The run is still counted against
    /// its sentences (see `maxFailedPasses`) so that a book the model keeps refusing converges.
    static let maxConsecutiveFailures = 10

    /// Passes a sentence's generation may fail, counted per sentence across launches, before
    /// it is stored as "speaks plain" and counts as done. A failure is never cached on its own
    /// (a transient one once poisoned whole books), but without a limit one sentence that fails
    /// every time keeps its book unfinished forever: every launch re-parses it and calls the
    /// model again. A pass counts each failed sentence once, when it ends, when a later sentence
    /// generates, or when a run of failures stops it. A pass that stops for another reason (the
    /// user switched preparation off, the app was suspended, the reader opened another book)
    /// counts nothing: it was interrupted, the sentences did not fail it.
    static let maxFailedPasses = 3
    private(set) var modelFaulted = false {
        didSet { refreshLabels() }
    }

    /// Persisted set of book ids fully baked at the current prompt version.
    private static var doneKey: String { "prosodyBaked.v\(ProsodyStore.promptVersion)" }
    /// Kept in memory as well: every library label reads it on every baked sentence.
    @ObservationIgnored private var doneCache: Set<String> = []
    private var doneBookIDs: Set<String> {
        get { doneCache }
        set { doneCache = newValue; defaults.set(Array(newValue), forKey: Self.doneKey) }
    }

    /// Books the pass took off the queue without finishing them (the file would not open, or a
    /// sentence kept failing): the library shows no label for them. Cleared when one is queued again.
    @ObservationIgnored private var leftQueueUnfinished: Set<UUID> = []

    /// Books whose EPUB failed to open, each with the fingerprint of the file that failed, so a
    /// broken file is not re-opened every launch. Persisted; cleared per book when it opens.
    private static let unreadableKey = "prosodyUnreadable"
    private var unreadableBooks: [String: String] {
        get { defaults.dictionary(forKey: Self.unreadableKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.unreadableKey) }
    }

    /// What identifies this version of the file for `unreadableBooks`: its size, its modification
    /// time and the app build (a parser fix ships with a new build and deserves another try).
    /// Nil when the file cannot be inspected, which is never remembered as unreadable.
    nonisolated static func fileFingerprint(_ url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(size):\(modified.timeIntervalSince1970):\(build)"
    }

    /// Whether the book is persisted as fully baked at the current prompt version.
    func isBaked(_ id: UUID) -> Bool { doneBookIDs.contains(id.uuidString) }

    /// Whether the pass may do work right now: the device can run it and the user has not
    /// switched preparation off.
    var canPrepare: Bool { isPreparationEnabled && isAvailable }

    /// Whether the background pass can run at all on this device. Never under a test host:
    /// the pass would keep the host busy over the DEBUG sample books after the tests finish,
    /// and `xcodebuild test` would never exit (see `AppEnvironment.isRunningTests`).
    var isAvailable: Bool {
        guard !modelFaulted else { return false }
        if let availability { return availability() }
        return !AppEnvironment.isUnitTestHost(environment: ProcessInfo.processInfo.environment) && ProsodyBaker.isModelAvailable
    }

    /// Probes the model again (the app calls this each time it returns to the foreground) and
    /// updates what the library shows. When the model has just become available, the library
    /// joins the queue, exactly as it does at launch.
    func refreshModelAvailability() {
        let wasAvailable = isAvailable
        ProsodyBaker.refreshModelAvailability()
        refreshLabels()
        if !wasAvailable, isAvailable { enqueue(entries: libraryEntries()) }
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
        guard canPrepare else { return }
        let done = doneBookIDs
        for entry in entries where !done.contains(entry.id.uuidString) {
            recency[entry.id] = max(recency[entry.id] ?? .distantPast, entry.recency)
            if !queue.contains(entry.id) {
                queue.append(entry.id)
                leftQueueUnfinished.remove(entry.id)
                if progress[entry.id] == nil { progress[entry.id] = 0 }
            }
        }
        kick()
    }

    /// The user's "Prepare narration" switch. OFF: the pass stops at the next sentence
    /// boundary (the sentence in the model finishes, everything baked is cached) and the
    /// scheduled background tasks are cancelled. ON again: the library is queued afresh and
    /// the pass resumes from the cache.
    func setPreparationEnabled(_ enabled: Bool) {
        guard enabled != isPreparationEnabled else { return }
        isPreparationEnabled = enabled
        defaults.set(enabled, forKey: Self.preparationEnabledKey)
        refreshLabels()
        if enabled {
            enqueue(entries: libraryEntries())
        } else {
            onPreparationDisabled?()
        }
    }

    /// Every book in the open library, for re-queuing after the switch comes back ON (books
    /// offered while it was OFF were not queued).
    private func libraryEntries() -> [Entry] {
        guard let context else { return [] }
        do {
            return try context.fetch(FetchDescriptor<Book>()).map(Entry.init)
        } catch {
            Log.prosody.error("could not list the library to resume preparation: \(String(describing: error), privacy: .public)")
            return []
        }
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
        // Nothing of the book outlives it: its label object and its unreadable-file entry.
        statuses[bookID] = nil
        leftQueueUnfinished.remove(bookID)
        if unreadableBooks[bookID.uuidString] != nil { unreadableBooks[bookID.uuidString] = nil }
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
        guard canPrepare, !isRunning, !isSuspended, !queue.isEmpty else { return }
        isRunning = true
        runTask = Task { await run() }
    }

    private func run() async {
        defer { isRunning = false }
        while !queue.isEmpty, !isSuspended, isPreparationEnabled {
            // The book being read first so its enrichment lands first, then most recent.
            guard let bookID = pendingOrder.first else { break }
            bakingBookID = bookID
            let finished = await bake(bookID)
            bakingBookID = nil
            cancelledBooks.remove(bookID)
            // A book preempted by the reader or suspended stays queued; its baked sentences are
            // already in the store, so resuming it later skips them.
            if finished {
                queue.removeAll { $0 == bookID }
                // Out of the queue without being done (unreadable, given up for this launch): no label.
                if !isBaked(bookID) { leftQueueUnfinished.insert(bookID); refreshLabels() }
            }
        }
        if queue.isEmpty || !isPreparationEnabled { onDrained?() }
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
        // A file that failed to open stays failed until it changes (or the app does): without
        // this, every launch unzipped and re-failed the same EPUB.
        let fingerprint = Self.fileFingerprint(url)
        if let fingerprint, unreadableBooks[bookID.uuidString] == fingerprint {
            Log.prosody.notice("prosody pass: skipping a book that did not open last time and has not changed")
            return nil
        }
        let parse = self.parse
        let doc: EPUBDocument
        do {
            doc = try await Task.detached(priority: .utility, operation: { try parse(url) }).value
        } catch {
            Log.prosody.error("prosody pass: book did not open: \(error.localizedDescription, privacy: .public)")
            if let fingerprint { unreadableBooks[bookID.uuidString] = fingerprint }
            return nil
        }
        if unreadableBooks[bookID.uuidString] != nil { unreadableBooks[bookID.uuidString] = nil }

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
        var failures = 0              // sentences whose generation failed (not cached; retried next pass)
        var consecutiveFailures = 0
        // The failed sentences not yet counted. Each is held against its sentence
        // (`ProsodyStore.recordFailedPass`) when a later sentence generates, when a run of
        // failures stops the pass, or when the pass ends. A suspension, switch-off, yield or
        // delete drops them: those interrupted the pass, the sentences did not fail it.
        var failedRun: [String] = []
        // Sentences already counted in THIS pass. A sentence that occurs twice in a book and
        // fails both times is one failed pass, not two (the cap is passes, not occurrences).
        var countedThisPass: Set<String> = []
        var heatNoted = false
        let total = sentences.count

        // Visit each sentence once. The cursor starts at the top of the book and, while this
        // book is the one being read, follows the reader: the sentences about to be spoken are
        // baked before anything behind them, and the part already read is picked up last.
        var visited = [Bool](repeating: false, count: total)
        var cursor = 0
        var followedIndex: Int?
        for _ in 0..<total {
            // Yield before every sentence. Stop for good if suspended or switched off by the
            // user; hand the pass to a different book the reader just opened (waiting for this
            // book to finish first left the open book unbaked for hours); sleep while the HD
            // voice is speaking so audio gets the device to itself, and while the device is hot.
            while true {
                if cancelledBooks.contains(bookID) { return true }
                if isSuspended || !isPreparationEnabled { await store.flush(); return false }
                if let active = activeReadingBookID, active != bookID, queue.contains(active) {
                    await store.flush()
                    return false
                }
                let hot = isThermallyConstrained
                guard isHDSynthesisActive || hot else { break }
                if hot, !heatNoted {
                    heatNoted = true
                    Log.prosody.notice("prosody pass paused: device is hot")
                }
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
                    failedRun.append(sentence)
                    consecutiveFailures += 1
                    if consecutiveFailures >= Self.maxConsecutiveFailures {
                        // Count the run before the pass stops. Otherwise a model that is down
                        // (or throttling the background) ends every pass on the same sentences,
                        // none of them is ever counted, and the book can never finish.
                        failures -= await holdFailedPasses(&failedRun, counted: &countedThisPass, store: store)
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
                    failures -= await holdFailedPasses(&failedRun, counted: &countedThisPass, store: store)
                }
                try? await Task.sleep(for: throttle)   // don't cook the device
            }
            // Failed sentences do not count as baked, so a book with failures still to retry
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
        failures -= await holdFailedPasses(&failedRun, counted: &countedThisPass, store: store)
        await store.flush()
        // A book is done when no sentence is left to retry. A sentence that failed fewer than
        // `maxFailedPasses` passes is left unmarked so the next pass retries it (baked ones are
        // skipped via the store); one that reached the limit was stored plain and no longer counts.
        if failures == 0 { markDone(bookID) }
        return true
    }

    /// Whether the device is hot enough (`.serious`, `.critical`) that the pass should rest.
    private var isThermallyConstrained: Bool {
        switch thermalState() {
        case .serious, .critical: true
        default: false
        }
    }

    /// Counts one failed pass against each sentence in the run, and stores as "speaks plain" any
    /// that reached `maxFailedPasses`, so they stop holding their book unfinished. A sentence
    /// already in `counted` (an earlier occurrence failed in this same pass) is not counted again.
    /// Returns how many of the run's sentences that settled. Empties the run.
    private func holdFailedPasses(_ run: inout [String], counted: inout Set<String>,
                                  store: ProsodyStore) async -> Int {
        defer { run.removeAll() }
        var settled = 0
        let bySentence = Dictionary(grouping: run) { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for (sentence, occurrences) in bySentence {
            guard counted.insert(sentence).inserted else { continue }
            let count = await store.recordFailedPass(for: sentence)
            guard count >= Self.maxFailedPasses else { continue }
            Log.prosody.notice("prosody pass: a sentence failed \(count) passes; speaking it plain")
            await store.store(ssml: ProsodyBaker.wrap(sentence), for: sentence)
            settled += occurrences.count
        }
        return settled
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
