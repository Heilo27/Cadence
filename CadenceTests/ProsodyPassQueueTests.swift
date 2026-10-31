import Testing
import Foundation
import UIKit
@testable import Cadence

/// The library-wide narration queue: order, priority, reader-follow, suspension and the
/// background handoff, driven through the coordinator's seams (`availability`,
/// `sentenceSource`, `baker`) with a `ScriptedModel`. No SwiftData, no EPUB, no real model.
@MainActor
struct ProsodyPassQueueTests {

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"

    /// A coordinator wired to scripted books. Each book is `count` sentences, tagged with the
    /// book's name and index so the model's prompts say which sentence was asked for when.
    @MainActor private struct Rig {
        let pass: ProsodyPassCoordinator
        let model: ScriptedModel
        let ids: [String: UUID]
        let source: (UUID) async -> ProsodyPassCoordinator.BakeInput?

        init(books: [String: Int], steps: [ScriptedModel.Step] = [.reply(ProsodyPassQueueTests.good)],
             delay: Duration = .zero, available: @escaping () -> Bool = { true }) {
            let ids = Dictionary(uniqueKeysWithValues: books.keys.map { ($0, UUID()) })
            let byID = Dictionary(uniqueKeysWithValues: books.map { (ids[$0.key]!, ($0.key, $0.value)) })
            let model = ScriptedModel(steps, respondDelay: delay)
            let suite = "ProsodyPassQueueTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defaults.removePersistentDomain(forName: suite)
            let source: (UUID) async -> ProsodyPassCoordinator.BakeInput? = { id in
                guard let (name, count) = byID[id] else { return nil }
                let sentences = (0..<count).map { i in
                    (text: "Hello there, friend \(name) number \(i).", context: ProsodyContext.standalone)
                }
                // Two chapters of equal length; ten tokens per sentence.
                let positions = (0..<count).map { i in
                    ProsodyPassCoordinator.ReadingPosition(chapter: i < count / 2 ? 0 : 1, token: (i % max(1, count / 2)) * 10)
                }
                return (sentences, positions)
            }
            self.source = source
            self.pass = ProsodyPassCoordinator(
                throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                baker: ProsodyBaker(makeSession: model.makeSession),
                availability: available,
                sentenceSource: source)
            self.model = model
            self.ids = ids
        }

        /// What the model was asked, in order, as (book name, sentence index).
        var asked: [(book: String, index: Int)] {
            model.prompts.compactMap { prompt in
                guard let m = prompt.firstMatch(of: /friend (\w+) number (\d+)/) else { return nil }
                return (String(m.1), Int(m.2)!)
            }
        }
        /// The books asked about, consecutive repeats collapsed: the order the pass worked in.
        var bookSequence: [String] {
            asked.map(\.book).reduce(into: []) { if $0.last != $1 { $0.append($1) } }
        }
        func entry(_ name: String, daysAgo: Double) -> ProsodyPassCoordinator.Entry {
            .init(id: ids[name]!, recency: Date(timeIntervalSinceNow: -daysAgo * 86_400))
        }
    }

    /// Poll (on the main actor) until `condition` holds; fails the test after ~5 s.
    private func wait(_ condition: @MainActor () -> Bool, _ what: String) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    // MARK: Order

    /// Most recently opened first; a never-opened book counts from when it was added; the book
    /// being read jumps the line.
    /// Red if: the sort is removed or flipped, or the active book is not hoisted.
    @Test func ordersByRecencyWithTheReadBookFirst() {
        let (a, b, c, d) = (UUID(), UUID(), UUID(), UUID())
        let now = Date()
        let recency = [a: now.addingTimeInterval(-300), b: now.addingTimeInterval(-100),
                       c: now.addingTimeInterval(-200), d: now.addingTimeInterval(-300)]
        #expect(ProsodyPassCoordinator.order([a, b, c, d], recency: recency, active: nil) == [b, c, a, d])
        #expect(ProsodyPassCoordinator.order([a, b, c, d], recency: recency, active: c) == [c, b, a, d])
        #expect(ProsodyPassCoordinator.order([a, b], recency: recency, active: UUID()) == [b, a])   // not queued: ignored
    }

    /// The whole library is baked, without any book being opened, in recency order.
    @Test func bakesEveryUnfinishedBookWithoutOpeningAnyInRecencyOrder() async {
        let rig = Rig(books: ["old": 3, "new": 3, "mid": 3])
        rig.pass.enqueue(entries: [rig.entry("old", daysAgo: 9), rig.entry("new", daysAgo: 1), rig.entry("mid", daysAgo: 5)])
        await rig.pass.waitUntilIdle()

        #expect(rig.bookSequence == ["new", "mid", "old"])
        #expect(rig.asked.count == 9)
        #expect(rig.ids.values.allSatisfy { rig.pass.isBaked($0) })
        #expect(!rig.pass.hasPendingWork)
    }

    /// Opening a book mid-run moves it to the front: the book in progress yields at the next
    /// sentence boundary, the opened book finishes, then the rest resume without re-baking.
    /// Red if: the yield check is removed (sequence would be [a, b, c]) or resume re-asks the model.
    @Test func switchingTheOpenBookReprioritisesAndResumesFromCache() async {
        let rig = Rig(books: ["a": 6, "b": 4, "c": 4], delay: .milliseconds(15))
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1), rig.entry("b", daysAgo: 2), rig.entry("c", daysAgo: 3)])
        await wait({ rig.model.prompts.count >= 2 }, "book a to start")

        rig.pass.activeReadingBookID = rig.ids["c"]
        await rig.pass.waitUntilIdle()

        #expect(rig.bookSequence == ["a", "c", "a", "b"])
        #expect(rig.asked.count == 14)                              // 6 + 4 + 4: nothing baked twice
        #expect(rig.ids.values.allSatisfy { rig.pass.isBaked($0) })
    }

    // MARK: Import

    /// A book imported after the pass started joins the queue; finished books are not re-queued.
    /// Red if: `enqueue` ignores new entries once running, or re-queues done books.
    @Test func importedBooksJoinTheQueueAndFinishedBooksStayOut() async {
        let rig = Rig(books: ["first": 3, "imported": 3])
        rig.pass.enqueue(entries: [rig.entry("first", daysAgo: 2)])
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.isBaked(rig.ids["first"]!))

        // The library change after an import re-submits everything, old books included.
        rig.pass.enqueue(entries: [rig.entry("first", daysAgo: 2), rig.entry("imported", daysAgo: 0)])
        await rig.pass.waitUntilIdle()

        #expect(rig.pass.isBaked(rig.ids["imported"]!))
        #expect(rig.bookSequence == ["first", "imported"])
        #expect(rig.asked.count == 6)
    }

    /// Nothing is queued where the pass cannot run (no model, or a test host).
    @Test func unavailablePassQueuesNothing() {
        let rig = Rig(books: ["a": 2], available: { false })
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        #expect(!rig.pass.hasPendingWork)
        #expect(rig.model.prompts.isEmpty)
    }

    // MARK: Expiry and resume

    /// Suspending (background time expired) stops at a sentence boundary and keeps the book
    /// queued; foregrounding finishes it with no sentence asked twice.
    /// Red if: suspend is ignored, drops the queue, or resume starts over.
    @Test func resumesFromTheCacheAfterExpiry() async {
        let rig = Rig(books: ["a": 8], delay: .milliseconds(15))
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        await wait({ rig.model.prompts.count >= 2 }, "baking to start")

        rig.pass.suspendForExpiry()
        await rig.pass.waitUntilIdle()
        let before = rig.model.prompts.count
        #expect(before >= 2 && before < 8)
        #expect(rig.pass.hasPendingWork)
        #expect(!rig.pass.isBaked(rig.ids["a"]!))

        rig.pass.enterForeground()
        await rig.pass.waitUntilIdle()

        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.asked.count == 8)
        #expect(rig.asked.map(\.index).sorted() == Array(0..<8))
    }

    /// A model that refuses work while backgrounded (Foundation Models rate limiting) parks the
    /// pass; it does not fault it for the launch the way a foreground run of failures does.
    /// Red if: the background branch is removed (modelFaulted would be true, queue cleared).
    @Test func backgroundRefusalSuspendsInsteadOfFaulting() async {
        let rig = Rig(books: ["a": 15], steps: [.fail])
        rig.pass.enterBackground()
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        await rig.pass.waitUntilIdle()

        #expect(rig.pass.isSuspended)
        #expect(!rig.pass.modelFaulted)
        #expect(rig.pass.hasPendingWork)
        #expect(rig.model.sessionsMade == ProsodyPassCoordinator.maxConsecutiveFailures)
    }

    // MARK: Playback

    /// While the HD voice is speaking the pass asks the model for nothing; it carries on after.
    /// Red if: the HD sleep is removed (prompts would be non-empty during the speech).
    @Test func yieldsToHDSpeech() async {
        let rig = Rig(books: ["a": 3])
        rig.pass.isHDSynthesisActive = true
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        try? await Task.sleep(for: .milliseconds(120))
        #expect(rig.model.prompts.isEmpty)
        #expect(rig.pass.hasPendingWork)

        rig.pass.isHDSynthesisActive = false
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.isBaked(rig.ids["a"]!))
    }

    // MARK: Reader position

    /// Start mid-book: from the reader's sentence to the end, then wrap to the part behind.
    /// Red if: the cursor ignores `readingPosition` (order would be 0...9) or does not wrap.
    @Test func bakesFromTheReaderForwardThenWrapsToTheStart() async {
        let rig = Rig(books: ["a": 10])
        let id = rig.ids["a"]!
        let input = await rig.source(id)!
        rig.pass.activeReadingBookID = id
        // Chapter 1, token 15: inside the sentence that starts at token 10 (index 6 of 10).
        rig.pass.readingPosition = .init(chapter: 1, token: 15)

        _ = await rig.pass.bakeSentences(bookID: id, sentences: input.sentences, positions: input.positions,
                                         using: ProsodyBaker(makeSession: rig.model.makeSession))

        #expect(rig.asked.map(\.index) == [6, 7, 8, 9, 0, 1, 2, 3, 4, 5])
    }

    /// The reader moving while the pass runs (a seek, a chapter change) redirects it at once.
    /// Red if: the position is read only once at the start.
    @Test func followsTheReaderWhenTheyJumpAhead() async {
        let rig = Rig(books: ["a": 20], delay: .milliseconds(15))
        let id = rig.ids["a"]!
        let input = await rig.source(id)!
        rig.pass.activeReadingBookID = id
        rig.pass.readingPosition = .init(chapter: 0, token: 0)

        let bake = Task {
            await rig.pass.bakeSentences(bookID: id, sentences: input.sentences, positions: input.positions,
                                         using: ProsodyBaker(makeSession: rig.model.makeSession))
        }
        await wait({ rig.model.prompts.count >= 2 }, "baking to start")
        rig.pass.readingPosition = .init(chapter: 1, token: 50)     // index 15 of 20
        _ = await bake.value

        let order = rig.asked.map(\.index)
        #expect(order.sorted() == Array(0..<20))                    // every sentence, once
        let afterJump = order.drop { $0 < 15 && order.firstIndex(of: $0)! < 3 }
        #expect(afterJump.prefix(5).allSatisfy { $0 >= 15 })        // the next ones are the reader's
        #expect(order.firstIndex(of: 19)! < order.firstIndex(of: 10)!)
    }

    /// A book nobody is reading is baked in book order even if a reading position is set.
    @Test func ignoresTheReaderPositionForOtherBooks() async {
        let rig = Rig(books: ["a": 6, "b": 6])
        let (a, b) = (rig.ids["a"]!, rig.ids["b"]!)
        let input = await rig.source(a)!
        rig.pass.activeReadingBookID = b
        rig.pass.readingPosition = .init(chapter: 1, token: 10)

        _ = await rig.pass.bakeSentences(bookID: a, sentences: input.sentences, positions: input.positions,
                                         using: ProsodyBaker(makeSession: rig.model.makeSession))
        // `a` yields to the active book `b` only if `b` is queued; it is not, so a runs whole, in order.
        #expect(rig.asked.map(\.index) == [0, 1, 2, 3, 4, 5])
    }

    @Test func sentenceIndexFindsTheSentenceContainingThePosition() {
        typealias P = ProsodyPassCoordinator.ReadingPosition
        let ps = [P(chapter: 0, token: 0), P(chapter: 0, token: 10), P(chapter: 1, token: 0), P(chapter: 1, token: 7)]
        func at(_ c: Int, _ t: Int) -> Int { ProsodyPassCoordinator.sentenceIndex(containing: P(chapter: c, token: t), in: ps) }
        #expect(at(0, 0) == 0)
        #expect(at(0, 9) == 0)
        #expect(at(0, 10) == 1)
        #expect(at(0, 500) == 1)       // past the end of chapter 0 stays in its last sentence
        #expect(at(1, 6) == 2)
        #expect(at(1, 7) == 3)
        #expect(at(9, 0) == 3)         // past the last chapter: last sentence
        #expect(ProsodyPassCoordinator.sentenceIndex(containing: P(chapter: 0, token: 0), in: []) == 0)
    }

    // MARK: Background handoff

    @MainActor
    private final class FakeBackgroundTime: BackgroundTimeProviding {
        private(set) var begun = 0
        private(set) var ended = 0
        var expiration: (@MainActor () -> Void)?
        func beginTask(expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
            begun += 1
            self.expiration = expiration
            return UIBackgroundTaskIdentifier(rawValue: begun)
        }
        func endTask(_ id: UIBackgroundTaskIdentifier) { ended += 1 }
    }

    /// Backgrounded with work: borrow time. Time runs out: suspend, end the task before the
    /// handler returns, keep the queue. Foregrounded: resume from the cache and finish.
    /// Red if: expiry does not suspend or does not end the task (iOS would kill the app), or
    /// foregrounding does not resume.
    @Test func backgroundExpiryHandsOffAndForegroundResumes() async {
        let rig = Rig(books: ["a": 8], delay: .milliseconds(15))
        let time = FakeBackgroundTime()
        let runner = ProsodyBackgroundRunner(pass: rig.pass, time: time)
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        await wait({ rig.model.prompts.count >= 1 }, "baking to start")

        runner.didEnterBackground()
        #expect(time.begun == 1)
        #expect(rig.pass.isBackgrounded)
        time.expiration?()                           // iOS: time is up
        #expect(time.ended == 1)
        #expect(rig.pass.isSuspended)
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.hasPendingWork)
        #expect(!rig.pass.isBaked(rig.ids["a"]!))

        runner.didBecomeActive()
        await rig.pass.waitUntilIdle()
        #expect(!rig.pass.isSuspended && !rig.pass.isBackgrounded)
        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.asked.count == 8)
    }

    /// Finishing the library in the background gives the time back at once.
    @Test func drainingTheQueueEndsTheBackgroundTask() async {
        let rig = Rig(books: ["a": 3])
        let time = FakeBackgroundTime()
        let runner = ProsodyBackgroundRunner(pass: rig.pass, time: time)
        rig.pass.isHDSynthesisActive = true          // hold the pass so we can background first
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        runner.didEnterBackground()
        #expect(time.begun == 1 && time.ended == 0)

        rig.pass.isHDSynthesisActive = false
        await rig.pass.waitUntilIdle()
        #expect(time.ended == 1)
    }

    /// With audio playing the audio background mode keeps the process alive, so the short
    /// grant expiring must give the grant back but must not stop the pass: it carries on and
    /// finishes the library.
    /// Red if: `expire()` suspends regardless of `isAudioPlaying`, or does not end the task.
    @Test func expiryWhileAudioPlaysDoesNotSuspend() async {
        let rig = Rig(books: ["a": 4])
        let time = FakeBackgroundTime()
        let runner = ProsodyBackgroundRunner(pass: rig.pass, time: time)
        rig.pass.isHDSynthesisActive = true          // hold the pass so there is real queued work
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        rig.pass.isAudioPlaying = true
        runner.didEnterBackground()
        #expect(time.begun == 1)
        #expect(rig.pass.hasPendingWork)

        time.expiration?()                           // iOS: the grant is up, audio is playing
        #expect(time.ended == 1)                     // the task is still ended before returning
        #expect(!rig.pass.isSuspended)

        rig.pass.isHDSynthesisActive = false
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.isBaked(rig.ids["a"]!))     // the pass kept going, in the background
        #expect(rig.pass.isBackgrounded)
    }

    /// Nothing to bake: backgrounding borrows no time.
    @Test func backgroundingWithNoWorkBorrowsNoTime() {
        let rig = Rig(books: ["a": 1])
        let time = FakeBackgroundTime()
        let runner = ProsodyBackgroundRunner(pass: rig.pass, time: time)
        runner.didEnterBackground()
        #expect(time.begun == 0)
    }

    // MARK: Timing

    @Test func meterReportsRateAndRollingAverage() {
        var meter = ProsodyBakeMeter()
        let t0 = Date(timeIntervalSince1970: 1_000)
        for i in 0..<5 { meter.record(milliseconds: Double(100 * (i + 1)), at: t0.addingTimeInterval(Double(i) * 6)) }
        let s = meter.snapshot(at: t0.addingTimeInterval(24))
        #expect(s.total == 5)
        #expect(s.averageMilliseconds == 300)                       // mean of 100...500
        #expect(abs(s.sentencesPerMinute - 12.5) < 0.001)           // 5 sentences over 24 s
        // Samples older than the window fall out of the rate but not the lifetime total.
        let later = meter.snapshot(at: t0.addingTimeInterval(500))
        #expect(later.sentencesPerMinute == 0)
        #expect(later.total == 5)
    }

    /// Only sentences the model generated are timed; cache hits would flatter the speed.
    @Test func cachedSentencesAreNotTimed() async {
        let rig = Rig(books: ["a": 4])
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        await rig.pass.waitUntilIdle()
        #expect(rig.pass.bakeStats.total == 4)

        // Same sentences again (a fresh pass over the same on-disk cache).
        let id = rig.ids["a"]!
        let input = await rig.source(id)!
        _ = await rig.pass.bakeSentences(bookID: id, sentences: input.sentences, positions: input.positions,
                                         using: ProsodyBaker(makeSession: rig.model.makeSession))
        #expect(rig.pass.bakeStats.total == 4)
        #expect(rig.asked.count == 4)
    }
}
