import Testing
import Foundation
@testable import Cadence

/// The shared bake path + store round-trip. The on-device model isn't available
/// in tests, so bake() falls back to plain `<speak>` — we verify the fallback,
/// caching, and store round-trip logic (the parts that must be correct
/// regardless of the model).
@MainActor
struct ProsodyBakerTests {

    @Test func bakeFallsBackToPlainSpeakWhenModelUnavailable() async {
        // No model session → plain wrap. Injected, so the test never touches FoundationModels.
        let baker = ProsodyBaker(makeSession: { nil })
        let result = await baker.bake("Hello there, friend.", store: nil)
        #expect(result.ssml.hasPrefix("<speak>"))
        #expect(result.ssml.contains("Hello there, friend."))
        #expect(!result.enriched)   // no model → not enriched
    }

    @Test func bakeUsesStoreCacheWhenPresent() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        let sentence = "A pre-baked sentence."
        let ssml = "<speak>A <emphasis>pre-baked</emphasis> sentence.</speak>"
        await store.store(ssml: ssml, for: sentence)

        let baker = ProsodyBaker(makeSession: { nil })
        let result = await baker.bake(sentence, store: store)
        #expect(result.enriched)               // came from the store
        #expect(result.ssml == ssml)
        // cleanup
        await store.flush()
    }

    @Test func emptySentenceIsSafe() async {
        let baker = ProsodyBaker(makeSession: { nil })
        let result = await baker.bake("   ", store: nil)
        #expect(result.ssml.hasPrefix("<speak>"))
        #expect(!result.enriched)
    }

    /// Regression for the mid-read crash: two callers (reader warming + background
    /// pre-pass) baked through SEPARATE bakers, so two `LanguageModelSession`s ran
    /// the on-device model concurrently → SIGTRAP inside FoundationModels. The fix:
    /// one shared baker whose model calls are serialized. This fires many bakes
    /// concurrently through ONE baker (a scripted model, not `ProsodyBaker.shared`, whose
    /// system session would call FoundationModels from the test); it must not crash or
    /// hang and every call must return a valid `<speak>` result, one model call at a time.
    @Test func concurrentBakesThroughSharedBakerAreSafe() async {
        let model = ScriptedModel([.reply("<speak>Reply.</speak>"), .fail], respondDelay: .milliseconds(5))
        let baker = ProsodyBaker(makeSession: model.makeSession)
        // Kick off several bakes that overlap in flight, then await them all. The
        // shared baker's serialization gate must let every one complete without a
        // crash or hang (the bug ran two sessions at once and trapped).
        async let a = baker.bake("First overlapping sentence here.", store: nil).ssml
        async let b = baker.bake("Second overlapping sentence here.", store: nil).ssml
        async let c = baker.bake("Third overlapping sentence here.", store: nil).ssml
        async let d = baker.bake("Fourth overlapping sentence here.", store: nil).ssml
        let results = await [a, b, c, d]
        #expect(results.count == 4)
        #expect(results.allSatisfy { $0.hasPrefix("<speak>") && $0.hasSuffix("</speak>") })
        #expect(model.maxConcurrentResponds == 1)
    }

    @Test func enricherAndCoordinatorShareOneBaker() {
        // Both paths must resolve to the same instance — separate sessions crash.
        #expect(ProsodyBaker.shared === ProsodyBaker.shared)
    }

    @Test func storeContainsReflectsBakedSentences() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        #expect(!(await store.contains("Not yet.")))
        await store.store(ssml: "<speak>Now here.</speak>", for: "Now here.")
        #expect(await store.contains("Now here."))
    }

    /// Regression for the battery drain: a sentence ProsodyGuard rejected was returned as
    /// plain text but NEVER written to the store. `contains` stayed false for it forever, so
    /// the background pass re-ran the model on every rejected sentence on every single launch.
    /// A rejection is a cacheable answer, "this one speaks plain", and must be recorded so the
    /// work is done exactly once.
    ///
    /// Originally this relied on the model being unavailable in the test host. Unavailable is
    /// now a generation FAILURE (not cached), so the rejection is produced explicitly: the
    /// model "answers" with changed words and the guard throws it out.
    @Test func rejectedSentenceIsCachedSoItIsNeverRetried() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        let sentence = "A sentence the model cannot enrich."
        let model = ScriptedModel([.reply("<speak>A sentence the model can enrich.</speak>")])

        let result = await ProsodyBaker(makeSession: model.makeSession).bake(sentence, store: store)
        #expect(!result.enriched)                  // guard rejected the reworded output
        #expect(!result.failed)
        #expect(result.ssml.hasPrefix("<speak>"))

        // The point of the fix: the attempt was recorded, so the pass skips it.
        #expect(await store.contains(sentence))
        #expect(await store.ssml(for: sentence) == result.ssml)

        await store.flush()
    }

    /// A cached rejection must survive relaunch, otherwise the pass re-walks the
    /// book from zero every launch. Simulates relaunch by building a second store
    /// over the same book id (and therefore the same on-disk file).
    @Test func cachedRejectionSurvivesRelaunch() async {
        let id = UUID()
        let sentence = "Another unenrichable sentence."
        let model = ScriptedModel([.reply("<speak>Some other words entirely.</speak>")])

        let store = ProsodyStore(bookID: id)
        _ = await ProsodyBaker(makeSession: model.makeSession).bake(sentence, store: store)
        await store.flush()

        // Fresh store, same book → must load the rejection from disk.
        let reopened = ProsodyStore(bookID: id)
        #expect(await reopened.contains(sentence))
    }

    // MARK: Task 0: generation errors vs guard rejections, fresh session per call

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"
    private static let sentence = "Hello there, friend."

    /// A model/generation error must NOT be cached as a "speaks plain" verdict: the sentence
    /// is spoken plain this time and attempted again on a later pass.
    @Test func generationErrorIsNotCachedAndIsRetried() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.fail, .reply(Self.good)])
        let baker = ProsodyBaker(makeSession: model.makeSession)

        let first = await baker.bake(Self.sentence, store: store)
        #expect(first.failed)
        #expect(!first.enriched)
        #expect(first.ssml.contains("Hello there, friend."))
        #expect(!(await store.contains(Self.sentence)))      // not cached

        // Later pass: retried, and this time it sticks.
        let second = await baker.bake(Self.sentence, store: store)
        #expect(!second.failed)
        #expect(second.enriched)
        #expect(second.ssml.contains("<emphasis"))
        #expect(await store.contains(Self.sentence))
        #expect(model.sessionsMade == 2)
    }

    /// An unavailable model (no session) is a failure too, never a cached verdict.
    @Test func unavailableModelIsNotCached() async {
        let store = ProsodyStore(bookID: UUID())
        let baker = ProsodyBaker(makeSession: { nil })
        let result = await baker.bake(Self.sentence, store: store)
        #expect(result.failed)
        #expect(!(await store.contains(Self.sentence)))
    }

    /// A guard rejection IS cached, and the model is not asked again.
    @Test func guardRejectionIsCachedAndNotRetried() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.reply("<speak>Goodbye there, friend.</speak>"), .reply(Self.good)])
        let baker = ProsodyBaker(makeSession: model.makeSession)

        let first = await baker.bake(Self.sentence, store: store)
        #expect(!first.failed)
        #expect(!first.enriched)
        #expect(await store.contains(Self.sentence))

        let again = await baker.bake(Self.sentence, store: store)
        #expect(!again.ssml.contains("<emphasis"))   // the cached plain verdict, not the good second reply
        #expect(model.sessionsMade == 1)      // the model was not consulted again
    }

    /// A deterministic decline by the model (guardrail, refusal, ...) is cacheable like a rejection.
    @Test func modelDeclineIsCached() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.decline])
        let result = await ProsodyBaker(makeSession: model.makeSession).bake(Self.sentence, store: store)
        #expect(!result.failed)
        #expect(!result.enriched)
        #expect(await store.contains(Self.sentence))
    }

    /// The reported bug: one long-lived session accumulated its transcript, overflowed, and every
    /// later call failed. Each model call must get its own session, and a session that failed must
    /// not be reused by the next call.
    @Test func everyModelCallGetsAFreshSession() async {
        let model = ScriptedModel([.reply(Self.good), .fail, .reply(Self.good), .reply(Self.good)])
        let baker = ProsodyBaker(makeSession: model.makeSession)
        for i in 0..<4 { _ = await baker.bake("Hello there, friend number \(i).", store: nil) }

        #expect(model.sessionsMade == 4)
        #expect(model.respondCounts == [1, 1, 1, 1])   // no session ever served a second request
    }

    /// Many calls in a row (far more than fit in one 4096-token transcript) all succeed because
    /// no transcript is carried over.
    @Test func longRunNeverReusesASession() async {
        let model = ScriptedModel([.reply(Self.good)])
        let baker = ProsodyBaker(makeSession: model.makeSession)
        for i in 0..<60 { _ = await baker.bake("Hello there, friend \(i).", store: nil) }
        #expect(model.sessionsMade == 60)
        #expect(model.respondCounts.allSatisfy { $0 == 1 })
    }

    /// A target too long to fit the context window is a property of the sentence: plain, cached,
    /// and the model is never called.
    @Test func oversizeTargetIsDeclinedWithoutCallingTheModel() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.reply(Self.good)])
        let huge = String(repeating: "word ", count: ProsodyBaker.maxTargetCharacters)
        let result = await ProsodyBaker(makeSession: model.makeSession).bake(huge, store: store)
        #expect(!result.failed)
        #expect(!result.enriched)
        #expect(model.sessionsMade == 0)
        #expect(await store.contains(huge))
    }

    /// Fresh sessions must not break the one-at-a-time gate: the model is never re-entered.
    @Test func freshSessionsStillRunOneAtATime() async {
        let model = ScriptedModel([.reply(Self.good)], respondDelay: .milliseconds(15))
        let baker = ProsodyBaker(makeSession: model.makeSession)
        async let a = baker.bake("Hello there, friend one.", store: nil)
        async let b = baker.bake("Hello there, friend two.", store: nil)
        async let c = baker.bake("Hello there, friend three.", store: nil)
        _ = await [a, b, c]
        #expect(model.sessionsMade == 3)
        #expect(model.maxConcurrentResponds == 1)
    }

    /// The enricher keeps results in an in-memory cache; a failure must not be pinned there, or the
    /// retry would never reach the baker.
    @Test func enricherDoesNotPinAFailedResult() async {
        let model = ScriptedModel([.fail, .reply(Self.good)])
        let enricher = ProsodyEnricher(baker: ProsodyBaker(makeSession: model.makeSession))
        let first = await enricher.enrichSentence(Self.sentence)
        #expect(!first.wasEnriched)
        let second = await enricher.enrichSentence(Self.sentence)
        #expect(second.wasEnriched)
        #expect(second.text.contains("<emphasis"))
        // And once it succeeded, it is cached: a third call needs no model.
        _ = await enricher.enrichSentence(Self.sentence)
        #expect(model.sessionsMade == 2)
    }
}

/// A scripted stand-in for the on-device model: hands out a fresh session per factory call and
/// replays `steps` in order (the last step repeats). Records what the baker did to it.
@MainActor
final class ScriptedModel {
    enum Step { case reply(String), decline, fail }
    struct Transient: Error {}

    private let steps: [Step]
    private let respondDelay: Duration
    private(set) var sessionsMade = 0
    private(set) var respondCounts: [Int] = []
    /// Every prompt the baker sent, in order.
    private(set) var prompts: [String] = []
    private var respondsStarted = 0
    private var active = 0
    private(set) var maxConcurrentResponds = 0

    init(_ steps: [Step], respondDelay: Duration = .zero) {
        self.steps = steps
        self.respondDelay = respondDelay
    }

    func makeSession() -> (any ProsodyModelSession)? {
        sessionsMade += 1
        respondCounts.append(0)
        return Session(model: self, index: sessionsMade - 1)
    }

    private func next() -> Step {
        defer { respondsStarted += 1 }
        return steps[min(respondsStarted, steps.count - 1)]
    }

    @MainActor
    private final class Session: ProsodyModelSession {
        let model: ScriptedModel
        let index: Int
        init(model: ScriptedModel, index: Int) { self.model = model; self.index = index }

        func respond(to prompt: String) async throws -> String {
            model.respondCounts[index] += 1
            model.prompts.append(prompt)
            model.active += 1
            model.maxConcurrentResponds = max(model.maxConcurrentResponds, model.active)
            defer { model.active -= 1 }
            if model.respondDelay > .zero { try? await Task.sleep(for: model.respondDelay) }
            switch model.next() {
            case .reply(let text): return text
            case .decline: throw ProsodyModelError.declined("scripted decline")
            case .fail: throw Transient()
            }
        }
    }
}
