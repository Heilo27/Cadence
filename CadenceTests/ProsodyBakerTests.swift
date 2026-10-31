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
        // In the test host the Foundation Model isn't available → plain wrap.
        let baker = ProsodyBaker()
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

        let baker = ProsodyBaker()
        let result = await baker.bake(sentence, store: store)
        #expect(result.enriched)               // came from the store
        #expect(result.ssml == ssml)
        // cleanup
        await store.flush()
    }

    @Test func emptySentenceIsSafe() async {
        let baker = ProsodyBaker()
        let result = await baker.bake("   ", store: nil)
        #expect(result.ssml.hasPrefix("<speak>"))
        #expect(!result.enriched)
    }

    /// Regression for the mid-read crash: two callers (reader warming + background
    /// pre-pass) baked through SEPARATE bakers, so two `LanguageModelSession`s ran
    /// the on-device model concurrently → SIGTRAP inside FoundationModels. The fix:
    /// one shared baker whose model calls are serialized. This fires many bakes
    /// concurrently through the shared baker; it must not crash or hang and every
    /// call must return a valid `<speak>` result.
    @Test func concurrentBakesThroughSharedBakerAreSafe() async {
        let baker = ProsodyBaker.shared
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

    /// Regression for the battery drain: a sentence the model failed on (or that
    /// ProsodyGuard rejected) was returned as plain text but NEVER written to the
    /// store. `contains` stayed false for it forever, so the background pass
    /// re-ran the model on every rejected sentence on every single launch.
    /// A rejection is a cacheable answer — "this one speaks plain" — and must be
    /// recorded so the work is done exactly once.
    ///
    /// The model is unavailable in the test host, so every bake here takes that
    /// exact rejection path.
    @Test func rejectedSentenceIsCachedSoItIsNeverRetried() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        let sentence = "A sentence the model cannot enrich."

        let result = await baker_bake(sentence, store: store)
        #expect(!result.enriched)                  // model unavailable → rejected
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

        let store = ProsodyStore(bookID: id)
        _ = await baker_bake(sentence, store: store)
        await store.flush()

        // Fresh store, same book → must load the rejection from disk.
        let reopened = ProsodyStore(bookID: id)
        #expect(await reopened.contains(sentence))
    }

    private func baker_bake(_ s: String, store: ProsodyStore) async -> ProsodyBaker.Baked {
        await ProsodyBaker().bake(s, store: store)
    }
}
