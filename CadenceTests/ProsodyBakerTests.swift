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

    @Test func storeContainsReflectsBakedSentences() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        #expect(!(await store.contains("Not yet.")))
        await store.store(ssml: "<speak>Now here.</speak>", for: "Now here.")
        #expect(await store.contains("Now here."))
    }
}
