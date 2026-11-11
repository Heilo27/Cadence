import Testing
import Foundation
import UIKit
import BackgroundTasks
import SwiftData
@testable import Cadence

/// TASK-013: a finished book is never re-walked, a sentence that keeps failing stops holding
/// its book open, the user can switch preparation off, and the pass rests while the device is hot.
@MainActor
struct ProsodyPreparationTests {

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"

    // MARK: Rig

    /// Stands in for `ProcessInfo.thermalState`.
    @MainActor private final class Thermal {
        var state: ProcessInfo.ThermalState = .nominal
    }

    /// Stands in for the Settings switch as the enricher sees it.
    @MainActor private final class Gate {
        var open = false
    }

    /// One "device": a defaults suite that outlives each simulated launch, a scripted model, and
    /// a source of sentences that counts how often a book is parsed.
    @MainActor private final class Device {
        let defaults: UserDefaults
        let suite = "ProsodyPreparationTests.\(UUID().uuidString)"
        let model: ScriptedModel
        let thermal = Thermal()
        let bookID = UUID()
        let sentenceTexts: [String]
        private(set) var loads = 0

        init(steps: [ScriptedModel.Step] = [.reply(ProsodyPreparationTests.good)],
             sentences: Int, texts: [String]? = nil, delay: Duration = .zero) {
            let d = UserDefaults(suiteName: suite) ?? .standard
            d.removePersistentDomain(forName: suite)
            defaults = d
            model = ScriptedModel(steps, respondDelay: delay)
            sentenceTexts = texts ?? (0..<sentences).map { "Hello there, friend number \($0)." }
        }

        /// A fresh app launch over the same defaults and the same on-disk caches.
        func launch() -> ProsodyPassCoordinator {
            let texts = sentenceTexts
            return ProsodyPassCoordinator(
                throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                baker: ProsodyBaker(makeSession: model.makeSession),
                availability: { true },
                thermalState: { [thermal] in thermal.state },
                sentenceSource: { [weak self] _ in
                    self?.loads += 1
                    let sentences = texts.map { (text: $0, context: ProsodyContext.standalone) }
                    let positions = texts.indices.map { ProsodyPassCoordinator.ReadingPosition(chapter: 0, token: $0 * 10) }
                    return (sentences, positions)
                })
        }

        var entry: ProsodyPassCoordinator.Entry { .init(id: bookID, recency: .now) }

        func cleanUp() {
            ProsodyStore.removeCache(bookID: bookID)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private func wait(_ condition: @MainActor () -> Bool, _ what: String) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    private final class FakeTask: NarrationPrepareTaskHandle {
        var expirationHandler: (() -> Void)?
        let progress = Progress()
        private(set) var completions: [Bool] = []
        func setTaskCompleted(success: Bool) { completions.append(success) }
        func updateTitle(_ title: String, subtitle: String) {}
    }

    @MainActor private final class FakeGrant: BackgroundTimeProviding {
        private(set) var began = 0
        private(set) var ended = 0
        func beginTask(expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
            began += 1
            return UIBackgroundTaskIdentifier(rawValue: 1)
        }
        func endTask(_ id: UIBackgroundTaskIdentifier) { ended += 1 }
    }

    /// Records what the tasks object hands the system scheduler.
    @MainActor private final class FakeScheduler {
        private(set) var submitted: [String] = []
        private(set) var cancelled: [String] = []
        func tasks(for pass: ProsodyPassCoordinator) -> ProsodyBackgroundTasks {
            ProsodyBackgroundTasks(pass: pass, progressInterval: .milliseconds(5),
                                   submit: { [self] in submitted.append($0.identifier) },
                                   cancel: { [self] in cancelled.append($0) })
        }
    }

    // MARK: AC1 - a sentence that keeps failing stops holding its book open

    /// Sentence 0 fails every pass, sentence 1 generates. After the third failed pass sentence 0
    /// is stored plain and the book is done; before that it is retried each pass.
    @Test func aSentenceThatFailsThreePassesIsStoredPlainAndTheBookConverges() async {
        let device = Device(steps: [.fail, .reply(Self.good), .fail, .fail], sentences: 2)
        defer { device.cleanUp() }
        let coordinator = device.launch()
        let stuck = device.sentenceTexts[0]
        let store = coordinator.store(for: device.bookID)

        for pass in 1...2 {
            _ = await coordinator.bakeSentences(bookID: device.bookID,
                sentences: device.sentenceTexts.map { ($0, .standalone) },
                using: ProsodyBaker(makeSession: device.model.makeSession))
            #expect(!coordinator.isBaked(device.bookID), "pass \(pass) must leave the book open")
            #expect(await store.failedPassCount(for: stuck) == pass)
            #expect(await store.ssml(for: stuck) == nil)
        }
        _ = await coordinator.bakeSentences(bookID: device.bookID,
            sentences: device.sentenceTexts.map { ($0, .standalone) },
            using: ProsodyBaker(makeSession: device.model.makeSession))

        #expect(coordinator.isBaked(device.bookID))
        #expect(await store.ssml(for: stuck) == ProsodyBaker.wrap(stuck))
        #expect(await store.failedPassCount(for: stuck) == 0)
        #expect(device.model.prompts.count == 4)            // 2 + 1 + 1, never more
    }

    /// The count survives relaunch (it is persisted per book), and a fourth launch finds the
    /// book done and does no work at all (AC2 for a book that needed the cap to finish).
    @Test func theFailureCountSpansLaunchesAndADoneBookIsNeverWalkedAgain() async {
        let device = Device(steps: [.fail, .reply(Self.good), .fail, .fail], sentences: 2)
        defer { device.cleanUp() }

        for launch in 1...3 {
            let coordinator = device.launch()
            coordinator.enqueue(entries: [device.entry])
            await coordinator.waitUntilIdle()
            #expect(coordinator.isBaked(device.bookID) == (launch == 3), "launch \(launch)")
        }
        #expect(device.loads == 3)
        let asked = device.model.prompts.count

        let fourth = device.launch()
        fourth.enqueue(entries: [device.entry])
        await fourth.waitUntilIdle()

        #expect(fourth.isBaked(device.bookID))
        #expect(device.loads == 3)                          // not parsed again
        #expect(device.model.prompts.count == asked)        // model not called
        #expect(!fourth.hasPendingWork)
    }

    /// Transient failures inside the cap are still retried: a sentence that failed once and
    /// then generates keeps its real enrichment, not plain, and its count is cleared.
    @Test func aSentenceThatRecoversWithinTheCapIsEnrichedNotPlain() async {
        let text = "Hello there, friend."
        let device = Device(steps: [.fail, .reply(Self.good)], sentences: 1, texts: [text])
        defer { device.cleanUp() }
        let coordinator = device.launch()
        let store = coordinator.store(for: device.bookID)
        let sentences = [(text, ProsodyContext.standalone)]
        let baker = ProsodyBaker(makeSession: device.model.makeSession)

        _ = await coordinator.bakeSentences(bookID: device.bookID, sentences: sentences, using: baker)
        #expect(!coordinator.isBaked(device.bookID))
        #expect(await store.failedPassCount(for: text) == 1)
        #expect(await store.ssml(for: text) == nil)

        _ = await coordinator.bakeSentences(bookID: device.bookID, sentences: sentences, using: baker)
        #expect(coordinator.isBaked(device.bookID))
        #expect(await store.ssml(for: text) == Self.good)
        #expect(await store.failedPassCount(for: text) == 0)
    }

    /// A run of failures long enough to stop the pass (the model is down or throttled) is still
    /// counted against its sentences, so a book the model keeps refusing converges instead of
    /// being retried forever. Twelve sentences: the first ten settle plain over three passes,
    /// the last two over three more, then the book is done.
    @Test func aRunOfFailuresThatFaultsThePassStillCountsAndTheBookConverges() async {
        let device = Device(steps: [.fail], sentences: 12)
        defer { device.cleanUp() }
        let coordinator = device.launch()
        let store = coordinator.store(for: device.bookID)
        let sentences = device.sentenceTexts.map { ($0, ProsodyContext.standalone) }
        let baker = ProsodyBaker(makeSession: device.model.makeSession)

        for pass in 1...5 {
            _ = await coordinator.bakeSentences(bookID: device.bookID, sentences: sentences, using: baker)
            #expect(!coordinator.isBaked(device.bookID), "pass \(pass) must leave the book open")
        }
        #expect(coordinator.modelFaulted)
        #expect(await store.failedPassCount(for: device.sentenceTexts[11]) == 2)

        _ = await coordinator.bakeSentences(bookID: device.bookID, sentences: sentences, using: baker)
        #expect(coordinator.isBaked(device.bookID))
        for text in device.sentenceTexts {
            #expect(await store.ssml(for: text) == ProsodyBaker.wrap(text))
        }
        // 10 + 10 + 10 asks for the first block, 2 + 2 + 2 for the rest, never more.
        #expect(device.model.prompts.count == 36)
    }

    /// Same, when the run ends the pass by suspending it in the background (rate limiting):
    /// the failed sentences are counted before the suspension, so the third background pass
    /// settles them and the next pass finds nothing left to do.
    @Test func aRunOfFailuresThatSuspendsTheBackgroundPassStillCountsAndTheBookConverges() async {
        let device = Device(steps: [.fail], sentences: 10)
        defer { device.cleanUp() }
        let coordinator = device.launch()
        let store = coordinator.store(for: device.bookID)
        let sentences = device.sentenceTexts.map { ($0, ProsodyContext.standalone) }
        let baker = ProsodyBaker(makeSession: device.model.makeSession)

        for pass in 1...3 {
            coordinator.enterBackground()
            let finished = await coordinator.bakeSentences(bookID: device.bookID, sentences: sentences, using: baker)
            #expect(!finished, "pass \(pass) is parked, not finished")
            #expect(!coordinator.modelFaulted)               // throttled, not broken
            #expect(await store.failedPassCount(for: device.sentenceTexts[0]) == (pass == 3 ? 0 : pass))
            coordinator.enterForeground()
        }
        for text in device.sentenceTexts {
            #expect(await store.ssml(for: text) == ProsodyBaker.wrap(text))
        }

        let last = await coordinator.bakeSentences(bookID: device.bookID, sentences: sentences, using: baker)
        #expect(last)
        #expect(coordinator.isBaked(device.bookID))
        #expect(device.model.prompts.count == 30)            // the fourth pass asked nothing
    }

    // MARK: AC2 - a finished book is never re-parsed

    @Test func aFinishedBookIsNotParsedOrBakedOnTheNextLaunch() async {
        let device = Device(sentences: 5)
        defer { device.cleanUp() }

        let first = device.launch()
        first.enqueue(entries: [device.entry])
        await first.waitUntilIdle()
        #expect(first.isBaked(device.bookID))
        #expect(device.loads == 1)
        #expect(device.model.prompts.count == 5)

        let second = device.launch()
        second.enqueue(entries: [device.entry])
        await second.waitUntilIdle()

        #expect(device.loads == 1)
        #expect(device.model.prompts.count == 5)
        #expect(!second.hasPendingWork)
    }

    /// Thread-safe tally for the `@Sendable` parse seam.
    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    /// A book whose EPUB will not open is remembered per file: later launches do not unzip it
    /// again, until the file changes.
    @Test func anUnreadableBookIsNotReparsedUntilItsFileChanges() async throws {
        let container = try ModelContainer(
            for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let filename = "t013-\(UUID().uuidString).epub"
        let book = Book(title: "Broken", author: "Nobody", storedFilename: filename)
        container.mainContext.insert(book)
        try FileManager.default.createDirectory(at: .booksDirectory, withIntermediateDirectories: true)
        try Data("not a zip".utf8).write(to: book.storedURL)
        let suite = "ProsodyPreparationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer {
            try? FileManager.default.removeItem(at: book.storedURL)
            ProsodyStore.removeCache(bookID: book.id)
            defaults.removePersistentDomain(forName: suite)
        }
        let parses = Tally()
        func launch() -> ProsodyPassCoordinator {
            let pass = ProsodyPassCoordinator(
                throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                availability: { true },
                parse: { _ in parses.bump(); throw EPUBParser.ParseError.notAZip })
            pass.setContext(container.mainContext)
            return pass
        }
        let entry = ProsodyPassCoordinator.Entry(id: book.id, recency: .now)

        let first = launch()
        first.enqueue(entries: [entry])
        await first.waitUntilIdle()
        #expect(parses.count == 1)
        #expect(!first.isBaked(book.id))

        let second = launch()
        second.enqueue(entries: [entry])
        await second.waitUntilIdle()
        #expect(parses.count == 1)                           // same file: not opened again
        #expect(!second.hasPendingWork)

        try Data("a different, longer, file".utf8).write(to: book.storedURL)
        let third = launch()
        third.enqueue(entries: [entry])
        await third.waitUntilIdle()
        #expect(parses.count == 2)                           // the file changed: tried again
    }

    // MARK: AC3 - the switch

    @Test func theSwitchDefaultsOnAndPersistsThroughOneKey() {
        let device = Device(sentences: 1)
        defer { device.cleanUp() }
        #expect(ProsodyPassCoordinator.preparationEnabledKey == "narration.prepareEnabled")
        let first = device.launch()
        #expect(first.isPreparationEnabled)

        first.setPreparationEnabled(false)
        #expect(device.defaults.object(forKey: ProsodyPassCoordinator.preparationEnabledKey) as? Bool == false)
        #expect(!device.launch().isPreparationEnabled)

        first.setPreparationEnabled(true)
        #expect(device.launch().isPreparationEnabled)
    }

    /// OFF stops the pass at the next sentence boundary and keeps the queue; nothing new asks
    /// the model while OFF; ON again resumes from the cache and finishes without re-asking.
    @Test func offStopsAtASentenceBoundaryAndOnResumesFromTheCache() async {
        let device = Device(sentences: 30, delay: .milliseconds(10))
        defer { device.cleanUp() }
        let pass = device.launch()
        pass.enqueue(entries: [device.entry])
        await wait({ device.model.prompts.count >= 3 }, "the pass to start")

        pass.setPreparationEnabled(false)
        await pass.waitUntilIdle()
        let stopped = device.model.prompts.count
        #expect(stopped < 30)
        #expect(!pass.isBaked(device.bookID))
        #expect(pass.hasPendingWork)                         // queue kept

        pass.enqueue(entries: [device.entry])                // an import while OFF
        try? await Task.sleep(for: .milliseconds(80))
        #expect(device.model.prompts.count == stopped)       // no new model calls

        pass.setPreparationEnabled(true)
        await pass.waitUntilIdle()
        #expect(pass.isBaked(device.bookID))
        #expect(device.model.prompts.count == 30)            // every sentence asked exactly once
    }

    @Test func offBeforeAnythingRunsMakesNoModelCallsAndOffersNoPrepare() async {
        let device = Device(sentences: 5)
        defer { device.cleanUp() }
        let pass = device.launch()
        pass.setPreparationEnabled(false)
        let tasks = FakeScheduler().tasks(for: pass)

        pass.enqueue(entries: [device.entry])
        await pass.waitUntilIdle()

        #expect(device.model.prompts.isEmpty)
        #expect(device.loads == 0)
        #expect(!pass.canPrepare)
        #expect(!tasks.canOfferPrepare)
    }

    @Test func offCancelsAndNeverSchedulesTheBackgroundTasks() async {
        let device = Device(sentences: 5)
        defer { device.cleanUp() }
        let pass = device.launch()
        let scheduler = FakeScheduler()
        let tasks = scheduler.tasks(for: pass)

        tasks.scheduleOvernight()
        #expect(scheduler.submitted == [NarrationTaskID.overnight])

        pass.setPreparationEnabled(false)
        #expect(Set(scheduler.cancelled) == [NarrationTaskID.overnight, NarrationTaskID.prepare])

        tasks.scheduleOvernight()
        tasks.startPrepare()
        #expect(scheduler.submitted == [NarrationTaskID.overnight])   // nothing new while OFF

        // The overnight task the system still launches does nothing and is not rescheduled.
        let task = FakeTask()
        await tasks.runOvernightPass(task, entries: [device.entry])
        #expect(task.completions == [true])
        #expect(device.model.prompts.isEmpty)
        #expect(scheduler.submitted == [NarrationTaskID.overnight])
    }

    @Test func backgroundingWhileOffAsksForNoTimeAndSchedulesNothing() {
        let device = Device(sentences: 5)
        defer { device.cleanUp() }
        let pass = device.launch()
        pass.enqueue(entries: [device.entry])                 // work is pending...
        pass.setPreparationEnabled(false)                     // ...then the user stops it
        let grant = FakeGrant()
        var overnight = 0
        let runner = ProsodyBackgroundRunner(pass: pass, time: grant, scheduleOvernight: { overnight += 1 })

        runner.didEnterBackground()

        #expect(grant.began == 0)
        #expect(overnight == 0)
    }

    @Test func switchingOffGivesBackTheBackgroundGrant() async {
        let device = Device(sentences: 40, delay: .milliseconds(10))
        defer { device.cleanUp() }
        let pass = device.launch()
        let grant = FakeGrant()
        let runner = ProsodyBackgroundRunner(pass: pass, time: grant)
        pass.enqueue(entries: [device.entry])
        runner.didEnterBackground()
        #expect(grant.began == 1)

        pass.setPreparationEnabled(false)
        await pass.waitUntilIdle()

        #expect(grant.ended == 1)
    }

    @Test func switchingOffEndsARunningContinuedTask() async {
        let device = Device(sentences: 40, delay: .milliseconds(10))
        defer { device.cleanUp() }
        let pass = device.launch()
        let tasks = FakeScheduler().tasks(for: pass)
        let task = FakeTask()
        pass.enqueue(entries: [device.entry])
        let run = Task { await tasks.runPrepare(task) }
        await wait({ task.progress.totalUnitCount > 0 }, "the prepare task to start")

        pass.setPreparationEnabled(false)
        await run.value

        #expect(task.completions.count == 1)
        #expect(device.model.prompts.count < 40)
    }

    // MARK: AC4 - narration with the switch OFF

    @Test func withTheSwitchOffNarrationUsesTheCacheAndNeverCallsTheModel() async {
        let model = ScriptedModel([.reply(
            "<speak>Hello there, <emphasis level=\"moderate\">again</emphasis>, friend.</speak>")])
        let enricher = ProsodyEnricher(baker: ProsodyBaker(makeSession: model.makeSession))
        let bookID = UUID()
        defer { ProsodyStore.removeCache(bookID: bookID) }
        let store = ProsodyStore(bookID: bookID)
        let cachedSentence = "Hello there, friend."
        let uncachedSentence = "Hello there, again, friend."
        await store.store(ssml: Self.good, for: cachedSentence)
        enricher.store = store
        let gate = Gate()
        enricher.allowsGeneration = { gate.open }

        let hit = await enricher.enrichSentence(cachedSentence)
        #expect(hit.wasEnriched)
        #expect(hit.text == Self.good)

        let miss = await enricher.enrichSentence(uncachedSentence)
        #expect(!miss.wasEnriched)
        #expect(miss.text == ProsodyBaker.wrap(uncachedSentence))   // plain, speakable
        #expect(model.prompts.isEmpty)

        // Switched back ON: the miss was not pinned plain, so it is enriched now.
        gate.open = true
        let enriched = await enricher.enrichSentence(uncachedSentence)
        #expect(enriched.wasEnriched)
        #expect(model.prompts.count == 1)
    }

    // MARK: AC5 - heat

    @Test func theHotPassWaitsAndResumesWhenTheDeviceCools() async {
        for hot in [ProcessInfo.ThermalState.serious, .critical] {
            let device = Device(sentences: 6)
            defer { device.cleanUp() }
            device.thermal.state = hot
            let pass = device.launch()
            pass.enqueue(entries: [device.entry])

            try? await Task.sleep(for: .milliseconds(120))
            #expect(device.model.prompts.isEmpty, "no work while \(hot.rawValue)")
            #expect(pass.hasPendingWork)

            device.thermal.state = .nominal
            await pass.waitUntilIdle()
            #expect(pass.isBaked(device.bookID))
            #expect(device.model.prompts.count == 6)
        }
    }

    @Test func aPassThatHeatsUpMidBookPausesAtTheNextSentence() async {
        let device = Device(sentences: 30, delay: .milliseconds(10))
        defer { device.cleanUp() }
        let pass = device.launch()
        pass.enqueue(entries: [device.entry])
        await wait({ device.model.prompts.count >= 3 }, "the pass to start")

        device.thermal.state = .serious
        try? await Task.sleep(for: .milliseconds(80))
        let paused = device.model.prompts.count
        try? await Task.sleep(for: .milliseconds(150))
        #expect(device.model.prompts.count == paused)
        #expect(paused < 30)

        device.thermal.state = .fair                          // "fair" is not hot enough to stop
        await pass.waitUntilIdle()
        #expect(pass.isBaked(device.bookID))
    }
}
