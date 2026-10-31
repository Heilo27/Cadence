import Testing
import Foundation
@testable import Cadence

/// The background pass's stop / fault / done-marking rules, driven through the
/// `bakeSentences` seam with a `ScriptedModel`: no SwiftData `Book`, no stored EPUB, and no
/// reliance on `isAvailable` (always false under a test host).
@MainActor
struct ProsodyPassCoordinatorTests {

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"

    /// A coordinator over a scratch defaults suite (the real baked-book set is untouched) and
    /// no throttle (the production 200 ms per sentence would make these tests slow).
    private func makeCoordinator() -> ProsodyPassCoordinator {
        let suite = "ProsodyPassCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return ProsodyPassCoordinator(throttle: .zero, defaults: defaults)
    }

    /// `count` distinct sentences (distinct so the store never answers one for another).
    private func sentences(_ count: Int) -> [(text: String, context: ProsodyContext)] {
        (0..<count).map { ("Hello there, friend number \($0).", .standalone) }
    }

    /// The pass gives up after `maxConsecutiveFailures` failures in a row: it stops asking the
    /// model, faults, drops the queue, and leaves the book unmarked.
    /// Red if: the stop is removed or the threshold changes (sessionsMade would not be 10).
    @Test func stopsAfterTenConsecutiveFailures() async {
        let coordinator = makeCoordinator()
        let model = ScriptedModel([.fail])
        let baker = ProsodyBaker(makeSession: model.makeSession)
        let id = UUID()

        let finished = await coordinator.bakeSentences(bookID: id, sentences: sentences(25), using: baker)

        #expect(ProsodyPassCoordinator.maxConsecutiveFailures == 10)
        #expect(finished)                           // nothing left to resume this launch
        #expect(model.sessionsMade == 10)           // 10th failure stopped it; 11th never asked
        #expect(coordinator.progress[id] == 0)      // failures are not progress
        #expect(!coordinator.isBaked(id))
    }

    /// Red if: `modelFaulted` is never set (or set early).
    @Test func tenConsecutiveFailuresSetModelFaulted() async {
        let coordinator = makeCoordinator()
        #expect(!coordinator.modelFaulted)

        // Nine failures: not yet.
        let nine = ScriptedModel([.fail])
        _ = await coordinator.bakeSentences(bookID: UUID(), sentences: sentences(9),
                                            using: ProsodyBaker(makeSession: nine.makeSession))
        #expect(!coordinator.modelFaulted)

        // Ten: faulted.
        let ten = ScriptedModel([.fail])
        _ = await coordinator.bakeSentences(bookID: UUID(), sentences: sentences(10),
                                            using: ProsodyBaker(makeSession: ten.makeSession))
        #expect(coordinator.modelFaulted)
        #expect(ten.sessionsMade == 10)
        #expect(!coordinator.isAvailable)
    }

    /// The count is of CONSECUTIVE failures: a success in between resets it.
    /// Red if: the reset on success is removed (the 10th failure overall would fault).
    @Test func successResetsTheConsecutiveFailureCount() async {
        let coordinator = makeCoordinator()
        let steps: [ScriptedModel.Step] = Array(repeating: .fail, count: 9) + [.reply(Self.good)]
            + Array(repeating: .fail, count: 9) + [.reply(Self.good)]
        let model = ScriptedModel(steps)
        let id = UUID()

        let finished = await coordinator.bakeSentences(bookID: id, sentences: sentences(20),
                                                       using: ProsodyBaker(makeSession: model.makeSession))

        #expect(finished)
        #expect(!coordinator.modelFaulted)
        #expect(model.sessionsMade == 20)           // walked the whole book
        #expect(coordinator.progress[id] == 2.0 / 20.0)
        #expect(!coordinator.isBaked(id))           // 18 sentences still unbaked
    }

    /// A book that finishes with any failed sentence is NOT marked done, so the next launch
    /// re-walks it and retries the failures.
    /// Red if: markDone is called regardless of `failures`.
    @Test func failedSentenceKeepsTheBookUnmarkedAndBelowFullProgress() async {
        let coordinator = makeCoordinator()
        let model = ScriptedModel([.reply(Self.good), .fail, .reply(Self.good)])
        let id = UUID()

        let finished = await coordinator.bakeSentences(bookID: id, sentences: sentences(3),
                                                       using: ProsodyBaker(makeSession: model.makeSession))

        #expect(finished)
        #expect(!coordinator.modelFaulted)
        #expect(!coordinator.isBaked(id))
        #expect(coordinator.progress[id] == 2.0 / 3.0)
    }

    /// Positive control: with no failures the book is marked done and reaches 1.0, so the
    /// "not marked" assertions above can only be failing for the failure.
    @Test func cleanRunMarksTheBookDone() async {
        let coordinator = makeCoordinator()
        let model = ScriptedModel([.reply(Self.good)])
        let id = UUID()

        let finished = await coordinator.bakeSentences(bookID: id, sentences: sentences(4),
                                                       using: ProsodyBaker(makeSession: model.makeSession))

        #expect(finished)
        #expect(coordinator.isBaked(id))
        #expect(coordinator.progress[id] == 1.0)
        #expect(!coordinator.modelFaulted)
    }

    /// The fault-stop path also leaves the book unmarked even when some sentences were baked
    /// first (a partial book must not be recorded as done).
    @Test func faultStopAfterSomeSuccessesDoesNotMarkDone() async {
        let coordinator = makeCoordinator()
        let steps: [ScriptedModel.Step] = [.reply(Self.good), .reply(Self.good)] + [.fail]
        let model = ScriptedModel(steps)
        let id = UUID()

        _ = await coordinator.bakeSentences(bookID: id, sentences: sentences(30),
                                            using: ProsodyBaker(makeSession: model.makeSession))

        #expect(coordinator.modelFaulted)
        #expect(model.sessionsMade == 12)           // 2 baked + 10 consecutive failures
        #expect(coordinator.progress[id] == 2.0 / 30.0)
        #expect(!coordinator.isBaked(id))
    }
}
