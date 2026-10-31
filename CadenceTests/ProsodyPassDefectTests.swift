import Testing
import Foundation
import UIKit
@testable import Cadence

/// QA defects found in TASK-001 (library-wide prosody queue), each reproduced from Worf's
/// report. Every test names the change that turns it red.
@MainActor
struct ProsodyPassDefectTests {

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"

    // MARK: Rig

    /// A coordinator over scripted books of `count` sentences each, with the background tasks
    /// that drive it and fakes for the system-owned parts (grant, BGTasks).
    @MainActor private struct Rig {
        let pass: ProsodyPassCoordinator
        let model: ScriptedModel
        let tasks: ProsodyBackgroundTasks
        let ids: [String: UUID]

        init(books: [String: Int], delay: Duration = .milliseconds(15)) {
            let ids = Dictionary(uniqueKeysWithValues: books.keys.map { ($0, UUID()) })
            let byID = Dictionary(uniqueKeysWithValues: books.map { (ids[$0.key]!, ($0.key, $0.value)) })
            let model = ScriptedModel([.reply(ProsodyPassDefectTests.good)], respondDelay: delay)
            let suite = "ProsodyPassDefectTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defaults.removePersistentDomain(forName: suite)
            let pass = ProsodyPassCoordinator(
                throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                baker: ProsodyBaker(makeSession: model.makeSession),
                availability: { true },
                sentenceSource: { id in
                    guard let (name, count) = byID[id] else { return nil }
                    let sentences = (0..<count).map { i in
                        (text: "Hello there, friend \(name) number \(i).", context: ProsodyContext.standalone)
                    }
                    let positions = (0..<count).map { ProsodyPassCoordinator.ReadingPosition(chapter: 0, token: $0 * 10) }
                    return (sentences, positions)
                })
            self.pass = pass
            self.model = model
            self.ids = ids
            self.tasks = ProsodyBackgroundTasks(pass: pass, progressInterval: .milliseconds(5))
        }

        func entry(_ name: String, daysAgo: Double) -> ProsodyPassCoordinator.Entry {
            .init(id: ids[name]!, recency: Date(timeIntervalSinceNow: -daysAgo * 86_400))
        }
        var asked: Int { model.prompts.count }
        /// Prompts about one book's sentences.
        func asked(about name: String) -> Int { model.prompts.filter { $0.contains("friend \(name) number") }.count }
    }

    /// Stands in for the system's task object.
    private final class FakeTask: NarrationPrepareTaskHandle {
        var expirationHandler: (() -> Void)?
        let progress = Progress()
        private(set) var completions: [Bool] = []
        func setTaskCompleted(success: Bool) { completions.append(success) }
        func updateTitle(_ title: String, subtitle: String) {}
    }

    /// Stands in for the `beginBackgroundTask` grant.
    @MainActor private final class FakeGrant: BackgroundTimeProviding {
        private(set) var ended = 0
        var expiration: (@MainActor () -> Void)?
        func beginTask(expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
            self.expiration = expiration
            return UIBackgroundTaskIdentifier(rawValue: 1)
        }
        func endTask(_ id: UIBackgroundTaskIdentifier) { ended += 1 }
    }

    /// Poll (on the main actor) until `condition` holds; fails the test after ~5 s.
    private func wait(_ condition: @MainActor () -> Bool, _ what: String) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    // MARK: Defects 1-3 - who owns a run

    /// The ~30 s grant ended while a user-tapped continued-processing task was running the
    /// pass. The task must keep going, finish the library and report success.
    /// Red if: grant expiry suspends the pass regardless of a live background task.
    @Test func grantExpiryDoesNotKillALiveContinuedTask() async {
        let rig = Rig(books: ["a": 8])
        let grant = FakeGrant()
        let runner = ProsodyBackgroundRunner(pass: rig.pass, time: grant)
        let task = FakeTask()
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        runner.didEnterBackground()
        let run = Task { await rig.tasks.runPrepare(task) }
        await wait({ task.progress.totalUnitCount > 0 }, "the prepare task to start")

        grant.expiration?()                                      // iOS: the grant is up
        #expect(grant.ended == 1)                                // the grant itself is returned
        #expect(!rig.pass.isSuspended)
        await run.value

        #expect(task.completions == [true])
        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.asked == 8)
    }

    /// The user cancelled the continued task (or the system did) while the app is in the
    /// foreground. The app is still running, so the pass must carry on and keep accepting
    /// imports.
    /// Red if: cancelling the task suspends the pass (enqueue and kick then do nothing).
    @Test func cancellingAContinuedTaskInTheForegroundNeverSuspendsThePass() async {
        let rig = Rig(books: ["a": 6, "b": 2])
        let task = FakeTask()
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 2)])
        let run = Task { await rig.tasks.runPrepare(task) }
        await wait({ task.progress.totalUnitCount > 0 }, "the prepare task to start")

        task.expirationHandler?()                                // cancelled in the foreground
        await run.value
        #expect(task.completions == [false])                     // the task ends unfinished
        #expect(!rig.pass.isSuspended)

        rig.pass.enqueue(entries: [rig.entry("b", daysAgo: 1)])  // a foreground import
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.pass.isBaked(rig.ids["b"]!))
    }

    /// The same cancel in the background, with no other runtime, leaves nothing to run the
    /// pass: it suspends and keeps its queue for the next foreground.
    /// Red if: a cancelled task in the background leaves the pass running unowned.
    @Test func cancellingTheLastBackgroundRuntimeSuspendsThePass() async {
        let rig = Rig(books: ["a": 8])
        let task = FakeTask()
        rig.pass.enterBackground()
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        let run = Task { await rig.tasks.runPrepare(task) }
        await wait({ task.progress.totalUnitCount > 0 }, "the prepare task to start")

        task.expirationHandler?()
        await run.value
        await rig.pass.waitUntilIdle()

        #expect(rig.pass.isSuspended)
        #expect(rig.pass.hasPendingWork)
        #expect(task.completions == [false])
    }

    /// The grant expired earlier in this process and left the pass suspended; the system now
    /// launches the overnight task. It has its own runtime, so it must lift the suspension
    /// and bake instead of reporting failure.
    /// Red if: the overnight task does not resume a pass suspended by an earlier grant expiry.
    @Test func overnightTaskLiftsASuspensionLeftByAnEarlierGrant() async {
        let rig = Rig(books: ["a": 5])
        let grant = FakeGrant()
        let runner = ProsodyBackgroundRunner(pass: rig.pass, time: grant)
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        await wait({ rig.asked >= 1 }, "baking to start")
        runner.didEnterBackground()
        grant.expiration?()
        #expect(rig.pass.isSuspended)
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.hasPendingWork)

        let task = FakeTask()
        await rig.tasks.runOvernightPass(task, entries: [rig.entry("a", daysAgo: 1)])

        #expect(task.completions == [true])
        #expect(!rig.pass.isSuspended)
        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.asked == 5)
    }

    // MARK: Defect 4 - deleting a book mid-bake

    /// Deleting a book that is baking stops the bake, drops its progress and baked mark, and
    /// removes its cache file, which a bake still in the model must not bring back. The books
    /// behind it carry on.
    /// Red if: `remove` leaves the book queued, its progress entry, or its cache file, or a
    /// late write recreates the file.
    @Test func deletingABookMidBakeStopsItAndDropsItsCache() async {
        let rig = Rig(books: ["a": 12, "b": 2], delay: .milliseconds(20))
        let a = rig.ids["a"]!
        let cache = URL.prosodyDirectory
            .appendingPathComponent("\(a.uuidString)-v\(ProsodyStore.promptVersion).json")
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1), rig.entry("b", daysAgo: 2)])
        await wait({ rig.asked >= 3 }, "book a to be mid-bake")
        await rig.pass.flushAll()
        #expect(FileManager.default.fileExists(atPath: cache.path))

        await rig.pass.remove(a)
        let askedAtDelete = rig.asked(about: "a")
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(rig.pass.progress[a] == nil)
        #expect(!rig.pass.isBaked(a))

        await rig.pass.waitUntilIdle()
        #expect(rig.asked(about: "a") <= askedAtDelete + 1)                // at most the sentence in the model
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(rig.pass.progress[a] == nil)
        #expect(!rig.pass.isBaked(a))
        #expect(rig.pass.isBaked(rig.ids["b"]!))                 // the next book was not disturbed
        #expect(!rig.pass.hasPendingWork)
    }

    /// Deleting a book that is only queued, or one never opened this launch, still clears it.
    @Test func deletingAQueuedBookRemovesItWithoutBaking() async {
        let rig = Rig(books: ["a": 6, "b": 3], delay: .milliseconds(20))
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1), rig.entry("b", daysAgo: 2)])
        await wait({ rig.asked >= 1 }, "book a to start")
        let b = rig.ids["b"]!
        await rig.pass.remove(b)
        await rig.pass.waitUntilIdle()

        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.pass.progress[b] == nil)
        #expect(!rig.pass.isBaked(b))
        #expect(rig.asked == 6)                                  // nothing was asked about b
    }

    // MARK: Defect 5 - in-flight dedupe

    /// The reader's look-ahead and the background pass both missed the cache for the same
    /// sentence and both called the model. The second caller must await the first's answer.
    /// Red if: `generateOutcome` stops sharing an in-flight call per sentence (two prompts).
    @Test func twoBakesOfOneSentenceCallTheModelOnce() async {
        let model = ScriptedModel([.reply(Self.good)], respondDelay: .milliseconds(30))
        let baker = ProsodyBaker(makeSession: model.makeSession)
        let sentence = "Hello there, friend."
        async let a = baker.bake(sentence, store: nil)
        async let b = baker.bake(sentence, store: nil)
        let (ra, rb) = await (a, b)

        #expect(model.prompts.count == 1)
        #expect(ra.enriched && rb.enriched)
        #expect(ra.ssml == rb.ssml)
    }

    /// Each caller still persists into its own store: sharing the model call must not cost
    /// the second caller its cache write.
    /// Red if: the second caller returns early without storing.
    @Test func sharedBakeStillFillsEachCallersStore() async {
        let model = ScriptedModel([.reply(Self.good)], respondDelay: .milliseconds(30))
        let baker = ProsodyBaker(makeSession: model.makeSession)
        let (idA, idB) = (UUID(), UUID())
        let (storeA, storeB) = (ProsodyStore(bookID: idA), ProsodyStore(bookID: idB))
        let sentence = "Hello there, friend dedupe store."
        async let a = baker.bake(sentence, store: storeA)
        async let b = baker.bake(sentence, store: storeB)
        _ = await (a, b)

        #expect(model.prompts.count == 1)
        #expect(await storeA.contains(sentence))
        #expect(await storeB.contains(sentence))
        await storeA.discard()
        await storeB.discard()
    }

    /// Different sentences are never merged, and a sentence asked again AFTER the first
    /// answer lands is a fresh call (a failure must be retryable, not remembered).
    /// Red if: the dedupe key is too coarse, or the entry is never cleared.
    @Test func dedupeOnlyCoversTheSameSentenceWhileInFlight() async {
        let model = ScriptedModel([.fail, .reply(Self.good), .reply(Self.good)], respondDelay: .milliseconds(10))
        let baker = ProsodyBaker(makeSession: model.makeSession)
        let first = await baker.bake("Hello there, friend.", store: nil)
        #expect(first.failed)
        let retry = await baker.bake("Hello there, friend.", store: nil)
        #expect(retry.enriched)                                   // asked again, not remembered
        async let a = baker.bake("Hello there, friend two.", store: nil)
        async let b = baker.bake("Hello there, friend three.", store: nil)
        _ = await (a, b)
        #expect(model.prompts.count == 4)
    }

    // MARK: Defect 4 - re-verification additions (Worf, 2026-10-31)

    /// A bake that was in the model when the book was deleted still reports its sentence to the
    /// discarded store. The write must not bring the cache file back. (The throttle hides this
    /// in the mid-bake test above when the store flushed less than a second earlier; a store
    /// that has never flushed writes at once, so it exposes the guard.)
    /// Red if: `ProsodyStore.store(ssml:)` or `flush()` stops honouring `discarded`.
    @Test func lateWriteToADiscardedStoreDoesNotRecreateTheCacheFile() async {
        let id = UUID()
        let cache = URL.prosodyDirectory
            .appendingPathComponent("\(id.uuidString)-v\(ProsodyStore.promptVersion).json")
        let store = ProsodyStore(bookID: id)
        await store.discard()
        await store.store(ssml: Self.good, for: "A late sentence.")
        await store.flush()

        #expect(!FileManager.default.fileExists(atPath: cache.path))
        let reopened = ProsodyStore(bookID: id)                  // a fresh instance reads the disk
        #expect(await reopened.contains("A late sentence.") == false)
    }

    /// Deleting a book whose store was never opened this launch removes the current cache file
    /// and every superseded prompt version, and only that book's.
    /// Red if: `ProsodyStore.removeCache` removes nothing, or skips a version.
    @Test func removingABookWithNoOpenStoreDeletesEveryCacheVersionAndSparesOthers() async {
        let rig = Rig(books: ["a": 1])
        let gone = UUID(), kept = UUID()
        let dir = URL.prosodyDirectory
        var goneFiles = [dir.appendingPathComponent("\(gone.uuidString).json")]
        goneFiles += (1...ProsodyStore.promptVersion).map { dir.appendingPathComponent("\(gone.uuidString)-v\($0).json") }
        let keptFile = dir.appendingPathComponent("\(kept.uuidString)-v\(ProsodyStore.promptVersion).json")
        for f in goneFiles + [keptFile] { try? Data("{}".utf8).write(to: f) }
        defer { try? FileManager.default.removeItem(at: keptFile) }
        #expect(goneFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        await rig.pass.remove(gone)

        #expect(goneFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(FileManager.default.fileExists(atPath: keptFile.path))
    }
}
