import Testing
import Foundation
import UIKit
import SwiftUI
import SwiftData
import Observation
import BackgroundTasks
@testable import Cadence

/// TASK-013 blind QA (Worf). Written without reading the implementer's tests first, then checked
/// against the FRD (NAR-7 AC1-AC6). Every test names the code change that turns it red.
///
/// Observation rules used throughout: persistence is read through a FRESH `ProsodyStore` or a
/// FRESH coordinator over the same defaults (never an in-memory array); counts are deltas of the
/// scripted model's prompt log, with the survivors' identity checked; expected values are literals.

// MARK: - Rig

/// A scripted model that fails by sentence (not by call order), so a "stubborn sentence" stays
/// stubborn however the pass reorders its work.
@MainActor
private final class QA13Model {
    struct Transient: Error {}
    let texts: [String]
    private(set) var prompts: [String] = []
    /// Sentences (substring of the prompt) that always fail.
    var failing: Set<String> = []
    /// When false the factory hands out no session at all (model unavailable).
    var available = true
    var delay: Duration = .zero
    /// Runs inside the model call, once per call, with the zero-based call index.
    var onRespond: ((Int) async -> Void)?

    init(texts: [String]) { self.texts = texts }

    /// How many times the model was asked about this exact sentence.
    func asks(_ text: String) -> Int { prompts.filter { $0.contains(text) }.count }

    func makeSession() -> (any ProsodyModelSession)? { available ? Session(model: self) : nil }

    static func enriched(_ text: String) -> String {
        "<speak>" + text.replacingOccurrences(
            of: "there", with: "<emphasis level=\"moderate\">there</emphasis>") + "</speak>"
    }

    fileprivate func respond(_ prompt: String) async throws -> String {
        let index = prompts.count
        prompts.append(prompt)
        if let onRespond { await onRespond(index) }
        if delay > .zero { try? await Task.sleep(for: delay) }
        if failing.contains(where: { prompt.contains($0) }) { throw Transient() }
        return Self.enriched(texts.first { prompt.contains($0) } ?? "")
    }

    @MainActor
    private final class Session: ProsodyModelSession {
        let model: QA13Model
        init(model: QA13Model) { self.model = model }
        func respond(to prompt: String) async throws -> String { try await model.respond(prompt) }
    }
}

@MainActor
private final class QA13Thermal { var state: ProcessInfo.ThermalState = .nominal }

/// One "device": a defaults suite that outlives each simulated launch, one book, a model, and a
/// sentence source that counts parses.
@MainActor
private final class QA13Device {
    let suite = "QATask013.\(UUID().uuidString)"
    let defaults: UserDefaults
    let bookID = UUID()
    let texts: [String]
    let model: QA13Model
    let thermal = QA13Thermal()
    private(set) var loads = 0

    init(texts: [String]) {
        self.texts = texts
        model = QA13Model(texts: texts)
        let d = UserDefaults(suiteName: suite) ?? .standard
        d.removePersistentDomain(forName: suite)
        defaults = d
    }

    /// A fresh app launch over the same defaults and the same on-disk caches.
    func launch() -> ProsodyPassCoordinator {
        let texts = self.texts
        return ProsodyPassCoordinator(
            throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
            baker: ProsodyBaker(makeSession: model.makeSession),
            availability: { true },
            thermalState: { [thermal] in thermal.state },
            sentenceSource: { [weak self] _ in
                self?.loads += 1
                return (texts.map { (text: $0, context: ProsodyContext.standalone) },
                        texts.indices.map { ProsodyPassCoordinator.ReadingPosition(chapter: 0, token: $0 * 10) })
            })
    }

    var entry: ProsodyPassCoordinator.Entry { .init(id: bookID, recency: .now) }

    /// One full launch: enqueue the library and let the pass run until it stops.
    @discardableResult
    func runLaunch() async -> ProsodyPassCoordinator {
        let pass = launch()
        pass.enqueue(entries: [entry])
        await pass.waitUntilIdle()
        return pass
    }

    func cleanUp() {
        ProsodyStore.removeCache(bookID: bookID)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private func qa13Wait(_ condition: @MainActor () -> Bool, _ what: String) async {
    for _ in 0..<1000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out waiting for \(what)")
}

private final class QA13Task: NarrationPrepareTaskHandle {
    var expirationHandler: (() -> Void)?
    let progress = Progress()
    private(set) var completions: [Bool] = []
    func setTaskCompleted(success: Bool) { completions.append(success) }
    func updateTitle(_ title: String, subtitle: String) {}
}

private let qa13Alpha = "Hello there, friend alpha."
private let qa13Bravo = "Hello there, friend bravo."
private let qa13Charlie = "Hello there, friend charlie."
private let qa13Delta = "Hello there, friend delta."

// MARK: - AC1: retry cap

@MainActor
struct QATask013RetryCapTests {

    /// OC-NAR7-AC1. given a book whose middle sentence always fails, when four launches run, then
    /// the sentence is asked on launches 1, 2 and 3 only (0/1/max/max+1), the count persists
    /// across fresh stores, the plain fallback lands on the third and the book is done.
    /// Red if: `maxFailedPasses` 3 -> 4 (book still open after launch 3, asked a 4th time), the
    /// count is not flushed (fresh store reads 0), or the plain store is skipped.
    @Test func aStubbornSentenceIsAskedThreeTimesThenSpokenPlainAndTheBookIsDone() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Charlie])
        defer { device.cleanUp() }
        device.model.failing = [qa13Bravo]

        var promptsPerLaunch: [Int] = []
        for launch in 1...4 {
            let before = device.model.prompts.count
            let pass = await device.runLaunch()
            promptsPerLaunch.append(device.model.prompts.count - before)

            let freshStore = ProsodyStore(bookID: device.bookID)           // not the pass's own store
            let freshPass = device.launch()                                // not this launch's coordinator
            switch launch {
            case 1, 2:
                #expect(await freshStore.failedPassCount(for: qa13Bravo) == launch, "launch \(launch)")
                #expect(await freshStore.ssml(for: qa13Bravo) == nil, "launch \(launch)")
                #expect(!freshPass.isBaked(device.bookID), "launch \(launch)")
            default:
                #expect(await freshStore.failedPassCount(for: qa13Bravo) == 0, "launch \(launch)")
                #expect(await freshStore.ssml(for: qa13Bravo) == "<speak>Hello there, friend bravo.</speak>")
                #expect(freshPass.isBaked(device.bookID), "launch \(launch)")
                #expect(!pass.hasPendingWork, "launch \(launch)")
            }
            // Survivors keep their real enrichment through every launch.
            #expect(await freshStore.ssml(for: qa13Alpha) == QA13Model.enriched(qa13Alpha))
            #expect(await freshStore.ssml(for: qa13Charlie) == QA13Model.enriched(qa13Charlie))
        }
        #expect(promptsPerLaunch == [3, 1, 1, 0])
        #expect(device.loads == 3)                      // the fourth launch never parsed the book
        #expect(device.model.asks(qa13Bravo) == 3)
        #expect(device.model.asks(qa13Alpha) == 1)
        #expect(device.model.asks(qa13Charlie) == 1)
    }

    /// OC-NAR7-AC1 negative. given a sentence that fails twice and then generates, when the third
    /// launch runs, then it is stored with its REAL enrichment (never plain) and the count is gone.
    /// Red if: a failure inside the cap is stored plain early, or success does not clear the count.
    @Test func aSentenceThatRecoversInsideTheCapKeepsItsRealEnrichment() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo])
        defer { device.cleanUp() }
        device.model.failing = [qa13Bravo]
        await device.runLaunch()
        await device.runLaunch()
        device.model.failing = []
        await device.runLaunch()

        let fresh = ProsodyStore(bookID: device.bookID)
        #expect(await fresh.ssml(for: qa13Bravo) == QA13Model.enriched(qa13Bravo))
        #expect(await fresh.failedPassCount(for: qa13Bravo) == 0)
        #expect(device.launch().isBaked(device.bookID))
        #expect(device.model.asks(qa13Bravo) == 3)
    }

    /// OC-NAR7-AC1. given a failing sentence that is the LAST in the book (the pass ends on it),
    /// when launches run, then it still counts once per pass and settles on the third.
    /// Red if: the end-of-pass `holdFailedPasses` is dropped (trailing failures never counted).
    @Test func aFailureAtTheVeryEndOfTheBookIsStillCounted() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo])
        defer { device.cleanUp() }
        device.model.failing = [qa13Bravo]
        for _ in 1...3 { await device.runLaunch() }
        #expect(await ProsodyStore(bookID: device.bookID).ssml(for: qa13Bravo) == "<speak>Hello there, friend bravo.</speak>")
        #expect(device.launch().isBaked(device.bookID))
    }

    /// OC-NAR7-AC1 boundary. given EVERY sentence failing, when three launches run (twelve
    /// sentences: the first ten fault the pass, the rest follow), then every sentence ends plain
    /// and the book is done, with no sentence asked more than three times.
    /// Red if: the 10-failure path stops the pass without counting (the book never converges).
    @Test func aModelThatFailsEverythingStillLetsTheBookConvergeAndNoSentenceIsAskedMoreThanThreeTimes() async {
        let texts = (0..<12).map { "Hello there, friend n\(String(format: "%02d", $0))." }
        let device = QA13Device(texts: texts)
        defer { device.cleanUp() }
        device.model.failing = Set(texts)
        for _ in 1...8 { await device.runLaunch() }

        let fresh = ProsodyStore(bookID: device.bookID)
        for t in texts {
            #expect(await fresh.ssml(for: t) == "<speak>\(t)</speak>", "\(t)")
            #expect(device.model.asks(t) <= 3, "\(t) asked \(device.model.asks(t))")
        }
        #expect(device.launch().isBaked(device.bookID))
    }

    /// OC-NAR7-AC1 (spec: a pass counts each sentence once). given the same sentence appears
    /// twice in a book and always fails, when ONE pass runs, then its count is 1.
    /// Known defect QA13-D1: `holdFailedPasses` runs between the two occurrences, so the same
    /// pass counts the sentence twice and a repeated sentence settles in 2 passes, not 3.
    /// withKnownIssue turns red the day this is fixed, so the marker cannot rot.
    @Test func aRepeatedFailingSentenceIsCountedOncePerPass() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Alpha, qa13Charlie])
        defer { device.cleanUp() }
        device.model.failing = [qa13Alpha]
        await device.runLaunch()
        let count = await ProsodyStore(bookID: device.bookID).failedPassCount(for: qa13Alpha)
        withKnownIssue("QA13-D1: a sentence repeated in one book is counted once per occurrence-run, not once per pass") {
            #expect(count == 1)
        }
    }

    /// OC-NAR7-AC1 (interrupted passes count nothing). given the user switches preparation off
    /// DURING a failing sentence, when the pass stops, then no failure is recorded and the sentence
    /// is asked again, once, after switching on.
    /// Red if: the switch-off path counts the trailing run.
    @Test func aPassStoppedBySwitchOffCountsNothing() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Charlie])
        defer { device.cleanUp() }
        device.model.failing = [qa13Alpha]
        let pass = device.launch()
        device.model.onRespond = { index in if index == 0 { pass.setPreparationEnabled(false) } }
        pass.enqueue(entries: [device.entry])
        await pass.waitUntilIdle()

        #expect(device.model.prompts.count == 1)
        let fresh = ProsodyStore(bookID: device.bookID)
        #expect(await fresh.failedPassCount(for: qa13Alpha) == 0)
        #expect(await fresh.ssml(for: qa13Alpha) == nil)
        #expect(!device.launch().isBaked(device.bookID))
    }
}

// MARK: - AC2: done is remembered

@MainActor
struct QATask013DoneTests {

    /// OC-NAR7-AC2. given a finished book, when the app launches again, then the book is not
    /// parsed, the model is not asked, the cell label is gone and nothing is pending; the done
    /// mark lives under the prompt-versioned key.
    /// Red if: `bake` parses before checking `isBaked` (loads becomes 2), `enqueue` queues done
    /// books, or the done key loses its `.v<promptVersion>` suffix.
    @Test func aFinishedBookCostsNothingOnTheNextLaunchAndIsRememberedPerPromptVersion() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo])
        defer { device.cleanUp() }
        await device.runLaunch()
        #expect(device.loads == 1)
        #expect(device.model.prompts.count == 2)

        let versionedKey = "prosodyBaked.v\(ProsodyStore.promptVersion)"
        #expect(device.defaults.stringArray(forKey: versionedKey) == [device.bookID.uuidString])
        #expect(device.defaults.stringArray(forKey: "prosodyBaked") == nil)

        let second = await device.runLaunch()
        #expect(device.loads == 1)
        #expect(device.model.prompts.count == 2)
        #expect(!second.hasPendingWork)
        let label = second.status(for: device.bookID).label
        withKnownIssue("QA13-D2: a book finished in an EARLIER launch is never seeded as progress 1.0, so its cell reads 'Narration queued' on every launch (pre-existing at 5fef114)") {
            #expect(label == nil)
        }
    }

    /// OC-NAR7-AC2 (done key versioned on promptVersion). given a done mark written under the
    /// PREVIOUS prompt version, when the app launches, then the book is walked again (the old
    /// version's mark does not count); a mark under the current version does suppress the walk.
    /// Red if: the done set ignores the prompt version.
    @Test func aDoneMarkFromAnOlderPromptVersionDoesNotCount() async {
        let old = QA13Device(texts: [qa13Alpha])
        defer { old.cleanUp() }
        old.defaults.set([old.bookID.uuidString], forKey: "prosodyBaked.v\(ProsodyStore.promptVersion - 1)")
        #expect(!old.launch().isBaked(old.bookID))
        await old.runLaunch()
        #expect(old.loads == 1)
        #expect(old.model.prompts.count == 1)

        let current = QA13Device(texts: [qa13Alpha])
        defer { current.cleanUp() }
        current.defaults.set([current.bookID.uuidString], forKey: "prosodyBaked.v\(ProsodyStore.promptVersion)")
        #expect(current.launch().isBaked(current.bookID))
        await current.runLaunch()
        #expect(current.loads == 0)
        #expect(current.model.prompts.isEmpty)
    }

    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    /// OC-NAR7-AC2 (unreadable remembered per file). given an unreadable EPUB, when launches run,
    /// then it is parsed once; a changed modification time ALONE (same size) re-opens it, and an
    /// untouched file does not. Also pins the stale-label side: the label of a book that will
    /// never bake must not read "queued" forever (QA13-D3, known issue).
    /// Red if: the fingerprint drops the mtime (the second change would not re-parse), or the
    /// unreadable mark is not persisted (launch 2 parses again).
    @Test func anUnreadableBookIsReopenedWhenOnlyItsModificationTimeChanges() async throws {
        let container = try ModelContainer(
            for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let book = Book(title: "Broken", author: "Nobody", storedFilename: "qa13-\(UUID().uuidString).epub")
        container.mainContext.insert(book)
        try FileManager.default.createDirectory(at: .booksDirectory, withIntermediateDirectories: true)
        try Data("not a zip".utf8).write(to: book.storedURL)
        let suite = "QATask013.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer {
            try? FileManager.default.removeItem(at: book.storedURL)
            ProsodyStore.removeCache(bookID: book.id)
            defaults.removePersistentDomain(forName: suite)
        }
        let parses = Tally()
        func launch() -> ProsodyPassCoordinator {
            let pass = ProsodyPassCoordinator(
                throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5), availability: { true },
                parse: { _ in parses.bump(); throw EPUBParser.ParseError.notAZip })
            pass.setContext(container.mainContext)
            return pass
        }
        let entry = ProsodyPassCoordinator.Entry(id: book.id, recency: .now)
        func run() async -> ProsodyPassCoordinator {
            let p = launch(); p.enqueue(entries: [entry]); await p.waitUntilIdle(); return p
        }

        _ = await run()
        #expect(parses.count == 1)
        let again = await run()
        #expect(parses.count == 1)
        #expect(!again.hasPendingWork)

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: book.storedURL.path)
        _ = await run()
        #expect(parses.count == 2)                      // same bytes, new mtime: tried again
        _ = await run()
        #expect(parses.count == 2)                      // and remembered again

        let label = again.status(for: book.id).label
        withKnownIssue("QA13-D3: an unreadable book keeps the 'Narration queued' label although nothing will ever bake it") {
            #expect(label == nil)
        }
    }
}

// MARK: - AC3: the switch

@MainActor
struct QATask013SwitchTests {

    /// OC-NAR7-AC3 default + persistence. given a fresh install, when the coordinator is built,
    /// then the switch is ON; flipping it OFF is read by a FRESH coordinator over the same defaults
    /// (and does no work); flipping it back ON is read ON.
    /// Red if: the default becomes false, the value is not persisted under "narration.prepareEnabled",
    /// or enqueue ignores the switch at launch.
    @Test func theSwitchDefaultsOnAndSurvivesRelaunch() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo])
        defer { device.cleanUp() }
        #expect(device.launch().isPreparationEnabled)
        #expect(device.defaults.object(forKey: "narration.prepareEnabled") == nil)

        device.launch().setPreparationEnabled(false)
        #expect(device.defaults.object(forKey: "narration.prepareEnabled") as? Bool == false)
        let off = await device.runLaunch()
        #expect(!off.isPreparationEnabled)
        #expect(!off.canPrepare)
        #expect(device.loads == 0)
        #expect(device.model.prompts.isEmpty)
        #expect(off.status(for: device.bookID).label == nil)

        off.setPreparationEnabled(true)
        #expect(device.launch().isPreparationEnabled)
        #expect(device.defaults.object(forKey: "narration.prepareEnabled") as? Bool == true)
    }

    /// OC-NAR7-AC3 mid-sentence. given the switch flips OFF while the model is answering sentence 1
    /// of 4, when the pass stops, then exactly that one sentence was asked, it is saved (the
    /// in-flight answer finishes), nothing else is saved, the book stays queued, and switching ON
    /// resumes WITHOUT re-asking the saved sentence.
    /// Red if: the loop does not re-check the switch each sentence (more than 1 ask), the in-flight
    /// answer is discarded (alpha missing from the fresh store), or resume restarts from zero.
    @Test func flippingOffMidSentenceStopsAtTheNextBoundaryAndResumesFromTheSavedSentences() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Charlie, qa13Delta])
        defer { device.cleanUp() }
        let pass = device.launch()
        device.model.onRespond = { index in if index == 0 { pass.setPreparationEnabled(false) } }
        pass.enqueue(entries: [device.entry])
        await pass.waitUntilIdle()

        #expect(device.model.prompts.count == 1)
        let fresh = ProsodyStore(bookID: device.bookID)
        #expect(await fresh.ssml(for: qa13Alpha) == QA13Model.enriched(qa13Alpha))
        #expect(await fresh.ssml(for: qa13Bravo) == nil)
        #expect(pass.hasPendingWork)
        #expect(pass.status(for: device.bookID).label == nil)
        #expect(!device.launch().isBaked(device.bookID))

        device.model.onRespond = nil
        pass.setPreparationEnabled(true)
        await pass.waitUntilIdle()
        #expect(pass.isBaked(device.bookID))
        #expect(device.model.prompts.count == 4)
        #expect(device.model.asks(qa13Alpha) == 1)
    }

    /// OC-NAR7-AC3 books added while OFF. given OFF at launch and a library with a book, when the
    /// switch comes ON, then the library joins the queue and the book bakes.
    /// Red if: `setPreparationEnabled(true)` does not re-queue the library (books offered while OFF
    /// were dropped by `enqueue`).
    @Test func switchingOnQueuesTheBooksThatWereOfferedWhileOff() async throws {
        let container = try ModelContainer(
            for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let book = Book(title: "Late", author: "A", storedFilename: "qa13-\(UUID().uuidString).epub")
        container.mainContext.insert(book)
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo])
        defer { device.cleanUp(); ProsodyStore.removeCache(bookID: book.id) }
        device.defaults.set(false, forKey: "narration.prepareEnabled")
        let pass = device.launch()
        pass.setContext(container.mainContext)
        pass.enqueue([book])
        #expect(!pass.hasPendingWork)
        #expect(device.model.prompts.isEmpty)

        pass.setPreparationEnabled(true)
        await qa13Wait({ pass.isBaked(book.id) }, "the late book to bake")
        #expect(device.model.prompts.count == 2)
    }

    /// OC-NAR7-AC3 flip while a background task runs. given the overnight task is running the
    /// pass and the user switches OFF after the second sentence, when the task winds down, then it
    /// completes exactly once, asks for no further run (nothing submitted), no third sentence was
    /// asked, and the grant/runtime are released (a later foreground run is not blocked).
    /// Red if: `runOvernightPass` reschedules while OFF, hangs on `waitUntilIdle`, or the pass
    /// ignores the switch while a task owns the runtime.
    @Test func flippingOffWhileTheOvernightTaskRunsStopsItWithoutReschedulingIt() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Charlie, qa13Delta])
        defer { device.cleanUp() }
        let pass = device.launch()
        var submitted: [String] = []
        let tasks = ProsodyBackgroundTasks(pass: pass, progressInterval: .milliseconds(5),
                                           submit: { submitted.append($0.identifier) }, cancel: { _ in })
        device.model.onRespond = { index in if index == 1 { pass.setPreparationEnabled(false) } }
        let task = QA13Task()

        await tasks.runOvernightPass(task, entries: [device.entry])

        #expect(task.completions == [false])            // not finished, but it ran to a clean end
        #expect(submitted.isEmpty)
        #expect(device.model.prompts.count == 2)
        #expect(await ProsodyStore(bookID: device.bookID).ssml(for: qa13Bravo) == QA13Model.enriched(qa13Bravo))

        // Not wedged: switch ON again and the foreground pass finishes the book.
        device.model.onRespond = nil
        pass.setPreparationEnabled(true)
        await pass.waitUntilIdle()
        #expect(pass.isBaked(device.bookID))
        #expect(device.model.prompts.count == 4)
    }

    /// OC-NAR7-AC3 ON path, same task, switch stays ON. given the overnight task runs a book to
    /// the end, when it finishes, then it completes with success and schedules nothing more.
    /// Red if: the OFF guard in `scheduleOvernight` also blocks the ON path, or the success
    /// flag is inverted.
    @Test func theOvernightTaskStillFinishesAndReportsSuccessWhileOn() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo])
        defer { device.cleanUp() }
        let pass = device.launch()
        var submitted: [String] = []
        let tasks = ProsodyBackgroundTasks(pass: pass, progressInterval: .milliseconds(5),
                                           submit: { submitted.append($0.identifier) }, cancel: { _ in })
        let task = QA13Task()
        await tasks.runOvernightPass(task, entries: [device.entry])
        #expect(task.completions == [true])
        #expect(submitted.isEmpty)
        #expect(pass.isBaked(device.bookID))

        // And the ON path still schedules: a pending overnight request is submitted once.
        tasks.scheduleOvernight()
        #expect(submitted == [NarrationTaskID.overnight])
    }

    /// OC-NAR7-AC3 continued task. given OFF, when the user taps "Finish preparing narration"
    /// (`startPrepare`) or the overnight request is scheduled, then neither reaches the system.
    /// Red if: either guard is removed.
    @Test func offBlocksBothBackgroundSubmissions() {
        let device = QA13Device(texts: [qa13Alpha])
        defer { device.cleanUp() }
        let pass = device.launch()
        var submitted: [String] = []
        let tasks = ProsodyBackgroundTasks(pass: pass, submit: { submitted.append($0.identifier) }, cancel: { _ in })
        pass.setPreparationEnabled(false)
        tasks.scheduleOvernight()
        tasks.startPrepare()
        #expect(submitted.isEmpty)
        pass.setPreparationEnabled(true)
        tasks.scheduleOvernight()
        #expect(submitted == [NarrationTaskID.overnight])
    }

    /// OC-NAR7-AC3 wiring (the real Settings screen). given a fresh install, when LibrarySettingsView
    /// is hosted, then a "Prepare narration" switch is on screen, ON, and flipping it turns the
    /// library's pass OFF and persists it.
    /// Red if: the Toggle is removed from LibrarySettingsView, is bound to the wrong object, or the
    /// default flips.
    @Test func theSettingsScreenShowsThePrepareNarrationSwitchAndItDrivesThePass() async throws {
        let key = "narration.prepareEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }

        let library = LibraryStore()
        #expect(library.prosodyPass.isPreparationEnabled)
        let host = UIHostingController(rootView: LibrarySettingsView(library: library))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 2400))
        window.rootViewController = host
        window.makeKeyAndVisible()
        for _ in 0..<30 { host.view.layoutIfNeeded(); try? await Task.sleep(for: .milliseconds(30)) }

        func switches(in view: UIView) -> [UISwitch] {
            (view as? UISwitch).map { [$0] } ?? view.subviews.flatMap { switches(in: $0) }
        }
        let all = switches(in: host.view)
        print("QA13-SWITCHES count=\(all.count)")
        // Settings order: "Prefer HD voice" (New Books), then "Prepare narration" (Narration).
        #expect(all.count == 2, "expected exactly the HD and Prepare narration switches")
        let prepare = try #require(all.last, "no switch for Prepare narration on the Settings screen")
        #expect(prepare.isOn)

        prepare.setOn(false, animated: false)
        prepare.sendActions(for: .valueChanged)
        await qa13Wait({ !library.prosodyPass.isPreparationEnabled }, "the switch to reach the pass")
        #expect(UserDefaults.standard.object(forKey: key) as? Bool == false)
        library.prosodyPass.setPreparationEnabled(true)
        window.isHidden = true
    }

    /// OC-NAR7-AC3/AC4 wiring. given the reader opens a book, when the switch is OFF/ON, then the
    /// enricher the reader speaks through reports generation disallowed/allowed.
    /// Red if: `ReadingSession` stops wiring `allowsGeneration` (default `{ true }` stays, so the
    /// reader's look-ahead keeps calling the model with the switch OFF).
    @Test func theReaderGeneratesOnlyWhileTheSwitchIsOn() throws {
        let key = "narration.prepareEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let container = try ModelContainer(
            for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let book = Book(title: "Wire", author: "A", storedFilename: "qa13-wire.epub")
        container.mainContext.insert(book)
        let library = LibraryStore()
        let session = ReadingSession(book: book, context: container.mainContext, library: library)
        let enricher = try #require(session.appleEngine.enricher)
        defer { library.prosodyPass.setPreparationEnabled(true) }

        library.prosodyPass.setPreparationEnabled(true)
        #expect(enricher.allowsGeneration())
        library.prosodyPass.setPreparationEnabled(false)
        #expect(!enricher.allowsGeneration())
        library.prosodyPass.setPreparationEnabled(true)
        #expect(enricher.allowsGeneration())
    }
}

// MARK: - AC4: narration with the switch off

@MainActor
struct QATask013NarrationOffTests {

    /// OC-NAR7-AC4. given the switch is OFF, when the reader asks for a cached and an uncached
    /// sentence, then the cached one is enriched, the uncached one is plain, the model is never
    /// created or asked, and nothing is saved as plain; when ON, the same uncached sentence is
    /// enriched and saved.
    /// Red if: `allowsGeneration` is ignored (a model ask appears), the miss is cached as plain
    /// (store.contains true while OFF), or ON stops generating.
    @Test func offSpeaksCachedEnrichedAndTheRestPlainWithoutTheModelThenOnEnriches() async {
        let model = QA13Model(texts: [qa13Alpha, qa13Bravo])
        let enricher = ProsodyEnricher(baker: ProsodyBaker(makeSession: model.makeSession))
        let bookID = UUID()
        defer { ProsodyStore.removeCache(bookID: bookID) }
        let store = ProsodyStore(bookID: bookID)
        await store.store(ssml: QA13Model.enriched(qa13Alpha), for: qa13Alpha)
        enricher.store = store
        var allowed = false
        enricher.allowsGeneration = { allowed }

        let hit = await enricher.enrichSentence(qa13Alpha)
        let miss = await enricher.enrichSentence(qa13Bravo)
        #expect(hit.wasEnriched)
        #expect(hit.text == QA13Model.enriched(qa13Alpha))
        #expect(!miss.wasEnriched)
        #expect(miss.text == "<speak>Hello there, friend bravo.</speak>")
        try? await Task.sleep(for: .milliseconds(50))   // any detached look-ahead would have landed
        #expect(model.prompts.isEmpty)
        #expect(!(await store.contains(qa13Bravo)))

        allowed = true
        let now = await enricher.enrichSentence(qa13Bravo)
        #expect(now.wasEnriched)
        #expect(model.asks(qa13Bravo) == 1)
        #expect(await store.ssml(for: qa13Bravo) == QA13Model.enriched(qa13Bravo))
    }
}

// MARK: - AC5: heat

@MainActor
struct QATask013ThermalTests {

    /// OC-NAR7-AC5 (all four states). given the device is in a thermal state, when the pass runs,
    /// then serious and critical make no model call at all and the pass resumes by itself once the
    /// device cools; nominal and fair run straight through.
    /// Red if: `.serious` or `.critical` is dropped from the constrained set, or the pass never
    /// re-checks the thermal state (never resumes).
    @Test(arguments: [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical])
    func thePassRestsAtSeriousAndCriticalAndResumesWhenItCools(state: ProcessInfo.ThermalState) async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Charlie])
        defer { device.cleanUp() }
        device.thermal.state = state
        let pass = device.launch()
        pass.enqueue(entries: [device.entry])
        let hot = state == .serious || state == .critical
        if hot {
            try? await Task.sleep(for: .milliseconds(150))
            #expect(device.model.prompts.isEmpty, "\(state.rawValue)")
            #expect(!pass.isBaked(device.bookID))
            device.thermal.state = .fair
        }
        await pass.waitUntilIdle()
        #expect(device.model.prompts.count == 3, "\(state.rawValue)")
        #expect(pass.isBaked(device.bookID))
    }

    /// OC-NAR7-AC5 mid-pass. given the device overheats while sentence 1 of 4 is in the model, when
    /// the model answers, then no further call is made until it cools, and the sentences already
    /// answered are not asked again afterwards.
    /// Red if: the thermal check happens only at pass start.
    @Test func overheatingMidPassPausesAfterTheSentenceInFlight() async {
        let device = QA13Device(texts: [qa13Alpha, qa13Bravo, qa13Charlie, qa13Delta])
        defer { device.cleanUp() }
        let pass = device.launch()
        device.model.onRespond = { [thermal = device.thermal] index in if index == 0 { thermal.state = .serious } }
        pass.enqueue(entries: [device.entry])
        await qa13Wait({ device.model.prompts.count == 1 }, "the first sentence")
        try? await Task.sleep(for: .milliseconds(150))
        #expect(device.model.prompts.count == 1)

        device.thermal.state = .nominal
        await pass.waitUntilIdle()
        #expect(device.model.prompts.count == 4)
        #expect(device.model.asks(qa13Alpha) == 1)
        #expect(pass.isBaked(device.bookID))
    }
}

// MARK: - Edge cases: delete and model loss

@MainActor
struct QATask013EdgeTests {

    /// OC-NAR7-EDGE delete mid-pass. given two books and the first is deleted while the model is
    /// answering its second sentence, when the pass finishes, then the deleted book has no cache,
    /// no failure counts, no done mark and no more asks, and the other book is fully baked
    /// (count delta + survivor identity).
    /// Red if: `remove` does not cancel the in-flight book (more asks, resurrected cache file),
    /// does not discard the store (late write recreates the file), or leaves the failure file.
    @Test func deletingTheBookBeingBakedLeavesNoTraceAndTheOtherBookFinishes() async {
        let echo = "Hello there, friend echo.", foxtrot = "Hello there, friend foxtrot."
        let doomedTexts = [qa13Alpha, qa13Bravo, qa13Charlie, qa13Delta, echo, foxtrot]
        let keptTexts = ["Hello there, kept one.", "Hello there, kept two."]
        let doomed = UUID(), kept = UUID()
        let model = QA13Model(texts: doomedTexts + keptTexts)
        let suite = "QATask013.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer {
            ProsodyStore.removeCache(bookID: doomed); ProsodyStore.removeCache(bookID: kept)
            defaults.removePersistentDomain(forName: suite)
        }
        // Four of the doomed book's sentences fail on the first pass, so a failure count exists on disk
        // and the second pass has four asks to make (the delete lands on the second).
        model.failing = [qa13Bravo, qa13Charlie, qa13Delta, echo]
        let source: (UUID) async -> ProsodyPassCoordinator.BakeInput? = { id in
            let t = id == doomed ? doomedTexts : keptTexts
            return (t.map { (text: $0, context: ProsodyContext.standalone) },
                    t.indices.map { ProsodyPassCoordinator.ReadingPosition(chapter: 0, token: $0 * 10) })
        }
        func make() -> ProsodyPassCoordinator {
            ProsodyPassCoordinator(throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                                   baker: ProsodyBaker(makeSession: model.makeSession),
                                   availability: { true }, sentenceSource: source)
        }
        let first = make()
        first.enqueue(entries: [.init(id: doomed, recency: .now)])
        await first.waitUntilIdle()
        #expect(await ProsodyStore(bookID: doomed).failedPassCount(for: qa13Bravo) == 1)
        #expect(await ProsodyStore(bookID: doomed).failedPassCount(for: echo) == 1)
        let askedBeforeDelete = model.prompts.count

        // Pass 2: delete the doomed book while the model answers its second ask.
        let pass = make()
        model.failing = []
        model.onRespond = { index in
            if index == askedBeforeDelete + 1 { await pass.remove(doomed) }
        }
        pass.enqueue(entries: [.init(id: doomed, recency: Date(timeIntervalSinceNow: -10)),
                               .init(id: kept, recency: Date(timeIntervalSinceNow: -100))])
        await pass.waitUntilIdle()

        let fresh = ProsodyStore(bookID: doomed)
        for t in doomedTexts { #expect(await fresh.ssml(for: t) == nil, "\(t) survived the delete") }
        #expect(await fresh.failedPassCount(for: qa13Bravo) == 0)
        #expect(!pass.isBaked(doomed))
        #expect(!(defaults.stringArray(forKey: "prosodyBaked.v\(ProsodyStore.promptVersion)") ?? []).contains(doomed.uuidString))
        let doomedAsksAfter = model.prompts.dropFirst(askedBeforeDelete).filter { p in doomedTexts.contains { p.contains($0) } }.count
        #expect(doomedAsksAfter == 2, "the deleted book kept being asked after the delete (\(doomedAsksAfter))")

        #expect(pass.isBaked(kept))
        let keptStore = ProsodyStore(bookID: kept)
        for t in keptTexts { #expect(await keptStore.ssml(for: t) == QA13Model.enriched(t)) }
        #expect(model.asks(keptTexts[0]) == 1 && model.asks(keptTexts[1]) == 1)
        #expect(!pass.hasPendingWork)
    }

    /// OC-NAR7-EDGE model lost mid-pass. given the model disappears (no session) after two good
    /// sentences of fourteen, when the pass runs in the foreground, then it stops (faulted), keeps
    /// the two answers, counts the ten failed attempts once each and leaves the last two untouched;
    /// the next launch (model back) finishes the book asking only about the twelve unanswered
    /// sentences.
    /// Red if: the fault path drops the answers, loops forever, or the next launch re-asks the
    /// saved ones.
    @Test func theModelVanishingMidPassFaultsTheRunKeepsTheAnswersAndTheNextLaunchResumes() async {
        let texts = (0..<14).map { "Hello there, friend m\(String(format: "%02d", $0))." }
        let device = QA13Device(texts: texts)
        defer { device.cleanUp() }
        device.model.onRespond = { [model = device.model] index in if index == 1 { model.available = false } }
        let pass = await device.runLaunch()

        #expect(pass.modelFaulted)
        #expect(device.model.prompts.count == 2)         // factory returned nil afterwards: no more asks
        let fresh = ProsodyStore(bookID: device.bookID)
        #expect(await fresh.ssml(for: texts[0]) == QA13Model.enriched(texts[0]))
        #expect(await fresh.ssml(for: texts[1]) == QA13Model.enriched(texts[1]))
        #expect(await fresh.failedPassCount(for: texts[2]) == 1)
        #expect(await fresh.failedPassCount(for: texts[11]) == 1)
        #expect(await fresh.failedPassCount(for: texts[12]) == 0)
        #expect(!device.launch().isBaked(device.bookID))
        #expect(!pass.hasPendingWork)
        #expect(pass.status(for: device.bookID).label == nil)

        device.model.available = true
        device.model.onRespond = nil
        await device.runLaunch()
        #expect(device.launch().isBaked(device.bookID))
        #expect(device.model.prompts.count == 14)
        #expect(device.model.asks(texts[0]) == 1)
    }
}

// MARK: - AC6: heat claim

@MainActor
struct QATask013HeatTests {

    /// Mirrors what a library cell reads (`BookCoverCell.prepLabel`) and counts invalidations.
    @MainActor private final class Cell {
        private(set) var invalidations = 0
        private let read: @MainActor () -> Void
        init(read: @escaping @MainActor () -> Void) { self.read = read; arm() }
        private func arm() {
            withObservationTracking { read() } onChange: { [weak self] in
                Task { @MainActor in self?.invalidations += 1; self?.arm() }
            }
        }
    }

    /// OC-NAR7-AC6 (redraws). given one book baking 40 sentences while 30 other cells and the
    /// toolbar's `canOfferPrepare` are watched, when it finishes, then the 30 waiting cells were
    /// invalidated zero times, the baking cell at most once per sentence, and the toolbar only a
    /// handful of times (queue changes), never per sentence. Before the fix: 31 cells x 40 = 1240.
    /// Limitation: SwiftUI's own body evaluation cannot be counted from a test; this mirrors the
    /// exact reads the view makes (status label; `canOfferPrepare`).
    /// Red if: `refreshLabels` publishes unchanged labels, `progress` becomes observed and a cell
    /// reads it, or `canOfferPrepare` starts reading per-sentence state.
    @Test func bakingInvalidatesOnlyTheBakingCellAndTheToolbarBarely() async {
        let texts = (0..<40).map { "Hello there, friend z\(String(format: "%02d", $0))." }
        let device = QA13Device(texts: texts)
        defer { device.cleanUp() }
        device.model.delay = .milliseconds(1)
        let pass = device.launch()
        let tasks = ProsodyBackgroundTasks(pass: pass, submit: { _ in }, cancel: { _ in })

        let baking = Cell { _ = pass.status(for: device.bookID).label }
        let waiting = (0..<30).map { _ in let id = UUID(); return Cell { _ = pass.status(for: id).label } }
        let toolbar = Cell { _ = tasks.canOfferPrepare }

        pass.enqueue(entries: [device.entry])
        await pass.waitUntilIdle()
        try? await Task.sleep(for: .milliseconds(60))

        let waitingTotal = waiting.reduce(0) { $0 + $1.invalidations }
        print("QA13-REDRAWS baking=\(baking.invalidations) waitingTotal=\(waitingTotal) toolbar=\(toolbar.invalidations) cells=31 sentences=40")
        #expect(pass.isBaked(device.bookID))
        #expect(waitingTotal == 0)
        #expect(baking.invalidations >= 2)               // it does follow the book (queued -> pct -> gone)
        #expect(baking.invalidations <= 42)
        #expect(toolbar.invalidations <= 3)
        #expect(pass.status(for: device.bookID).label == nil)
    }

    /// OC-NAR7-AC6 (one probe). given the cached availability, when 2000 reads go through both the
    /// baker and the enricher, then the live probe count does not move; one explicit refresh adds
    /// exactly one probe, and the enricher agrees with the baker.
    /// Red if: `isModelAvailable` probes live again, or the enricher grows its own probe.
    @Test func modelAvailabilityIsProbedOncePerRefreshNotPerRead() {
        let enricher = ProsodyEnricher()
        _ = ProsodyBaker.isModelAvailable
        let before = ProsodyBaker.availabilityProbeCount
        var agree = true
        for _ in 0..<1000 {
            agree = agree && (enricher.isModelAvailable == ProsodyBaker.isModelAvailable)
        }
        #expect(ProsodyBaker.availabilityProbeCount == before)
        #expect(agree)

        let fresh = ProsodyBaker.refreshModelAvailability()
        #expect(ProsodyBaker.availabilityProbeCount == before + 1)
        #expect(enricher.isModelAvailable == fresh)
    }
}
