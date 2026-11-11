import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The prosody-enrichment engine — the "make the read sound human" feature.
///
/// Concept (validated by research): raw ebook prose read by any TTS engine is
/// flat because the engine doesn't know where emphasis, pauses, and beats fall.
/// Apple's on-device Foundation Models (~3B, iOS 26+) annotate the text with
/// prosody hints *before* it reaches the voice, giving a more natural pace and
/// inflection — all on-device, no network, no per-book cost.
///
/// Safety: the on-device model is known to hallucinate, so we NEVER trust its
/// output blindly. `ProsodyGuard` verifies the model only inserted allowed SSML
/// markup and preserved every word; anything else is discarded and the original
/// text is spoken. That check is what makes this safe to ship on by default.
enum ProsodyMode {
    case passthrough        // speak text exactly as written
    case foundationModel    // enrich via on-device Foundation Models, verified
}

struct EnrichedText: Equatable {
    let text: String
    let wasEnriched: Bool
}

@MainActor
final class ProsodyEnricher {
    /// Default to on-device enrichment; the enricher self-checks availability and
    /// falls back to passthrough when the model isn't usable on this device.
    var mode: ProsodyMode = .foundationModel

    /// In-memory cache for this session (fast path for re-reads within a run).
    private var cache: [String: EnrichedText] = [:]

    /// On-disk cache for the current book, so a completed prosody pass survives
    /// relaunch and is never recomputed. Set when a book is opened.
    var store: ProsodyStore?

    /// The shared enrich→verify→store path. Production always uses `ProsodyBaker.shared`
    /// (one serialization gate app-wide); the parameter exists so tests can inject a baker.
    private let baker: ProsodyBaker

    init(baker: ProsodyBaker = .shared) {
        self.baker = baker
    }

    /// Whether this enricher may call the model. Set by the reading session from the user's
    /// "Prepare narration" switch (`ProsodyPassCoordinator.isPreparationEnabled`, its one home).
    /// While false, narration still uses whatever the disk cache already holds and speaks the
    /// rest plain, and nothing here calls Foundation Models.
    var allowsGeneration: @MainActor () -> Bool = { true }

    /// User pronunciation corrections, applied to the final SSML so mispronounced
    /// names/words read right. Set when a book is opened.
    var lexicon: PronunciationLexicon?

    /// Enrich a SINGLE sentence into `<speak>`-wrapped SSML, ready for
    /// `AVSpeechUtterance(ssmlRepresentation:)`. This is the streaming path: one
    /// short model call, verified by `ProsodyGuard`, cached in memory and on disk.
    /// On any failure or when disabled, returns the plain sentence wrapped in
    /// `<speak>` so the caller can uniformly build an SSML utterance.
    func enrichSentence(_ sentence: String, context: ProsodyContext = .standalone) async -> EnrichedText {
        let base = await enrichSentenceRaw(sentence, context: context)
        return applyLexiconIfNeeded(to: base, sentence: sentence)
    }

    /// Non-blocking enrichment for streaming playback.
    ///
    /// Returns the enriched SSML ONLY if it's already in the in-memory cache
    /// (instant). Otherwise it returns the plain sentence immediately AND kicks
    /// off enrichment in the background (fire-and-forget, never cancelled) so the
    /// result is cached for next time. This is what keeps playback from starving:
    /// we never block the audio queue on the on-device model, and we never cancel
    /// an in-flight model call (cancellation was corrupting it — CancellationError
    /// / unsafeForcedSync — and causing play/pause stutter).
    func enrichSentenceNonBlocking(_ sentence: String, context: ProsodyContext = .standalone) -> EnrichedText {
        if mode == .foundationModel, let cached = cache[sentence] {
            return applyLexiconIfNeeded(to: cached, sentence: sentence)
        }
        // Not ready → warm it in the background for next time, speak plain now.
        if mode == .foundationModel, isModelAvailable, cache[sentence] == nil {
            Task { [weak self] in _ = await self?.enrichSentenceRaw(sentence, context: context) }
        }
        let plain = EnrichedText(text: Self.wrap(sentence), wasEnriched: false)
        return applyLexiconIfNeeded(to: plain, sentence: sentence)
    }

    private func applyLexiconIfNeeded(to base: EnrichedText, sentence: String) -> EnrichedText {
        // Apply pronunciation corrections LAST — they're user state independent of
        // the book, so they're never baked into the disk cache, and they operate
        // on text outside existing SSML tags.
        guard let lexicon, lexicon.hasMatches(in: sentence) else { return base }
        let subbed = Self.applyLexicon(lexicon, to: base.text)
        return EnrichedText(text: subbed, wasEnriched: base.wasEnriched)
    }

    /// Enrich (or passthrough), cached, WITHOUT lexicon substitution.
    private func enrichSentenceRaw(_ sentence: String, context: ProsodyContext) async -> EnrichedText {
        if let cached = cache[sentence] { return cached }
        guard mode == .foundationModel else {
            return EnrichedText(text: Self.wrap(sentence), wasEnriched: false)
        }
        guard allowsGeneration() else {
            // Preparation is switched off: cache only, no model call. A miss is plain for now
            // and is not remembered, so switching back on enriches it.
            if let store, let cached = await store.ssml(for: sentence) {
                let result = EnrichedText(text: cached, wasEnriched: true)
                cache[sentence] = result
                return result
            }
            return EnrichedText(text: Self.wrap(sentence), wasEnriched: false)
        }
        // The shared baker handles cache-check → model → ProsodyGuard → store.
        let baked = await baker.bake(sentence, store: store, context: context)
        let result = EnrichedText(text: baked.ssml, wasEnriched: baked.enriched)
        // A generation FAILURE is plain for this time only. Pinning it here would turn a
        // transient error into a permanent "speaks plain" for the rest of the session.
        if !baked.failed { cache[sentence] = result }
        return result
    }

    /// Apply pronunciation `<sub>` substitutions to SSML, only on text OUTSIDE
    /// existing tags (so we don't corrupt `<break/>`/`<emphasis>` markup).
    static func applyLexicon(_ lexicon: PronunciationLexicon, to ssml: String) -> String {
        var out = ""
        var insideTag = false
        var textRun = ""
        for ch in ssml {
            if ch == "<" {
                if !textRun.isEmpty { out += lexicon.applySSML(to: textRun); textRun = "" }
                insideTag = true
                out.append(ch)
            } else if ch == ">" {
                insideTag = false
                out.append(ch)
            } else if insideTag {
                out.append(ch)
            } else {
                textRun.append(ch)
            }
        }
        if !textRun.isEmpty { out += lexicon.applySSML(to: textRun) }
        return out
    }

    // SSML helpers forward to the shared baker so there's one implementation.
    static func wrap(_ text: String) -> String { ProsodyBaker.wrap(text) }
    static func ensureSpeakWrapped(_ s: String) -> String { ProsodyBaker.ensureSpeakWrapped(s) }
    static func xmlEscape(_ s: String) -> String { ProsodyBaker.xmlEscape(s) }
    static func unfence(_ s: String) -> String { ProsodyBaker.unfence(s) }

    /// Whether the on-device model is usable. One home: `ProsodyBaker.isModelAvailable` (cached).
    var isModelAvailable: Bool { ProsodyBaker.isModelAvailable }

    /// Break a chapter into paragraph-sized groups. Retained for tests.
    static func segment(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
